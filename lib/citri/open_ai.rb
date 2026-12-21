require 'json'
require 'securerandom'
require 'uri'
require_relative 'cancelled'
require_relative 'metrics'
require_relative 'monitor_page'

module Citri
  # An OpenAI-compatible Rack application for engines that include it. This
  # module handles routing, JSON, the fields every engine treats alike, SSE
  # framing and timings. The engine provides:
  #
  #   model_id, context_size   the reported model ID and context capacity
  #   properties               engine fields of GET /props
  #   default_seed             the seed of requests without one (nil: random)
  #   max_output_tokens        the output cap of requests without one (nil: none)
  #   prepare(request)         render and tokenize, raising ArgumentError for a
  #                            bad request; returns an object with prompt_tokens
  #   complete(prepared, request, limit, timings) { |field, value| }
  #                            generate, yielding :content, :reasoning_content
  #                            or :tool_calls; returns [finish_reason, cached_tokens]
  #   close
  #   memory_cache               the prompt cache for the memory guard, or nil;
  #                            the guard checks resident_bytes and may drop_all
  #
  # complete runs with the slot held, one request at a time, and reports the
  # prompt and each token through timings. Output buffers text for it.
  module OpenAI
    KEEPALIVE_SECONDS = 1
    SAMPLE_FIELDS = %w[temperature reasoning_temperature top_k top_p min_p presence_penalty repetition_penalty].freeze
    ROUTES = %w[/v1 /props /slots /health /tools /metrics /monitor].freeze
    SLOT = Mutex.new
    DEFAULT_MEMORY_FLOOR_MIB = 2048

    # A completion request after the checks common to every engine. sampling
    # holds the request's sampling fields as symbols.
    Request = Struct.new(:chat, :data, :sampling, :seed, :stops, :cache_key, :reuse, keyword_init: true)

    class Timings
      attr_reader :predicted_n
      # Called with llama.cpp's prompt_progress fields during prefill.
      attr_accessor :on_progress
      # Called with the new predicted_n after each record_token.
      attr_accessor :on_token

      def start_prompt(fresh, cached)
        @prompt_n, @cache_n = fresh, cached
        @predicted_n = 0
        @start = clock
        @processed = cached
        report_progress
      end

      # Set by PromptCache#generate to the cache park the request used;
      # recorded into /metrics history so keyless requests stay traceable.
      attr_accessor :cache_session

      def advance_prompt(n)
        @processed += n
        report_progress
      end

      def finish_prompt
        @decode_start = clock
        @processed = @cache_n + @prompt_n
        report_progress
      end

      private def report_progress
        @on_progress&.call(total: @cache_n + @prompt_n, cache: @cache_n, processed: @processed,
                           time_ms: (clock - @start).round)
      end

      def record_token(phase = nil)
        @predicted_n += 1
        @last_token = clock
        @on_token&.call(@predicted_n, phase)
      end

      def record_drafts(offered, accepted)
        @drafts_offered = (@drafts_offered || 0) + offered
        @drafts_accepted = (@drafts_accepted || 0) + accepted
      end

      def to_h
        prompt_ms = @prompt_n.positive? ? @decode_start - @start : 0.0
        steps = [@predicted_n - 1, 0].max
        decode_ms = steps.positive? ? @last_token - @decode_start : 0.0
        {cache_n: @cache_n, prompt_n: @prompt_n, prompt_ms: prompt_ms,
         prompt_per_token_ms: @prompt_n.positive? ? prompt_ms / @prompt_n : 0.0,
         prompt_per_second: prompt_ms.positive? ? 1000 * @prompt_n / prompt_ms : 0.0,
         predicted_n: @predicted_n, predicted_ms: decode_ms,
         predicted_per_token_ms: steps.positive? ? decode_ms / steps : 0.0,
         predicted_per_second: decode_ms.positive? ? 1000 * steps / decode_ms : 0.0,
          drafts_offered: @drafts_offered || 0, drafts_accepted: @drafts_accepted || 0}
      end

      private def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)
    end

    # Token pieces can split a UTF-8 character or a requested stop sequence.
    # Hold the unfinished suffix until the next token or end of generation.
    class Output
      def initialize(stops, &emit)
        @stops, @emit = stops, emit
        @decoder = Encoding::Converter.new('UTF-8', 'UTF-16LE', invalid: :replace, undef: :replace)
        @pending = +''
      end

      def write(bytes)
        @pending << @decoder.convert(bytes).encode('UTF-8')
        if (at = @stops.filter_map { |s| @pending.index(s) }.min)
          @emit.call(@pending[0,at]) if at.positive?
          return false
        end
        keep = @stops.map do |s|
          [s.size-1, @pending.size].min.downto(1).find { |n| @pending.end_with?(s[0,n]) } || 0
        end.max || 0
        n = @pending.size - keep
        @emit.call(@pending.slice!(0,n)) if n.positive?
        true
      end

      def finish
        @pending << @decoder.finish.encode('UTF-8')
        @emit.call(@pending) unless @pending.empty?
      end
    end

    def call(env)
      @metrics ||= Metrics.new
      @openai_created ||= Time.now.to_i
      route = env['PATH_INFO'].to_s
      method = env['REQUEST_METHOD']
      model = {id: model_id, object: 'model', created: @openai_created, owned_by: 'citri'}
      result = case route
               when '/health' then {status: 'ok'}
               when '/props' then {role: 'model', model_alias: model_id, total_slots: 1}.merge(properties)
               when '/tools' then []
               when '/slots' then [{id: 0, is_processing: SLOT.locked?, n_ctx: context_size}]
               when '/metrics', '/metrics/prometheus'
                 return openai_error(405, 'Use GET') unless %w[GET HEAD].include?(method)
                 params = URI.decode_www_form(env['QUERY_STRING'].to_s).to_h
                 if route == '/metrics/prometheus' || params['format'] == 'prometheus' ||
                    env['HTTP_ACCEPT'].to_s.downcase.include?('text/plain') ||
                    env['HTTP_ACCEPT'].to_s.downcase.include?('openmetrics')
                   return [200, {'content-type' => 'text/plain; version=0.0.4'}, [@metrics.prometheus]]
                 end
                 limit = Integer(params['limit'], exception: false)
                 limit = nil if limit.nil? || limit <= 0
                 snapshot = @metrics.snapshot(all_requests: params['all_requests'] == 'true', limit: limit)
                 payload = {engine: {model: model_id, max_context: context_size,
                                     images: properties.dig(:modalities, :vision) == true}}
                   .merge(snapshot)
                   .merge(totals: snapshot[:totals].merge(created: @openai_created), time: Time.now.to_f)
                 return [200, {'content-type' => 'application/json'}, [JSON.generate(payload)]]
               when '/monitor'
                 return openai_error(405, 'Use GET') unless %w[GET HEAD].include?(method)
                 return [200, {'content-type' => 'text/html'}, [MonitorPage.monitor_page]]
               when '/v1/models' then {object: 'list', data: [model]}
               when "/v1/models/#{model_id}" then model
               when '/v1/chat/completions', '/v1/completions'
                 return openai_error(405, 'Use POST') unless method == 'POST'
                 return openai_error(415, 'Expected application/json') unless env['CONTENT_TYPE'].to_s.split(';').first == 'application/json'
                 data = JSON.parse(env['rack.input'].read.to_s)
                 raise ArgumentError, 'expected a JSON object' unless data.is_a?(Hash)
                 return openai_error(404, 'Unknown model', 'model_not_found') if data['model'] && data['model'] != model_id
                 return completion(data, route == '/v1/chat/completions', env['HTTP_X_CONVERSATION_ID'])
               else return openai_error(404, 'Unknown endpoint')
               end
      return openai_error(405, 'Use GET') unless %w[GET HEAD].include?(method)
      [200, {'content-type' => 'application/json'}, [JSON.generate(result)]]
    rescue JSON::ParserError
      openai_error(400, 'Invalid JSON')
    rescue ArgumentError => e
      openai_error(400, e.message)
    rescue StandardError => e
      warn "citri: #{e.full_message}"
      openai_error(500, 'Inference failed')
    end

    # Engine hook: the object the memory guard inspects before each completion
    # (resident_bytes) and frees when it refuses (drop_all). nil: no cache.
    def memory_cache = nil

    # CITRI_MEMORY_FLOOR_MIB in MiB; 0 disables the guard. Missing, empty,
    # non-integer or negative falls back to the default.
    def self.memory_floor_mib
      raw = ENV['CITRI_MEMORY_FLOOR_MIB']
      floor = begin
                Integer(raw, 10)
              rescue ArgumentError, TypeError
                DEFAULT_MEMORY_FLOOR_MIB
              end
      floor.negative? ? DEFAULT_MEMORY_FLOOR_MIB : floor
    end

    # MemAvailable from /proc/meminfo in bytes; nil when unreadable or absent.
    def self.available_memory_bytes
      line = File.read('/proc/meminfo')[/MemAvailable:\s+(\d+)\s+kB/, 1]
      line && line.to_i * 1024
    rescue SystemCallError
      nil
    end

    private

    def openai_error(status, message, code = nil)
      [status, {'content-type' => 'application/json'},
       [JSON.generate(error: {message: message, type: status == 500 ? 'server_error' : 'invalid_request_error', code: code})]]
    end

    def completion(data, chat, conversation_id)
      raise ArgumentError, 'only one choice is supported' unless data.fetch('n',1) == 1
      if data['logprobs'] || (data['logit_bias'] && data['logit_bias'] != {}) || data['echo'] || data['suffix']
        raise ArgumentError, 'log probabilities, logit bias, echo and suffix are unsupported'
      end
      if data['continue_final_message'] || data['add_generation_prompt'] == false
        raise ArgumentError, 'continuing a partial assistant message is unsupported'
      end
      raise ArgumentError, 'only text output is supported' if data['response_format'] && data['response_format'] != {'type'=>'text'}
      raise ArgumentError, 'frequency_penalty is unsupported' unless data.fetch('frequency_penalty',0) == 0
      stream = data.fetch('stream',false)
      raise ArgumentError, 'stream must be boolean' unless [true,false].include?(stream)
      live_timings = data.fetch('timings_per_token', false)
      raise ArgumentError, 'timings_per_token must be boolean' unless [true,false].include?(live_timings)
      progress = data.fetch('return_progress', false)
      raise ArgumentError, 'return_progress must be boolean' unless [true,false].include?(progress)
      options = data.slice(*SAMPLE_FIELDS).transform_keys(&:to_sym)
      options[:repetition_penalty] ||= data['repeat_penalty'] if data.key?('repeat_penalty')
      raise ArgumentError, 'sampling parameters must be numeric' unless options.values.all? { |v| v.is_a?(Numeric) }
      raise ArgumentError, 'top_k must be an integer' if options.key?(:top_k) && !options[:top_k].is_a?(Integer)
      # Without --seed or a seed in the request, each request samples with its own.
      seed = data.fetch('seed') { default_seed || SecureRandom.random_number(1 << 31) }
      raise ArgumentError, 'seed must be an integer' unless seed.is_a?(Integer)
      stops = data['stop'] || []
      stops = [stops] if stops.is_a?(String)
      raise ArgumentError, 'stop expects up to four nonempty strings' unless stops.is_a?(Array) && stops.size <= 4 && stops.all? { |s| s.is_a?(String) && !s.empty? }
      stream_options = data.fetch('stream_options', {})
      raise ArgumentError, 'expected an object for stream_options' unless stream_options.is_a?(Hash)
      cache_key = data.fetch('prompt_cache_key',conversation_id)
      raise ArgumentError, 'prompt_cache_key must be a string' unless cache_key.nil? || cache_key.is_a?(String)
      reuse = data.fetch('cache_prompt',true)
      raise ArgumentError, 'cache_prompt must be boolean' unless [true,false].include?(reuse)
      request = Request.new(chat: chat, data: data, sampling: options, seed: seed, stops: stops, cache_key: cache_key, reuse: reuse)

      if (reason = memory_guard_reason)
        @metrics.record(id: "rejected-#{SecureRandom.hex(12)}", time: Time.now.to_f, duration_s: 0.0,
                        finish: 'rejected', prompt_tokens: 0, cached_tokens: 0, output_tokens: 0,
                        prompt_ms: 0.0, decode_ms: 0.0, decode_tok_s: 0.0,
                        cache_key: cache_key, conversation_id: conversation_id, error_message: reason)
        return openai_error(503, "Server memory too low (#{reason})", 'memory_guard')
      end

      prepared = prepare(request)
      prompt_tokens = prepared.prompt_tokens
      room = context_size - prompt_tokens
      raise ArgumentError, "prompt has #{prompt_tokens} tokens with a context size of #{context_size}" unless room.positive?
      pre_encode = data['n_predict'] == 0 && !data.key?('max_tokens') && !data.key?('max_completion_tokens')
      limit = data.fetch('max_completion_tokens') { data.fetch('max_tokens') { data.fetch('n_predict', max_output_tokens || room) } }
      limit = room if limit == -1 && !data.key?('max_completion_tokens')
      raise ArgumentError, 'expected a positive integer token limit' unless pre_encode || (limit.is_a?(Integer) && limit.positive?)
      limit = [room, limit].min

      base = {id: "#{chat ? 'chatcmpl' : 'cmpl'}-#{SecureRandom.hex(12)}", model: model_id, created: Time.now.to_i,
              object: chat ? (stream ? 'chat.completion.chunk' : 'chat.completion') : 'text_completion'}
      timings = Timings.new
      # Shared with stream_response so a client disconnect is recorded distinctly
      # from a server error.
      disconnect_flag = {disconnected: false}
      response_text = +''
      generate = proc do |&emit|
        usage = stats = nil
        finish = 'error'
        error_message = nil
        collect = ->(field, value) do
          response_text << value.to_s if value.is_a?(String) && field != :tool_calls
          emit.call(field, value)
        end
        SLOT.synchronize do
          begin
            started_at = Time.now.to_f
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            @metrics.begin_generation(prompt_tokens, limit)
            timings.on_token = ->(n, phase) { @metrics.token(n, phase) }
            previous_on_progress = timings.on_progress
            timings.on_progress = ->(fields) do
              previous_on_progress&.call(fields)
              @metrics.progress(fields[:processed], fields[:total])
              # PromptCache#generate fills cache_session before start_prompt,
              # so it is already known at the first progress callback.
              @metrics.park_session(timings.cache_session) if timings.cache_session
            end
            reason, cached = complete(prepared, request, limit, timings, &collect)
            stats = timings.to_h
            warn format("citri %s: prefill %d tokens (%.2f tok/s), %d cached; decode %d tokens (%.2f tok/s)",
                        base[:id], stats[:prompt_n], stats[:prompt_per_second], stats[:cache_n],
                        stats[:predicted_n], stats[:predicted_per_second])
            usage = {prompt_tokens: prompt_tokens, prompt_tokens_details: {cached_tokens: cached},
                     completion_tokens: timings.predicted_n, total_tokens: prompt_tokens + timings.predicted_n}
            finish = reason
            [reason, usage, stats]
          rescue Citri::Cancelled, Errno::EPIPE, Errno::ECONNRESET, IOError
            # The client dropped the stream mid-generation.
            disconnect_flag[:disconnected] = true
            raise
          rescue StandardError => e
            sanitized = e.message.to_s.gsub(response_text, '') unless response_text.empty?
            sanitized ||= e.message.to_s
            error_message = "#{e.class}: #{sanitized}"[0, 200]
            raise
          ensure
            # Covers a failure before start_prompt; never masks the original error.
            stats ||= (timings.to_h rescue nil)
            @metrics.end_generation
            @metrics.record(id: base[:id], time: started_at,
                            duration_s: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(3),
                            finish: disconnect_flag[:disconnected] ? 'disconnect' : finish,
                            prompt_tokens: usage ? usage[:prompt_tokens] : prompt_tokens,
                            cached_tokens: usage ? (usage.dig(:prompt_tokens_details, :cached_tokens) || 0) : (stats ? stats[:cache_n] : 0),
                            output_tokens: stats ? stats[:predicted_n] : 0,
                            prompt_ms: stats ? stats[:prompt_ms] : 0.0,
                            decode_ms: stats ? stats[:predicted_ms] : 0.0,
                            decode_tok_s: stats ? stats[:predicted_per_second].round(1) : 0.0,
                            cache_key: request.cache_key, conversation_id: conversation_id,
                            cache_session: timings.cache_session,
                            drafts_offered: stats&.fetch(:drafts_offered, 0) || 0,
                            drafts_accepted: stats&.fetch(:drafts_accepted, 0) || 0,
                            error_message: disconnect_flag[:disconnected] ? nil : error_message)
          end
        end
      end
      if stream
        stream_response(base, chat, stream_options['include_usage'], live_timings && timings, generate, progress && timings, disconnect_flag)
      else
        complete_response(base, chat, generate)
      end
    end

    # A callable body: the server passes it the connection once the headers are sent.
    def stream_response(base, chat, include_usage, live_timings, generate, progress, disconnect_flag = nil)
      body = proc do |stream|
        lock = Mutex.new
        write = lambda do |data|
          lock.synchronize { stream.write(data) }
        rescue Errno::EPIPE, Errno::ECONNRESET, IOError
          disconnect_flag[:disconnected] = true if disconnect_flag
          raise Cancelled
        end
        # The chat UI abandons a stream that sends nothing for a few seconds, as
        # while the model loads or a long prompt fills; SSE comments keep it alive.
        stop = Queue.new
        keepalive = Thread.new do
          write.call(": keepalive\n\n") while stop.pop(timeout: KEEPALIVE_SECONDS).nil?
        rescue Cancelled
        end
        send_event = ->(obj) { write.call("data: #{JSON.generate(obj)}\n\n") }
        chunk = lambda do |field, value, finish, stats = nil|
          choice = chat ? {delta: field ? {field=>value} : {}} : {text: value || ''}
          event = base.merge(choices: [choice.merge(index: 0, finish_reason: finish)])
          event[:timings] = stats if stats
          send_event.call(event)
        end
        chunk.call(:role, 'assistant', nil) if chat
        # With return_progress, report prefill progress as llama-server does.
        if progress
          progress.on_progress = lambda do |fields|
            choice = chat ? {delta: {}} : {text: ''}
            send_event.call(base.merge(choices: [choice.merge(index: 0, finish_reason: nil)], prompt_progress: fields))
          end
        end
        begin
          reason, usage, stats = generate.call { |field,value| chunk.call(field, value, nil, live_timings && live_timings.to_h) }
        rescue Cancelled
          raise
        rescue StandardError => e
          warn "citri: #{e.full_message}"
          send_event.call(error: {type: 'server_error', message: 'Inference failed'})
          write.call("data: [DONE]\n\n")
          next
        end
        chunk.call(nil,nil,reason,stats)
        send_event.call(base.merge(choices: [], usage: usage, timings: stats)) if include_usage
        write.call("data: [DONE]\n\n")
      rescue Cancelled
        # The client closed the stream.
      ensure
        stop&.push(true)
        keepalive&.join
        stream.close rescue nil
      end
      [200, {'content-type' => 'text/event-stream', 'cache-control' => 'no-cache'}, body]
    end

    def complete_response(base, chat, generate)
      message = {role: 'assistant', content: +''}
      reason, usage, stats = generate.call do |field,value|
        if field == :tool_calls
          (message[field] ||= []).concat(value.map { |call| call.reject { |key,_| key == :index } })
        else
          (message[field] ||= +'') << value
        end
      end
      message[:content] = nil if message[:tool_calls] && message[:content].empty?
      choice = chat ? {message: message} : {text: message[:content]}
      [200, {'content-type' => 'application/json'},
       [JSON.generate(base.merge(choices: [choice.merge(index: 0, finish_reason: reason)], usage: usage, timings: stats))]]
    end

    # nil when the request may run or the guard is disabled; a reason string
    # when it must be refused, after freeing the cache under the slot lock.
    def memory_guard_reason
      floor = Citri::OpenAI.memory_floor_mib
      return nil unless floor.positive?
      available = Citri::OpenAI.available_memory_bytes
      return nil unless available
      cache = memory_cache
      # Generation may be mutating the cache on another thread; read under SLOT.
      resident = SLOT.synchronize { cache.respond_to?(:resident_bytes) ? cache.resident_bytes : 0 }
      floor_bytes = floor * 1024**2
      if available < floor_bytes
        reason = "#{available / 1024**2} MiB available < #{floor} MiB floor"
      elsif resident > available - floor_bytes
        reason = "cache #{resident / 1024**2} MiB exceeds headroom #{(available - floor_bytes) / 1024**2} MiB"
      else
        return nil
      end
      warn "citri: memory guard: #{reason}; dropping cache"
      begin
        SLOT.synchronize { cache.drop_all } if cache.respond_to?(:drop_all)
      rescue StandardError => e
        warn "citri: memory guard: drop failed: #{e.class}"
      end
      reason
    end
  end
end
