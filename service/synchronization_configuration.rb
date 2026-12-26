require_relative 'settings'
require_relative 'port_source'
require_relative 'synchronization_health'

module Service
  # Non-secret configuration and acknowledgment state shared with the web app.
  module SynchronizationConfiguration
    KEYS = %i[port_source opnsense_skip qbit_skip loop_freq].freeze
    OPNSENSE_ADDRESS = :opnsense_interface_addr
    private_constant :OPNSENSE_ADDRESS

    Snapshot = Data.define(*KEYS) do
      # Pending source/skip metadata keeps its existing public meaning.
      def source_or_skip_changed?(other)
        port_source != other.port_source ||
          opnsense_skip != other.opnsense_skip ||
          qbit_skip != other.qbit_skip
      end
    end

    @mutex = Mutex.new
    @snapshot = nil
    @opnsense_observation = nil
    @opnsense_ack_revision = 0

    def self.capture(config)
      snapshot = from_config(config)
      @mutex.synchronize do
        @opnsense_observation = nil
        @snapshot = snapshot
      end
    end

    def self.current(settings)
      @mutex.synchronize { @snapshot } || resolve(settings)
    end

    def self.health_status(config)
      worker, checks = SynchronizationHealth::INSTANCE.status(config)
      checks['opnsense'] = 503 if checks['opnsense'] == 200 && !yield
      [worker, checks]
    end

    def self.reset
      @mutex.synchronize do
        @snapshot = nil
        @opnsense_observation = nil
      end
    end

    def self.opnsense_alias_scope(destination, alias_name)
      Digest::SHA256.hexdigest(JSON.generate([destination, alias_name])) if destination
    end

    def self.observe_opnsense(scope, target)
      @mutex.synchronize { @opnsense_observation = [scope, target] if target }
    end

    def self.clear_opnsense_observation(unless_target: nil)
      discarded = @mutex.synchronize do
        next if @opnsense_observation&.last == unless_target

        @opnsense_observation.tap { @opnsense_observation = nil }
      end
      SynchronizationHealth::INSTANCE.invalidate(:opnsense) if discarded
    end

    # A WireGuard change can invalidate an acknowledged apply while the
    # synchronizer is waiting to commit its local result.
    def self.invalidate_opnsense_acknowledgment
      @mutex.synchronize { @opnsense_ack_revision += 1 }
      SynchronizationHealth::INSTANCE.invalidate(:opnsense)
    end

    def self.opnsense_ack_revision
      @mutex.synchronize { @opnsense_ack_revision }
    end

    def self.opnsense_status_source(settings)
      scope, target = @mutex.synchronize { @opnsense_observation }
      return unless target

      Source.db.transaction do
        next unless scope == configured_opnsense_scope(settings)

        source = Source[name: 'opnsense']
        source.tap(&:stat) if source&.counter&.opnsense_target == target
      end
    rescue IntegrationError
      nil
    end

    def self.configured_opnsense_scope(settings)
      opnsense_alias_scope(settings.integration_destination(OPNSENSE_ADDRESS), settings.value(:opnsense_alias_name))
    end
    private_class_method :configured_opnsense_scope

    def self.resolve(settings)
      from_config(KEYS.to_h { |key| [key, settings.value(key)] })
    end

    def self.configured_port_source(config)
      PortSource.name(config).dup.freeze
    rescue PortSource::ConfigurationError
      nil
    end

    def self.from_config(config)
      Snapshot.new(
        port_source: configured_port_source(config),
        opnsense_skip: config[:opnsense_skip].to_s.downcase == 'true',
        qbit_skip: config[:qbit_skip].to_s.downcase == 'true',
        loop_freq: config.fetch(:loop_freq)
      )
    end
  end
end
