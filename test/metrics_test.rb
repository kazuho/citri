# test/metrics_test.rb
require 'minitest/autorun'
require_relative '../lib/citri/metrics'

class MetricsTest < Minitest::Test
  def record(m, **overrides)
    fields = {id: 'req-1', time: 100.0, duration_s: 1.5, finish: 'stop', prompt_tokens: 10,
              cached_tokens: 4, output_tokens: 2, prompt_ms: 1000.0, decode_ms: 500.0,
              decode_tok_s: 4.0}
    m.record(**fields.merge(overrides))
  end

  def test_record_accumulates_totals_and_history
    m = Citri::Metrics.new
    record(m)
    snapshot = m.snapshot
    assert_equal({requests: 1, prompt_tokens: 10, cached_tokens: 4, output_tokens: 2,
                  prompt_ms: 1000.0, decode_ms: 500.0, drafts_offered: 0, drafts_accepted: 0,
                  requests_rejected: 0},
                 snapshot[:totals])
    assert_equal 1, snapshot[:requests_kept]
    expected_keys = %i[id time duration_s finish prompt_tokens cached_tokens output_tokens
                       prompt_ms decode_ms decode_tok_s prefill_tok_s cache_key conversation_id cache_session drafts_offered drafts_accepted error_message].sort
    assert_equal expected_keys, snapshot[:requests].first.keys.sort
    assert_equal 'stop', snapshot[:requests].first[:finish]
  end

  def test_record_carries_cache_session_when_given
    m = Citri::Metrics.new
    record(m, cache_session: 3)
    assert_equal 3, m.snapshot[:requests].first[:cache_session]
    record(m)
    assert_nil m.snapshot[:requests].first[:cache_session]
  end

  def test_record_carries_error_message
    m = Citri::Metrics.new
    record(m, finish: 'error', error_message: 'RuntimeError: boom')
    assert_equal 'RuntimeError: boom', m.snapshot[:requests].first[:error_message]
    record(m)
    assert_nil m.snapshot[:requests].first[:error_message]
  end

  def test_record_accumulates_speculative_drafts_when_given
    m = Citri::Metrics.new
    record(m, drafts_offered: 3, drafts_accepted: 2)
    snapshot = m.snapshot
    assert_equal 3, snapshot[:totals][:drafts_offered]
    assert_equal 2, snapshot[:totals][:drafts_accepted]
    assert_equal 3, snapshot[:requests].first[:drafts_offered]
    assert_equal 2, snapshot[:requests].first[:drafts_accepted]
  end

  def test_record_stores_prefill_tok_s_per_request
    m = Citri::Metrics.new
    record(m, prompt_tokens: 10, cached_tokens: 4, prompt_ms: 1000.0, decode_tok_s: 0.0)
    # prefill_tok_s = (10 - 4) / (1000 / 1000) = 6.0
    assert_equal 6.0, m.snapshot[:requests].first[:prefill_tok_s]
  end

  def test_snapshot_stats_use_stored_prefill_tok_s
    m = Citri::Metrics.new
    record(m, prompt_tokens: 10, cached_tokens: 4, prompt_ms: 1000.0, decode_tok_s: 0.0)
    record(m, prompt_tokens: 8, cached_tokens: 2, prompt_ms: 500.0, decode_tok_s: 0.0)
    # (10-4)/1.0 = 6.0 ; (8-2)/0.5 = 12.0 ; mean 9.0
    stats = m.snapshot[:stats]
    assert_equal({mean: 9.0, median: 9.0, p95: 11.7, min: 6.0, max: 12.0, n: 2},
                 stats[:prompt_tok_s])
  end

  def test_snapshot_limits_and_order
    m = Citri::Metrics.new
    13.times { |i| record(m, id: "r#{i}") }
    snapshot = m.snapshot
    assert_equal 13, snapshot[:requests_kept]
    assert_equal 12, snapshot[:requests].size
    assert_equal 'r12', snapshot[:requests].first[:id]
    assert_equal 'r1', snapshot[:requests].last[:id]
    all = m.snapshot(all_requests: true)
    assert_equal 13, all[:requests].size
    assert_equal 'r12', all[:requests].first[:id]
    assert_equal 'r0', all[:requests].last[:id]
  end

  def test_snapshot_stats_decode_and_prompt
    m = Citri::Metrics.new
    [2, 4, 6, 8].each do |v|
      record(m, decode_tok_s: v.to_f, prompt_tokens: v, cached_tokens: 0, prompt_ms: 1000.0)
    end
    stats = m.snapshot[:stats]
    expected = {mean: 5.0, median: 5.0, p95: 7.7, min: 2.0, max: 8.0, n: 4}
    assert_equal expected, stats[:decode_tok_s]
    assert_equal expected, stats[:prompt_tok_s]
  end

  def test_snapshot_stats_subtract_cached_and_skip_nonpositive_rates
    m = Citri::Metrics.new
    record(m, prompt_tokens: 10, cached_tokens: 4, prompt_ms: 1000.0, decode_tok_s: 0.0)
    record(m, prompt_tokens: 6, cached_tokens: 0, prompt_ms: 1000.0, decode_tok_s: 4.0)
    record(m, prompt_tokens: 5, cached_tokens: 5, prompt_ms: 1000.0, decode_tok_s: 0.0)
    record(m, prompt_tokens: 5, cached_tokens: 0, prompt_ms: 0.0, decode_tok_s: 0.0)
    stats = m.snapshot[:stats]
    assert_equal({mean: 6.0, median: 6.0, p95: 6.0, min: 6.0, max: 6.0, n: 2},
                 stats[:prompt_tok_s])
    assert_equal({mean: 4.0, median: 4.0, p95: 4.0, min: 4.0, max: 4.0, n: 1},
                 stats[:decode_tok_s])
  end

  def test_snapshot_stats_default_to_zero_when_history_is_empty
    snapshot = Citri::Metrics.new.snapshot
    empty = {mean: 0.0, median: 0.0, p95: 0.0, min: 0.0, max: 0.0, n: 0}
    assert_equal({decode_tok_s: empty, prompt_tok_s: empty, wall_s: empty}, snapshot[:stats])
    assert_equal({}, snapshot[:finish_counts])
  end

  def test_snapshot_finish_counts
    m = Citri::Metrics.new
    record(m, finish: 'stop')
    record(m, finish: 'stop')
    record(m, finish: 'error', error_message: 'RuntimeError: boom')
    record(m, finish: 'disconnect')
    record(m, finish: 'tool_calls')
    assert_equal({'stop' => 2, 'error' => 1, 'disconnect' => 1, 'tool_calls' => 1},
                 m.snapshot[:finish_counts])
  end

  def test_history_keeps_only_500_records
    m = Citri::Metrics.new
    505.times { |i| record(m, id: "r#{i}") }
    snapshot = m.snapshot(all_requests: true)
    assert_equal 500, snapshot[:requests_kept]
    assert_equal 500, snapshot[:requests].size
    assert_equal 'r504', snapshot[:requests].first[:id]
    assert_equal 'r5', snapshot[:requests].last[:id]
  end

  def test_snapshot_limit_caps_returned_requests
    m = Citri::Metrics.new
    15.times { |i| record(m, id: "r#{i}") }
    snap = m.snapshot(limit: 5)
    assert_equal 5, snap[:requests].size
    assert_equal 'r14', snap[:requests].first[:id]
    assert_equal 'r10', snap[:requests].last[:id]
    assert_equal 15, snap[:requests_kept]
    assert_equal 15, snap[:stats][:decode_tok_s][:n]
    assert_equal({'stop' => 15}, snap[:finish_counts])
    assert_equal 12, m.snapshot(limit: 0)[:requests].size
    assert_equal 12, m.snapshot(limit: -1)[:requests].size
  end

  def test_snapshot_records_are_isolated_from_history
    m = Citri::Metrics.new
    record(m)
    first = m.snapshot[:requests].first
    first[:finish] = 'mutated'
    assert_equal 'stop', m.snapshot[:requests].first[:finish]
  end

  def test_live_state_transitions
    m = Citri::Metrics.new
    assert_equal 'idle', m.snapshot[:live][:state]
    refute m.snapshot[:live][:busy]
    m.begin_generation(7, 512)
    assert_equal 'reading', m.snapshot[:live][:state]
    assert m.snapshot[:live][:busy]
    assert_equal 7, m.snapshot[:live][:prompt_tokens]
    assert_equal 0, m.snapshot[:live][:prompt_processed]
    assert_equal 7, m.snapshot[:live][:prompt_total]
    assert_equal 512, m.snapshot[:live][:max_output_tokens]
    m.progress(3, 7)
    live = m.snapshot[:live]
    assert_equal 3, live[:prompt_processed]
    assert_equal 7, live[:prompt_total]
    assert_kind_of Float, live[:elapsed_s]
    assert live[:tok_s] >= 0.0
    m.token(1, 'thinking')
    live = m.snapshot[:live]
    assert_equal 'generating', live[:state]
    assert_equal 1, live[:generated]
    assert_equal 'thinking', live[:phase]
    assert_kind_of Float, live[:tok_s]
    assert_kind_of Float, live[:elapsed_s]
    m.token(2, 'writing')
    assert_equal 'writing', m.snapshot[:live][:phase]
    m.token(3, 'tool_call')
    assert_equal 'tool_call', m.snapshot[:live][:phase]
    m.end_generation
    assert_equal 'idle', m.snapshot[:live][:state]
    refute m.snapshot[:live][:busy]
    assert_equal 0, m.snapshot[:live][:generated]
    assert_nil m.snapshot[:live][:max_output_tokens]
    # context of the last request is kept while idle, not dropped to zero
    assert_equal 7, m.snapshot[:live][:prompt_tokens]
  end

  def test_live_park_is_exposed_and_dropped_when_idle
    m = Citri::Metrics.new
    assert_nil m.snapshot[:live][:park]
    m.begin_generation(7, 512)
    assert_nil m.snapshot[:live][:park]
    m.park_session(2)
    assert_equal 2, m.snapshot[:live][:park]
    # progress and token merge, so they keep the park key.
    m.progress(3, 7)
    assert_equal 2, m.snapshot[:live][:park]
    m.token(1, 'thinking')
    assert_equal 2, m.snapshot[:live][:park]
    m.end_generation
    assert_nil m.snapshot[:live][:park]
  end

  def test_prometheus_text
    m = Citri::Metrics.new
    record(m)
    text = m.prometheus
    assert_equal 11, text.scan(/^# TYPE /).size
    {
      'llamacpp:prompt_tokens_total' => '6',
      'llamacpp:prompt_tokens_cached_total' => '4',
      'llamacpp:tokens_predicted_total' => '2',
      'llamacpp:prompt_tokens_seconds' => '6.0',
      'llamacpp:predicted_tokens_seconds' => '4.0',
      'llamacpp:requests_processing' => '0',
      'citri:requests_total' => '1',
      'citri:requests_rejected_total' => '0',
      'citri:drafts_offered_total' => '0',
      'citri:drafts_accepted_total' => '0',
      'citri:model_loaded' => '1'
    }.each do |name, value|
      assert_includes text, "# HELP #{name} "
      assert_match(/^# TYPE #{name} (counter|gauge)$/, text)
      assert_includes text, "#{name} #{value}\n"
    end
  end

  def test_prometheus_requests_processing_is_one_while_busy
    m = Citri::Metrics.new
    m.begin_generation(1)
    assert_includes m.prometheus, "llamacpp:requests_processing 1\n"
  end

  def test_record_counts_rejected_requests_separately
    m = Citri::Metrics.new
    record(m, finish: 'rejected', prompt_tokens: 0, cached_tokens: 0, output_tokens: 0,
           prompt_ms: 0.0, decode_ms: 0.0, decode_tok_s: 0.0, error_message: 'memory')
    snapshot = m.snapshot
    assert_equal 1, snapshot[:totals][:requests_rejected]
    assert_equal 0, snapshot[:totals][:prompt_tokens] # Rejected requests carry no tokens.
    assert_equal({'rejected' => 1}, snapshot[:finish_counts])
    text = m.prometheus
    assert_includes text, "# HELP citri:requests_rejected_total Requests rejected"
    assert_includes text, "# TYPE citri:requests_rejected_total counter"
    assert_includes text, "citri:requests_rejected_total 1\n"
  end
end
