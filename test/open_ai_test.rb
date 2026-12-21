require 'minitest/autorun'
require 'minitest/mock'
require 'stringio'
require 'tmpdir'
require 'rack/mock_request'
require_relative '../lib/citri/open_ai'
require_relative '../lib/citri/server'
require_relative '../lib/citri/launcher'
require_relative '../lib/citri/local_client'

class OpenAITest < Minitest::Test
  # Each prompt character is a token; generation yields the given pieces.
  class Engine
    include Citri::OpenAI
    Prepared = Struct.new(:prompt_tokens, :request)
    attr_reader :model_id, :context_size, :default_seed, :max_output_tokens, :requests, :prepares
    attr_accessor :pieces, :failure, :failure_after, :drafts, :memory_cache

    def initialize(pieces: [], seed: nil, max_output_tokens: nil, drafts: nil)
      @model_id, @context_size, @pieces, @default_seed, @max_output_tokens = 'fake', 16, pieces, seed, max_output_tokens
      @drafts = drafts
      @requests = []
      @prepares = 0
    end

    def properties = {modalities: {vision: false}}

    def prepare(request)
      @prepares += 1
      text = request.chat ? request.data.fetch('messages').map { |m| m.fetch('content') }.join : request.data['prompt']
      raise ArgumentError, 'expected a nonempty text prompt' unless text.is_a?(String) && !text.empty?
      Prepared.new(text.size, request)
    end

    def complete(prepared, request, limit, timings)
      @requests << [request, limit]
      timings.start_prompt(prepared.prompt_tokens, 0)
      timings.advance_prompt(prepared.prompt_tokens)
      raise failure if failure && failure_after.nil?
      timings.finish_prompt
      output = Output.new(request.stops) { |s| yield :content, s }
      reason = catch(:stop) do
        @pieces.first(limit).each_with_index do |piece, i|
          raise failure if failure && !failure_after.nil? && i == failure_after
          timings.record_token
          throw :stop, 'stop' unless output.write(piece)
        end
        output.finish
        timings.predicted_n == limit ? 'length' : 'stop'
      end
      timings.record_drafts(*@drafts) if @drafts
      [reason, 0]
    end

    def close; end
  end

  # Stand-in for the engine's prompt cache for the memory guard: how much RAM
  # it holds resident and how many times drop_all was called.
  class FakeCache
    attr_reader :drops, :resident_under_lock
    def initialize(resident_bytes, drops = 0)
      @resident_bytes, @drops = resident_bytes, drops
      @resident_under_lock = nil
    end
    def resident_bytes
      @resident_under_lock = Citri::OpenAI::SLOT.owned?
      @resident_bytes
    end
    def drop_all
      @drops += 1
    end
  end

  MIB = 1024 * 1024

  # Replaces a Citri::OpenAI class method until teardown restores the original.
  def stub_class_method(name, value)
    singleton = Citri::OpenAI.singleton_class
    original = singleton.instance_method(name)
    singleton.define_method(name) { value }
    (@stub_cleanup ||= []) << -> { singleton.define_method(name, original) }
  end

  def stub_memory_floor(mib) = stub_class_method(:memory_floor_mib, mib)
  def stub_available_memory(bytes) = stub_class_method(:available_memory_bytes, bytes)

  def teardown
    @stub_cleanup&.each(&:call)
    @stub_cleanup = nil
  end

  # Sets CITRI_MEMORY_FLOOR_MIB for the block, restoring the previous value.
  def with_memory_floor_env(value)
    saved = ENV['CITRI_MEMORY_FLOOR_MIB']
    if value.nil?
      ENV.delete('CITRI_MEMORY_FLOOR_MIB')
    else
      ENV['CITRI_MEMORY_FLOOR_MIB'] = value
    end
    yield
  ensure
    ENV.delete('CITRI_MEMORY_FLOOR_MIB')
    ENV['CITRI_MEMORY_FLOOR_MIB'] = saved unless saved.nil?
  end

  def post(app, path, data)
    env = Rack::MockRequest.env_for(path, method: 'POST', input: JSON.generate(data), 'CONTENT_TYPE' => 'application/json')
    status, headers, body = app.call(env)
    text = if body.respond_to?(:call)
             io = StringIO.new
             body.call(io)
             io.string
           else
             body.join
           end
    [status, headers, text]
  end

  def get(app, path) = app.call(Rack::MockRequest.env_for(path))

  def quiet = capture_io { return yield }

  def test_models_props_and_errors
    engine = Engine.new
    status, _, body = get(engine, '/v1/models')
    assert_equal [200, ['fake']], [status, JSON.parse(body.join)['data'].map { |m| m['id'] }]
    props = JSON.parse(get(engine, '/props')[2].join)
    assert_equal ['model', 'fake', 1, {'vision'=>false}], props.values_at('role', 'model_alias', 'total_slots', 'modalities')
    assert_equal 404, get(engine, '/v1/nothing')[0]
    assert_equal 405, get(engine, '/v1/completions')[0]
    env = Rack::MockRequest.env_for('/v1/completions', method: 'POST', input: '{', 'CONTENT_TYPE' => 'application/json')
    status, _, body = engine.call(env)
    assert_equal [400, 'Invalid JSON'], [status, JSON.parse(body.join).dig('error', 'message')]
    assert_equal 404, post(engine, '/v1/completions', model: 'other', prompt: 'x')[0]
  end

  def test_stop_across_utf8_and_token_boundaries
    engine = Engine.new(pieces: ["\xe2".b, "\x82\xacST".b, 'OP and more', 'unseen'])
    _, _, body = quiet { post(engine, '/v1/chat/completions', messages: [{role: 'user', content: 'Hi'}], stop: ['STOP', 'END']) }
    reply = JSON.parse(body)
    assert_equal ['€', 'stop', 3], [reply.dig('choices', 0, 'message', 'content'), reply.dig('choices', 0, 'finish_reason'),
                                   reply.dig('usage', 'completion_tokens')]
  end

  def test_stream_usage_and_progress
    engine = Engine.new(pieces: %w[a b c])
    status, headers, body = quiet do
      post(engine, '/v1/chat/completions', messages: [{role: 'user', content: 'Hi'}], max_tokens: 2, stream: true,
           return_progress: true, stream_options: {include_usage: true})
    end
    assert_equal [200, 'text/event-stream'], [status, headers['content-type']]
    frames = body.split("\n\n").map { |line| line.delete_prefix('data: ') }
    assert_equal '[DONE]', frames.pop
    frames.map! { |f| JSON.parse(f) }
    progress = frames.filter_map { |f| f['prompt_progress'] }
    assert_equal [0, 2, 2], progress.map { |p| p['processed'] }
    deltas = frames.filter_map { |f| f.dig('choices', 0, 'delta')&.values&.first }
    assert_equal %w[assistant a b], deltas
    assert_equal 'length', frames[-2].dig('choices', 0, 'finish_reason')
    assert_equal 4, frames.last.dig('usage', 'total_tokens')
  end

  def test_limits_seeds_and_pre_encode
    engine = Engine.new(pieces: %w[a], seed: 5, max_output_tokens: 3)
    quiet do
      post(engine, '/v1/completions', prompt: 'abcd')
      post(engine, '/v1/completions', prompt: 'abcd', max_tokens: 50, seed: 9)
      post(engine, '/v1/completions', prompt: 'abcd', n_predict: 0)
    end
    assert_equal [[5, 3], [9, 12], [5, 0]], engine.requests.map { |r, limit| [r.seed, limit] }
    engine = Engine.new
    quiet { 3.times { post(engine, '/v1/completions', prompt: 'x') } }
    assert_equal 3, engine.requests.map { |r, _| r.seed }.uniq.size
    status, _, body = post(engine, '/v1/completions', prompt: 'x' * 16)
    assert_equal [400, 'prompt has 16 tokens with a context size of 16'], [status, JSON.parse(body).dig('error', 'message')]
  end

  def test_rejects_bad_requests_before_streaming
    engine = Engine.new
    [{messages: []}, {prompt: 'x', max_tokens: 0}, {prompt: 'x', stop: 7}, {prompt: 'x', seed: 'one'}].each do |data|
      status, headers, body = post(engine, data.key?(:prompt) ? '/v1/completions' : '/v1/chat/completions', data.merge(stream: true))
      assert_equal [400, 'application/json', 'invalid_request_error'], [status, headers['content-type'], JSON.parse(body).dig('error', 'type')]
    end
  end

  def test_stream_reports_inference_errors_and_closes
    engine = Engine.new
    engine.failure = IOError.new('spill failed')
    out, log = capture_io { post(engine, '/v1/completions', prompt: 'x', stream: true) }
    assert_includes log, 'spill failed'
    _ = out
    _, _, body = quiet { post(engine, '/v1/completions', prompt: 'x', stream: true) }
    assert_includes body, 'Inference failed'
    assert_match(/data: \[DONE\]\n\n\z/, body)
  end

  def test_disconnect_raises_cancelled_inside_the_engine
    engine = Engine.new(pieces: %w[a b c d])
    env = Rack::MockRequest.env_for('/v1/completions', method: 'POST', input: JSON.generate(prompt: 'x', stream: true),
                                    'CONTENT_TYPE' => 'application/json')
    _, _, body = engine.call(env)
    socket = Object.new
    writes = 0
    socket.define_singleton_method(:write) { |data| (writes += 1) == 2 ? raise(Errno::EPIPE) : data.bytesize }
    socket.define_singleton_method(:close) { }
    quiet { body.call(socket) }
    assert_equal 2, writes
    refute Citri::OpenAI::SLOT.locked?
  end

  def test_server_routes_api_and_ui_files
    Dir.mktmpdir do |ui|
      File.write(File.join(ui, 'index.html'), '<html>')
      File.write(File.join(ui, 'app.webmanifest'), '{}')
      app = Citri::Server.app(Engine.new, ui)
      status, headers, body = app.call(Rack::MockRequest.env_for('/'))
      assert_equal [200, 'text/html', '<html>'], [status, headers['content-type'], (+'').tap { |s| body.each { |part| s << part } }]
      assert_equal 'application/manifest+json', app.call(Rack::MockRequest.env_for('/app.webmanifest'))[1]['content-type']
      assert_equal 'ok', JSON.parse(app.call(Rack::MockRequest.env_for('/health'))[2].join)['status']
      assert_equal 404, app.call(Rack::MockRequest.env_for('/missing.js'))[0]
    end
  end

  def test_monitor_page_renders_lemon_progress
    app = Citri::Server.app(Engine.new, nil)
    status, headers, body = app.call(Rack::MockRequest.env_for('/monitor'))
    html = +''
    body.each { |part| html << part }
    assert_equal 200, status
    assert_equal 'text/html', headers['content-type']
    assert_includes html, 'citron-clip'
    assert_includes html, '--citron-juice'
    assert_includes html, '300 - 195'
    assert_includes html, 'drops-group'
    # Both theme blocks must define --juice (the lemon uses it in dark and light).
    assert_includes html, '--warning: #ffb347; --juice: oklch(0.82 0.17 95);'
    assert_includes html, '--warning: #b06e00; --juice: oklch(0.72 0.16 95);'
    # Lemon.svelte proposal fidelity details (PO decision).
    assert_includes html, 'role="progressbar"'
    assert_includes html, 'aria-valuemin="0"'
    assert_includes html, 'aria-valuemax="100"'
    assert_includes html, "svg.setAttribute('aria-valuenow', Math.round(juicePct));"
    assert_includes html, '.lemon .level { transition: transform 0.6s ease; }'
    assert_includes html, 'max-width: 165px'
    assert_includes html, 'var(--card, #fbf3c4)'
    assert_includes html, 'var(--juice, #b89b00)'
    assert_includes html, 'var(--juice, #f5cf1e)'
    assert_includes html, 'var(--warning, #e6b800)'
    assert_includes html, 'var(--success, #5e9e3a)'
    # PO card simplification: no status dots, no duplicate phase text.
    refute_includes html, 'dot-read'
    refute_includes html, 'dot-gen'
    refute_includes html, 'id="phase"'
    # tok/s moved to the first wip-row (where the dots were).
    first_row = html.index('<div class="wip-row">')
    tok_at = html.index('<div class="tok">')
    second_row = html.index('<div class="wip-row">', first_row + 1)
    assert tok_at && first_row && tok_at > first_row && (second_row.nil? || tok_at < second_row),
           'live-tok row must be inside the first wip-row'
    assert_includes html, 'id="live-tok"'
    # Badge shows the current phase, not busy/idle.
    assert_includes html, "badge($('badge'), live.busy ? 'warning' : 'success', live.phase ?? live.state);"
    # Active park shown live after the badge; empty when idle or keyed.
    assert_includes html, 'id="park"'
    assert_includes html, "'park #' + live.park"
    # The slot vocabulary is gone from user-facing text.
    refute_includes html, 'slot #'
    # Active-phase row highlight.
    assert_includes html, '.wip-row.active'
    assert_includes html, "classList.toggle('active', p.isReading)"
    assert_includes html, "classList.toggle('active', p.isGenerating)"
    # Juice drops run at a fixed 1.5s speed; the dynamic duration system is gone.
    refute_includes html, 'dropDur'
    refute_includes html, 'dropTargetDur'
    refute_includes html, '300 / mean'
    assert_includes html, 'animation: dr 1.5s infinite;'
    assert_includes html, 'animation: rp 1.5s infinite;'
    # Counter tweening and pause/resume stay.
    assert_includes html, 'tweenNum'
    assert_includes html, "'--drop-state', active ? 'running' : 'paused'"
  end

  def test_local_client_reads_streamed_and_buffered_replies
    engine = Engine.new(pieces: %w[he llo])
    client = Citri::LocalClient.new(engine)
    text = +''
    quiet do
      client.post('/v1/chat/completions', messages: [{role: 'user', content: 'Hi'}], stream: true) do |event|
        text << event.dig('choices', 0, 'delta', 'content').to_s
      end
    end
    assert_equal 'hello', text
    reply = quiet { client.post('/v1/completions', prompt: 'Hi') }
    assert_equal 'hello', reply.dig('choices', 0, 'text')
    error = assert_raises(Citri::LocalClient::Error) { client.post('/v1/completions', prompt: '') }
    assert_equal 'expected a nonempty text prompt', error.message
  end

  def test_event_parser_joins_partial_writes
    events = []
    parser = Citri::LocalClient::EventParser.new { |data| events << data }
    "data: {\"a\":1}\n\ndata: [DONE]\n\n".each_char { |c| parser.write(c) }
    assert_equal ['{"a":1}', '[DONE]'], events
  end

  def test_metrics_json_prometheus_and_monitor
    engine = Engine.new(pieces: %w[a])
    quiet { post(engine, '/v1/completions', prompt: 'x') }
    status, headers, body = get(engine, '/metrics')
    assert_equal [200, 'application/json'], [status, headers['content-type']]
    snapshot = JSON.parse(body.join)
    assert_equal %w[engine live requests requests_kept time totals stats finish_counts].sort, snapshot.keys.sort
    assert_equal({'model' => 'fake', 'max_context' => 16, 'images' => false}, snapshot['engine'])
    assert_equal 1, snapshot['totals']['requests']

    status, headers, body = get(engine, '/metrics/prometheus')
    assert_equal [200, 'text/plain; version=0.0.4'], [status, headers['content-type']]
    assert_includes body.join, '# HELP llamacpp:prompt_tokens_total'
    assert_includes body.join, '# HELP citri:requests_total'

    status, headers, body = get(engine, '/metrics?format=prometheus')
    assert_equal 'text/plain; version=0.0.4', headers['content-type']
    env = Rack::MockRequest.env_for('/metrics', 'HTTP_ACCEPT' => 'text/plain')
    assert_equal 'text/plain; version=0.0.4', engine.call(env)[1]['content-type']

    env = Rack::MockRequest.env_for('/metrics', method: 'POST')
    assert_equal 405, engine.call(env)[0]
    env = Rack::MockRequest.env_for('/monitor', method: 'POST')
    assert_equal 405, engine.call(env)[0]

    status, headers, body = get(engine, '/monitor')
    assert_equal [200, 'text/html'], [status, headers['content-type']]
    assert_includes body.join, 'Citri Monitor'
    assert_includes body.join, "fetch('/metrics?all_requests=true')"
    refute_includes body.join, 'Citron'
  end

  def test_metrics_records_successful_completion
    engine = Engine.new(pieces: %w[he llo])
    quiet { post(engine, '/v1/chat/completions', messages: [{role: 'user', content: 'Hi'}]) }
    snapshot = JSON.parse(get(engine, '/metrics')[2].join)
    assert_equal 1, snapshot['requests'].size
    assert_equal 1, snapshot['requests_kept']
    assert_equal 1, snapshot['totals']['requests']
    entry = snapshot['requests'].first
    assert_operator entry['prompt_tokens'], :>, 0
    assert_operator entry['output_tokens'], :>, 0
    assert_equal 'stop', entry['finish']
    assert_equal 'idle', snapshot['live']['state']
    assert_equal false, snapshot['live']['busy']
  end

  def test_metrics_records_engine_error_without_leaking_output
    engine = Engine.new(pieces: %w[secretoutput secretoutput])
    engine.failure = StandardError.new('boom secretoutput in generated text')
    engine.failure_after = 1
    quiet { post(engine, '/v1/completions', prompt: 'x') }
    snapshot = JSON.parse(get(engine, '/metrics')[2].join)
    assert_equal 1, snapshot['requests'].size
    entry = snapshot['requests'].first
    assert_equal 'error', entry['finish']
    assert_operator entry['error_message'].length, :<=, 200
    refute_includes entry['error_message'], 'secretoutput'
    assert_equal [0, 0], entry.values_at('drafts_offered', 'drafts_accepted')
  end

  def test_metrics_limit_caps_requests_but_requests_kept_is_full
    engine = Engine.new(pieces: %w[a])
    quiet { 3.times { post(engine, '/v1/completions', prompt: 'x') } }
    snapshot = JSON.parse(get(engine, '/metrics?limit=2')[2].join)
    assert_equal 2, snapshot['requests'].size
    assert_equal 3, snapshot['requests_kept']
    snapshot = JSON.parse(get(engine, '/metrics?limit=bogus')[2].join)
    assert_equal 3, snapshot['requests'].size
    snapshot = JSON.parse(get(engine, '/metrics?limit=-1')[2].join)
    assert_equal 3, snapshot['requests'].size
    snapshot = JSON.parse(get(engine, '/metrics?limit=0')[2].join)
    assert_equal [3, 3], [snapshot['requests'].size, snapshot['requests_kept']]
  end

  def test_metrics_records_streamed_completion
    engine = Engine.new(pieces: %w[a b])
    quiet { post(engine, '/v1/completions', prompt: 'x', stream: true) }
    snapshot = JSON.parse(get(engine, '/metrics')[2].join)
    assert_equal 1, snapshot['requests'].size
    assert_equal 'stop', snapshot['requests'].first['finish']
    assert_equal 2, snapshot['requests'].first['output_tokens']
    assert_equal 'idle', snapshot['live']['state']
  end

  def test_timings_record_token_phase_and_on_token
    timings = Citri::OpenAI::Timings.new
    timings.start_prompt(2, 0)
    seen = []
    timings.on_token = ->(n, phase) { seen << [n, phase] }
    timings.record_token('decode')
    timings.record_token
    assert_equal [[1, 'decode'], [2, nil]], seen
    assert_equal 2, timings.predicted_n
  end

  def test_timings_record_drafts_accumulates_and_defaults_to_zero
    timings = Citri::OpenAI::Timings.new
    timings.start_prompt(0, 0)
    assert_equal [0, 0], timings.to_h.values_at(:drafts_offered, :drafts_accepted)
    timings.record_drafts(3, 2)
    timings.record_drafts(1, 1)
    assert_equal [4, 3], timings.to_h.values_at(:drafts_offered, :drafts_accepted)
  end

  def test_completion_reports_draft_counters_in_response_and_metrics
    engine = Engine.new(pieces: %w[a b], drafts: [3, 2])
    _, _, body = quiet { post(engine, '/v1/completions', prompt: 'x') }
    assert_equal [3, 2], JSON.parse(body).dig('timings').values_at('drafts_offered', 'drafts_accepted')
    snapshot = JSON.parse(get(engine, '/metrics')[2].join)
    assert_equal [3, 2], snapshot['totals'].values_at('drafts_offered', 'drafts_accepted')
    assert_equal [3, 2], snapshot['requests'].first.values_at('drafts_offered', 'drafts_accepted')
    assert_includes get(engine, '/metrics/prometheus')[2].join, 'citri:drafts_offered_total 3'
    assert_includes get(engine, '/metrics/prometheus')[2].join, 'citri:drafts_accepted_total 2'
  end

  def test_stream_reports_draft_counters_in_final_chunks
    engine = Engine.new(pieces: %w[a b], drafts: [3, 2])
    _, _, body = quiet do
      post(engine, '/v1/completions', prompt: 'x', stream: true, timings_per_token: true,
           stream_options: {include_usage: true})
    end
    frames = body.split("\n\n").map { |line| line.delete_prefix('data: ') }
    assert_equal '[DONE]', frames.pop
    frames.map! { |f| JSON.parse(f) }
    final = frames.find { |f| f.dig('choices', 0, 'finish_reason') }
    assert_equal [3, 2], final['timings'].values_at('drafts_offered', 'drafts_accepted')
    assert_equal [3, 2], frames.last['timings'].values_at('drafts_offered', 'drafts_accepted')
  end

  def test_metrics_records_disconnect
    engine = Engine.new(pieces: %w[a b c d])
    env = Rack::MockRequest.env_for('/v1/completions', method: 'POST', input: JSON.generate(prompt: 'x', stream: true),
                                    'CONTENT_TYPE' => 'application/json')
    _, _, body = engine.call(env)
    socket = Object.new
    writes = 0
    socket.define_singleton_method(:write) { |data| (writes += 1) == 2 ? raise(Errno::EPIPE) : data.bytesize }
    socket.define_singleton_method(:close) { }
    quiet { body.call(socket) }
    snapshot = JSON.parse(get(engine, '/metrics')[2].join)
    assert_equal 'disconnect', snapshot['requests'].first['finish']
    assert_nil snapshot['requests'].first['error_message']
    assert_equal 'idle', snapshot['live']['state']
  end

  def test_launcher_options
    launcher, options = Citri::Launcher.parse(%w[-e Qwen4/Mac -I ../x -m unsloth:iq1s --cpu-threads 6 --hybrid-experts=auto
                                                 --enable-mtp --disable-langfix --listen 9000])
    assert_equal({includes: ['../x'], engine: 'Qwen4/Mac', listen: '9000'}, launcher)
    assert_equal({model: 'unsloth:iq1s', cpu_threads: '6', hybrid_experts: 'auto', mtp: true, langfix: false}, options)
    assert_equal true, Citri::Launcher.parse(%w[--listen --model m]).first[:listen]
    assert_equal ['127.0.0.1', 9000], Citri::Launcher.endpoint('9000')
    assert_equal ['::1', 8081], Citri::Launcher.endpoint('[::1]:8081')
    assert_equal ['127.0.0.1', 8080], Citri::Launcher.endpoint(true)
    assert_raises(ArgumentError) { Citri::Launcher.endpoint('99999') }
    assert_raises(ArgumentError) { Citri::Launcher.parse(%w[stray]) }
    assert_raises(ArgumentError) { Citri::Launcher.load_engine('qwen4/mac') }
    assert_raises(ArgumentError) { Citri::Launcher.load_engine('Qwen4/../Mac') }
  end

  def test_memory_guard_refuses_when_available_below_floor
    engine = Engine.new(pieces: %w[a])
    engine.memory_cache = FakeCache.new(0)
    stub_memory_floor 2048
    stub_available_memory 1024 * MIB
    out, log = quiet { @r = post(engine, '/v1/chat/completions', messages: [{role: 'user', content: 'Hi'}]) }
    status, headers, body = @r
    assert_equal 503, status
    assert_equal 'application/json', headers['content-type']
    error = JSON.parse(body).fetch('error')
    assert_equal 'memory_guard', error['code']
    assert_match(/memory too low/i, error['message'])
    assert_equal 1, engine.memory_cache.drops
    assert_equal 0, engine.prepares
    assert engine.requests.empty?
    assert engine.memory_cache.resident_under_lock, 'resident_bytes must be read under SLOT'
    snapshot = JSON.parse(get(engine, '/metrics')[2].join)
    assert_equal 'rejected', snapshot['requests'].first['finish']
    assert_equal 1, snapshot['totals']['requests_rejected']
    assert_equal 1, snapshot['finish_counts']['rejected']
    assert_equal 0, snapshot['requests'].first['prompt_tokens']
    assert_includes get(engine, '/metrics/prometheus')[2].join, 'citri:requests_rejected_total 1'
  end

  def test_memory_guard_refuses_when_cache_exceeds_headroom
    engine = Engine.new(pieces: %w[a])
    engine.memory_cache = FakeCache.new(3000 * MIB)
    stub_memory_floor 2048
    stub_available_memory 4096 * MIB
    status, _, body = quiet { post(engine, '/v1/completions', prompt: 'x') }
    assert_equal 503, status
    error = JSON.parse(body).fetch('error')
    assert_equal 'memory_guard', error['code']
    assert_match(/headroom/i, error['message'])
    assert_equal 1, engine.memory_cache.drops
    assert engine.memory_cache.resident_under_lock, 'resident_bytes must be read under SLOT'
  end

  def test_memory_guard_allows_when_enough_memory
    engine = Engine.new(pieces: %w[he llo])
    engine.memory_cache = FakeCache.new(100 * MIB)
    stub_memory_floor 2048
    stub_available_memory 8192 * MIB
    status, _, body = quiet { post(engine, '/v1/completions', prompt: 'hi') }
    assert_equal 200, status
    assert_equal 'hello', JSON.parse(body).dig('choices', 0, 'text')
    assert_equal 0, engine.memory_cache.drops
    assert_equal 1, engine.prepares
  end

  def test_memory_guard_allows_without_cache_under_tight_headroom
    engine = Engine.new(pieces: %w[a])
    engine.memory_cache = nil
    stub_memory_floor 2048
    stub_available_memory 2100 * MIB
    status, _, body = quiet { post(engine, '/v1/completions', prompt: 'x') }
    assert_equal 200, status
    assert_equal 'a', JSON.parse(body).dig('choices', 0, 'text')
    assert_equal 1, engine.prepares
  end

  def test_memory_guard_refuses_even_when_drop_all_raises
    engine = Engine.new(pieces: %w[a])
    cache = FakeCache.new(0)
    cache.define_singleton_method(:drop_all) { raise 'boom' }
    engine.memory_cache = cache
    stub_memory_floor 2048
    stub_available_memory 1024 * MIB
    status, _, body = quiet { post(engine, '/v1/completions', prompt: 'x') }
    assert_equal 503, status
    error = JSON.parse(body).fetch('error')
    assert_equal 'memory_guard', error['code']
    assert_match(/memory too low/i, error['message'])
  end

  def test_memory_guard_disabled_when_floor_zero
    engine = Engine.new(pieces: %w[a])
    engine.memory_cache = FakeCache.new(1 << 30)
    stub_memory_floor 0
    stub_available_memory 1 * MIB
    status, _, _ = quiet { post(engine, '/v1/completions', prompt: 'x') }
    assert_equal 200, status
    assert_equal 0, engine.memory_cache.drops
  end

  def test_memory_guard_stream_request_returns_json_503_without_sse
    engine = Engine.new(pieces: %w[a])
    engine.memory_cache = FakeCache.new(0)
    stub_memory_floor 2048
    stub_available_memory 1024 * MIB
    status, headers, body = quiet { post(engine, '/v1/completions', prompt: 'x', stream: true) }
    assert_equal 503, status
    assert_equal 'application/json', headers['content-type']
    assert_equal 'memory_guard', JSON.parse(body).dig('error', 'code')
    refute_includes body, 'data:'
    refute_includes headers['content-type'], 'text/event-stream'
  end

  def test_memory_guard_is_permissive_without_proc_meminfo
    engine = Engine.new(pieces: %w[a])
    engine.memory_cache = FakeCache.new(1 << 30)
    stub_memory_floor 2048
    stub_available_memory nil
    status, _, _ = quiet { post(engine, '/v1/completions', prompt: 'x') }
    assert_equal 200, status
    assert_equal 0, engine.memory_cache.drops
  end

  def test_memory_floor_env_parsing
    with_memory_floor_env(nil) { assert_equal 2048, Citri::OpenAI.memory_floor_mib }
    with_memory_floor_env('0') { assert_equal 0, Citri::OpenAI.memory_floor_mib }
    with_memory_floor_env('512') { assert_equal 512, Citri::OpenAI.memory_floor_mib }
    with_memory_floor_env('abc') { assert_equal 2048, Citri::OpenAI.memory_floor_mib }
    with_memory_floor_env('') { assert_equal 2048, Citri::OpenAI.memory_floor_mib }
    with_memory_floor_env('-5') { assert_equal 2048, Citri::OpenAI.memory_floor_mib }
  end
end
