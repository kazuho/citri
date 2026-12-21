# lib/citri/metrics.rb
module Citri
  # In-memory metrics state: bounded history of finished requests, cumulative
  # totals, and the live generation state. All reads/writes go through @lock;
  # consumers never touch /metrics through @slot.
  class Metrics
    HISTORY_LIMIT = 500
    SNAPSHOT_LIMIT = 12

    def initialize
      @lock = Mutex.new
      @history = []
      @totals = {requests: 0, prompt_tokens: 0, cached_tokens: 0, output_tokens: 0,
                 prompt_ms: 0.0, decode_ms: 0.0, drafts_offered: 0, drafts_accepted: 0,
                 requests_rejected: 0}
      @live = {state: 'idle', busy: false, elapsed_s: 0.0, prompt_tokens: 0, generated: 0, tok_s: 0.0}
      @started_at = nil
    end

    def begin_generation(prompt_tokens, max_output_tokens = nil)
      @lock.synchronize do
        @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @live = {state: 'reading', busy: true, elapsed_s: 0.0,
                 prompt_tokens: prompt_tokens, prompt_processed: 0, prompt_total: prompt_tokens,
                 max_output_tokens: max_output_tokens, generated: 0, tok_s: 0.0}
      end
      nil
    end

    # Called during prefill with Timings#on_progress fields: {total, cache, processed, time_ms}.
    # Keeps elapsed_s and tok_s live so /monitor can show prefill throughput.
    def progress(processed, total)
      @lock.synchronize do
        elapsed = if @started_at
                    Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at
                  else
                    0.0
                  end
        elapsed = elapsed.round(3)
        tok_s = elapsed > 0 ? (processed / elapsed).round(2) : 0.0
        @live = @live.merge(prompt_processed: processed, prompt_total: total,
                            elapsed_s: elapsed, tok_s: tok_s)
      end
      nil
    end

    # The PromptCache park the running request belongs to; /monitor shows it
    # live in the Work in progress card. progress/token merge and keep the key;
    # end_generation drops it again (no park while idle).
    def park_session(id)
      @lock.synchronize { @live = @live.merge(park: id) }
      nil
    end

    def token(predicted_n, phase = nil)
      @lock.synchronize do
        elapsed = if @started_at
                    Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at
                  else
                    0.0
                  end
        elapsed = elapsed.round(3)
        tok_s = elapsed > 0 ? (predicted_n / elapsed).round(2) : 0.0
        @live = @live.merge(state: 'generating', generated: predicted_n,
                            elapsed_s: elapsed, tok_s: tok_s, phase: phase)
      end
      nil
    end

    def end_generation
      @lock.synchronize do
        @started_at = nil
        # Keep the last prompt size so /monitor shows the context of the previous
        # request while idle instead of dropping to zero.
        @last_prompt_tokens = @live[:prompt_tokens].to_i
        @live = {state: 'idle', busy: false, elapsed_s: 0.0, prompt_tokens: @last_prompt_tokens,
                 prompt_processed: 0, prompt_total: 0, max_output_tokens: nil,
                 generated: 0, tok_s: 0.0}
      end
      nil
    end

    def record(id:, time:, duration_s:, finish:, prompt_tokens:, cached_tokens:,
               output_tokens:, prompt_ms:, decode_ms:, decode_tok_s:,
               cache_key: nil, conversation_id: nil, cache_session: nil,
               drafts_offered: 0, drafts_accepted: 0, error_message: nil)
      prefill_tok_s = if prompt_ms.to_f.positive?
                        ((prompt_tokens - cached_tokens) / (prompt_ms / 1000.0)).round(2)
                      else
                        0.0
                      end
      @lock.synchronize do
        @totals[:requests] += 1
        @totals[:prompt_tokens] += prompt_tokens
        @totals[:cached_tokens] += cached_tokens
        @totals[:output_tokens] += output_tokens
        @totals[:prompt_ms] += prompt_ms.to_f
        @totals[:decode_ms] += decode_ms.to_f
        @totals[:drafts_offered] += drafts_offered
        @totals[:drafts_accepted] += drafts_accepted
        @totals[:requests_rejected] += 1 if finish == 'rejected'
        @history << {id: id, time: time, duration_s: duration_s, finish: finish,
                     prompt_tokens: prompt_tokens, cached_tokens: cached_tokens,
                     output_tokens: output_tokens, prompt_ms: prompt_ms, decode_ms: decode_ms,
                     decode_tok_s: decode_tok_s, prefill_tok_s: prefill_tok_s,
                     cache_key: cache_key, conversation_id: conversation_id,
                     cache_session: cache_session,
                     drafts_offered: drafts_offered,
                     drafts_accepted: drafts_accepted, error_message: error_message}
        @history.shift while @history.size > HISTORY_LIMIT
      end
      nil
    end

    def snapshot(all_requests: false, limit: nil)
      @lock.synchronize do
        requests = @history.map(&:dup)
        requests = requests.reverse
        # limit: positive Integer caps returned requests; nil, 0 or negative falls
        # back to the default (all_requests -> everything, else SNAPSHOT_LIMIT).
        cap = limit.is_a?(Integer) && limit.positive? ? limit : (all_requests ? nil : SNAPSHOT_LIMIT)
        requests = requests.first(cap) if cap
        {
          live: @live.dup,
          requests: requests,
          requests_kept: @history.size,
          totals: @totals.dup,
          stats: compute_stats,
          finish_counts: compute_finish_counts,
        }
      end
    end

    def prometheus
      @lock.synchronize do
        totals = @totals
        busy = @live[:busy]
        read = totals[:prompt_tokens] - totals[:cached_tokens]
        prompt_tok_s = totals[:prompt_ms] > 0 ? (read / (totals[:prompt_ms] / 1000.0)).round(3) : 0
        decode_tok_s = totals[:decode_ms] > 0 ? (totals[:output_tokens] / (totals[:decode_ms] / 1000.0)).round(3) : 0

        lines = []
        add_counter(lines, 'llamacpp:prompt_tokens_total', 'Prompt tokens read', read)
        add_counter(lines, 'llamacpp:prompt_tokens_cached_total', 'Prompt tokens the conversation cache already held', totals[:cached_tokens])
        add_counter(lines, 'llamacpp:tokens_predicted_total', 'Tokens generated', totals[:output_tokens])
        add_gauge(lines, 'llamacpp:prompt_tokens_seconds', 'Average prompt read throughput in tokens/s', prompt_tok_s)
        add_gauge(lines, 'llamacpp:predicted_tokens_seconds', 'Average generation throughput in tokens/s', decode_tok_s)
        add_gauge(lines, 'llamacpp:requests_processing', 'Requests running', busy ? 1 : 0)
        add_counter(lines, 'citri:requests_total', 'Requests finished', totals[:requests])
        add_counter(lines, 'citri:requests_rejected_total', 'Requests rejected', totals[:requests_rejected])
        add_counter(lines, 'citri:drafts_offered_total', 'Speculative draft tokens offered', totals[:drafts_offered])
        add_counter(lines, 'citri:drafts_accepted_total', 'Speculative draft tokens accepted', totals[:drafts_accepted])
        add_gauge(lines, 'citri:model_loaded', '1 while the model is loaded', 1)
        lines.join
      end
    end

    private

    def compute_stats
      decode = @history.filter_map { |r| v = r[:decode_tok_s].to_f; v if v > 0 }
      prompt = @history.filter_map { |r| v = r[:prefill_tok_s].to_f; v if v > 0 }
      wall = @history.filter_map { |r| v = r[:duration_s].to_f; v if v > 0 }
      {decode_tok_s: aggregate(decode), prompt_tok_s: aggregate(prompt), wall_s: aggregate(wall)}
    end

    def compute_finish_counts
      counts = Hash.new(0)
      @history.each { |r| counts[r[:finish]] += 1 }
      counts
    end

    def aggregate(values)
      return {mean: 0.0, median: 0.0, p95: 0.0, min: 0.0, max: 0.0, n: 0} if values.empty?
      sorted = values.sort
      n = sorted.size
      mid = n.odd? ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2.0
      {mean: (values.sum / n.to_f).round(2), median: mid.round(2),
       p95: percentile(sorted, 0.95).round(2), min: sorted.first.to_f.round(2),
       max: sorted.last.to_f.round(2), n: n}
    end

    def percentile(sorted, p)
      return sorted.first.to_f if sorted.size == 1
      k = (sorted.size - 1) * p
      lower = k.floor
      upper = [lower + 1, sorted.size - 1].min
      sorted[lower] + (sorted[upper] - sorted[lower]) * (k - lower)
    end

    def add_counter(lines, name, help, value)
      lines << "# HELP #{name} #{help}\n# TYPE #{name} counter\n#{name} #{value}\n"
    end

    def add_gauge(lines, name, help, value)
      lines << "# HELP #{name} #{help}\n# TYPE #{name} gauge\n#{name} #{value}\n"
    end
  end
end
