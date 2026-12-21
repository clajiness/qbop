require_relative 'integration_destinations'

module Service
  # The Rack app and synchronizer share a process. Coordinate activation with in-flight checks.
  module IntegrationSynchronization
    Snapshot = Struct.new(:revision, :stale)
    private_constant :Snapshot

    @configuration_lock = Mutex.new
    @locks = IntegrationDestinations::CREDENTIALS.transform_values { Mutex.new }.freeze
    @running = {}

    def self.capture
      @configuration_lock.synchronize do
        config = yield
        @running = @locks.to_h { |address, _lock| [address, Snapshot.new(revision(address, config), false)] }
      end
    end

    def self.activate(address, config)
      candidate_revision = revision(address, config)
      @locks.fetch(address).synchronize do
        @configuration_lock.synchronize do
          result = yield
          snapshot = @running[address]
          snapshot.stale = true if snapshot && snapshot.revision != candidate_revision
          result
        end
      end
    end

    def self.run(address, snapshots)
      @locks.fetch(address).synchronize do
        if snapshots.fetch(address).stale
          label = IntegrationDestinations::LABELS.fetch(address)
          raise IntegrationError.safe("#{label} configuration changed. Restart qbop to resume synchronization.")
        end

        yield
      end
    end

    def self.revision(address, config)
      destination = IntegrationDestinations.identity(address, config[address])
      keys = IntegrationDestinations.keys(address) - [address]
      values = config.values_at(*keys).map(&:dup)
      IntegrationDestinations.revision(address, [destination, *values])
    end
    private_class_method :revision
  end
end
