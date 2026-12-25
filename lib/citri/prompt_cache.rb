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
    Block = Struct.new(:bytes, :refs, :snapshots, :at) do
      # A block equals only itself, whatever it holds.
      def ==(other) = equal?(other)
      def eql?(other) = equal?(other)
      def hash = object_id.hash
    end
    attr_reader :bytes

    def initialize(file_backed)
      @file_backed, @bytes = file_backed, 0
    end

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
      @bytes -= block.bytes
      @spill.release(block.at, block.bytes) if block.at
      block.snapshots = nil
    end

    def close = @spill&.close
  end

  # One conversation on the device, and the sessions that were there before it
  # in host memory or a spill file. A session is a list of references: to its
  # checkpoints (the state at a position) and to the pieces of its K/V, which
  # is indexed by position, cut at its checkpoints at least. Conversations with the same
  # beginning share both, whoever sent them.
  #
  # When the budget is used up, checkpoints go by a virtual clock, which ticks
  # when another conversation than the last one is used. A conversation's end is
  # worth the time it was last used, its second most important checkpoint one
  # less, and so on; a shared checkpoint is worth the most that any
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
  # on after another one, and keeps @target then. prefill_segment(ids, pos, stop,
  # timings) prefills ids[pos...stop]; the prompt's last segment
  # ends at ids.size-1, and an engine may leave a drafter's features out of
  # the others, since only that segment's drafter state has to be current
  # (a restored intermediate checkpoint then proposes less until the
  # drafter's window refills, but the target still verifies every token).
  # decode(ids, boundary, limit, sampling, seed, timings) steps the last
  # prompt token and yields each output token. release_device frees what
  # bind made, prepare_sampling adapts a request's sampling to its prompt,
  # and begin_prompt runs before the first prefill. Work that is neither
  # prefill nor decode (moving weights in or out of GPU memory) runs in
  # timings.excluded { ... } when timings is given.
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
  class PromptCache
    Cancelled = Citri::Cancelled
    SPACING = 8192
    # checkpoints: blocks by position, the last one at the end of tokens.
    # pieces: [from, to, block], from 0 to the end of tokens.
    # used: when the virtual clock says it was used. paused: whether a request
    # that waits for the GPU goes on from its end.
    Session = Struct.new(:tokens, :checkpoints, :pieces, :used, :paused)
    attr_reader :cached_tokens

    # sessions: has no effect (deprecated, as is @session_limit, which engines
    # for citri 0.1 pass to park).
    def initialize(capacity, sessions: nil, ram_mib: 1024, storage: :ram)
      raise ArgumentError, 'cache-storage must be file or ram' unless [:file,:ram].include?(storage)
      @file_backed = storage == :file
      @budget = ram_mib*1024**2
      @blocks = Blocks.new(@file_backed)
      @session_limit = 0
      @gpu = GPULock.new
      @sessions = []
      @clock = @used = 0 # now, and when the live conversation came
      @checkpoints, @pieces = {}, []
      @prompt_end = 0
      @capacity = capacity
    end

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

    def close
      release_graph
      discard(@sessions.last) until @sessions.empty?
      @blocks.close
    end

    # key: has no effect (deprecated): the cache goes by the prompt alone.
    def generate(ids, limit, sampling:, seed:, reuse:, key: nil, timings: nil, &emit)
      @gpu.synchronize { generate_session(ids, limit, sampling, seed, reuse, timings, &emit) }
    end

    # The device state went while the request waited for the GPU.
    class Lost < StandardError; end

    private

    def write_session(path)
      raise ArgumentError, 'this engine cannot save sessions' unless respond_to?(:fingerprint)
      join_pending_snapshot
      tokens = @target&.tokens
      raise ArgumentError, 'there is no session to save' if tokens.nil? || tokens.empty?
      live = states.map(&:snapshot)
      points = @checkpoints.sort.map { |position, block| [position, @blocks.read(block)] }
      bytes = SessionFile.write(path, fingerprint: fingerprint, tokens: tokens, live: live, checkpoints: points,
                                kv: ->(io) { @target.transfer_kv(tokens.size, io) })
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
        park
        self.checkpoints = {}
        trim_pieces(0)
        @used = @clock += 1
        @target.transfer_kv(tokens.size, io, tokens.size)
        @target.tokens.replace(tokens)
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

    def generate_session(ids, limit, sampling, seed, reuse, timings, &emit)
      # Restoring, parking and resuming reuse the state staging that a
      # deferred snapshot may still be reading.
      join_pending_snapshot
      sampling = prepare_sampling(sampling, ids)
      boundary = ids.size - 1
      @bound, @timings = [sampling, boundary], timings
      bind(*@bound)
      position = select_session(ids,boundary,reuse)
      unless position == @target.position
        restore(position)
        self.checkpoints = @checkpoints.reject { |n,_| n > position }
      end
      trim_pieces(position)
      @saved = false
      @prompt_end = boundary
      @cached_tokens = @target.position
      fresh = ids.size - @cached_tokens - (limit.zero? ? 1 : 0)
      timings&.start_prompt(fresh, @cached_tokens)
      begin_prompt
      # Plan which checkpoint positions survive thinning at the boundary, so
      # snapshot() (a ~140 MiB state copy) only runs for those. The final
      # checkpoint table is exactly the one thinning would have left; only a
      # request cancelled mid-prefill sees a sparser table than before.
      @checkpoint_boundary = boundary
      @checkpoint_start = @target.position
      # A changed final question can otherwise miss up to SPACING tokens.
      # Split only at an existing 512-token batch boundary, or
      # reuse a matching checkpoint left by an earlier suffix edit.
      @question_edge = nil
      if reuse && boundary >= 16_384
        edge = ((boundary - 128) / 512) * 512
        previous = [@checkpoint_start, ((boundary - 1) / SPACING) * SPACING].max
        @question_edge = edge if edge >= previous && (edge - previous) % 512 == 0
      end
      @checkpoint_plan = nil
      while @target.position < boundary
        pos = @target.position
        stop = next_stop(pos)
        prefill_segment(ids, pos, stop, timings)
        checkpoint(stop)
      end
      if limit.zero?
        timings&.finish_prompt
        return
      end
      decode(ids, boundary, limit, sampling, seed, timings, &emit)
    rescue Cancelled, Lost
      raise
    rescue StandardError
      # A failed dispatch may already have changed part of the device state.
      release_graph
      raise
    end

    # What belongs to the request beside its conversation.
    REQUEST_STATE = %i[@bound @timings @prompt_end @used @cached_tokens
                       @checkpoint_boundary @checkpoint_start @checkpoint_plan @question_edge].freeze

    # For engines to call between prefill batches or decoding rounds, where the
    # target's tokens and the states are all that the conversation has on the
    # device: lets another request use the GPU if one waits and this one has had
    # it for a slice, and returns when this one can go on. Meanwhile the
    # conversation is a session, which stays. Without room for that in the
    # budget, this one just goes on.
    def yield_generation
      return unless @gpu.due?
      @timings ? @timings.excluded { switch_generation } : switch_generation
    end

    def switch_generation
      join_pending_snapshot
      size = @target.tokens.size
      extra = !@checkpoints.key?(size)
      session = park or return
      session.paused = true
      # Only the session needs the checkpoint here.
      @blocks.release(@checkpoints.delete(size)) if extra
      @saved = true
      state, target = REQUEST_STATE.map { |name| instance_variable_get(name) }, @target
      begin
        @gpu.hand_over
        raise Lost, 'the device state was lost' unless @target.equal?(target)
        bind(*state.first)
        park(moving(session), [session.checkpoints[size]])
        resume(session,size)
      ensure
        session.paused = false
      end
      discard(session)
      @blocks.release(@checkpoints.delete(size)) if extra
      @saved = false
      REQUEST_STATE.zip(state) { |name, value| instance_variable_set(name, value) }
      evict_for(0)
    end

    def prepare_sampling(sampling, _ids) = sampling
    def begin_prompt; end
    def release_device; end

    def release_graph
      join_pending_snapshot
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
      @pending_snapshot = nil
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
      if defer && !@file_backed &&
         states.all? { |s| s.respond_to?(:begin_snapshot) }
        finishers = states.map(&:begin_snapshot)
        thread = Thread.new { finishers.map(&:call) }
        thread.report_on_exception = false
        @pending_snapshot = thread
        return @blocks.add(state_bytes, DeferredSnapshot.new(thread))
      end
      @blocks.add(state_bytes, states.map(&:snapshot))
    end

    # Position 0 has no checkpoint: nil states reset the target and drafter.
    def restore(position)
      block = @checkpoints[position]
      rewind(position, block ? @blocks.read(block) : [])
    end

    def rewind(position, snapshots)
      target, draft = snapshots
      @target.rewind(position,target)
      @drafter&.rewind(draft)
    end

    def reusable(tokens, checkpoints, ids, boundary)
      n = 0
      max = [tokens.size,boundary].min
      n += 1 while n < max && ids[n] == tokens[n]
      return n if n == tokens.size
      checkpoints.keys.select { |pos| pos <= n }.max || 0
    end

    # Puts the conversation that shares the most with ids on the device, and
    # returns the position to continue from.
    def select_session(ids, boundary, reuse)
      live = @target.tokens
      best = nil
      position = reuse ? reusable(live,@checkpoints,ids,boundary) : 0
      if reuse
        @sessions.each do |session|
          n = reusable(session.tokens,session.checkpoints,ids,boundary)
          best, position = session, n if n > position
        end
      end
      # From the last prompt's end on, the same conversation goes on, with
      # another reply or without the reasoning of the last one. Otherwise its
      # continuation is still to be expected.
      return position unless best || @saved || (position < live.size && position < @prompt_end)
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

    # The bytes that are free once the session is on the device: its K/V in
    # host memory may go then.
    def moving(session) = session.pieces.map(&:last).select { |block| block.refs == 1 }.sum(&:bytes)

    def resume(session,position)
      pieces = session.pieces.select { |_,to,_| to <= position }
      raise 'the session K/V has no cut here' unless pieces.last[1] == position
      # What both conversations share is on the device already.
      same = pieces.zip(@pieces).take_while { |a,b| b && a.last.equal?(b.last) }.size
      @target.tokens.replace(session.tokens.first(position))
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
        @target.transfer_kv(cuts.last, whole)
        start = kv_sizes(from)
      end
      cuts.each do |to|
        if whole
          stop = to == cuts.last ? whole.map(&:bytesize) : kv_sizes(to)
          kv = whole.each_with_index.map { |data,i| data.byteslice(start[i], stop[i]-start[i]) }
          start = stop
        else
          @target.transfer_kv(to, kv = [], from: from)
        end
        yield from, to, kv
        from = to
      end
    end

    # Loads the pieces after the first `same`, which the device has.
    def load_kv(pieces, same)
      read = ->(block) { @blocks.read(block).first.first }
      if ranges?
        pieces.drop(same).each { |from,to,block| @target.transfer_kv(to, read.(block), to, from: from) }
      elsif same < pieces.size
        to = pieces.last[1]
        @target.transfer_kv(to, pieces.map { |_,_,block| read.(block) }.transpose.map(&:join), to)
      end
    end

    # Without from:, the bytes of each string that transfer_kv(n) gives. Those
    # of 1024 positions repeat, unless kv_bytes disagrees.
    def kv_sizes(n)
      sizes = ->(count) { [].tap { |kv| @target.transfer_kv(count, kv) }.map(&:bytesize) }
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

    # Makes bytes more fit, if possible. The live conversation's own saved K/V
    # goes first, since the device has it too, then the checkpoints worth the
    # least. head: the position of the live conversation's end, which may have
    # no checkpoint yet.
    def evict_for(bytes, head: @checkpoints.keys.max, own: true, needed: [])
      while @blocks.bytes+bytes > @budget
        if own && @pieces.last&.last&.refs == 1
          @blocks.release(@pieces.pop.last)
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
        PromptCache.by_importance(checkpoints.keys | [tail]).each_with_index do |position,i|
          next unless (block = checkpoints[position])
          # Between equals, the one of the conversation used earlier goes.
          worth[block] = [worth[block], [used-i,used]].compact.max
        end
      end
      @sessions.each { |session| count.call(session.checkpoints, session.tokens.size, session.used) }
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
      self.checkpoints = @checkpoints.reject { |_,other| other.equal?(block) }
    end

    # Keeps the conversation on the device as a session, if the budget allows.
    # It stays the live one, sharing the session's blocks, and returns the
    # session. moving: bytes in
    # use that are about to be freed. needed: checkpoints that must stay.
    def park(moving = 0, needed = [])
      return if @saved
      join_pending_snapshot
      tokens = @target.tokens
      trim_pieces(tokens.size)
      return if tokens.empty?
      # Save the last piece anew if it can be longer now, for few pieces.
      while @pieces.last&.last&.refs == 1 && saved_kv < tokens.size && saved_kv % SPACING != 0 && !@checkpoints.key?(saved_kv)
        @blocks.release(@pieces.pop.last)
      end
      return if @target.kv_bytes(tokens.size)+state_bytes > @budget
      bytes = @target.kv_bytes(tokens.size)-@target.kv_bytes(saved_kv)-moving
      bytes += state_bytes unless @checkpoints[tokens.size]
      return unless evict_for(bytes, head: tokens.size, own: false, needed: needed)
      saved = saved_kv
      # Also cut at multiples of SPACING, so that a piece on its way to a file
      # takes little memory.
      cuts = @checkpoints.keys + (saved/SPACING+1..tokens.size/SPACING).map { |i| i*SPACING } + [tokens.size]
      save_kv(saved, cuts.select { |n| n > saved }.uniq.sort) do |from,to,kv|
        @pieces << [from, to, @blocks.add(kv.sum(&:bytesize), [[kv, nil]])]
      end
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
    # the tail: at most max(SPACING, GROWTH*(tail-newer)), with position 0 as an
    # implicit checkpoint. Allowances only grow as the tail advances, so a
    # dropped position is never needed again, and rewinding d tokens re-prefills
    # at most max(SPACING, GROWTH*d) tokens.
    GROWTH = 0.5
    def self.thin_checkpoints(positions, tail)
      kept = [tail]
      older = positions.select { |n| n < tail }.sort.reverse
      older.each_with_index do |n,i|
        kept << n if kept.last - (older[i+1] || 0) > [SPACING, GROWTH*(tail-kept.last)].max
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
      stop = [@checkpoint_boundary, (pos / SPACING + 1) * SPACING].min
      @question_edge && pos < @question_edge ? [stop, @question_edge].min : stop
    end

    # Positions whose snapshot thinning at @checkpoint_boundary would keep,
    # simulating the same thinning over every remaining segment stop.
    def checkpoint_plan
      return @checkpoint_plan if @checkpoint_plan
      kept = @checkpoints.keys
      pos = @checkpoint_start
      while pos < @checkpoint_boundary
        stop = next_stop(pos)
        survivors = PromptCache.thin_checkpoints(kept, stop)
        kept = kept.select { |n| survivors.include?(n) } + [stop]
        pos = stop
      end
      kept << @question_edge if @question_edge
      @checkpoint_plan = kept.to_h { |n| [n, true] }
    end

    def checkpoint(position)
      survivors = PromptCache.thin_checkpoints(@checkpoints.keys,position)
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
    end
  end
end
