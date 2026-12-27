require_relative 'events'

module Framework
  # Coordinates admission and background work in the single Puma process.
  class Lifecycle
    BACKGROUND_GRACE = 150
    HTTP_GRACE = 900

    def self.clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def initialize
      @mutex = Mutex.new
      @changed = ConditionVariable.new
      @background = 0
    end

    def stopping?
      @mutex.synchronize { !@background_deadline.nil? }
    end

    def shutdown
      @mutex.synchronize do
        return if @background_deadline

        @background_deadline = self.class.clock + BACKGROUND_GRACE
        @changed.broadcast
      end
      Events.shutdown
    end

    def wait_until(deadline)
      @mutex.synchronize do
        while !@background_deadline && (remaining = deadline - self.class.clock).positive?
          @changed.wait(@mutex, remaining)
        end
      end
    end

    def run_background
      admitted = admit_background
      return unless admitted

      yield
    ensure
      if admitted
        @mutex.synchronize do
          @background -= 1
          @changed.broadcast
        end
      end
    end

    def wait_for_background
      drained = @mutex.synchronize do
        while @background.positive? && (remaining = @background_deadline - self.class.clock).positive?
          @changed.wait(@mutex, remaining)
        end
        @background.zero?
      end
      warn 'qbop background jobs exceeded the shutdown grace period' unless drained
    end

    private

    def admit_background
      @mutex.synchronize do
        return false if @background_deadline

        @background += 1
        true
      end
    end

    INSTANCE = new
  end
end
