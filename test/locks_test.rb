require 'minitest/autorun'
require 'timeout'
require_relative '../lib/citri/gpu_lock'
require_relative '../lib/citri/semaphore'

class LocksTest < Minitest::Test
  # A lock on a clock that advances only when told to.
  class ManualLock < Citri::GPULock
    attr_accessor :now
    private def clock = @now ||= 0.0
  end

  def settle(&block) = Timeout.timeout(5) { sleep 0.001 until block.call }

  # Starts a thread, and waits until it waits.
  def waiting(&block) = Thread.new(&block).tap { |thread| settle { thread.stop? } }

  def finish(*threads) = threads.each { |thread| thread.join(5) or flunk 'stuck' }

  def test_the_one_that_used_the_gpu_least_goes_next
    gpu, log, gate = ManualLock.new, [], Queue.new
    first = waiting do
      gpu.synchronize do
        gpu.now += 5
        gate.pop
        gpu.hand_over while gpu.due?
        log << :first
      end
    end
    # Those that come now start level with the first, not ahead of it.
    others = %i[b c].map do |name|
      waiting do
        gpu.synchronize do
          3.times do
            log << name
            gpu.now += 1
            gpu.hand_over if gpu.due?
          end
        end
      end
    end
    gate << true
    finish(first, *others)
    assert_equal %i[b c first b c b c], log
  end

  def test_one_alone_is_never_due
    gpu = ManualLock.new
    gpu.synchronize do
      gpu.now = 100
      refute gpu.due?
    end
  end

  # The caller goes on, and a request that waits gets the GPU after that.
  def test_what_comes_after_has_the_gpu_until_it_is_done
    gpu, log, gate = Citri::GPULock.new, [], Queue.new
    returned = gpu.synchronize(after: -> { gate.pop; log << gpu.wanted? }) { :returned }
    assert_equal :returned, returned
    request = waiting { gpu.synchronize { log << :request } }
    assert_empty log
    gate << true
    finish(request)
    assert_equal [true, :request], log
    # Also after an error and after throw.
    assert_raises(RuntimeError) { gpu.synchronize(after: -> { log << :error }) { raise 'x' } }
    catch(:stop) { gpu.synchronize(after: -> { log << :throw }) { throw :stop } }
    Timeout.timeout(5) { gpu.synchronize {} }
    assert_equal %i[error throw], log.last(2)
  end

  def test_an_error_gives_the_gpu_back
    gpu = Citri::GPULock.new
    assert_raises(RuntimeError) { gpu.synchronize { raise 'x' } }
    assert_equal :ran, Timeout.timeout(5) { gpu.synchronize { :ran } }
  end

  def test_places_go_in_order
    places, log, gate = Citri::Semaphore.new(1), [], Queue.new
    first = waiting { places.synchronize { gate.pop } }
    assert places.busy?
    others = 4.times.map { |i| waiting { places.synchronize { log << i } } }
    others.delete_at(1).tap(&:kill).join
    gate << true
    finish(first, *others)
    assert_equal [0, 2, 3], log
    refute places.busy?
    assert_raises(ArgumentError) { Citri::Semaphore.new(0) }
  end

  def test_one_that_waits_for_all_places_is_not_overtaken
    places, log, gate = Citri::Semaphore.new(3), [], Queue.new
    first = 2.times.map { waiting { places.synchronize { gate.pop } } }
    all = waiting { places.synchronize(3) { log << :all } }
    late = waiting { places.synchronize { log << :late } }
    assert_empty log
    2.times { gate << true }
    finish(*first, all, late)
    assert_equal %i[all late], log
    assert_raises(RuntimeError) { places.synchronize(3) { raise 'x' } }
    refute places.busy?
  end
end
