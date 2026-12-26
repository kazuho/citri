module Citri
  # The GPU, which one request uses at a time. The holder may hand it over
  # once it has had it for a slice and another request waits; next is the one
  # that has used it for the least time. A request that comes starts level with
  # the one that has used it least.
  class GPULock
    SLICE = 1.0 # seconds
    class Entry
      attr_accessor :used, :since, :request
    end

    def initialize(slice: SLICE)
      @slice = slice
      @lock, @changed = Mutex.new, ConditionVariable.new
      @entries, @waiting = [], [] # all requests, and those that wait, in order
      @holder = @following = nil
    end

    # request: anything that following should tell the holder about it.
    def synchronize(request = nil)
      entry = Entry.new
      entry.request = request
      @lock.synchronize do
        entry.used = @entries.map { |other| other.used + (other.equal?(@holder) ? clock-other.since : 0) }.min || 0.0
        @entries << entry
        take(entry)
      end
      yield
    ensure
      @lock.synchronize do
        [@entries, @waiting].each { |list| list.delete(entry) }
        @holder = nil if @holder.equal?(entry)
        @following = nil if @following.equal?(entry)
        @changed.broadcast
      end
    end

    # Whether the holder should hand it over.
    def due? = @lock.synchronize { !@waiting.empty? && clock-@holder.since >= @slice }

    # The request that is next, which stays next, whoever comes meanwhile.
    def following = @lock.synchronize { (@following ||= first)&.request }

    # Hands it over, and returns when it is back.
    def hand_over
      @lock.synchronize do
        entry, @holder = @holder, nil
        entry.used += clock-entry.since
        take(entry)
      end
    end

    private

    def take(entry)
      @waiting << entry
      @changed.broadcast
      @changed.wait(@lock) until @holder.nil? && (@following || first).equal?(entry)
      @following = nil
      @waiting.delete(entry)
      @holder = entry
      entry.since = clock
    end

    def first = @waiting.min_by(&:used)

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
