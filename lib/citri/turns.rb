module Citri
  # Requests that take turns on one device. At most `places` run at a time, the
  # others wait in the order they came. The one that has the turn may pass it on
  # once a slice is over and another one waits; the next turn goes to the one
  # that has used the device for the least time. A request that comes starts
  # level with the one that has used it least.
  class Turns
    SLICE = 1.0 # seconds
    class Entry
      attr_accessor :used, :since
    end

    def initialize(places, slice: SLICE)
      raise ArgumentError, 'parallel must be positive' unless places.positive?
      @places, @slice = places, slice
      @lock, @changed = Mutex.new, ConditionVariable.new
      # Those that wait for a place, that have one, and of these those that wait
      # for the turn, each in order.
      @queue, @active, @ready = [], [], []
      @holder = nil
    end

    # Runs the block with the turn, once there is a place.
    def run
      entry = Entry.new
      @lock.synchronize do
        @queue << entry
        @changed.wait(@lock) until @queue.first.equal?(entry) && @active.size < @places
        @queue.shift
        entry.used = @active.map { |other| other.used + (other.equal?(@holder) ? clock-other.since : 0) }.min || 0.0
        @active << entry
        @changed.broadcast
        take(entry)
      end
      yield
    ensure
      @lock.synchronize do
        [@queue, @active, @ready].each { |list| list.delete(entry) }
        @holder = nil if @holder.equal?(entry)
        @changed.broadcast
      end
    end

    # Whether the one that has the turn should pass it on.
    def due? = @lock.synchronize { !@ready.empty? && clock-@holder.since >= @slice }

    # Passes the turn on, and returns when it is back.
    def pass
      @lock.synchronize do
        entry, @holder = @holder, nil
        entry.used += clock-entry.since
        take(entry)
      end
    end

    # The number of places, and of those taken.
    attr_reader :places
    def busy = @lock.synchronize { @active.size }

    private

    def take(entry)
      @ready << entry
      @changed.broadcast
      @changed.wait(@lock) until @holder.nil? && @ready.min_by(&:used).equal?(entry)
      @ready.delete(entry)
      @holder = entry
      entry.since = clock
    end

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
