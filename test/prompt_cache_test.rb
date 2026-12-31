require 'minitest/autorun'
require 'timeout'
require_relative '../lib/citri/prompt_cache'
require_relative '../lib/citri/open_ai'

class PromptCacheTest < Minitest::Test
  # generate returns once what follows the response is done too.
  module Settle
    def generate(...)
      super
    ensure
      @gpu.synchronize {}
    end
  end

  # The smallest engine: bind keeps one target; prefill writes its rows.
  class Cache < Citri::PromptCache
    prepend Settle

    def initialize(target, capacity = 1 << 20, **options)
      super(capacity, **options)
      @fake = target
    end

    private

    def bind(*) = @target ||= @fake

    def prefill_segment(ids, pos, stop, timings)
      @target.prefill(ids.slice(pos, stop-pos)) { |_, n| timings&.advance_prompt(n) }
    end
  end

  # Position-indexed attention rows and recurrent state, which can rewind
  # only to a saved boundary. Snapshots hold the position and the token sum.
  class Target
    attr_reader :tokens
    def initialize
      @tokens, @rows = [], []
    end
    def position = @tokens.size
    def state_bytes = 16
    def kv_bytes(n) = n*8
    def snapshot = [[[position,@tokens.sum].pack('Q2')],@tokens.last]

    def prefill(ids)
      pos = position
      @rows[pos,ids.size] = ids
      @tokens.concat(ids)
      yield pos,ids.size
    end

    def rewind(n,saved)
      @tokens.slice!(n..)
      raise 'wrong KV' unless @tokens == @rows.first(n)
      raise 'wrong checkpoint' unless n.zero? || saved == snapshot
    end

    attr_reader :moved

    def transfer_kv(n,kv,stored_tokens=nil,from:0)
      @moved = @moved.to_i + n-from
      if kv.is_a?(Array)
        stored_tokens ? @rows[from,n-from] = kv.first.unpack('Q*') : kv << @rows[from...n].pack('Q*')
      elsif stored_tokens
        @rows = kv.pread(kv_bytes(n),0).unpack('Q*')
      else
        kv.pwrite(@rows.first(n).pack('Q*'),0)
      end
    end
  end

  def cache(target = Target.new, storage: :file, **options) = Cache.new(target, storage: storage, **options)

  def warm(c, ids,reuse:true)
    c.generate(ids,0,sampling:nil,seed:1,reuse:reuse)
    verify(c)
    c.cached_tokens
  end

  # Every block's references are those of the sessions and the live
  # conversation, and the byte count is that of the blocks they refer to.
  def verify(c)
    get = ->(name) { c.instance_variable_get(name) }
    held = get[:@checkpoints].values + get[:@pieces].map(&:last)
    get[:@residents].each_value { |r| held.concat(r.checkpoints.values, r.pieces.map(&:last)) }
    get[:@sessions].each { |s| held.concat(s.checkpoints.values, s.pieces.map(&:last)) }
    counts = held.group_by(&:object_id).transform_values(&:size)
    unique = held.uniq(&:object_id)
    unique.each { |block| assert_equal counts[block.object_id], block.refs }
    assert_equal unique.sum(&:bytes), get[:@blocks].bytes
    get[:@sessions].each do |s|
      assert_equal s.tokens.size, s.checkpoints.keys.max
      assert_equal [0]+s.pieces.map { |_,to,_| to }, s.pieces.map(&:first)+[s.tokens.size]
      assert_empty s.checkpoints.keys - s.pieces.map { |_,to,_| to }
    end
  end

  def each_storage
    [:file,:ram].each do |storage|
      c = yield storage
    ensure
      c&.close
    end
  end

  def test_live_session_rewinds_and_extends_without_spilling_kv
    target = Target.new
    def target.transfer_kv(*) = raise('unexpected KV transfer')
    c = cache(target)
    assert_equal 0,warm(c, [1,2,3])
    target.prefill([3,4,5]) {} # Simulate decoding past the prompt checkpoint.
    assert_equal 2,warm(c, [1,2,3,4,6,7])
    assert_equal 5,warm(c, [1,2,3,4,6,7,8])
  ensure
    c&.close
  end

  def test_sessions_restore_exact_rows
    each_storage do |storage|
      c = cache(storage: storage)
      %w[A B C D E].each { |k| assert_equal 0,warm(c, [k.ord,2,3]) }
      %w[A C B E D].each { |k| assert_equal 2,warm(c, [k.ord,2,3]) }
      c
    end
  end

  def test_the_session_used_least_recently_goes_first
    each_storage do |storage|
      c = cache(storage: storage, ram_mib: 1)
      # Each takes 8*40000 bytes of K/V and its checkpoints.
      a, b, d, e = 4.times.map { |i| Array.new(40_000, i) }
      [a, b, d].each { |ids| assert_equal 0, warm(c, ids) }
      assert_equal 39_999, warm(c, a)
      assert_equal 0, warm(c, e)
      assert_equal 0, warm(c, [9, 9])
      assert_equal 39_999, warm(c, a)
      assert_equal 0, warm(c, b)
      c
    end
  end

  # The conversations used last keep more of their checkpoints, and all of
  # them their end.
  def test_conversations_thin_out_as_others_are_used
    each_storage do |storage|
      c = cache(target = heavy_target, storage: storage)
      c.instance_variable_set(:@budget, 2_050_000) # 20 checkpoints
      chats = 4.times.map { |i| [i]*2000 }
      chats.each_with_index { |ids, i| 10.times { chats[i] = ids += [i]*1000; warm(c, ids) } }
      counts = lambda do
        sessions = c.instance_variable_get(:@sessions).sort_by(&:used)
        sessions.map { |s| s.checkpoints.size } << checkpoints(c).size
      end
      assert_equal 20, counts.call.sum
      assert_equal counts.call.sort, counts.call
      assert_operator counts.call.first, :<, counts.call.last
      chats.first(3).each { |ids| assert_equal ids.size-1, warm(c, ids) }
      c
    end
  end

  # Prefills 512 tokens at a time and decodes tokens that depend on all rows
  # before them, yielding wherever it may.
  class TurnCache < Cache
    attr_reader :switches

    private

    def prefill_segment(ids, pos, stop, timings)
      (pos...stop).step(512) do |at|
        super(ids, at, [at+512, stop].min, timings)
        yield_generation
      end
    end

    def decode(ids, _boundary, limit, *)
      token = ids.last
      limit.times do
        @target.prefill([token]) {}
        rows = @target.instance_variable_get(:@rows).first(@target.position)
        yield token = (rows.sum*31 + rows.last*7 + rows.size) % 1009
        yield_generation
      end
    end

    def switch_generation
      @switches = @switches.to_i+1
      super
    end
  end

  def slice(c, seconds) = c.instance_variable_set(:@gpu, Citri::GPULock.new(slice: seconds))

  # Runs the blocks on threads that all wait for the GPU before one starts.
  def together(c, count)
    gate = Queue.new
    holder = Thread.new { c.instance_variable_get(:@gpu).synchronize { gate.pop } }
    sleep 0.001 until holder.stop?
    threads = Array.new(count) { |i| Thread.new { yield i } }
    sleep 0.001 until threads.all?(&:stop?)
    gate << true
    holder.join
    threads.map(&:value)
  end

  # Each request keeps its own settings and timings.
  def test_a_request_that_goes_on_is_bound_again
    c = TurnCache.new(Target.new, storage: :ram)
    slice(c, 0)
    bound = nil
    c.define_singleton_method(:bind) { |sampling, size| bound = [sampling, size]; super(sampling, size) }
    timings = Array.new(3) { Citri::OpenAI::Timings.new }
    together(c, 3) do |i|
      c.generate([i]*(1000+i), 20, sampling: i, seed: 1, reuse: true, timings: timings[i]) { assert_equal [i, 999+i], bound }
    end
    assert_equal [1000, 1001, 1002], timings.map { |t| t.instance_variable_get(:@prompt_n) }
  ensure
    c&.close
  end

  def test_requests_in_turns_reply_as_alone
    each_storage do |storage|
      # Budgets for all of them, for some and for none.
      [40_000_000, 700_000, 150_000, 0].each do |budget|
        rng = Random.new(budget)
        shared = Array.new(9000) { rng.rand(1000) }
        prompts = Array.new(12) { |i| shared.first([9000, 8500, 300][i%3]) + Array.new(1+rng.rand(9000)) { rng.rand(1000) } }
        prompts << prompts.first << prompts.first
        reply = ->(c, ids, system_end = nil) { [].tap { |out| c.generate(ids, 30, sampling: nil, seed: 1, reuse: true, system_end: system_end) { |t| out << t } } }
        alone = prompts.map { |ids| TurnCache.new(Target.new, storage: :ram, ram_mib: 0).then { |c| reply.(c, ids) } }
        c = TurnCache.new(Target.new, storage: storage)
        c.instance_variable_set(:@budget, budget)
        slice(c, 0)
        replies = together(c, prompts.size) do |i|
          reply.(c, prompts[i], [300, 8500, nil][i%3])
        end
        assert_equal alone, replies
        assert_operator c.instance_variable_get(:@blocks).bytes, :<=, budget
        assert_operator c.switches, :>, 100 unless budget.zero?
        assert c.instance_variable_get(:@sessions).none?(&:paused)
        verify(c)
        c.close
      end
      nil
    end
  end

  def test_a_cancelled_request_leaves_the_others_alone
    c = TurnCache.new(Target.new, storage: :ram)
    slice(c, 0)
    prompts = Array.new(4) { |i| Array.new(3000, i+1) }
    alone = prompts.map { |ids| [].tap { |out| TurnCache.new(Target.new, storage: :ram).generate(ids, 40, sampling: nil, seed: 1, reuse: true) { |t| out << t } } }
    replies = together(c, 4) do |i|
      out = []
      c.generate(prompts[i], 40, sampling: nil, seed: 1, reuse: true) { |t| i == 1 && out.size == 9 ? raise(Citri::Cancelled) : out << t }
      out
    rescue Citri::Cancelled
      :cancelled
    end
    assert_operator c.switches, :>, 50
    assert_equal :cancelled, replies.delete_at(1)
    alone.delete_at(1)
    assert_equal alone, replies
    verify(c)
  ensure
    c&.close
  end

  def test_lost_device_state_fails_only_those_that_were_running
    c = TurnCache.new(Target.new, storage: :ram)
    slice(c, 0)
    started = Queue.new
    waiting = Thread.new do
      c.generate([1]*600, 50, sampling: nil, seed: 1, reuse: true) { started << true; sleep 0.002 }
      :done
    rescue Citri::PromptCache::Lost
      :lost
    end
    started.pop
    failed = Thread.new do
      c.instance_variable_set(:@fake, Target.new)
      c.generate([2]*600, 5, sampling: nil, seed: 1, reuse: true) { raise 'dispatch failed' }
    rescue RuntimeError => e
      e.message
    end
    assert_equal ['dispatch failed', :lost], [failed.value, waiting.value]
    out = []
    c.generate([1]*600, 5, sampling: nil, seed: 1, reuse: true) { |t| out << t }
    assert_equal 5, out.size
    verify(c)
  ensure
    c&.close
  end

  # A device with several slots, each a Target of its own. All calls about a
  # conversation have to say which.
  class Slots
    attr_reader :all
    def initialize(count) = @all = Array.new(count) { Target.new }
    def state_bytes = 16
    def kv_bytes(n) = n*8
    %i[tokens position snapshot rewind prefill].each do |name|
      define_method(name) { |*args, slot:, **options, &block| @all.fetch(slot).public_send(name, *args, **options, &block) }
    end
    def transfer_kv(*args, slot:, from: 0) = @all.fetch(slot).transfer_kv(*args, from: from)
    def moved = @all.sum { |target| target.moved.to_i }
  end

  # TurnCache for them.
  class SlotCache < Citri::PromptCache
    prepend Settle
    attr_reader :resident_sessions, :switches
    def initialize(count, **options)
      super(1 << 20, **options)
      @resident_sessions = count
    end
    def slots = @target

    private

    def bind(sampling, _, slot:)
      @target ||= Slots.new(@resident_sessions)
      (@settings ||= {})[slot] = sampling
    end

    def prefill_segment(ids, pos, stop, timings, slot:)
      (pos...stop).step(512) do |at|
        @target.prefill(ids[at...[at+512, stop].min], slot: slot) { |_, n| timings&.advance_prompt(n) }
        slot = yield_generation
      end
    end

    def decode(ids, _boundary, limit, sampling, *, slot:)
      token = ids.last
      limit.times do
        raise 'bound to another request' unless @settings[slot] == sampling
        @target.prefill([token], slot: slot) {}
        rows = @target.all[slot].instance_variable_get(:@rows).first(@target.position(slot: slot))
        yield token = (rows.sum*31 + rows.last*7 + rows.size) % 1009
        slot = yield_generation
      end
    end

    def switch_generation
      @switches = @switches.to_i+1
      super
    end
  end

  def ask(c, ids, limit = 30, sampling: nil, system_end: nil) = [].tap { |out| c.generate(ids, limit, sampling: sampling, seed: 1, reuse: true, system_end: system_end) { |t| out << t } }
  def alone(ids, limit = 30) = ask(TurnCache.new(Target.new, storage: :ram, ram_mib: 0), ids, limit)

  def test_conversations_in_slots_do_not_move
    each_storage do |storage|
      c = SlotCache.new(3, storage: storage)
      slice(c, 0)
      prompts = Array.new(3) { |i| Array.new(3000, i+1) }
      assert_equal prompts.map { |ids| alone(ids, 40) }, together(c, 3) { |i| ask(c, prompts[i], 40, sampling: i) }
      assert_operator c.switches, :>, 100
      assert_equal 0, c.slots.moved
      # Neither do they later, one after another.
      prompts.each do |ids|
        ask(c, ids + alone(ids, 40).first(39) + [5])
        assert_equal 3039, c.cached_tokens
      end
      assert_equal 0, c.slots.moved
      # A fourth one takes the slot used least recently.
      ask(c, [9]*100)
      assert_equal [[2], [3], [9]], c.slots.all.map { |t| t.tokens.first(1) }.sort
      assert_equal 1, c.instance_variable_get(:@sessions).size
      verify(c)
      c
    end
  end

  # The beginning of a conversation is copied to another slot, also while its
  # request waits, and the conversation stays.
  def test_a_branch_gets_a_slot_of_its_own
    each_storage do |storage|
      c = SlotCache.new(2, storage: storage)
      shared = Array.new(20_000) { |i| i%997 }
      c.generate(shared.first(16_385), 0, sampling: nil, seed: 1, reuse: true)
      ask(c, shared + [1]*3000)
      ask(c, shared + [2]*3000)
      assert_equal 16_384, c.cached_tokens
      assert_equal [1, 2], c.slots.all.map { |t| t.tokens[20_000] }
      # Out of the first one, and into the second.
      assert_equal 2*16_384, c.slots.moved
      verify(c)
      c
    end
    c = SlotCache.new(2, storage: :ram)
    slice(c, 0)
    ids = Array.new(20_000) { |i| i%997 }
    second = nil
    first = Thread.new do
      out = []
      c.generate(ids, 300, sampling: 1, seed: 1, reuse: true) { |t| out << t; second ||= Thread.new { ask(c, ids + [4], 20, sampling: 2) }; sleep 0.0005 }
      out
    end
    assert_equal alone(ids, 300), first.value
    assert_equal alone(ids + [4], 20), second.value
    assert_operator c.slots.moved, :>, 0
    verify(c)
  ensure
    c&.close
  end

  def test_requests_in_slots_reply_as_alone
    [2, 3, 5].product([40_000_000, 700_000, 150_000, 0]).each_with_index do |(count, budget), n|
      rng = Random.new(Integer(ENV.fetch('SEED', 1))*100+n)
      shared = Array.new(9000) { rng.rand(1000) }
      prompts = Array.new(9) { |i| shared.first([9000, 8500, 300][i%3]) + Array.new(1+rng.rand(9000)) { rng.rand(1000) } }
      prompts << prompts.first << prompts.first
      c = SlotCache.new(count, storage: n.even? ? :ram : :file)
      c.instance_variable_set(:@budget, budget)
      slice(c, 0)
      2.times do
        assert_equal prompts.map { |ids| alone(ids) }, together(c, prompts.size) { |i| ask(c, prompts[i], sampling: i, system_end: [300, 8500, nil][i%3]) }
        assert_operator c.instance_variable_get(:@blocks).bytes, :<=, budget
        assert c.instance_variable_get(:@sessions).none?(&:paused)
        verify(c)
        prompts = prompts.map { |ids| ids.first(1+rng.rand(ids.size)) + Array.new(1+rng.rand(900)) { rng.rand(1000) } }
      end
      c.close
      assert_equal 0, c.instance_variable_get(:@blocks).bytes
    end
  end

  def test_requests_in_slots_that_end_early
    c = SlotCache.new(2, storage: :ram)
    slice(c, 0)
    prompts = Array.new(5) { |i| Array.new(3000, i+1) }
    replies = together(c, 5) do |i|
      out = []
      c.generate(prompts[i], 40, sampling: i, seed: 1, reuse: true) { |t| i.odd? && out.size == 9 ? raise(Citri::Cancelled) : out << t }
      out
    rescue Citri::Cancelled
      :cancelled
    end
    assert_equal prompts.each_with_index.map { |ids, i| i.odd? ? :cancelled : alone(ids, 40) }, replies
    verify(c)
    # A failure ends all of them, and the next ones start anew.
    replies = together(c, 4) do |i|
      out = []
      c.generate(prompts[i], 40, sampling: i, seed: 1, reuse: true) { |t| i == 1 && out.size == 9 ? raise('failed') : out << t }
      out
    rescue Citri::PromptCache::Lost, RuntimeError => e
      e.class
    end
    assert_includes replies, RuntimeError
    assert_operator replies.count(Citri::PromptCache::Lost), :>, 0
    verify(c)
    assert_equal alone(prompts[0]), ask(c, prompts[0])
  ensure
    c&.close
  end

  def test_sessions_are_saved_from_and_restored_to_slots
    Dir.mktmpdir do |dir|
      a, b = Array.new(2) { SlotCache.new(2, storage: :ram).tap { |c| def c.fingerprint = 'slots' } }
      ask(a, [1]*9000)
      ask(a, [2]*9000)
      a.save_session("#{dir}/s")
      ask(b, [3]*50)
      ask(b, [4]*50)
      b.restore_session("#{dir}/s")
      # In the place of the one used least recently.
      assert_equal [[2], [4]], b.slots.all.map { |t| t.tokens.first(1) }
      verify(b)
      ask(b, b.slots.all.first.tokens + [7])
      assert_equal 9029, b.cached_tokens
      [a, b].each(&:close)
    end
  end

  # As in engines for citri 0.1: K/V from position 0 only, as one string for
  # each range, of which one has a row for every `ratio` positions.
  class OldTarget < Target
    attr_accessor :ratio
    def kv_bytes(n) = n*8 + n/(ratio||4)*8
    def transfer_kv(n, kv, stored_tokens=nil)
      groups = n/(ratio||4)
      if stored_tokens
        @rows = kv[0].byteslice(0, 8*n).unpack('Q*')
        raise 'wrong groups' unless kv[1].byteslice(0, 8*groups) == sums(groups)
      else
        kv << @rows.first(n).pack('Q*') << sums(groups)
      end
    end
    def sums(count) = @rows.each_slice(ratio||4).first(count).map(&:sum).pack('Q*')
  end

  def test_targets_without_ranges
    each_storage do |storage|
      [4, 3].each do |ratio|
        rng = Random.new(3)
        target = OldTarget.new.tap { |t| t.ratio = ratio }
        c = cache(target, storage: storage, sessions: 4)
        chats = [Array.new(20_000) { rng.rand(1000) }]
        40.times do
          ids = chats.sample(random: rng)
          ids = ids.first(1+rng.rand(ids.size)) + Array.new(1+rng.rand(3000)) { rng.rand(1000) }
          warm(c, ids)
          assert_equal ids[0...-1], target.instance_variable_get(:@rows).first(target.position)
          chats << ids
        end
        c.generate(chats.last, 0, sampling: nil, seed: 1, reuse: true, key: 'ignored')
        assert_operator c.cached_tokens, :>, 0
        c.close
      end
      nil
    end
  end

  # Two conversations after the same beginning, as of two agents.
  def test_a_shared_beginning_is_stored_and_moved_once
    each_storage do |storage|
      target = Target.new
      c = cache(target, storage: storage)
      system = Array.new(30_000, 1)
      a, b = system+Array.new(3000, 2), system+Array.new(3000, 3)
      assert_equal 0, warm(c, a.first(24_577))
      assert_equal 24_576, warm(c, a)
      assert_equal 24_576, warm(c, b)
      # The first session's K/V went to host memory whole, and nothing back.
      assert_equal a.size-1, target.moved
      assert_equal a.size-1, warm(c, a+[4])
      # The second one saves and the first one loads only what follows.
      assert_equal (a.size-1)+2*(a.size-1-24_576), target.moved
      kv = c.instance_variable_get(:@sessions).concat([]).flat_map(&:pieces).map(&:last).uniq(&:object_id).sum(&:bytes)
      assert_equal 8*(b.size-1), kv
      c
    end
  end

  # Two conversations, each larger than half the budget.
  def test_large_conversations_alternate
    each_storage do |storage|
      c = cache(storage: storage, ram_mib: 1)
      a, b = Array.new(80_000, 1), Array.new(80_000, 2)
      assert_equal 0, warm(c, a)
      assert_equal 0, warm(c, b)
      3.times { [a, b].each { |ids| assert_equal 79_999, warm(c, ids) } }
      c
    end
  end

  def test_a_new_reply_replaces_the_old_one
    target = Target.new
    c = cache(target, storage: :ram)
    warm(c, [1,2,3,4])
    target.prefill([4,5,6]) {} # a reply
    assert_equal 3, warm(c, [1,2,3,4])
    target.prefill([4,7,8]) {} # another
    assert_equal 3, warm(c, [1,2,3,4,9])
    assert_empty c.instance_variable_get(:@sessions)
    # An edit before the prompt's end leaves a conversation that may go on.
    assert_equal 0, warm(c, [1,5,3,4])
    assert_equal 1, c.instance_variable_get(:@sessions).size
  ensure
    c&.close
  end

  # Conversations that grow, fork, get edited and return, against rows that
  # the target checks at every step (Target#rewind and #prefill).
  def test_random_conversations
    each_storage do |storage|
      rng = Random.new(5)
      target = Target.new
      c = cache(target, storage: storage, ram_mib: 2)
      c.instance_variable_set(:@budget, 900_000)
      chats = [[0]]
      hits = 0
      400.times do
        ids = chats.sample(random: rng).dup
        ids = ids.first(1+rng.rand(ids.size)) if rng.rand < 0.3
        ids += Array.new(1+rng.rand(rng.rand < 0.3 ? 12_000 : 200)) { rng.rand(1000) }
        ids = ids.first(50_000)
        hits += 1 if warm(c, ids, reuse: rng.rand > 0.05).positive?
        assert_equal ids[0...-1], target.tokens
        assert_equal target.tokens, target.instance_variable_get(:@rows).first(target.position)
        target.prefill(ids.last(1)+Array.new(rng.rand(300)) { rng.rand(1000) }) {}
        chats << target.tokens.dup
        chats.shift if chats.size > 12
        assert_operator c.instance_variable_get(:@blocks).bytes, :<=, 900_000
      end
      assert_operator hits, :>, 200
      c
    end
  end

  def test_branch_uses_valid_checkpoint_and_discards_abandoned_suffix
    each_storage do |storage|
      c = cache(storage: storage)
      ids = (0...17000).to_a
      assert_equal 0,warm(c, ids.first(8193))
      assert_equal 8192,warm(c, ids)
      edit = ids.dup
      edit[12000] = -1
      assert_equal 8192,warm(c, edit)
      assert_equal edit.size-1,warm(c, edit)
      assert_equal 0,warm(c, edit,reuse:false)
      c
    end
  end

  def test_shared_checkpoint_survives_unkeyed_branch
    each_storage do |storage|
      c = cache(storage: storage)
      a = Array.new(20000,1)
      b = Array.new(20000,2)
      b[0,9000] = a.first(9000)
      assert_equal 0,warm(c, a.first(8193))
      assert_equal 8192,warm(c, a)
      assert_equal 8192,warm(c, b)
      assert_equal 19999,warm(c, a)
      assert_equal 19999,warm(c, b)
      assert_equal 8192,warm(c, a.first(10000))
      c
    end
  end

  def test_partial_resume_keeps_parked_tail_for_full_return
    each_storage do |storage|
      c = cache(storage: storage)
      a = Array.new(20000,1)
      b = Array.new(20000,2)
      assert_equal 0,warm(c, a.first(8193))
      assert_equal 8192,warm(c, a)
      assert_equal 0,warm(c, b)
      # Shorter branch sharing a prefix partially resumes parked a...
      assert_equal 8192,warm(c, a.first(10000))
      assert_equal 19999,warm(c, b)
      # ...and the full a history must still hit, not re-prefill.
      assert_equal 19999,warm(c, a)
      c
    end
  end

  def test_zero_host_budget_retains_only_live_state
    each_storage do |storage|
      c = cache(storage: storage, ram_mib:0)
      assert_equal 0,warm(c, [1,2,3])
      assert_equal 2,warm(c, [1,2,3,4])
      assert_equal 0,warm(c, [5,2,3])
      assert_equal 0,warm(c, [1,2,3])
      c
    end
  end

  def test_automatic_restore_of_a_parked_unkeyed_sequence
    each_storage do |storage|
      c = cache(storage: storage)
      assert_equal 0,warm(c, [1,2,3,4])
      assert_equal 0,warm(c, [5,6,7,8])
      assert_equal 3,warm(c, [1,2,3,9])
      c
    end
  end

  def test_file_is_unlinked_and_space_is_reused
    spill = Citri::SpillFile.new
    assert_empty Dir.glob(File.join(Dir.tmpdir, "citri-#{Process.pid}-*"))
    a = spill.store(['abc','defgh'])
    b = spill.store(['12345678'])
    d = spill.store(['tail'])
    assert_equal [0, 8, 16], [a, b, d]
    assert_equal ['abc','defgh'], spill.load(a,[3,5])
    spill.release(a, 8)
    assert_equal 0, spill.store(['zz'])
    assert_equal 2, spill.store(['yyy'])
    spill.release(b, 8)
    # 5...16 is one free extent now.
    assert_equal 5, spill.store(['x'*11])
    assert_equal ['tail'], spill.load(d,[4])
    spill.release(d, 4)
    assert_equal 16, spill.store(['longer than before'])
  ensure
    spill&.close
  end

  def test_blocks_are_freed_with_the_last_reference
    [true, false].each do |file|
      blocks = Citri::Blocks.new(file)
      snapshots = [[['abcd','efgh'],[9,8,7]], [['ij','klmn'],[7,19]]]
      block = blocks.add(14, snapshots)
      blocks.retain(block)
      blocks.release(block)
      assert_equal [14, snapshots], [blocks.bytes, blocks.read(block)]
      blocks.release(block)
      assert_equal 0, blocks.bytes
      blocks.close
    end
  end

  # Every request's end and every response's end stays while there is room.
  def test_a_checkpoint_where_each_input_and_output_ends
    each_storage do |storage|
      c = cache(target = Target.new, storage: storage)
      ids, ends = [1]*50, []
      50.times do |i|
        reply(c, target, ids, 5+i)
        ends << ids.size-1 << target.position
        ids = target.tokens + [2, 3+i]
      end
      verify(c)
      assert_equal ends, checkpoints(c).sort
      # Back to the end of any of them.
      [90, 71, 40, 1].each { |i| assert_equal ends[i], warm(c, target.tokens.first(ends[i]) + [99, 99]) }
      c
    end
  end

  # As the engines do, which leave with throw at the end of a response.
  def reply(c, target, ids, tokens)
    c.define_singleton_method(:decode) { |*, &_| target.prefill([ids.last] + [7]*tokens) {}; throw :stop }
    catch(:stop) { c.generate(ids, 100, sampling: nil, seed: 1, reuse: true) }
    c.singleton_class.remove_method(:decode)
  end

  def test_the_end_of_a_response_gets_its_checkpoint_after_it
    [Target, DeferringTarget].each do |type|
      c = cache(target = type.new, storage: :ram)
      reply(c, target, [1]*100, 20)
      assert_equal [99, 120], checkpoints(c)
      verify(c)
      assert_equal 120, warm(c, target.tokens + [8, 9])
      # Another message in place of the last one, and another response.
      assert_equal 120, warm(c, target.tokens.first(120) + [5, 5, 5])
      assert_equal 99, warm(c, [1]*100 + [3])
      c.close
    end
  end

  # When a request is interrupted before its end, there is none.
  def test_no_checkpoint_where_a_prompt_was_cancelled
    c = cache(target = Target.new, storage: :ram)
    c.define_singleton_method(:prefill_segment) { |ids, pos, *| target.prefill(ids[pos, 512]) {}; raise Citri::Cancelled }
    assert_raises(Citri::Cancelled) { c.generate([1]*3000, 0, sampling: nil, seed: 1, reuse: true) }
    assert_empty checkpoints(c)
    c.singleton_class.remove_method(:prefill_segment)
    assert_equal 512, warm(c, [1]*3000)
  ensure
    c&.close
  end

  # Of a conversation with a budget for few checkpoints, those that stay are
  # further apart the older they are.
  def test_the_checkpoint_worth_the_least_goes
    each_storage do |storage|
      c = cache(target = heavy_target, storage: storage)
      c.instance_variable_set(:@budget, 1_250_000) # 12 checkpoints
      200.times { |i| warm(c, target.tokens + [1]*101) }
      kept = checkpoints(c).sort.reverse
      assert_equal 12, kept.size
      ages = kept.map { |n| (target.position-n)/101.0 }.map(&:round)
      assert_equal [0, 1, 2], ages.first(3)
      gaps = ages.each_cons(2).map { |a, b| b-a }
      assert_operator gaps.last(3).min, :>, gaps.first(3).max
      assert_operator ages.last, :>, 60
      # The one shortly before the end of a long input, which would have to be
      # read again without it, outlasts others, also that at its end.
      warm(c, target.tokens + [2]*50_000)
      long = target.position
      before = checkpoints(c).sort[-2]
      assert_includes 128..639, long-before
      100.times { warm(c, target.tokens + [1]*101) }
      assert_includes checkpoints(c), before
      refute_includes checkpoints(c), long
      c
    end
  end

  # A target with checkpoints of 100,000 bytes and little K/V.
  def heavy_target
    Target.new.tap do |target|
      def target.state_bytes = 100_000
      def target.snapshot = [[[position,@tokens.sum].pack('Q2').ljust(100_000, '.')],@tokens.last]
      def target.kv_bytes(n) = n/1000*8
      def target.transfer_kv(n,kv,stored_tokens=nil,from:0)
        stored_tokens ? @rows[from,n-from] = Marshal.load(@kept[kv.first.unpack1('Q')]) : kv << [keep(Marshal.dump(@rows[from...n]))].pack('Q')
      end
      def target.keep(rows) = (@kept ||= []).push(rows).size-1
    end
  end

  # What an edited message leaves behind is worth little, a conversation that
  # nothing else has the beginning of a lot.
  def test_a_conversation_outlasts_abandoned_branches
    each_storage do |storage|
      c = cache(target = heavy_target, storage: storage)
      c.instance_variable_set(:@budget, 1_250_000)
      warm(c, other = [5]*60_000)
      warm(c, ids = [1]*30_000)
      40.times { |i| warm(c, ids += [1]*100 + [i]); warm(c, ids[0..-2] + [100+i]*50) }
      assert_equal 59_999, warm(c, other)
      c
    end
  end

  # Any of the conversations that branch off somewhere may go back there, so
  # six outweigh one that was used later.
  def test_where_more_conversations_branch_off_is_worth_more
    each_storage do |storage|
      c = cache(target = heavy_target, storage: storage)
      c.instance_variable_set(:@budget, 10_000_000)
      16.times { warm(c, target.tokens + [1]*1001) }
      trunk, points = target.tokens.dup, checkpoints(c).sort
      many, one = points[7], points[11]
      6.times { |i| assert_equal many, warm(c, trunk.first(many) + [2+i]*1001) }
      assert_equal one, warm(c, trunk.first(one) + [8]*1001)
      10.times { warm(c, target.tokens + [9]*1001) }
      tables = c.instance_variable_get(:@sessions).map(&:checkpoints) << c.instance_variable_get(:@checkpoints)
      others = tables.flat_map { |table| table.reject { |n, _| [many, one].include?(n) }.values }
      # Both have the same tokens before them. The first to go of the two:
      assert_same tables.last[one], c.send(:least_worth, target.position, others)
      c
    end
  end

  def test_append_keeps_the_normal_end_of_prompt_checkpoint
    each_storage do |storage|
      c = cache(storage: storage)
      ids = Array.new(64_668, 1)
      assert_equal 0, warm(c, ids)
      assert_equal ids.length - 1, warm(c, ids + Array.new(83, 2))
      c
    end
  end

  def test_question_edge_survives_successive_edits
    each_storage do |storage|
      c = cache(storage: storage)
      [20_748, 64_668].each do |n|
        prefix = Array.new(n - 16, n)
        4.times do |i|
          ids = prefix + Array.new(16, i)
          expected = i.zero? ? 0 : ((n - 1 - 128) / 512) * 512
          assert_equal expected, warm(c, ids)
        end
      end
      c
    end
  end

  def test_short_prompt_and_early_edit
    each_storage do |storage|
      c = cache(storage: storage)
      # Shorter than what gets a checkpoint before its end.
      ids = Array.new(8192, 1)
      warm(c, ids)
      ids[-20] = 2
      assert_equal 0, warm(c, ids)
      ids = Array.new(8193, 3)
      warm(c, ids)
      ids[-20] = 2
      assert_equal 7680, warm(c, ids)
      # Also after the conversation has gone on.
      assert_equal 8192, warm(c, ids + [4]*100)
      ids[-20] = 5
      assert_equal 7680, warm(c, ids)
      long = Array.new(20_748, 1)
      warm(c, long)
      long[100] = 2
      assert_equal 0, warm(c, long)
      assert_equal 0, warm(c, long, reuse: false)
      c
    end
  end

  def test_a_new_conversation_goes_on_from_the_system_message
    each_storage do |storage|
      [20, 3000, 11_000, 17_000].each do |size|
        c = cache(storage: storage)
        stops = []
        c.define_singleton_method(:prefill_segment) { |ids, pos, stop, timings| stops << stop; super(ids, pos, stop, timings) }
        ask = lambda do |ids, system_end = size|
          c.generate(ids, 0, sampling: nil, seed: 1, reuse: true, system_end: system_end)
          verify(c)
          c.cached_tokens
        end
        system = Array.new(size) { |i| i % 7 }
        first = system + [10]*900
        assert_equal 0, ask.(first)
        assert_includes stops, size
        assert_equal size, ask.(system + [11]*900)
        assert_equal size, ask.(system + [12]*900)
        # It stays when a conversation grows, and is there only once.
        [9000, 30_000, 70_000].each { |n| ask.(system + [12]*n) }
        assert_includes c.instance_variable_get(:@checkpoints), size
        assert_equal size, ask.(system + [13]*900)
        assert_equal first.size-1, ask.(first)
        blocks = c.instance_variable_get(:@sessions).filter_map { |s| s.checkpoints[size] } + [c.instance_variable_get(:@checkpoints)[size]]
        assert_equal 1, blocks.uniq(&:object_id).size
        c.close
      end
      nil
    end
  end

  # The other checkpoints are those that there are without it.
  def test_the_system_message_adds_one_checkpoint
    prompts = [100, 9000, 20_000, 60_000, 60_500, 90_000].map { |n| [1]*3000 + [2]*n }
    tables = [nil, 3000].map do |system_end|
      c = cache
      prompts.map do |ids|
        c.generate(ids, 0, sampling: nil, seed: 1, reuse: true, system_end: system_end)
        c.instance_variable_get(:@checkpoints).keys.sort
      end
    ensure
      c&.close
    end
    assert_equal tables[0], tables[1].map { |positions| positions - [3000] }
    assert(tables[1].all? { |positions| positions.include?(3000) })
  end

  # When the budget is used up, the other checkpoints of a long conversation
  # go before that of its system message, which goes before its end.
  def test_the_system_message_outlasts_all_but_the_end
    each_storage do |storage|
      target = Target.new
      def target.state_bytes = 1_000_000
      def target.snapshot = [[[position,@tokens.sum].pack('Q2').ljust(1_000_000, '.')],@tokens.last]
      c = cache(target, storage: storage)
      positions = -> { c.instance_variable_get(:@checkpoints).keys.sort }
      ask = ->(ids, system_end) { c.generate(ids, 0, sampling: nil, seed: 1, reuse: true, system_end: system_end); verify(c); c.cached_tokens }
      long = [1]*7000 + [2]*53_000
      grow = -> { 5.times { |i| ask.(long[0...-1] + [3]*(i+1), 7000) } }
      # As if from a saved session: the mark comes with the next request.
      ask.(long.first(7001), nil)
      assert_equal 7000, ask.(long, 7000)
      grow.()
      assert_operator positions.call.size, :>, 5
      4.downto(1) do |count|
        c.instance_variable_set(:@budget, count*1_000_000 + 500_000)
        c.send(:evict_for, 0)
        assert_equal count, positions.call.size
        assert_equal count > 1, positions.call.include?(7000)
        assert_includes positions.call, long.size-1+4
      end
      c.instance_variable_set(:@budget, 4_500_000)
      assert_equal 0, ask.([1]*7000 + [3]*100, 7000)
      assert_equal 7000, ask.([1]*7000 + [4]*100, 7000)
      c
    end
  end

  # Which request each one goes on from, by what observers see.
  def test_observers_can_follow_conversations
    c = cache
    c.define_singleton_method(:decode) do |ids, _, _, _, _, timings, &emit|
      @target.prefill([ids.last]) {}
      timings.finish_prompt
      [7, 8].each { |id| emit.call(id); @target.prefill([id]) {} }
    end
    left = {}
    ask = lambda do |name, ids, system_end: 100, &emit|
      timings, resumed = Citri::OpenAI::Timings.new, nil
      timings.on_cache = lambda do |event, checkpoint:, tokens:, system:|
        assert_equal Digest::SHA256.hexdigest((ids+[7, 8]).first(tokens).pack('l<*')), checkpoint
        event == :resume ? resumed = [left.fetch(checkpoint), tokens, system] : left[checkpoint] ||= name
      end
      c.generate(ids, 2, sampling: nil, seed: 1, reuse: true, system_end: system_end, timings: timings, &(emit || proc {}))
      resumed
    end
    system = [1]*100
    first = system+[2]*50
    assert_nil ask.(:first, first)
    # The first reply dropped, from the prompt's end; the next turn, from the
    # reply's; that again; and another conversation.
    edited = first+[4]*50
    assert_equal [:first, 149, false], ask.(:edited, edited)
    assert_equal [:edited, 202, false], ask.(:second, edited+[7, 8]+[3]*50)
    assert_equal [:second, 251, false], ask.(:again, edited+[7, 8]+[3]*50)
    assert_equal [:first, 100, true], ask.(:other, system+[5]*50)
    # A request that is cancelled leaves its end too.
    cancelled = system+[6]*50
    assert_raises(Citri::Cancelled) { ask.(:cancelled, cancelled) { raise Citri::Cancelled } }
    assert_equal [:cancelled, 150, false], ask.(:next, cancelled+[3]*50)
  ensure
    c&.close
  end

  # A tokenizer of words, whose tokens are their digests, and each number's
  # digits in groups of three: what follows can change the last tokens.
  def words(text) = text.scan(/\d{1,3}|[a-z]+| |[^\da-z ]/)
  def token(word) = word.sum + word.bytesize*1000
  def ask_text(c, text, system_end: nil, cut: ->(_) { true })
    known, size = c.known_tokens(text)
    ids = known + words(text.byteslice(size..)).map { |w| token(w) }
    pieces = words(text)
    assert_equal pieces.map { |w| token(w) }, ids
    offset = ->(n) { pieces.first(n).sum(&:bytesize) if cut.(n) }
    c.generate(ids, 0, sampling: nil, seed: 1, reuse: true, system_end: system_end, text: text, offset: offset)
    verify(c)
    held = [c.instance_variable_get(:@checkpoints), *c.instance_variable_get(:@sessions).map(&:checkpoints)].flat_map(&:values)
    assert_empty c.instance_variable_get(:@blocks).instance_variable_get(:@texts).keys - held
    known.size
  end

  # A target whose snapshots finish on a thread, once the gate opens.
  class DeferringTarget < Target
    attr_accessor :gate, :copies
    def begin_snapshot
      @copies = @copies.to_i+1
      saved, gate = snapshot, @gate
      lambda do
        gate&.pop
        saved
      end
    end
  end

  # What follows a response, the end of which is where the target is.
  def respond(c)
    c.instance_variable_get(:@gpu).synchronize do
      ends, position = c.instance_variable_get(:@ends), c.send(:live_position)
      ends << position unless ends.last == position
      c.send(:after_response)
    end
  end

  def checkpoints(c) = c.instance_variable_get(:@checkpoints).keys

  def test_an_idle_conversation_is_saved_before_another_needs_its_place
    target = DeferringTarget.new
    c = cache(target, storage: :ram)
    warm(c, a = [1]*20_000)
    target.prefill([2]*300) {}
    respond(c)
    verify(c)
    assert_equal [20_299, 20_299], [target.position, checkpoints(c).max]
    target.moved.then do |moved|
      assert_equal 20_299, moved
      def target.snapshot = caller_locations.any? { |l| l.label == 'park' } ? raise('parked with a copy') : super
      warm(c, [3, 3])
      assert_equal moved, target.moved
    end
    assert_equal 20_299, warm(c, a[0...-1] + [2]*300 + [4])
  ensure
    c&.close
  end

  # A request that comes while the checkpoint is copied does not wait for
  # that, and nothing else is saved.
  def test_a_request_goes_before_what_is_saved_ahead
    c = Class.new(Citri::PromptCache) do # returns without waiting for what follows
      private
      def bind(*) = @target ||= DeferringTarget.new
      def prefill_segment(ids, pos, stop, _) = @target.prefill(ids[pos...stop]) {}
      def decode(ids, *) = @target.prefill([ids.last, 7, 7]) {}
    end.new(1 << 20, storage: :ram)
    gpu = c.instance_variable_get(:@gpu)
    ask = ->(ids) { c.generate(ids, 1, sampling: nil, seed: 1, reuse: true) }
    ask.([1]*100)
    target = c.instance_variable_get(:@target)
    # Nobody else comes: the K/V is saved.
    Timeout.timeout(5) { sleep 0.001 until target.moved }
    assert_equal [99, 102], gpu.synchronize { checkpoints(c) }
    assert_equal 102, target.moved
    # The copy of the prompt's end may finish, that of the response's end not.
    target.gate = Queue.new << true
    ask.([1]*200)
    Timeout.timeout(5) { gpu.synchronize { assert c.instance_variable_get(:@pending_snapshot).alive? } }
    assert_includes checkpoints(c), 202
    assert_equal 102, target.moved
    target.gate << true
    gpu.synchronize { c.send(:join_pending_snapshot) }
    verify(c)
  ensure
    c&.close
  end

  def test_going_on_keeps_other_copies
    target = DeferringTarget.new
    c = cache(target, storage: :ram)
    warm(c, [1]*3)
    target.prefill([2]*20_000) {}
    respond(c)
    target.gate = Queue.new
    c.generate(ids = [1]*2 + [2]*20_000 + [3]*3_000, 0, sampling: nil, seed: 1, reuse: true)
    copy = c.instance_variable_get(:@pending_snapshot)
    assert copy.alive?
    gate, target.gate = target.gate, nil
    target.prefill([8, 9]) {} # A short reply, which the next prompt replaces.
    later = Thread.new { sleep 0.05; gate << true }
    assert_equal ids.size-1, warm(c, ids[0...-1] + [5, 6])
    assert copy.value
  ensure
    later&.join
    c&.close
  end

  def test_what_is_not_saved_ahead
    c = cache(plain = Target.new, storage: :ram)
    warm(c, [1, 2, 3])
    respond(c)
    assert_nil plain.moved
    c.close
    c = cache(target = DeferringTarget.new, storage: :file)
    warm(c, [1, 2, 3])
    respond(c)
    assert_nil target.moved
    c.close
    # Without room, it gives up nothing for that.
    c = cache(target = DeferringTarget.new, storage: :ram)
    warm(c, [1, 2, 3])
    target.prefill([3, 4]) {}
    c.instance_variable_set(:@budget, 16+4*8+15)
    respond(c)
    assert_nil target.moved
    assert_equal [2, 4], checkpoints(c)
    # A request that waits stops it.
    c.instance_variable_set(:@budget, 1 << 20)
    gpu = c.instance_variable_get(:@gpu)
    def gpu.wanted? = true
    respond(c)
    assert_nil target.moved
    verify(c)
  ensure
    c&.close
  end

  def test_only_the_next_slot_is_saved_ahead_once_all_are_taken
    c = SlotCache.new(2, storage: :ram)
    ask(c, a = [1]*600)
    slots = c.slots
    def slots.begin_snapshot(slot:) = snapshot(slot: slot).then { |saved| -> { saved } }
    respond(c)
    assert_equal 0, slots.moved
    ask(c, [2]*600)
    respond(c)
    assert_equal [slots.all[0].position, nil], slots.all.map(&:moved)
    assert_equal 1, c.instance_variable_get(:@slot)
    # It is saved once.
    moved = slots.moved
    respond(c)
    assert_equal moved, slots.moved
    ask(c, [3]*600)
    assert_equal moved, slots.moved
    verify(c)
    ask(c, a + [5])
    assert_operator c.cached_tokens, :>=, 599
    verify(c)
  ensure
    c&.close
  end

  def test_random_conversations_with_copies_ahead
    random = Random.new(7)
    c = cache(target = DeferringTarget.new, storage: :ram)
    c.instance_variable_set(:@budget, 2_000_000)
    chats = 5.times.map { |i| [i]*random.rand(1..20_000) }
    200.times do
      ids = chats[random.rand(5)]
      ids.concat([random.rand(5)]*random.rand(1..2_000)) if ids.size < 40_000
      warm(c, ids)
      target.prefill([7]*random.rand(1..50)) {}
      respond(c) if random.rand < 0.8
      verify(c)
    end
    assert_operator target.copies, :>, 100
  ensure
    c&.close
  end

  def test_known_tokens
    each_storage do |storage|
      c = cache(storage: storage)
      assert_equal [[], 0], c.known_tokens('anything')
      system = 'be brief ' * 500 # 2,000 tokens
      first = system + 'what is this ' * 10 + '1234567 plus 2'
      assert_equal 0, ask_text(c, first, system_end: 2000)
      # The same prompt, one that goes on, another question, and another system message.
      n = words(first).size
      assert_equal n-1-16, ask_text(c, first, system_end: 2000)
      assert_equal n-1-16, ask_text(c, first + '34 is it right', system_end: 2000)
      assert_equal 2000-16, ask_text(c, system + 'who are you and what is 12', system_end: 2000)
      assert_equal 0, ask_text(c, 'be ' + first)
      # In the middle of a long text, from its checkpoints.
      long = system + 'a b ' * 12_000
      ask_text(c, long.byteslice(0, system.bytesize + 39_002), system_end: 2000)
      ask_text(c, long, system_end: 2000)
      assert_equal 2000+39_002-1-16, ask_text(c, long.byteslice(0, system.bytesize + 40_000) + 'something else', system_end: 2000)
      c
    end
  end

  def test_known_tokens_where_the_text_cannot_be_cut
    text = 'a b ' * 300
    # Not at some, not after some, and nowhere.
    [[->(n) { n % 10 == 4 }, 1174], [->(n) { n <= 1180 }, 1180], [->(n) { n <= 1000 }, 0], [->(_) {}, 0]].each do |cut, expected|
      c = cache
      ask_text(c, text, cut: cut)
      assert_equal expected, c.known_tokens(text).first.size
    ensure
      c&.close
    end
  end

  def test_known_tokens_go_with_their_checkpoints
    c = cache(storage: :ram)
    text = 'a b ' * 300
    ask_text(c, text)
    assert_equal 1183, c.known_tokens(text).first.size
    c.send(:evict_for, c.instance_variable_get(:@budget), own: true)
    assert_equal [[], 0], c.known_tokens(text)
  ensure
    c&.close
  end

  # While other threads generate.
  def test_known_tokens_from_any_thread
    c = TurnCache.new(Target.new, storage: :ram)
    c.instance_variable_set(:@budget, 60_000)
    slice(c, 0)
    8.times.map do |i|
      Thread.new do
        12.times do |j|
          text = 'be brief ' * 200 + "#{i%3} " + 'x y ' * (100*j+i)
          known, size = c.known_tokens(text)
          ids = known + words(text.byteslice(size..)).map { |w| token(w) }
          assert_equal words(text).map { |w| token(w) }, ids
          sizes = words(text).map(&:bytesize)
          c.generate(ids, 3, sampling: nil, seed: 1, reuse: true, system_end: 800, text: text, offset: ->(n) { sizes.first(n).sum }) {}
        end
      end
    end.each(&:join)
    verify(c)
  ensure
    c&.close
  end

  def test_when_there_is_no_checkpoint_of_the_system_message
    [[nil, {}], [0, {}], [899, {}], [900, {}], [5000, {}], [300, {reuse: false}], [300, {ram_mib: 0}]].each do |system_end, options|
      c = cache(ram_mib: options.fetch(:ram_mib, 1))
      stops = []
      c.define_singleton_method(:prefill_segment) { |ids, pos, stop, timings| stops << stop; super(ids, pos, stop, timings) }
      c.generate([1]*900, 0, sampling: nil, seed: 1, reuse: options.fetch(:reuse, true), system_end: system_end)
      assert_equal [899], stops
    ensure
      c&.close
    end
  end

  def test_the_question_edge_after_a_long_system_message
    c = cache
    ask = ->(ids) { c.generate(ids, 0, sampling: nil, seed: 1, reuse: true, system_end: 17_001); verify(c); c.cached_tokens }
    prompt = [1]*17_001 + [2]*6000
    assert_equal 0, ask.(prompt + [3]*50)
    edge = 17_001 + 11*512
    assert_equal edge, ask.(prompt + [4]*50)
    assert_equal edge, ask.(prompt + [5]*50)
  ensure
    c&.close
  end

  class SessionCache < Cache
    attr_accessor :fingerprint
  end

  def test_a_saved_session_restores_in_another_cache
    Dir.mktmpdir do |dir|
      each_storage do |storage|
        ids = (1..20_000).to_a
        a = SessionCache.new(Target.new, storage: storage)
        a.fingerprint = 'model 1'
        warm(a, ids.first(8193))
        warm(a, ids)
        path = File.join(dir, "chat-#{storage}")
        tokens, bytes = a.save_session(path)
        assert_equal ids.size - 1, tokens
        assert_equal bytes, File.size(path)
        a.close
        b = SessionCache.new(Target.new, storage: storage)
        b.fingerprint = 'model 1'
        warm(b, [7, 8, 9])
        assert_equal [ids.size - 1, bytes], b.restore_session(path)
        # The live session continues where it was saved, and its checkpoints
        # still serve a rewind; the replaced session was parked.
        assert_equal ids.size - 1, warm(b, ids + [5])
        assert_equal 8192, warm(b, ids.first(9000) + [1, 2, 3])
        assert_equal 2, warm(b, [7, 8, 9])
        b
      end
    end
  end

  def test_restoring_a_session_checks_the_engine
    Dir.mktmpdir do |dir|
      a = SessionCache.new(Target.new, storage: :ram)
      a.fingerprint = 'model 1'
      warm(a, [1, 2, 3])
      path = File.join(dir, 's')
      a.save_session(path)
      b = SessionCache.new(Target.new, storage: :ram)
      b.fingerprint = 'model 2'
      warm(b, [4, 5])
      assert_raises(ArgumentError) { b.restore_session(path) }
      assert_equal [4, 5].first(1), b.instance_variable_get(:@target).tokens
      File.write(path, 'not a session')
      b.fingerprint = 'model 1'
      assert_raises(ArgumentError) { b.restore_session(path) }
      plain = cache(Target.new, storage: :ram)
      warm(plain, [1, 2])
      assert_raises(ArgumentError) { plain.save_session(path) }
    end
  end

  def test_session_metadata_round_trips_as_tagged_json
    value = [nil, :reset, [1, 2.5, 'bytes'.b], {'k' => [true, false]}, -3]
    assert_equal value, Citri::SessionFile.decode(JSON.parse(JSON.generate(Citri::SessionFile.encode(value))))
    assert_raises(ArgumentError) { Citri::SessionFile.encode(Object.new) }
  end
end
