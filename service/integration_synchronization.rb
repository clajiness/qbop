require_relative 'integration_destinations'
require_relative 'synchronization_health'

module Service
  # The Rack app and synchronizer share a process. Coordinate activation with in-flight checks.
  module IntegrationSynchronization
    class Busy < IntegrationError; end
    class ConfigurationChanged < IntegrationError; end

    OPNSENSE = :opnsense_interface_addr
    Snapshot = Struct.new(:revision, :stale, :https_verification)
    HEALTH_CHECK = { OPNSENSE => :opnsense, qbit_addr: :qbit, gluetun_addr: :source }.freeze
    private_constant :Snapshot, :HEALTH_CHECK

    @configuration_lock = Mutex.new
    @locks = IntegrationDestinations::CREDENTIALS.transform_values { Mutex.new }.freeze
    @running = {}

    def self.capture
      @configuration_lock.synchronize do
        config = yield
        @running = @locks.to_h { |address, _lock| [address, Snapshot.new(revision(address, config), false)] }
      end
    end

    def self.stop(snapshots = @running)
      @configuration_lock.synchronize { @running = {} if @running.equal?(snapshots) }
    end

    # Publish only the non-secret TLS mode after the worker builds an HTTPS client.
    def self.record_https_verification(address, snapshots, config)
      return unless IntegrationDestinations.parse(address, config[address]).scheme == 'https'

      key = IntegrationDestinations::TLS_KEYS.fetch(address)
      @configuration_lock.synchronize { snapshots.fetch(address).https_verification = config[key] != false }
    rescue IntegrationUrl::InvalidBaseUrl
      nil
    end

    def self.running_tls_verification
      @configuration_lock.synchronize do
        IntegrationDestinations::TLS_KEYS.each_with_object({}) do |(address, key), modes|
          snapshot = @running[address]
          modes[key] = snapshot.https_verification if snapshot && !snapshot.stale && !snapshot.https_verification.nil?
        end
      end
    end

    def self.activate(address, config)
      candidate_revision = revision(address, config)
      update(address) { |running_revision| [yield, running_revision != candidate_revision] }
    end

    # Lock order is integration, configuration, SQLite. The configuration lock
    # is only held for local work, so other integrations can finish their I/O.
    def self.update(address)
      exclusive(address) do
        @configuration_lock.synchronize do
          snapshot = @running[address]
          result, changed = yield snapshot&.revision
          invalidate(address, snapshot) if snapshot && changed
          result
        end
      end
    end

    def self.run(address, snapshots, source: nil)
      exclusive(address) do
        check_running!(snapshots, source, address)
        yield
      end
    end

    # Called with the integration lock held after a delayed startup capture.
    def self.refresh_revision(address, snapshots, config)
      @configuration_lock.synchronize { snapshots.fetch(address).revision = revision(address, config) }
    end

    # WireGuard can hold OPNsense for several requests. Other callers can retry
    # rather than waiting behind it with an HTTP thread or a synchronization cycle.
    def self.exclusive(address, &block)
      lock = @locks.fetch(address)
      return lock.synchronize(&block) unless address == OPNSENSE
      raise Busy.safe('OPNsense is busy with another operation. Try again shortly.') unless lock.try_lock

      begin
        yield
      ensure
        lock.unlock
      end
    end

    def self.check_running!(snapshots, *addresses)
      stale = @configuration_lock.synchronize do
        addresses.compact.find { |key| snapshots.fetch(key).stale }
      end
      return unless stale

      label = IntegrationDestinations::LABELS.fetch(stale)
      raise ConfigurationChanged.safe("#{label} configuration changed. Restart qbop to resume synchronization.")
    end

    def self.invalidate(address, snapshot)
      snapshot.stale = true
      SynchronizationHealth::INSTANCE.invalidate(HEALTH_CHECK.fetch(address))
    end
    private_class_method :invalidate

    def self.revision(address, config)
      destination = IntegrationDestinations.identity(address, config[address])
      keys = IntegrationDestinations.keys(address) - [address]
      values = config.values_at(*keys).map(&:dup)
      IntegrationDestinations.revision(address, [destination, *values])
    end
    private_class_method :revision
  end
end
