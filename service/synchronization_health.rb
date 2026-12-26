require_relative '../framework/lifecycle'
require_relative 'proton'

module Service
  # Only reconciliations in the current process count toward readiness.
  class SynchronizationHealth
    TARGETS = %i[opnsense qbit].freeze

    def initialize
      @mutex = Mutex.new
      @worker = :stopped
      @checks = {}
    end

    def worker=(state)
      @mutex.synchronize do
        @worker = state
        @checks.clear unless state == :running
      end
    end

    def observed(port, at:, generation: nil)
      @mutex.synchronize do
        clear_downstream_checks unless @port == port && @generation == generation
        @port = port
        @generation = generation
        @checks[:source] = at
      end
    end

    def reconciled(target, port, generation: nil)
      @mutex.synchronize do
        @checks[target] = Framework::Lifecycle.clock if @port == port && @generation == generation
      end
    end

    def invalidate_downstream
      @mutex.synchronize { clear_downstream_checks }
    end

    def invalidate(target)
      @mutex.synchronize { @checks.delete(target) }
    end

    def status(config)
      @mutex.synchronize do
        now = Framework::Lifecycle.clock
        worker = Framework::Lifecycle::INSTANCE.stopping? ? :stopping : @worker
        [worker, checks(config, now, worker == :running)]
      end
    end

    private

    def clear_downstream_checks
      TARGETS.each { |target| @checks.delete(target) }
    end

    def checks(config, now, running)
      interval = config.loop_freq
      interval = [interval, Proton::MAX_POLL_INTERVAL].min if config.port_source == 'proton'
      source_age = interval * 3
      source_age = [source_age, Proton::LEASE_SECONDS].min if config.port_source == 'proton'
      source = running && fresh?(:source, now, source_age)
      {
        'protonvpn' => source ? 200 : 503,
        'opnsense' => target_status(:opnsense, config.opnsense_skip, source, now, interval),
        'qbit' => target_status(:qbit, config.qbit_skip, source, now, interval)
      }
    end

    def target_status(target, skipped, source, now, interval)
      return 'skipped' if skipped

      source && fresh?(target, now, interval * 3) ? 200 : 503
    end

    def fresh?(target, now, age)
      @checks[target] && now - @checks[target] < age
    end

    INSTANCE = new
  end
end
