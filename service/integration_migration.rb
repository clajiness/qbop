require_relative 'settings'
require_relative 'integration_synchronization'
require_relative 'gluetun'
require_relative 'opnsense'
require_relative 'qbit'

module Service
  # Validate a candidate without holding a SQLite write lock, then activate it with a revision check.
  class IntegrationMigration # rubocop:disable Metrics/ClassLength
    Destination = IntegrationDestinations
    Plan = Data.define(:rows, :stored, :replacements, :binding, :backup, :config)
    private_constant :Plan

    def initialize(settings)
      @settings = settings
    end

    def migrate(address, revision:, url:, credentials:, reuse:, restore: false) # rubocop:disable Metrics/ParameterLists
      plan = Setting.db.transaction do
        @settings.check_integration_revision!(address, revision)
        prepare(address, url, credentials, reuse:, restore:)
      end
      probe(address, plan.config)
      activate(address, revision, plan)
    rescue IntegrationError, Settings::ConfigurationError, Faraday::Error, Timeout::Error, SocketError => e
      raise Settings::ValidationError, "Integration migration failed: #{IntegrationError.describe(e)}.", cause: nil
    end

    private

    def prepare(address, url, credentials, reuse:, restore:)
      rows = @settings.integration_storage(address)
      backup = @settings.current_integration_backup(address, rows)
      authorize_environment_credentials(address, reuse)
      return restore_plan(address, rows, backup, url) if restore

      stored = candidate_storage(address, rows, url, reuse:)
      replacements = replacement_credentials(address, credentials)
      config, identity = validated_candidate(address, stored, replacements)
      Plan.new(rows:, stored:, replacements:, binding: { 'destination' => identity }, backup:, config:)
    end

    def authorize_environment_credentials(address, approved)
      return if approved || Destination::CREDENTIALS.fetch(address).none? { |key| @settings.environment_managed?(key) }

      invalid!('Confirm the ENV credentials to use them at this destination')
    end

    def candidate_storage(address, rows, url, reuse:)
      storage = rows.slice(address.to_s, *Destination::OPTIONS.fetch(address).map(&:to_s))
      configure_candidate_address(address, storage, url)
      return storage unless reuse

      keys = Destination::CREDENTIALS.fetch(address).reject { |key| @settings.environment_managed?(key) }
      storage.merge(rows.slice(*keys.map(&:to_s)))
    end

    def configure_candidate_address(address, storage, url)
      return if url.to_s.empty?

      if @settings.environment_managed?(address)
        invalid!('Use the ENV-managed address or update it in the environment first')
      end
      storage[address.to_s] = @settings.canonical_integration_value(address, url)
    end

    def validated_candidate(address, stored, replacements)
      config = @settings.integration_values(address, stored_values: stored.except(*replacements.keys.map(&:to_s)))
                        .merge(replacements)
      identity = configuration_identity(address, config)
      validate_credentials(address, config)
      keep_active_credentials(address, config, stored, replacements)
      [config, identity]
    end

    def replacement_credentials(address, credentials)
      Destination::CREDENTIALS.fetch(address).each_with_object({}) do |key, replacements|
        value = credentials[key.to_s]
        next if value.nil? || value == ''

        invalid!("Use the ENV value for #{@settings.integration_label(key)}") if @settings.environment_managed?(key)

        replacements[key] = @settings.canonical_integration_value(key, value)
      end
    end

    def restore_plan(address, rows, backup, url) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
      previous = rows[Destination.previous_key(address)]
      invalid!('There is no previous configuration to restore') unless previous

      saved = JSON.parse(previous)
      binding = saved.fetch('binding')
      stored = rows.slice(*Destination::OPTIONS.fetch(address).map(&:to_s)).merge(saved.fetch('values'))
      require_restore_address(binding, url)
      restore_address(address, stored, url)
      config = @settings.integration_values(address, stored_values: stored)
      config[address] = Destination.effective_url(address, config[address], binding)
      identity = configuration_identity(address, config)
      if binding['destination'] && binding['destination'] != identity
        invalid!('Restore the previous ENV address before restoring these settings')
      end

      validate_credentials(address, config)

      Plan.new(rows:, stored:, replacements: {}, binding: binding.merge('destination' => identity), backup:, config:)
    rescue JSON::ParserError, KeyError
      invalid!('The previous integration configuration is unreadable')
    end

    def require_restore_address(binding, url)
      return if binding['destination'] || !url.to_s.empty?

      invalid!('Enter and confirm the previous address before restoring its saved credentials')
    end

    def restore_address(address, stored, url)
      return if url.to_s.empty?

      confirmed = @settings.canonical_integration_value(address, url)
      if @settings.environment_managed?(address)
        configured = @settings.value(address)
        return if Destination.identity(address, configured) == Destination.identity(address, confirmed)

        invalid!('The confirmed address must match the current ENV address')
      end
      stored[address.to_s] = confirmed
    end

    def configuration_identity(address, config)
      uri = Destination.parse(address, config[address])
      if uri.scheme == 'https' && !config[Destination::OPTIONS.fetch(address).first]
        invalid!('Enable certificate verification before activating an HTTPS destination')
      end

      Destination.identity(address, config[address])
    end

    def validate_credentials(address, config)
      active_credential_keys(address, config).each do |key|
        value = config[key]
        @settings.canonical_integration_value(key, value) unless value.to_s.strip.empty?
      end
    end

    def active_credential_keys(address, config)
      keys = Destination::CREDENTIALS.fetch(address)
      return keys if address == :opnsense_interface_addr

      config[keys.first].to_s.strip.empty? ? keys.drop(1) : keys.first(1)
    end

    def keep_active_credentials(address, config, stored, replacements)
      inactive = Destination::CREDENTIALS.fetch(address) - active_credential_keys(address, config)
      if inactive.intersect?(replacements.keys)
        invalid!('Provide credentials for only the selected authentication method')
      end

      inactive.each { |key| stored.delete(key.to_s) }
    end

    def activate(address, revision, plan)
      IntegrationSynchronization.activate(address, plan.config) do
        Setting.db.transaction(mode: :immediate) do
          @settings.check_integration_revision!(address, revision)
          unless @settings.integration_storage(address) == plan.rows
            invalid!('Integration settings changed. Reload the page and try again')
          end

          @settings.activate_integration!(address, plan)
        end
      end
    end

    def probe(address, config)
      case address
      when :gluetun_addr
        Gluetun.new(config).current_port
      when :opnsense_interface_addr
        opnsense = Opnsense.new(config)
        opnsense.validate_wireguard_config
        config[:opnsense_alias_name].to_s.empty? ? opnsense.wireguard_targets : opnsense.get_alias_uuid
      when :qbit_addr
        probe_qbit(config)
      end
    end

    def probe_qbit(config)
      invalid!('Provide a qBittorrent API key or username and password') unless qbit_credentials?(config)
      port = Qbit.new(config).qbt_app_preferences
      invalid!('qBittorrent did not return a valid listen port') unless (0..65_535).cover?(port)
    end

    def qbit_credentials?(config)
      !config[:qbit_api_key].to_s.strip.empty? ||
        config.values_at(:qbit_user, :qbit_pass).none? { |value| value.to_s.strip.empty? }
    end

    def invalid!(message)
      raise Settings::ValidationError, "#{message}.", cause: nil
    end
  end
end
