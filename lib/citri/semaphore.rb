module Citri
  # A number of places. Those that wait for some get them in the order they
  # came, so that one that waits for all of them is not overtaken.
  class Semaphore
    attr_reader :places

    def initialize(places)
      raise ArgumentError, 'expected a positive number of places' unless places.is_a?(Integer) && places.positive?
      @places = @free = places
      @lock, @changed, @queue = Mutex.new, ConditionVariable.new, []
    end

    # Runs the block while it has count places.
    def synchronize(count = 1)
      ticket, taken = Object.new, 0
      @lock.synchronize do
        @queue << ticket
        @changed.wait(@lock) until @queue.first.equal?(ticket) && @free >= count
        @queue.shift
        @free -= taken = count
        @changed.broadcast
      end
      yield
    ensure
      @lock.synchronize do
        @queue.delete(ticket)
        @free += taken
        @changed.broadcast
      end
    end

    def busy? = @lock.synchronize { @free < @places }
  end
end
