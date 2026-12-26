require_relative 'settings_validation'
require_relative 'settings_encryption'
require_relative 'settings_resolution'
require_relative 'settings_metadata'
require_relative 'integration_destinations'
require_relative 'integration_synchronization'

module Service
  # Resolves settings and coordinates transactional writes to integration overrides.
  class Settings # rubocop:disable Metrics/ClassLength
    ValidationError = SettingsValidation::ValidationError
    ConfigurationError = SettingsEncryption::ConfigurationError
    Resolution = SettingsResolution
    Destinations = IntegrationDestinations
    SESSION_LIMIT_KEYS = %i[web_session_idle_seconds web_session_max_age_seconds].freeze
    SESSION_LIMIT_RANGE = 0..2_147_483_647

    DEFINITIONS = {
      web_session_idle_seconds: { environment: %w[WEB_SESSION_IDLE_SECONDS], name: 'web_session_idle_seconds',
                                  default: 1800, blank_is_absent: false, read: :session_limit, write: :integer,
                                  range: SESSION_LIMIT_RANGE },
      web_session_max_age_seconds: { environment: %w[WEB_SESSION_MAX_AGE_SECONDS], name: 'web_session_max_age_seconds',
                                     default: 43_200, blank_is_absent: false, read: :session_limit, write: :integer,
                                     range: SESSION_LIMIT_RANGE },
      loop_freq: { environment: %w[LOOP_FREQ], name: 'loop_freq', default: 45, blank_is_absent: true,
                   read: :loop_frequency, write: :integer },
      required_attempts: { environment: %w[REQUIRED_ATTEMPTS], name: 'required_attempts', default: 3,
                           blank_is_absent: true, read: :required_attempts, write: :integer, range: 1..10 },
      port_source: { environment: %w[PORT_SOURCE], name: 'port_source', default: 'proton', blank_is_absent: false,
                     write: :enum, allowed: %w[proton gluetun] },
      proton_gateway: { environment: %w[PROTON_GATEWAY], name: 'proton_gateway', default: '10.2.0.1',
                        blank_is_absent: true, write: :text },
      ui_mode: { environment: %w[UI_MODE], name: 'ui_mode', default: 'dark', blank_is_absent: true,
                 preserve_blank: true, read: :downcase, write: :enum, allowed: %w[dark light], case_insensitive: true },
      log_lines: { environment: %w[LOG_LINES], name: 'log_lines', default: 50, blank_is_absent: true,
                   preserve_blank: true, write: :integer, range: 1..5000 },
      log_reverse: { environment: %w[LOG_REVERSE], name: 'log_reverse', default: 'false', blank_is_absent: true,
                     preserve_blank: true, write: :boolean },
      log_to_stdout: { environment: %w[LOG_TO_STDOUT], name: 'log_to_stdout', default: 'false', blank_is_absent: true,
                       preserve_blank: true, write: :boolean },
      gluetun_addr: { environment: %w[GLUETUN_ADDR], name: 'gluetun_addr', default: 'http://gluetun:8000',
                      blank_is_absent: true, write: :url },
      gluetun_ssl_verify: { environment: %w[GLUETUN_SSL_VERIFY], name: 'gluetun_ssl_verify', default: true,
                            blank_is_absent: true, read: :tls_verification, write: :boolean },
      opnsense_skip: { environment: %w[OPN_SKIP], name: 'opnsense_skip', default: 'false', blank_is_absent: true,
                       preserve_blank: true, write: :boolean },
      opnsense_interface_addr: { environment: %w[OPN_INTERFACE_ADDR], name: 'opnsense_interface_addr', default: nil,
                                 blank_is_absent: true, preserve_blank: true, write: :url },
      opnsense_alias_name: { environment: %w[OPN_ALIAS_NAME OPN_PROTON_ALIAS_NAME], name: 'opnsense_alias_name',
                             default: nil, blank_is_absent: true, write: :text },
      opnsense_ssl_verify: { environment: %w[OPN_SSL_VERIFY], name: 'opnsense_ssl_verify', default: true,
                             blank_is_absent: true, read: :tls_verification, write: :boolean },
      qbit_skip: { environment: %w[QBIT_SKIP], name: 'qbit_skip', default: 'false', blank_is_absent: true,
                   preserve_blank: true, write: :boolean },
      qbit_addr: { environment: %w[QBIT_ADDR], name: 'qbit_addr', default: nil, blank_is_absent: true,
                   preserve_blank: true, write: :url },
      qbit_ssl_verify: { environment: %w[QBIT_SSL_VERIFY], name: 'qbit_ssl_verify', default: true,
                         blank_is_absent: true, read: :tls_verification, write: :boolean },
      gluetun_api_key: { environment: %w[GLUETUN_API_KEY], name: 'gluetun_api_key', default: nil,
                         blank_is_absent: true, write: :secret, secret: true },
      gluetun_user: { environment: %w[GLUETUN_USER], name: 'gluetun_user', default: nil,
                      blank_is_absent: true, write: :secret, secret: true },
      gluetun_pass: { environment: %w[GLUETUN_PASS], name: 'gluetun_pass', default: nil,
                      blank_is_absent: true, write: :secret, secret: true },
      opnsense_api_key: { environment: %w[OPN_API_KEY], name: 'opnsense_api_key', default: nil,
                          blank_is_absent: true, preserve_blank: true, write: :secret, secret: true },
      opnsense_api_secret: { environment: %w[OPN_API_SECRET], name: 'opnsense_api_secret', default: nil,
                             blank_is_absent: true, preserve_blank: true, write: :secret, secret: true },
      qbit_api_key: { environment: %w[QBIT_API_KEY], name: 'qbit_api_key', default: nil,
                      blank_is_absent: true, write: :secret, secret: true },
      qbit_user: { environment: %w[QBIT_USER], name: 'qbit_user', default: nil,
                   blank_is_absent: true, preserve_blank: true, write: :secret, secret: true },
      qbit_pass: { environment: %w[QBIT_PASS], name: 'qbit_pass', default: nil,
                   blank_is_absent: true, preserve_blank: true, write: :secret, secret: true }
    }.transform_values(&:freeze).freeze
    SECRET_NAMES = DEFINITIONS.values.filter_map { |definition| definition[:name] if definition[:secret] }.freeze
    # About and /api/about use the same public names. Never resolve a credential to mask it.
    DIAGNOSTIC_MASKS = DEFINITIONS.each_value.with_object({}) do |definition, masks|
      masks[definition[:environment].first.downcase.to_sym] = '***'.freeze if definition[:secret]
    end.freeze
    private_constant :DEFINITIONS, :SECRET_NAMES

    def initialize(environment: ENV, encryption_key_path: SettingsEncryptionKey::DEFAULT_PATH)
      @environment = environment
      @encryption_key_path = encryption_key_path
      @resolutions = {}
    end

    # Source identifies the selected input layer, including legacy blanks and numeric normalization.
    # Invalid authoritative values never cause a lower-precedence layer to be selected.
    def resolve(key)
      @resolutions[key] ||= resolve_setting(DEFINITIONS.fetch(key))
    end

    def value(key) = resolve(key).value

    def self.keys = DEFINITIONS.keys

    def session_limits
      definitions = DEFINITIONS.values_at(*SESSION_LIMIT_KEYS)
      stored_values = Setting.where(name: SESSION_LIMIT_KEYS.map(&:to_s)).select_hash(:name, :value)
      idle, max_age = definitions.map { |definition| resolve_setting(definition, stored_values:).value }
      return [idle, max_age] unless idle.positive? && max_age.positive? && idle > max_age

      raise ValidationError, 'WEB_SESSION_IDLE_SECONDS must not exceed WEB_SESSION_MAX_AGE_SECONDS.'
    end

    def database_value_present?(key)
      !Setting.where(name: DEFINITIONS.fetch(key).fetch(:name)).empty?
    end

    # A page render reads ordinary values and secret presence without retrieving ciphertext.
    def all_metadata
      ordinary_names = DEFINITIONS.values.filter_map { |definition| definition[:name] unless definition[:secret] }
      stored_values = Setting.where(name: ordinary_names).select_hash(:name, :value)
      Setting.where(name: SECRET_NAMES).select_map(:name).each { |name| stored_values[name] = nil }
      self.class.keys.to_h { |key| [key, metadata(key, stored_values: stored_values)] }
    end

    def metadata(key, stored_values: nil) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
      definition = DEFINITIONS.fetch(key)
      result = resolve_setting(definition, include_secret: false, stored_values: stored_values)
      range = definition[:range]
      database_present = stored_values ? stored_values.key?(definition.fetch(:name)) : database_value_present?(key)
      display_value = result.display_value
      SettingsMetadata.new(
        key: key, label: definition.fetch(:environment).first, value: display_value, source: result.source,
        redacted_url: result.redacted_url?(display_value),
        environment_name: result.environment_name, environment_override: result.environment_override?,
        secret: result.secret?,
        database_value_present: database_present,
        default_value: definition.fetch(:default), input_type: definition.fetch(:write),
        choices: definition[:allowed]&.dup&.freeze,
        minimum: range&.begin || (1 if definition[:write] == :integer), maximum: range&.end
      )
    end

    # Never inspect or serialize the injected environment or plaintext-bearing caches.
    def inspect = "#<#{self.class.name}>"
    alias to_s inspect
    def as_json(*) = inspect

    def pretty_print(printer)
      printer.text(inspect)
    end

    def set(key, value, revision: nil)
      definition = write_definition(key)
      change_setting(key, revision:) { persist(definition, canonical_database_value(definition, value)) }
      @resolutions.delete(key)
      resolve(key)
    end

    def delete(key, revision: nil)
      definition = write_definition(key)
      change_setting(key, revision:, deleting: true) { Setting.where(name: definition.fetch(:name)).delete }
      @resolutions.delete(key)
      resolve(key)
    end

    def integration_revisions
      names = Destinations::CREDENTIALS.keys.flat_map { |address| revision_names(address) }
      rows = Setting.where(name: names).select_hash(:name, :value)
      Destinations::CREDENTIALS.keys.to_h { |address| [address, integration_revision(address, rows)] }
    end

    def integration_revision(address, rows = nil)
      rows ||= Setting.where(name: revision_names(address)).select_hash(:name, :value)
      persisted = rows.values_at(*revision_names(address))
      environment = Destinations.keys(address).map { |key| environment_selection(DEFINITIONS.fetch(key)) }
      Destinations.revision(address, [persisted, environment])
    end

    # Check availability and revision before resolving credentials, in the same SQLite snapshot.
    def integration_connection(address, expected_revision: nil, disabled_by: nil)
      Setting.db.transaction(mode: :immediate) do
        if disabled_by && resolve_setting(DEFINITIONS.fetch(disabled_by)).value.to_s.downcase == 'true'
          raise Destinations::Disabled.safe('Integration is disabled.')
        end

        check_integration_revision!(address, expected_revision) unless expected_revision.nil?
        config = integration_values(address)
        bind_integration!(address, config)
        [config, integration_revision(address)]
      end
    end

    # Call inside the transaction that resolved config. Rewrite only the client's private snapshot.
    def bind_integration!(address, config)
      stored_binding = binding_record(address)
      return unless credentials_present?(address)

      value = config[address]
      return unless Destinations.identity(address, value)

      binding = existing_binding(address, value, stored_binding)
      effective_url = Destinations.effective_url(address, value, binding)
      identity = Destinations.identity(address, effective_url)
      Destinations.confirmation_required!(address) unless binding['destination'] == identity

      config[address] = effective_url.freeze
      write_binding(address, binding) unless stored_binding['destination']
    end

    def integration_values(address, stored_values: nil)
      stored_values = decrypt_integration_rows(address, stored_values) if stored_values
      Destinations.keys(address).to_h do |key|
        [key, resolve_setting(DEFINITIONS.fetch(key), stored_values:).value]
      end
    end

    def integration_destination(address)
      effective_connection_value(address, address)
    end

    def integration_storage(address)
      metadata = [Destinations.binding_key(address), Destinations.previous_key(address)]
      names = Destinations.keys(address).map(&:to_s) + metadata
      Setting.where(name: names).select_hash(:name, :value)
    end

    def previous_integrations
      names = Destinations::CREDENTIALS.keys.to_h { |address| [Destinations.previous_key(address), address] }
      Setting.where(name: names.keys).select_hash(:name, :value).to_h do |name, backup|
        address = names.fetch(name)
        [address, previous_integration_scheme(address, backup)]
      end
    end

    def environment_managed?(key)
      !!environment_selection(DEFINITIONS.fetch(key), include_value: false)
    end

    def integration_label(key) = DEFINITIONS.fetch(key).fetch(:environment).first

    def canonical_integration_value(key, value)
      SettingsValidation.canonical_value(DEFINITIONS.fetch(key), value)
    end

    def check_integration_revision!(address, expected)
      Destinations.check_revision!(integration_revision(address), expected)
    end

    # Only the migration service calls this, after validating the candidate outside the transaction.
    def activate_integration!(address, plan)
      stored = plan.stored.merge(encrypt_replacements(plan.replacements))
      integration_override_names(address).each { |name| replace_row(name, stored[name]) }
      replace_row(Destinations.previous_key(address), JSON.generate(plan.backup))
      write_binding(address, plan.binding)
      @resolutions.clear
    end

    def discard_previous_integration!(address, revision:)
      IntegrationSynchronization.exclusive(address) do
        Setting.db.transaction(mode: :immediate) do
          check_integration_revision!(address, revision)
          replace_row(Destinations.previous_key(address), nil)
          write_binding(address, binding_record(address))
        end
      end
    end

    def current_integration_backup(address, rows)
      # The configured ENV address may already be a candidate. Only established data belongs in the backup.
      { 'values' => rows.slice(*integration_override_names(address)),
        'binding' => existing_binding(address, rows[address.to_s]) }
    end

    def self.validate_loop_frequency(value)
      frequency = Integer(value, exception: false)
      frequency&.positive? ? frequency : DEFINITIONS[:loop_freq][:default]
    end

    def self.validate_required_attempts(value)
      attempts = value&.to_i
      attempts&.between?(1, 10) ? attempts : DEFINITIONS[:required_attempts][:default]
    end

    private

    def previous_integration_scheme(address, backup)
      saved = JSON.parse(backup)
      return unless saved.is_a?(Hash)

      binding = saved['binding']
      values = saved['values']
      return unless binding.is_a?(Hash) && binding['destination'] && values.is_a?(Hash)

      value = resolve_setting(DEFINITIONS.fetch(address), stored_values: values).value
      confirmed_restore_scheme(address, value, binding)
    rescue JSON::ParserError
      nil
    end

    def confirmed_restore_scheme(address, value, binding)
      effective = Destinations.effective_url(address, value, binding)
      return unless Destinations.identity(address, effective) == binding['destination']

      Destinations.parse(address, effective).scheme
    end

    def change_setting(key, revision:, deleting: false, &block)
      return change_integration_setting(key, revision:, deleting:, &block) unless SESSION_LIMIT_KEYS.include?(key)

      Setting.db.transaction(mode: :immediate) do
        yield
        session_limits
      end
    end

    def encrypt_replacements(replacements)
      replacements.to_h { |key, value| [key.to_s, canonical_database_value(DEFINITIONS.fetch(key), value)] }
    end

    def decrypt_integration_rows(address, rows)
      plaintext = rows.dup
      Destinations::CREDENTIALS.fetch(address).each do |key|
        name = key.to_s
        next unless rows.key?(name) && !environment_managed?(key)

        plaintext[name] = encryption.decrypt(name, rows.fetch(name))
      end
      plaintext
    end

    def change_integration_setting(key, revision:, deleting: false) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength,Metrics/CyclomaticComplexity
      address_key = Destinations.address_key(key)
      return yield unless address_key

      IntegrationSynchronization.update(address_key) do |running_revision|
        watch_connection = running_revision && (key == address_key || Destinations::CREDENTIALS.fetch(address_key).include?(key))
        Setting.db.transaction(mode: :immediate) do
          check_integration_revision!(address_key, revision) unless revision.nil?
          previous = effective_connection_value(address_key, key) if watch_connection
          binding, had_credentials = binding_before_write(address_key)
          yield
          update_integration_binding(address_key, key, binding, had_credentials:, deleting:)
          [nil, watch_connection && previous != effective_connection_value(address_key, key)]
        end
      end
    rescue IntegrationError => e
      raise ValidationError, IntegrationError.describe(e), cause: nil
    end

    def effective_connection_value(address, key)
      definition = DEFINITIONS.fetch(key)
      value = resolve_setting(definition).value
      return value unless key == address

      Destinations.identity(address, Destinations.effective_url(address, value, binding_record(address)))
    rescue ConfigurationError
      # A lost encryption key must not prevent clearing an unreadable credential.
      Setting[name: definition.fetch(:name)]&.value
    end

    def binding_before_write(address)
      if credentials_present?(address)
        value = resolve_setting(DEFINITIONS.fetch(address)).value
        [existing_binding(address, value), true]
      else
        [binding_record(address), false]
      end
    end

    def update_integration_binding(address, key, binding, had_credentials:, deleting:)
      if !credentials_present?(address)
        binding = {}
      elsif key == address || (Destinations::CREDENTIALS.fetch(address).include?(key) && !deleting)
        binding = validate_settings_destination(address, binding, had_credentials:)
      end
      write_binding(address, binding)
    end

    def validate_settings_destination(address, binding, had_credentials:)
      value = resolve_setting(DEFINITIONS.fetch(address)).value
      effective = Destinations.effective_url(address, value, binding)
      identity = Destinations.identity(address, effective)
      return binding unless identity
      return { 'destination' => identity } unless had_credentials
      return binding if binding['destination'] == identity

      Destinations.confirmation_required!(address)
    end

    def credentials_present?(address)
      Destinations::CREDENTIALS.fetch(address).any? do |key|
        environment_managed?(key) || database_value_present?(key)
      end
    end

    def existing_binding(address, value, binding = binding_record(address))
      return binding if binding['destination']

      configured = Destinations.identity(address, value)
      saved = Setting[name: address.to_s]&.value
      return binding unless configured && configured == Destinations.identity(address, saved)

      legacy = Destinations.identity(address, Destinations.legacy_url(address, saved))
      binding.merge('destination' => legacy, 'legacy_address' => configured)
    end

    def binding_record(address)
      Destinations.record(Setting[name: Destinations.binding_key(address)]&.value)
    end

    def write_binding(address, binding)
      return if binding.empty? && !Setting[name: Destinations.binding_key(address)]

      replace_row(Destinations.binding_key(address), JSON.generate(binding.merge('revision' => SecureRandom.hex(16))))
    end

    def revision_names(address)
      [address.to_s, *Destinations::OPTIONS.fetch(address).map(&:to_s), Destinations.binding_key(address)]
    end

    def integration_override_names(address)
      [address, *Destinations::CREDENTIALS.fetch(address)].map(&:to_s)
    end

    def replace_row(name, value)
      if value.nil?
        Setting.where(name:).delete
      else
        Setting.dataset.insert_conflict(target: :name, update: { value: }).insert(name:, value:)
      end
    end

    def write_definition(key)
      DEFINITIONS.fetch(key) { raise ValidationError, 'Unsupported setting key.', cause: nil }
    end

    def resolve_setting(definition, include_secret: true, stored_values: nil)
      value, source, environment_name, env_override = selected_value(definition, include_secret:, stored_values:)
      value = normalize_value(definition, value)
      Resolution.new(value: value.freeze, source: source, environment_name:, input_type: definition[:write],
                     environment_override: env_override, secret: definition.fetch(:secret, false))
    end

    def normalize_value(definition, value)
      case definition[:read]
      when :loop_frequency then self.class.validate_loop_frequency(value)
      when :required_attempts then self.class.validate_required_attempts(value)
      when :downcase then value&.then { |text| text.to_s.downcase }
      when :tls_verification then value.to_s.strip.downcase(:ascii) != 'false'
      when :session_limit then SettingsValidation.canonical_value(definition, value).to_i
      else value
      end
    end

    def selected_value(definition, include_secret:, stored_values:)
      include_value = include_secret || !definition[:secret]
      environment = environment_selection(definition, include_value: include_value)
      return environment if environment

      database = database_selection(definition, include_value: include_value, stored_values: stored_values)
      return database if database

      # Blank placeholders permit DB overrides but retain their legacy behavior without an override.
      if definition[:preserve_blank]
        legacy_blank = environment_selection(definition, include_blank: true, include_value: include_value)
      end
      legacy_blank || [definition.fetch(:default), :default, nil, false]
    end

    def environment_selection(definition, include_blank: false, include_value: true)
      name = definition.fetch(:environment).find do |environment_name|
        @environment.key?(environment_name) &&
          (include_blank || !definition[:blank_is_absent] || !@environment[environment_name].to_s.strip.empty?)
      end
      [include_value ? @environment[name] : nil, :environment, name, !include_blank] if name
    end

    def database_selection(definition, include_value:, stored_values:)
      name = definition.fetch(:name)
      if stored_values
        [include_value ? stored_values[name] : nil, :database, nil, false] if stored_values.key?(name)
      elsif include_value
        setting = Setting[name: name]
        [database_value(definition, setting), :database, nil, false] if setting
      elsif !Setting.where(name: name).empty?
        [nil, :database, nil, false]
      end
    end

    def database_value(definition, setting)
      definition[:secret] ? encryption.decrypt(definition.fetch(:name), setting.value) : setting.value
    end

    def canonical_database_value(definition, value)
      canonical = SettingsValidation.canonical_value(definition, value)
      return canonical unless definition[:secret]

      encryption.encrypt(definition.fetch(:name), canonical) { encrypted_credentials_present? }
    end

    def encrypted_credentials_present?
      return true if Setting.where(name: SECRET_NAMES).any?

      names = Destinations::CREDENTIALS.keys.map { |address| Destinations.previous_key(address) }
      Setting.where(name: names).select_map(:value).any? do |value|
        (JSON.parse(value).fetch('values').keys & SECRET_NAMES).any?
      end
    end

    def persist(definition, value)
      Setting.dataset.insert_conflict(target: :name, update: { value: value })
             .insert(name: definition.fetch(:name), value: value)
    rescue Sequel::DatabaseError
      raise unless definition[:secret]

      raise ConfigurationError, 'Database credential could not be stored.', cause: nil
    end

    def encryption
      @encryption ||= SettingsEncryption.new(key_path: @encryption_key_path)
    end
  end
end
