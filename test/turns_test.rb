require 'minitest/autorun'
require 'timeout'
require_relative '../lib/citri/turns'

class TurnsTest < Minitest::Test
  # Turns on a clock that advances only when told to.
  class ManualTurns < Citri::Turns
    attr_accessor :now
    private def clock = @now ||= 0.0
  end

  def settle(&block) = Timeout.timeout(5) { sleep 0.001 until block.call }

  # Starts a request that works a second at a time and passes the turn on
  # whenever it is due.
  def request(turns, log, name, seconds)
    Thread.new do
      turns.run do
        seconds.times do
          log << name
          turns.now += 1
          turns.pass if turns.due?
        end
      end
    end
  end

  def test_the_one_that_used_the_least_goes_next
    turns, log, gate = ManualTurns.new(3), [], Queue.new
    first = Thread.new do
      turns.run do
        turns.now += 5
        gate.pop
        turns.pass while turns.due?
        log << :first
      end
    end
    settle { turns.busy == 1 }
    # Those that come now start level with the first, not ahead of it.
    others = %i[b c].map { |name| request(turns, log, name, 3).tap { |t| settle { t.stop? && turns.busy == (name == :b ? 2 : 3) } } }
    gate << true
    [first, *others].each { |t| t.join(5) or flunk 'stuck' }
    assert_equal [:b, :c, :first], log.first(3)
    assert_equal %i[b c b c], log.drop(3)
  end

  def test_one_alone_is_never_due
    turns = ManualTurns.new(2)
    turns.run do
      turns.now = 100
      refute turns.due?
    end
    assert_equal 0, turns.busy
  end

  def test_the_others_wait_for_a_place_in_order
    turns, log, gate = Citri::Turns.new(1, slice: 0), [], Queue.new
    first = Thread.new { turns.run { gate.pop; refute turns.due? } }
    settle { turns.busy == 1 }
    others = 4.times.map { |i| Thread.new { turns.run { log << i } }.tap { |t| settle { t.stop? } } }
    killed = others.delete_at(1).tap(&:kill)
    killed.join
    gate << true
    [first, *others].each { |t| t.join(5) or flunk 'stuck' }
    assert_equal [0, 2, 3], log
  end

  def test_an_error_gives_the_turn_back
    turns = Citri::Turns.new(1)
    assert_raises(RuntimeError) { turns.run { raise 'x' } }
    assert_equal :ran, Timeout.timeout(5) { turns.run { :ran } }
    assert_raises(ArgumentError) { Citri::Turns.new(0) }
  end
end
