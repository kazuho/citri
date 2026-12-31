require 'digest'
require 'tmpdir'
require_relative 'cancelled'
require_relative 'session_file'
require_relative 'gpu_lock'

module Citri
  # File-backed checkpoints spill to a file in TMPDIR that is unlinked as soon as
  # it is opened: they cost disk space instead of memory, and the space is
  # freed whenever the process exits. The page cache keeps recent ones warm.
  class SpillFile
    def self.open
      path = File.join(Dir.tmpdir,"citri-#{Process.pid}-#{Random.rand(1<<32).to_s(16)}")
      io = File.open(path,File::RDWR|File::CREAT|File::EXCL,0600)
      File.unlink(path)
      io
    rescue SystemCallError
      io&.close
      raise
    end

    def initialize
      @io = self.class.open
      @end, @free = 0, [] # the free extents [position, bytes], in order
    end

    # Writes the strings one after another, without joining them in RAM, where
    # they fit first. Returns the position.
    def store(parts)
      bytes = parts.sum(&:bytesize)
      index = @free.index { |_, free| free >= bytes }
      at = pos = index ? @free[index].first : @end
      parts.each do |data|
        raise IOError, 'short checkpoint write' unless @io.pwrite(data,pos) == data.bytesize
        pos += data.bytesize
      end
      if !index then @end = pos
      elsif @free[index].last == bytes then @free.delete_at(index)
      else @free[index] = [pos, @free[index].last-bytes]
      end
      at
    end

    def load(at,sizes)
      sizes.map do |bytes|
        data = @io.pread(bytes,at)
        raise IOError, 'short checkpoint read' unless data.bytesize == bytes
        at += bytes
        data
      end
    end

    def release(at,bytes)
      return if bytes.zero?
      index = @free.index { |pos,_| pos > at } || @free.size
      @free.insert(index,[at,bytes])
      [index,index-1].each do |i|
        next if i.negative? || !(following = @free[i+1]) || @free[i].sum != following.first
        @free[i] = [@free[i].first, @free[i].last+following.last]
        @free.delete_at(i+1)
      end
      @end = @free.pop.first if @free.last.sum == @end
    end
    def close = @io.close
  end

  # What the cached sessions are made of: snapshots ([[parts, meta], ...]) in
  # RAM or in a spill file. Sessions share them, and one is freed when the last
  # reference to it is released. bytes counts each once.
  class Blocks
    # system: whether it is a checkpoint at the end of a system message.
    Block = Struct.new(:bytes, :refs, :snapshots, :at, :system) do
      # A block equals only itself, whatever it holds.
      def ==(other) = equal?(other)
      def eql?(other) = equal?(other)
      def hash = object_id.hash
    end
    attr_reader :bytes

    def initialize(file_backed)
      @file_backed, @bytes = file_backed, 0
      @texts, @lock = {}, Mutex.new
    end

    # The beginning of a prompt that a checkpoint is from: its size in bytes
    # and digest, and its tokens.
    Text = Struct.new(:size, :digest, :tokens)

    # Has texts give the text as long as the block is there.
    def describe(block, text) = @lock.synchronize { @texts[block] = text }

    # The texts, the shortest first. For any thread.
    def texts = @lock.synchronize { @texts.values }.sort_by(&:size)

    # A block with one reference, the caller's. bytes: the size of the parts;
    # snapshots may respond to value instead, which returns them (in RAM).
    def add(bytes, snapshots)
      at = nil
      if @file_backed
        parts = snapshots.flat_map(&:first)
        at = (@spill ||= SpillFile.new).store(parts)
        snapshots = snapshots.map { |list, meta| [list.map(&:bytesize), meta] }
        bytes = parts.sum(&:bytesize)
      end
      @bytes += bytes
      Block.new(bytes, 1, snapshots, at)
    end

    def read(block)
      return block.snapshots.respond_to?(:value) ? block.snapshots.value : block.snapshots unless block.at
      at = block.at
      block.snapshots.map do |sizes, meta|
        parts = @spill.load(at, sizes)
        at += sizes.sum
        [parts, meta]
      end
    end

    def retain(block) = block.tap { block.refs += 1 }

    def release(block)
      block.refs -= 1
      return unless block.refs.zero?
      @lock.synchronize { @texts.delete(block) }
      @bytes -= block.bytes
      @spill.release(block.at, block.bytes) if block.at
      block.snapshots = nil
    end

    def close = @spill&.close
  end

  # The conversations on the device, and the sessions that were there before
  # them in host memory or a spill file. The device has a slot for each of
  # resident_sessions conversations; the one in use is called the live one
  # here. A conversation leaves its slot when another one needs it, from the
  # slot used least recently. A session is a list of references: to its
  # checkpoints (the state at a position) and to the pieces of its K/V, which
  # is indexed by position, cut at its checkpoints at least. Conversations with the same
  # beginning share both, whoever sent them.
  #
  # When the budget is used up, checkpoints go by a virtual clock, which ticks
  # when another conversation than the last one is used. A conversation's end is
  # worth the time it was last used, the end of its system message one less, its
  # next most important checkpoint two less, and so on; a shared checkpoint is worth the most that any
  # conversation gives it. The one worth the least goes first, so that a
  # conversation thins out as others are used, and goes with its end.
  #
  # The device's token history describes the K/V actually written there,
  # including any accepted draft tokens.
  #
  # generate may be called on several threads. One runs at a time, and the
  # others wait, unless the engine calls yield_generation, as often as it
  # likes, where another one may go on.
  #
  # An engine subclasses it. bind(sampling, prompt_tokens) builds the graphs
  # for a request and sets @target, and @drafter if there is one; it can
  # call park and release_graph first. It is called again when the request goes
  # on after another one, and keeps @target then. With several slots, it is called
  # to build the graphs, and once the request has its slot. prefill_segment(ids, pos, stop,
  # timings) prefills ids[pos...stop]; the prompt's last segment
  # ends at ids.size-1, and an engine may leave a drafter's features out of
  # the others, since only that segment's drafter state has to be current
  # (a restored intermediate checkpoint then proposes less until the
  # drafter's window refills, but the target still verifies every token).
  # It had better be current at @system_end too, where a segment ends if the
  # request gets a checkpoint there, as new conversations go on from it.
  # decode(ids, boundary, limit, sampling, seed, timings) steps the last
  # prompt token and yields each output token. release_device frees what
  # bind made, prepare_sampling adapts a request's sampling to its prompt,
  # and begin_prompt runs before the first prefill. Work that is neither
  # prefill nor decode (moving weights in or out of GPU memory) runs in
  # timings.excluded { ... } when timings is given.
  #
  # resident_sessions is the number of slots, 1 by default. With more, bind,
  # prefill_segment, decode and, of the target and the drafter, position, tokens,
  # transfer_kv, snapshot, begin_snapshot and rewind also get slot:, the slot
  # they are about, from 0. Slots start empty. A request may go on in another
  # slot than before: yield_generation returns it.
  #
  # The target provides position, tokens, kv_bytes(n), transfer_kv(n, kv,
  # stored_tokens = nil, from: 0), state_bytes, snapshot and rewind(position,
  # state). transfer_kv appends the K/V of positions from...n to the array kv
  # as strings, or with stored_tokens (n) writes such an array back; kv may
  # also be a file, with from 0 (for a saved session). Targets of engines for
  # citri 0.1 have no from: (deprecated), which costs more copying.
  # A drafter provides state_bytes, snapshot and rewind(state). A snapshot
  # is [parts, meta]: byte strings the cache may store in a file, and
  # whatever the engine needs to restore them. A nil state resets.
  #
  # Optionally, both provide begin_snapshot, which copies the state to host
  # staging and returns a callable that builds the same [parts, meta] from
  # it. When both have it and storage is in RAM, the checkpoints taken while
  # prefilling use it: the cache runs the callable on a thread while the
  # engine prefills the next segment or decodes, so neither may write that
  # staging, and joins the thread before the next snapshot, restore, park,
  # resume or release. Otherwise, and for parking, the cache calls snapshot.
  # write_back needs it too, and may kill the thread, for which it is best that
  # the callable copies in pieces, without holding Ruby's lock.
  class PromptCache
    Cancelled = Citri::Cancelled
    SPACING = 8192
    # checkpoints: blocks by position, the last one at the end of tokens.
    # pieces: [from, to, block], from 0 to the end of tokens.
    # used: when the virtual clock says it was used. paused: whether a request
    # that waits for the GPU goes on from its end.
    Session = Struct.new(:tokens, :checkpoints, :pieces, :used, :paused)
    # A conversation in a slot that is not in use. saved: whether it is a
    # session as it is. turn: that of the request that it belongs to.
    Resident = Struct.new(:checkpoints, :pieces, :used, :saved, :prompt_end, :turn)
    # A request, which waits for the GPU between its turns, its conversation in
    # a slot or a session. ids, text and offset: as generate gets them.
    Turn = Struct.new(:waiting, :slot, :session, :ids, :text, :offset)
    attr_reader :cached_tokens

    # sessions: has no effect (deprecated, as is @session_limit, which engines
    # for citri 0.1 pass to park). spacing: the least distance between
    # checkpoints, a multiple of the 512 tokens of a prefill batch.
    def initialize(capacity, sessions: nil, ram_mib: 1024, storage: :ram, spacing: SPACING)
      raise ArgumentError, 'cache-storage must be file or ram' unless [:file,:ram].include?(storage)
      raise ArgumentError, 'cache-spacing must be a positive multiple of 512' unless spacing.positive? && (spacing % 512).zero?
      @spacing = spacing
      @file_backed = storage == :file
      @budget = ram_mib*1024**2
      @blocks = Blocks.new(@file_backed)
      @session_limit = 0
      @gpu = GPULock.new
      @sessions = []
      @clock = @used = 0 # now, and when the live conversation came
      @writer = @written = nil # write_back's thread, and the block whose snapshot it left pending
      @checkpoints, @pieces = {}, []
      @prompt_end = 0
      @slot, @residents = 0, {} # the live conversation's, and the others by slot
      @capacity = capacity
    end

    # The conversations that the device holds at a time.
    def resident_sessions = 1

    # Writes the live session (its K/V, state and checkpoints) to path, for
    # restore_session, possibly in another process. Needs a fingerprint
    # from the engine: what the saved state depends on, such as the model
    # files and the options that change its layout. Returns the tokens and
    # bytes written.
    def save_session(path) = @gpu.synchronize { write_session(path) }

    # Makes the session saved at path the live one, parking the live
    # session first as a switch between conversations does. Returns the
    # tokens and bytes read.
    def restore_session(path) = @gpu.synchronize { read_session(path) }

    # Saves the conversation that would leave its slot next, so that the request
    # that needs the slot does not wait for that. For after a response: it runs
    # on a thread, only while no request uses the GPU, only if all slots are
    # taken, and only where the budget has room without giving up anything. A
    # request that comes waits for the piece being saved at most, and one that
    # goes on with this conversation has the rest abandoned.
    def write_back
      return if @writer&.alive?
      @writer = Thread.new do
        @gpu.if_idle { save_next_to_leave }
      rescue StandardError => e
        warn "citri: saving an idle conversation failed: #{e.full_message}"
      end
    end

    def close
      @writer&.join
      release_graph
      discard(@sessions.last) until @sessions.empty?
      @blocks.close
    end

    # The tokens that text, a prompt, is known to begin with, from the
    # checkpoints of earlier ones, and the bytes of it that they are. The rest
    # can be tokenized on its own. For any thread, before generate.
    def known_tokens(text)
      digest, position, known = Digest::SHA256.new, 0, nil
      @blocks.texts.each do |candidate|
        break if candidate.size > text.bytesize
        digest << text.byteslice(position, candidate.size-position)
        position = candidate.size
        known = candidate if digest.digest == candidate.digest
      end
      known ? [known.tokens, known.size] : [[], 0]
    end

    # text: the prompt that ids are the tokens of, for known_tokens. offset:
    # gives the byte of it where the n-th token starts, the first being the
    # 0th, or nil where the text cannot be cut.
    # system_end: the tokens up to the end of the system message, if there is
    # one, for a checkpoint that other conversations with it can go on from.
    # key: has no effect (deprecated): the cache goes by the prompt alone.
    def generate(ids, limit, sampling:, seed:, reuse:, system_end: nil, text: nil, offset: nil, key: nil, timings: nil, &emit)
      turn = Turn.new(false, nil, nil, ids, text, offset)
      @gpu.synchronize(turn) { generate_session(ids, limit, sampling, seed, reuse, system_end, timings, turn, &emit) }
    end

    # The device state went while the request waited for the GPU.
    class Lost < StandardError; end

    private

    def write_session(path)
      raise ArgumentError, 'this engine cannot save sessions' unless respond_to?(:fingerprint)
      join_pending_snapshot
      tokens = live_tokens if @target
      raise ArgumentError, 'there is no session to save' if tokens.nil? || tokens.empty?
      live = states.map { |state| state.snapshot(**on) }
      points = @checkpoints.sort.map { |position, block| [position, @blocks.read(block)] }
      bytes = SessionFile.write(path, fingerprint: fingerprint, tokens: tokens, live: live, checkpoints: points,
                                kv: ->(io) { @target.transfer_kv(tokens.size, io, **on) })
      [tokens.size, bytes]
    end

    def read_session(path)
      raise ArgumentError, 'this engine cannot save sessions' unless respond_to?(:fingerprint)
      join_pending_snapshot
      raise ArgumentError, 'the engine has no device state yet' unless @target
      File.open(path, 'rb') do |io|
        saved = SessionFile.read(io)
        raise ArgumentError, 'the session was saved for another model or setup' unless saved['fingerprint'] == fingerprint
        tokens = saved.fetch('tokens')
        raise ArgumentError, "the session's #{tokens.size} tokens exceed the context" if tokens.size > @capacity
        raise ArgumentError, 'the session K/V does not match this model' unless saved['kv_bytes'] == @target.kv_bytes(tokens.size)
        use(spare_slot)
        park
        self.checkpoints = {}
        trim_pieces(0)
        @used = @clock += 1
        @target.transfer_kv(tokens.size, io, tokens.size, **on)
        live_tokens.replace(tokens)
        rewind(tokens.size, saved['live'])
        # The table as it was saved, which thinning already shaped; the oldest
        # go first if this cache's budget is smaller.
        points = saved['checkpoints']
        points.shift until points.empty? || points.size*state_bytes <= @budget
        evict_for(points.size*state_bytes)
        @checkpoints = points.to_h { |position, snapshots| [position, @blocks.add(state_bytes, snapshots)] }
        @prompt_end = @checkpoints.keys.max || tokens.size
        @saved = false
        [tokens.size, io.size]
      end
    end

    def generate_session(ids, limit, sampling, seed, reuse, system_end, timings, turn, &emit)
      sampling = prepare_sampling(sampling, ids)
      boundary = ids.size - 1
      @bound, @timings, @request = [sampling, boundary], timings, turn
      bind(*@bound, **on) if on.empty? || !@target
      position = select_session(ids,boundary,reuse)
      abandon_write_back
      unless position == live_position
        restore(position)
        self.checkpoints = @checkpoints.reject { |n,_| n > position }
      end
      trim_pieces(position)
      bind(*@bound, **on) unless on.empty?
      @turn = nil
      @saved = false
      @prompt_end = boundary
      @cached_tokens = live_position
      observe(:resume, @cached_tokens, system_end) if @cached_tokens.positive?
      fresh = ids.size - @cached_tokens - (limit.zero? ? 1 : 0)
      timings&.start_prompt(fresh, @cached_tokens)
      begin_prompt
      # Plan which checkpoint positions survive thinning at the boundary, so
      # snapshot() (a ~140 MiB state copy) only runs for those. The final
      # checkpoint table is exactly the one thinning would have left; only a
      # request cancelled mid-prefill sees a sparser table than before.
      @checkpoint_boundary = boundary
      @checkpoint_start = live_position
      @system_end = (system_end if reuse && system_end&.between?(1, boundary-1) && state_bytes <= @budget)
      # It may be there already, from a saved session or a request without one.
      @checkpoints[@system_end]&.system = true
      # A changed final question can otherwise miss up to @spacing tokens.
      # Split only at an existing 512-token batch boundary, or
      # reuse a matching checkpoint left by an earlier suffix edit.
      @question_edge = nil
      if reuse && boundary >= 16_384
        # Batches start anew at the last stop before it.
        last = [((boundary - 1) / @spacing) * @spacing, @system_end || 0].max
        edge = last + ((boundary - 128 - last) / 512) * 512
        previous = [@checkpoint_start, last].max
        @question_edge = edge if edge >= previous && (edge - previous) % 512 == 0
      end
      @checkpoint_plan = nil
      while live_position < boundary
        pos = live_position
        stop = next_stop(pos)
        prefill_segment(ids, pos, stop, timings, **on)
        checkpoint(stop)
      end
      if limit.zero?
        timings&.finish_prompt
      else
        decode(ids, boundary, limit, sampling, seed, timings, **on, &emit)
      end
      observe_end
    rescue Lost
      raise
    rescue Cancelled
      observe_end
      raise
    rescue StandardError
      # A failed dispatch may already have changed part of the device state.
      release_graph
      raise
    end

    # Tells observers of a state that requests can go on from. Its name is the
    # digest of the tokens up to it, so that the same beginning has the same one.
    def observe(event, position, system_end = @system_end)
      return unless @timings&.on_cache
      digest = Digest::SHA256.hexdigest(live_tokens.first(position).pack('l<*'))
      @timings.on_cache.call(event, checkpoint: digest, tokens: position, system: position == system_end)
    end

    # The conversation can go on from its end too, with or without a checkpoint.
    def observe_end
      observe(:checkpoint, live_position) if @target && live_position.positive? && !@checkpoints.key?(live_position)
    end

    # What belongs to the request beside its conversation.
    REQUEST_STATE = %i[@request @bound @timings @prompt_end @used @cached_tokens
                       @checkpoint_boundary @checkpoint_start @checkpoint_plan @question_edge @system_end].freeze

    # For engines to call between prefill batches or decoding rounds, where the
    # target's tokens and the states are all that the conversation has on the
    # device: lets another request use the GPU if one waits and this one has had
    # it for a slice. Returns when this one can go on, the slot to go on in.
    # Meanwhile the conversation keeps its slot, or is a session if the next
    # request needs it. Without room for that in the budget, this one just goes on.
    def yield_generation
      if @gpu.due?
        @timings ? @timings.excluded { switch_generation } : switch_generation
      end
      @slot
    end

    def switch_generation
      join_pending_snapshot
      turn, size = @request, live_tokens.size
      state, target = REQUEST_STATE.map { |name| instance_variable_get(name) }, @target
      extra = !@checkpoints.key?(size)
      @turn, turn.slot, turn.waiting = turn, @slot, true
      begin
        return unless @gpu.following&.slot || !spare_slots.empty? || leave_slot(turn)
        @gpu.hand_over
        raise Lost, 'the device state was lost' unless @target.equal?(target)
        session = turn.session
        if session
          use(spare_slot)
          park(moving(session), [session.checkpoints[size]])
          resume(session,size)
        else
          use(turn.slot)
        end
      ensure
        turn.waiting = false
        turn.session&.paused = false
        turn.slot = turn.session = nil
      end
      if session
        discard(session)
        # Only the session needed the checkpoint here.
        @blocks.release(@checkpoints.delete(size)) if extra
      end
      @saved, @turn = false, nil
      REQUEST_STATE.zip(state) { |name, value| instance_variable_set(name, value) }
      bind(*@bound, **on)
      evict_for(0)
    end

    # Makes the live conversation, whose request waits, a session, so that
    # another one can have its slot. Returns whether the budget allows it.
    def leave_slot(turn)
      size = live_tokens.size
      extra = !@checkpoints.key?(size)
      session = park or return false
      session.paused = true
      @blocks.release(@checkpoints.delete(size)) if extra
      @saved, @turn = true, nil
      turn.slot, turn.session = nil, session
      true
    end

    # What calls about the live conversation's slot get, for engines with several.
    def on = slot_option(@slot)
    def slot_option(slot) = resident_sessions > 1 ? {slot: slot} : {}
    def tokens_in(slot) = @target.tokens(**slot_option(slot))
    def live_tokens = tokens_in(@slot)
    def live_position = @target.position(**on)

    # Makes the conversation in a slot the live one.
    def use(slot)
      return if slot == @slot
      @residents[@slot] = Resident.new(@checkpoints, @pieces, @used, @saved, @prompt_end, @turn)
      @slot = slot
      @checkpoints, @pieces, @used, @saved, @prompt_end, @turn = *(@residents.delete(slot) || Resident.new({}, [], 0, false, 0, nil))
    end

    # The slots without a request that waits, the live one first.
    def spare_slots
      [@slot, *(0...resident_sessions).reject { |slot| slot == @slot }].reject do |slot|
        (slot == @slot ? @turn : @residents[slot]&.turn)&.waiting
      end
    end

    # The slot for another conversation: an empty one, or the one used least
    # recently. A waiting request leaves its slot only if none is left, which
    # the one that handed the GPU over prevented unless the next one gave up.
    def spare_slot
      slot = spare_slots.min_by do |i|
        [tokens_in(i).empty? ? 0 : 1, i == @slot ? @used : @residents[i]&.used || 0, i]
      end
      return slot if slot
      raise Lost, 'no room to save a waiting session' unless leave_slot(@turn)
      @slot
    end

    def prepare_sampling(sampling, _ids) = sampling
    def begin_prompt; end
    def release_device; end

    def release_graph
      join_pending_snapshot
      # The slots go with the graphs.
      @residents.each_value do |resident|
        (resident.checkpoints.values + resident.pieces.map(&:last)).each { |block| @blocks.release(block) }
      end
      @residents.clear
      @slot, @turn = 0, nil
      release_device
      @configuration = @target = @drafter = nil
      @saved = false # whether the live conversation is a session as it is
      self.checkpoints = {}
      trim_pieces(0)
    end

    # A checkpoint snapshot whose host copy is still running on a thread.
    class DeferredSnapshot
      def initialize(thread) = @thread = thread
      def value = @value ||= @thread.value
    end

    def join_pending_snapshot
      @pending_snapshot&.join
      @pending_snapshot = @written = nil
    end

    # Replacing the table releases the checkpoints that leave it.
    def checkpoints=(table)
      @checkpoints.each { |position,block| @blocks.release(block) unless table[position].equal?(block) }
      @checkpoints = table
    end

    # The live conversation's saved K/V holds only up to position.
    def trim_pieces(position)
      @blocks.release(@pieces.pop.last) while !@pieces.empty? && @pieces.last[1] > position
    end

    # The position up to which the live conversation's K/V is saved.
    def saved_kv = @pieces.empty? ? 0 : @pieces.last[1]

    def states = [@target, @drafter].compact

    # A block of the target's and the drafter's snapshots. With defer:, RAM
    # storage and begin_snapshot on both, the copies to staging run now and a
    # thread builds the snapshots while the GPU continues (see the class
    # comment for when it is joined); reading the block waits for it.
    def snapshot(defer: false)
      join_pending_snapshot
      if defer && defers?
        finishers = states.map { |state| state.begin_snapshot(**on) }
        thread = Thread.new { finishers.map(&:call) }
        thread.report_on_exception = false
        @pending_snapshot = thread
        return @blocks.add(state_bytes, DeferredSnapshot.new(thread))
      end
      @blocks.add(state_bytes, states.map { |state| state.snapshot(**on) })
    end

    def defers? = !@file_backed && states.all? { |s| s.respond_to?(:begin_snapshot) }

    # Position 0 has no checkpoint: nil states reset the target and drafter.
    # This writes the staging that a deferred snapshot may be reading.
    def restore(position)
      join_pending_snapshot
      block = @checkpoints[position]
      rewind(position, block ? @blocks.read(block) : [])
    end

    def rewind(position, snapshots)
      target, draft = snapshots
      @target.rewind(position,target,**on)
      @drafter&.rewind(draft,**on)
    end

    # The tokens at the beginning of both, up to boundary.
    def common(tokens, ids, boundary)
      n = 0
      max = [tokens.size,boundary].min
      n += 1 while n < max && ids[n] == tokens[n]
      n
    end

    def reusable(tokens, checkpoints, ids, boundary)
      n = common(tokens, ids, boundary)
      return n if n == tokens.size
      checkpoints.keys.select { |pos| pos <= n }.max || 0
    end

    # Puts the conversation that shares the most with ids on the device, as the
    # live one, and returns the position to continue from. copy: whether the
    # beginning of a conversation in a slot may be copied to another one.
    def select_session(ids, boundary, reuse, copy: true)
      last = @slot
      best = nil # a slot or a session
      position = 0
      spare = spare_slots
      if reuse
        spare.each do |slot|
          n = reusable(tokens_in(slot), checkpoints_in(slot), ids, boundary)
          best, position = slot, n if n > position
        end
        # From one whose request waits, only a copy will do, from a checkpoint.
        ((0...resident_sessions).to_a-spare).each do |slot|
          break unless copy
          n = common(tokens_in(slot), ids, boundary)
          n = checkpoints_in(slot).keys.select { |pos| pos <= n }.max || 0
          best, position = slot, n if n > position
        end
        @sessions.each do |session|
          n = reusable(session.tokens,session.checkpoints,ids,boundary)
          best, position = session, n if n > position
        end
      end
      if best.is_a?(Integer)
        use(best)
        # From the last prompt's end on, the same conversation goes on, with
        # another reply or without the reasoning of the last one. Otherwise its
        # continuation is still to be expected.
        if !@turn&.waiting && !@saved && (position == live_tokens.size || position >= @prompt_end)
          @used = @clock += 1 unless best == last
          return position
        end
        free = copy && !@saved && resident_sessions > 1 ? spare_slot : @slot
        best = nil
        unless free == @slot
          # It keeps its slot, and another one gets the beginning.
          best = beginning(position) or return select_session(ids, boundary, reuse, copy: false)
          use(free)
        end
      else
        use(spare_slot)
        if best.nil? && !@saved && (live_tokens.empty? || @prompt_end.zero?)
          @used = @clock += 1 unless @slot == last
          return position
        end
      end
      @clock += 1
      needed = [(best ? best.checkpoints : @checkpoints)[position]]
      whole = best && position == best.tokens.size && !best.paused
      needed << best.checkpoints[best.tokens.size] if best
      best.used = @clock if whole
      park(whole ? moving(best) : 0, needed)
      resume(best,position) if best
      @used = @clock
      evict_for(0, needed: [@checkpoints[position]])
      position
    end

    def checkpoints_in(slot) = slot == @slot ? @checkpoints : @residents[slot]&.checkpoints || {}

    # A session, for resume alone, with the live conversation up to a
    # checkpoint; nil if the budget does not allow saving its K/V.
    def beginning(position)
      join_pending_snapshot
      saved = saved_kv
      if saved < position
        bytes = @target.kv_bytes(position)-@target.kv_bytes(saved)
        return unless evict_for(bytes, head: live_tokens.size, own: false, needed: [@checkpoints[position]])
        save_pieces(saved, position)
      end
      session = Session.new(live_tokens.first(position), @checkpoints.select { |n,_| n <= position },
                            @pieces.select { |_,to,_| to <= position }, @used)
      (session.pieces.map(&:last)+session.checkpoints.values).each { |block| @blocks.retain(block) }
      session
    end

    # Saves the live conversation's K/V between the positions. Also cuts it at
    # multiples of SPACING, so that a piece on its way to a file takes little
    # memory.
    def save_pieces(saved, position)
      cuts = @checkpoints.keys + (saved/SPACING+1..position/SPACING).map { |i| i*SPACING } + [position]
      save_kv(saved, cuts.select { |n| n > saved && n <= position }.uniq.sort) do |from,to,kv|
        @pieces << [from, to, @blocks.add(kv.sum(&:bytesize), [[kv, nil]])]
      end
    end

    # The bytes that are free once the session is on the device: its K/V in
    # host memory may go then.
    def moving(session) = session.pieces.map(&:last).select { |block| block.refs == 1 }.sum(&:bytes)

    def resume(session,position)
      pieces = session.pieces.select { |_,to,_| to <= position }
      raise 'the session K/V has no cut here' unless pieces.last[1] == position
      # What both conversations share is on the device already.
      same = pieces.zip(@pieces).take_while { |a,b| b && a.last.equal?(b.last) }.size
      live_tokens.replace(session.tokens.first(position))
      load_kv(pieces,same)
      checkpoints = session.checkpoints.select { |n,_| n <= position }
      (pieces.map(&:last)+checkpoints.values).each { |block| @blocks.retain(block) }
      self.checkpoints = {}
      trim_pieces(0)
      @checkpoints, @pieces = checkpoints, pieces
      restore(position)
    ensure
      # A session that ids leave before its end stays.
      discard(session) if position == session.tokens.size && !session.paused
    end

    # Whether the target moves the K/V from any position on.
    def ranges? = @target.method(:transfer_kv).parameters.include?([:key, :from])

    # Yields the K/V between the cuts, the first of them after from.
    def save_kv(from, cuts)
      if !ranges? && !cuts.empty?
        whole = []
        @target.transfer_kv(cuts.last, whole, **on)
        start = kv_sizes(from)
      end
      cuts.each do |to|
        if whole
          stop = to == cuts.last ? whole.map(&:bytesize) : kv_sizes(to)
          kv = whole.each_with_index.map { |data,i| data.byteslice(start[i], stop[i]-start[i]) }
          start = stop
        else
          @target.transfer_kv(to, kv = [], from: from, **on)
        end
        yield from, to, kv
        from = to
      end
    end

    # Loads the pieces after the first `same`, which the device has.
    def load_kv(pieces, same)
      read = ->(block) { @blocks.read(block).first.first }
      if ranges?
        pieces.drop(same).each { |from,to,block| @target.transfer_kv(to, read.(block), to, from: from, **on) }
      elsif same < pieces.size
        to = pieces.last[1]
        @target.transfer_kv(to, pieces.map { |_,_,block| read.(block) }.transpose.map(&:join), to, **on)
      end
    end

    # Without from:, the bytes of each string that transfer_kv(n) gives. Those
    # of 1024 positions repeat, unless kv_bytes disagrees.
    def kv_sizes(n)
      sizes = ->(count) { [].tap { |kv| @target.transfer_kv(count, kv, **on) }.map(&:bytesize) }
      unit = @kv_unit ||= sizes.(1024)
      return unit.map { 0 } if n.zero?
      rest = n % 1024
      guess = unit.map { |bytes| n/1024*bytes }
      guess = guess.zip(sizes.(rest)).map(&:sum) if rest.positive?
      guess.sum == @target.kv_bytes(n) ? guess : sizes.(n)
    end

    def state_bytes = states.sum(&:state_bytes)

    def discard(session)
      @sessions.delete_if { |other| other.equal?(session) }
      (session.pieces.map(&:last)+session.checkpoints.values).each { |block| @blocks.release(block) }
    end

    # Makes bytes more fit, if possible. The saved K/V of the conversations in
    # the slots goes first, since the device has it too (with own: false, not
    # the live one's), then the checkpoints worth the
    # least. head: the position of the live conversation's end, which may have
    # no checkpoint yet.
    def evict_for(bytes, head: @checkpoints.keys.max, own: true, needed: [])
      while @blocks.bytes+bytes > @budget
        if own && @pieces.last&.last&.refs == 1
          @blocks.release(@pieces.pop.last)
        elsif (other = @residents.each_value.select { |r| r.pieces.last&.last&.refs == 1 }.min_by(&:used))
          @blocks.release(other.pieces.pop.last)
        else
          block = least_worth(head,needed)
          return false unless block
          drop(block)
        end
      end
      true
    end

    # The checkpoint worth the least, except those needed.
    def least_worth(head, needed)
      worth = {}.compare_by_identity
      count = lambda do |checkpoints, tail, used|
        system = checkpoints.keys.select { |position| checkpoints[position].system } - [tail]
        last, *others = PromptCache.by_importance((checkpoints.keys | [tail]) - system)
        [last, *system, *others].each_with_index do |position,i|
          next unless (block = checkpoints[position])
          # Between equals, the one of the conversation used earlier goes.
          worth[block] = [worth[block], [used-i,used]].compact.max
        end
      end
      @sessions.each { |session| count.call(session.checkpoints, session.tokens.size, session.used) }
      @residents.each { |slot, resident| count.call(resident.checkpoints, tokens_in(slot).size, resident.used) }
      count.call(@checkpoints, head, @used) if head
      needed += @sessions.select(&:paused).map { |session| session.checkpoints[session.tokens.size] }
      worth.reject { |block,_| needed.include?(block) }.min_by(&:last)&.first
    end

    # Takes a checkpoint from every conversation. A session does not outlast its
    # end: what is left of it then is what others share.
    def drop(block)
      @sessions.dup.each do |session|
        position = session.checkpoints.key(block)
        if position == session.tokens.size then discard(session)
        elsif position then @blocks.release(session.checkpoints.delete(position))
        end
      end
      @residents.each_value do |resident|
        position = resident.checkpoints.key(block)
        @blocks.release(resident.checkpoints.delete(position)) if position
      end
      self.checkpoints = @checkpoints.reject { |_,other| other.equal?(block) }
    end

    # Has the last piece saved anew if it can be longer now, for few pieces.
    def drop_short_piece(size)
      while @pieces.last&.last&.refs == 1 && saved_kv < size && saved_kv % SPACING != 0 && !@checkpoints.key?(saved_kv)
        @blocks.release(@pieces.pop.last)
      end
    end

    # For write_back: what park would save of the conversation in the slot that
    # it would be called for.
    def save_next_to_leave
      return unless @target && defers?
      last, slot = @slot, spare_slot
      return if tokens_in(slot).empty?
      use(slot)
      save_ahead unless @saved
    rescue StandardError
      # As after a request that failed.
      release_graph
      raise
    ensure
      use(last) if last && @target
    end

    def save_ahead
      size = live_tokens.size
      trim_pieces(size)
      bytes = @target.kv_bytes(size)-@target.kv_bytes(saved_kv)
      bytes += state_bytes unless @checkpoints[size]
      return if @blocks.bytes+bytes > @budget
      drop_short_piece(size)
      until saved_kv == size
        return if @gpu.wanted?
        save_pieces(saved_kv, [(saved_kv/SPACING+1)*SPACING, size].min)
      end
      return if @gpu.wanted? || @checkpoints[size]
      @written = @checkpoints[size] = snapshot(defer: true)
    end

    # The live conversation goes on, so that it needs no checkpoint where it
    # was. One that is complete goes as any other does.
    def abandon_write_back
      position = @checkpoints.key(@written) if @written && @pending_snapshot.alive?
      return unless position
      @pending_snapshot.kill
      join_pending_snapshot
      @blocks.release(@checkpoints.delete(position))
    end

    # Keeps the conversation on the device as a session, if the budget allows.
    # It stays the live one, sharing the session's blocks, and returns the
    # session. moving: bytes in
    # use that are about to be freed. needed: checkpoints that must stay.
    def park(moving = 0, needed = [])
      return if @saved
      join_pending_snapshot
      tokens = live_tokens
      trim_pieces(tokens.size)
      return if tokens.empty?
      drop_short_piece(tokens.size)
      return if @target.kv_bytes(tokens.size)+state_bytes > @budget
      bytes = @target.kv_bytes(tokens.size)-@target.kv_bytes(saved_kv)-moving
      bytes += state_bytes unless @checkpoints[tokens.size]
      return unless evict_for(bytes, head: tokens.size, own: false, needed: needed)
      saved = saved_kv
      save_pieces(saved, tokens.size)
      @checkpoints[tokens.size] ||= snapshot
      # A session that this one continues has nothing more to offer.
      @sessions.select { |old| old.tokens.size <= tokens.size && old.tokens == tokens.first(old.tokens.size) }
               .each { |old| discard(old) unless old.paused || needed.any? { |block| old.checkpoints.value?(block) } }
      session = Session.new(tokens.dup, @checkpoints.dup, @pieces.dup, @used)
      (session.pieces.map(&:last)+session.checkpoints.values).each { |block| @blocks.retain(block) }
      @sessions << session
      session
    end

    # The gap between neighboring checkpoints may grow with their distance from
    # the tail: at most max(spacing, GROWTH*(tail-newer)), with position 0 as an
    # implicit checkpoint. Allowances only grow as the tail advances, so a
    # dropped position is never needed again, and rewinding d tokens re-prefills
    # at most max(spacing, GROWTH*d) tokens.
    GROWTH = 0.5
    def self.thin_checkpoints(positions, tail, spacing = SPACING)
      kept = [tail]
      older = positions.select { |n| n < tail }.sort.reverse
      older.each_with_index do |n,i|
        kept << n if kept.last - (older[i+1] || 0) > [spacing, GROWTH*(tail-kept.last)].max
      end
      kept.drop(1)
    end

    # The positions, the most important first: the end (the last), then in the
    # reverse of the order in which they would go if the allowance above
    # (GROWTH) shrank the table further.
    def self.by_importance(positions)
      left = positions.sort
      tail = left.last
      dropped = []
      while left.size > 1
        i = (0...left.size-1).min_by do |k|
          newer = left[k+1]
          newer == tail ? Float::INFINITY : (newer-(k.zero? ? 0 : left[k-1])).fdiv(tail-newer)
        end
        dropped << left.delete_at(i)
      end
      left + dropped.reverse
    end

    # Keep the planning pass and the actual prefill on the same schedule.
    def next_stop(pos)
      stop = [@checkpoint_boundary, (pos / @spacing + 1) * @spacing].min
      [@system_end, @question_edge].each { |n| stop = n if n && pos < n && n < stop }
      stop
    end

    # The checkpoints that stay once there is one at tail. That of the system
    # message always does, and is not counted among the others.
    def surviving(positions, tail)
      PromptCache.thin_checkpoints(positions - [@system_end], tail, @spacing) + (positions & [@system_end])
    end

    # Positions whose snapshot thinning at @checkpoint_boundary would keep,
    # simulating the same thinning over every remaining segment stop.
    def checkpoint_plan
      return @checkpoint_plan if @checkpoint_plan
      kept = @checkpoints.keys
      pos = @checkpoint_start
      while pos < @checkpoint_boundary
        stop = next_stop(pos)
        kept = surviving(kept, stop) + [stop]
        pos = stop
      end
      kept << @question_edge if @question_edge
      @checkpoint_plan = kept.to_h { |n| [n, true] }
    end

    def checkpoint(position)
      survivors = surviving(@checkpoints.keys, position)
      survivors << @question_edge if @question_edge && position == @checkpoint_boundary
      kept = @checkpoints.select { |n,_| survivors.include?(n) }
      if @checkpoint_boundary && !checkpoint_plan[position]
        self.checkpoints = kept
        return
      end
      bytes = state_bytes
      if bytes > @budget
        self.checkpoints = kept
        return
      end
      self.checkpoints = kept
      return unless evict_for(bytes, head: position)
      @checkpoints[position] = snapshot(defer: true)
      @checkpoints[position].system = true if position == @system_end
      describe(@checkpoints[position], position)
      observe(:checkpoint, position)
    end

    # The last tokens before a checkpoint can be others when the text goes on in
    # another way, those of its last word that is. So the text that it is known
    # by ends this many tokens before it, or up to twice as many where the text
    # cannot be cut there.
    BACK = 16

    def describe(block, position)
      return unless @request.text && position > BACK
      size = nil
      n = (position-BACK).downto([position-2*BACK, 1].max).find { |i| size = @request.offset.(i) } or return
      digest = Digest::SHA256.digest(@request.text.byteslice(0, size))
      @blocks.describe(block, Blocks::Text.new(size, digest, @request.ids.first(n).freeze))
    end
  end
end
