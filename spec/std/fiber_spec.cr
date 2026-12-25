require "./sync/spec_helper"

describe Fiber do
  it "#resumable?" do
    ch = Channel(Bool).new

    Sync::CONCURRENT.spawn do
      fiber = spawn do
        # not resumable: fiber is running (sent second)
        ch.send Fiber.current.resumable?
      end

      # resumable: fiber hasn't been resumed (sent first)
      ch.send fiber.resumable?
    end

    {true, false}.each do |expected|
      select
      when resumable = ch.receive
        resumable.should eq(expected)
      when timeout(1.second)
        raise "reached timeout"
      end
    end
  end

  describe "cancelation" do
    it "creates a new token and cancels once" do
      fiber = Fiber.new { }
      token = fiber.arm_cancelation
      fiber.try_cancel?(token).should be_true
      fiber.try_cancel?(token).should be_false
    end

    it "invalidates previous token" do
      fiber = Fiber.new { }

      token1 = fiber.arm_cancelation
      token2 = fiber.arm_cancelation
      token2.should_not eq(token1)

      fiber.try_cancel?(token1).should be_false
      fiber.try_cancel?(token2).should be_true
    end

    it "rejects an unarmed token" do
      fiber = Fiber.new { }
      unarmed = Fiber::CancelationToken.unarmed
      unarmed.unarmed?.should be_true
      fiber.try_cancel?(unarmed).should be_false

      armed = fiber.arm_cancelation
      armed.unarmed?.should be_false
      fiber.try_cancel?(unarmed).should be_false
      fiber.try_cancel?(armed).should be_true
    end
  end

  describe ".timeout" do
    it "expires" do
      fiber = Fiber.current
      token = fiber.arm_cancelation
      elapsed = Time.measure { Fiber.timeout(10.microseconds, token) }
      elapsed.should be >= 9.microseconds
    end

    it "is canceled" do
      fiber = Fiber.current
      token = fiber.arm_cancelation

      spawn do
        fiber.try_cancel?(token).should be_true
        fiber.enqueue
      end

      elapsed = Time.measure { Fiber.timeout(1.second, token) }
      elapsed.should be < 1.second
    end

    it "expires or is canceled" do
      {% if flag?(:"evloop=libevent") %}
        # µs is too fast for libevent where timeout always expires before we can cancel
        pending!
      {% end %}

      iterations = 2000

      tokens = Channel(Fiber::CancelationToken).new(1)
      results = Channel(Fiber::TimeoutResult).new(1)

      suspended_fiber = spawn do
        iterations.times do
          token = Fiber.current.arm_cancelation
          tokens.send(token)

          result = Fiber.timeout(10.microseconds, token)
          results.send(result)
        end
      end

      iterations.times do
        token = tokens.receive
        sleep rand(7..11).microseconds

        canceled = suspended_fiber.try_cancel?(token)
        suspended_fiber.enqueue if canceled
        results.receive.should eq(canceled ? Fiber::TimeoutResult::CANCELED : Fiber::TimeoutResult::EXPIRED)
      end
    end

    it "rejects an unarmed token" do
      expect_raises(ArgumentError, "Timeout requires an armed cancelation token") do
        Fiber.timeout(0.seconds, Fiber::CancelationToken.unarmed)
      end
    end
  end

  describe "switching inside exception handlers" do
    it "yields and communicates over channels inside rescue and ensure blocks" do
      events = [] of String
      gate = Channel(String).new

      worker = spawn do
        begin
          events << "try"
          raise "boom-1"
        rescue ex
          events << "rescue:#{ex.message}"
          Fiber.yield
          GC.collect
          events << "rescue-after-yield:#{gate.receive}"
        ensure
          events << "ensure-1"
          Fiber.yield
          events << "ensure-1-after-yield"
        end

        caught_outer = begin
          begin
            raise "boom-unmatched"
          ensure
            events << "unmatched-ensure-before-yield"
            Fiber.yield
            GC.collect
            events << "unmatched-ensure-after-yield:#{gate.receive}"
          end
          "unreachable"
        rescue ex
          Fiber.yield
          "outer-caught:#{ex.message}"
        end
        events << caught_outer

        caught_from_rescue = begin
          begin
            raise "boom-in-try"
          rescue
            Fiber.yield
            raise "boom-in-rescue"
          ensure
            events << "rescue-raise-ensure-before-yield"
            Fiber.yield
            events << "rescue-raise-ensure-after-yield:#{gate.receive}"
          end
        rescue ex
          Fiber.yield
          "caught-rescue-raise:#{ex.message}"
        end
        events << caught_from_rescue
        gate.send("done")
      end

      _ = worker
      gate.send("msg-1")
      gate.send("msg-2")
      gate.send("msg-3")
      gate.receive.should eq("done")

      events.should eq([
        "try",
        "rescue:boom-1",
        "rescue-after-yield:msg-1",
        "ensure-1",
        "ensure-1-after-yield",
        "unmatched-ensure-before-yield",
        "unmatched-ensure-after-yield:msg-2",
        "outer-caught:boom-unmatched",
        "rescue-raise-ensure-before-yield",
        "rescue-raise-ensure-after-yield:msg-3",
        "caught-rescue-raise:boom-in-rescue",
      ])
    end
  end
end
