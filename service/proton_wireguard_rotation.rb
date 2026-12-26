require_relative 'helpers'
require_relative 'integration_error'
require_relative 'opnsense'
require_relative 'proton_wireguard'

module Service
  # Safely rotates an existing OPNsense WireGuard instance and peer.
  class ProtonWireguardRotation # rubocop:disable Metrics/ClassLength
    LOCK_PATH = File.expand_path('../data/wireguard-import.lock', __dir__)
    INSTANCE_FIELDS = %w[pubkey privkey tunneladdress].freeze
    PEER_FIELDS = %w[name pubkey tunneladdress serveraddress serverport].freeze
    ADDRESS_FAMILY_NAMES = { 4 => 'IPv4', 6 => 'IPv6' }.freeze

    class Error < IntegrationError; end
    class Busy < Error; end

    def initialize(config, opnsense: Service::Opnsense.new(config), lock_path: LOCK_PATH)
      @opnsense = opnsense
      @lock_path = lock_path
    end

    def validate_request(instance_uuid:, peer_uuid:)
      @opnsense.validate_wireguard_config
      {
        instance_uuid: validate_uuid(instance_uuid, 'instance'),
        peer_uuid: validate_uuid(peer_uuid, 'peer')
      }
    rescue Service::Opnsense::WireguardImportError => e
      raise Error.safe(IntegrationError.describe(e)), cause: nil
    end

    def rotate(wireguard, instance_uuid:, peer_uuid:, rename_peer: false, &before_changes)
      peer_name = requested_peer_name(wireguard, rename_peer)
      selection = validate_request(instance_uuid: instance_uuid, peer_uuid: peer_uuid)
      with_lock { perform_rotation(wireguard, peer_name: peer_name, **selection, &before_changes) }
    end

    private

    def perform_rotation(wireguard, instance_uuid:, peer_uuid:, peer_name:) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
      state = { instance_uuid: instance_uuid, peer_uuid: peer_uuid }
      completed = false
      rollback_attempted = false

      begin
        prepare_rotation(state)
        prepare_address_policy(state, wireguard)
        yield if block_given?
        set_instance_enabled(state, false)
        @opnsense.reconfigure_wireguard
        verify_instance_stopped(state)
        update_peer(state, wireguard.fetch(:peer), peer_name)
        update_instance(state, wireguard.fetch(:instance))
        @opnsense.reconfigure_wireguard
        set_instance_enabled(state, true)
        @opnsense.reconfigure_wireguard
        verify_instance_active(
          state,
          instance_public_key: wireguard.fetch(:instance).fetch(:public_key),
          peer_public_key: wireguard.fetch(:peer).fetch(:public_key),
          state_label: 'imported'
        )
        completed = true

        { instance_name: state[:instance_name], peer_name: peer_name || state[:peer_name] }
      rescue StandardError => e
        rollback_required = rotation_changed?(state)
        rollback_attempted = true
        raise rotation_error(e, rollback_required, rollback(state)), cause: nil
      ensure
        # Thread termination still runs ensure; restore state if the request thread is interrupted.
        rollback(state) unless completed || rollback_attempted
      end
    end

    def prepare_rotation(state) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
      instance = @opnsense.wireguard_instance(state[:instance_uuid])
      peer = @opnsense.wireguard_peer(state[:peer_uuid])
      state[:instance_name] = instance['name'].to_s
      state[:peer_name] = peer['name'].to_s
      state[:interface] = instance['interface'].to_s
      raise Error.safe('opnsense did not return the instance interface') if state[:interface].empty?

      state[:original_enabled] = enabled?(instance['enabled'])
      raise Error.safe('instance must be enabled before import') unless state[:original_enabled]
      raise Error.safe('peer must be enabled before import') unless enabled?(peer['enabled'])

      instance_peers = selected_values(instance['peers'])
      state[:current_enabled] = state[:original_enabled]
      peer_instances = selected_values(peer['servers'])
      unless instance_peers == [state[:peer_uuid]] && peer_instances == [state[:instance_uuid]]
        raise Error.safe('the selected wireguard instance and peer must be dedicated to each other.')
      end

      original_instance = normalized_fields(instance, INSTANCE_FIELDS)
      original_peer = normalized_fields(peer, PEER_FIELDS).merge('servers' => state[:instance_uuid])
      validate_peer_restore(original_peer)
      state[:original_instance_public_key] = original_runtime_public_key(original_instance)
      state[:original_instance] = original_instance
      state[:original_peer] = original_peer
    end

    def validate_peer_restore(peer)
      name, public_key, address, port = peer.values_at('name', 'pubkey', 'serveraddress', 'serverport')
      invalid_rollback_field!('peer name') unless ProtonWireguard::OPNSENSE_PEER_NAME.match?(name)
      invalid_rollback_field!('peer public key') unless ProtonWireguard.valid_key?(public_key)
      unless address.empty? || ProtonWireguard.valid_endpoint_address?(address)
        invalid_rollback_field!('peer endpoint address')
      end
      invalid_rollback_field!('peer endpoint port') unless valid_optional_port?(port)
    end

    def valid_optional_port?(port)
      port.empty? || (port.match?(/\A[1-9][0-9]{0,4}\z/) && port.to_i <= 65_535)
    end

    def original_runtime_public_key(instance)
      public_key, private_key = instance.values_at('pubkey', 'privkey')
      invalid_rollback_field!('instance private key') unless ProtonWireguard.valid_key?(private_key)

      # OPNsense allows an empty stored public key. WireGuard derives its runtime key from the private key.
      public_key = Service::Helpers.new.generate_wg_public_key(private_key) if public_key.empty?
      invalid_rollback_field!('instance public key') unless ProtonWireguard.valid_key?(public_key)

      public_key
    end

    def invalid_rollback_field!(field)
      raise Error.safe("opnsense did not return a complete wireguard rollback snapshot (invalid #{field})")
    end

    def prepare_address_policy(state, wireguard)
      state[:instance_tunnel_addresses] = addresses_for_existing_families(
        wireguard.fetch(:instance).fetch(:tunnel_addresses),
        state.fetch(:original_instance).fetch('tunneladdress'),
        'instance tunnel addresses', allow_empty: true
      )
      state[:peer_allowed_ips] = addresses_for_existing_families(
        wireguard.fetch(:peer).fetch(:allowed_ips),
        state.fetch(:original_peer).fetch('tunneladdress'),
        'peer allowed IPs'
      )
    end

    # Mark writes before sending them because OPNsense may save a request whose response is lost.
    def update_peer(state, peer, peer_name)
      state[:peer_updated] = true
      payload = {
        'pubkey' => peer.fetch(:public_key),
        'tunneladdress' => opnsense_list(state.fetch(:peer_allowed_ips)),
        'serveraddress' => peer.fetch(:endpoint_address),
        'serverport' => peer.fetch(:endpoint_port).to_s,
        'servers' => state.fetch(:original_peer).fetch('servers')
      }
      payload['name'] = peer_name if peer_name
      @opnsense.save_wireguard_peer(state[:peer_uuid], payload)
    end

    def requested_peer_name(wireguard, rename_peer)
      return unless rename_peer

      metadata = wireguard.fetch(:metadata, {})
      Service::ProtonWireguard.peer_name_for(metadata[:proton_server_identifier])
    rescue Service::ProtonWireguard::ImportError => e
      raise Error.safe(IntegrationError.describe(e)), cause: nil
    end

    def update_instance(state, instance)
      state[:instance_updated] = true
      payload = {
        'pubkey' => instance.fetch(:public_key),
        'privkey' => instance.fetch(:private_key),
        'tunneladdress' => opnsense_list(state.fetch(:instance_tunnel_addresses))
      }
      @opnsense.save_wireguard_instance(state[:instance_uuid], payload)
    end

    def addresses_for_existing_families(imported_value, existing_value, subject, allow_empty: false)
      return '' if allow_empty && existing_value.empty?

      imported = addresses_with_families(imported_value, "proton #{subject}")
      required_families = addresses_with_families(
        existing_value, "adopted opnsense #{subject}"
      ).map(&:last).uniq
      validate_required_families(imported, required_families, subject)

      imported.select { |_address, family| required_families.include?(family) }.map(&:first).join(', ')
    end

    def validate_required_families(imported, required_families, subject)
      missing_families = required_families - imported.map(&:last)
      return if missing_families.empty?

      missing = missing_families.map { |family| ADDRESS_FAMILY_NAMES.fetch(family) }.join(' and ')
      raise Error.safe("proton configuration is missing #{missing} required by the adopted opnsense #{subject}")
    end

    def addresses_with_families(value, subject)
      addresses = value.split(',', -1).map(&:strip)
      raise Error.safe("#{subject} did not contain any addresses") if addresses.empty?

      addresses.map do |address|
        cidr = address.match(%r{\A([0-9a-f:.]+)/([0-9]+)\z}i)
        raise IPAddr::InvalidAddressError unless cidr

        [address, IPAddr.new("#{cidr[1]}/#{cidr[2].to_i}").ipv4? ? 4 : 6]
      end
    rescue IPAddr::InvalidAddressError
      raise Error.safe("#{subject} contains an invalid address"), cause: nil
    end

    def set_instance_enabled(state, enabled)
      state[:current_enabled] = enabled
      @opnsense.save_wireguard_instance(state[:instance_uuid], 'enabled' => enabled ? '1' : '0')
    end

    def rollback(state)
      return [] unless rotation_changed?(state)

      errors = []
      return errors if objects_changed?(state) &&
                       state[:current_enabled] &&
                       !disable_for_rollback(state, errors)

      restore_configuration(state, errors)
      restore_enabled_state(state, errors)
      rollback_action(errors, 'original enabled state apply') { @opnsense.reconfigure_wireguard }
      verify_restored_runtime(state, errors)
      errors
    end

    def restore_configuration(state, errors)
      return unless objects_changed?(state)

      restore_peer(state, errors) if state[:peer_updated]
      restore_instance(state, errors) if state[:instance_updated]
      rollback_action(errors, 'restored configuration apply') { @opnsense.reconfigure_wireguard }
    end

    def restore_enabled_state(state, errors)
      return if state[:current_enabled] == state[:original_enabled]

      rollback_action(errors, 'original enabled state restore') do
        set_instance_enabled(state, state[:original_enabled])
      end
    end

    def rotation_changed?(state)
      objects_changed?(state) ||
        (state.key?(:current_enabled) && state[:current_enabled] != state[:original_enabled])
    end

    def objects_changed?(state)
      state[:peer_updated] || state[:instance_updated]
    end

    def disable_for_rollback(state, errors)
      rollback_action(errors, 'instance disable') { set_instance_enabled(state, false) }
      rollback_action(errors, 'disabled state apply') { @opnsense.reconfigure_wireguard }
      rollback_action(errors, 'disabled state verification') { verify_instance_stopped(state) }
    end

    def restore_peer(state, errors)
      rollback_action(errors, 'peer restore') do
        @opnsense.save_wireguard_peer(state[:peer_uuid], state[:original_peer])
      end
    end

    def restore_instance(state, errors)
      rollback_action(errors, 'instance restore') do
        @opnsense.save_wireguard_instance(state[:instance_uuid], state[:original_instance])
      end
    end

    def rollback_action(errors, label)
      yield
      true
    rescue StandardError => e
      errors << "#{label} failed (#{IntegrationError.describe(e)})"
      false
    end

    def verify_instance_stopped(state)
      active = @opnsense.wireguard_runtime.any? { |record| record['if'].to_s == state[:interface] }
      return unless active

      raise Error.safe('opnsense wireguard instance is still active after disable/apply')
    end

    def verify_instance_active(state, instance_public_key:, peer_public_key:, state_label:)
      records = @opnsense.wireguard_runtime.select { |record| record['if'].to_s == state[:interface] }
      instance_active = runtime_key_present?(records, 'interface', instance_public_key)
      peer_active = runtime_key_present?(records, 'peer', peer_public_key)
      return if instance_active && peer_active

      raise Error.safe("opnsense wireguard instance is not active with the #{state_label} keys")
    end

    def runtime_key_present?(records, type, public_key)
      records.any? { |record| record['type'] == type && record['public-key'].to_s == public_key }
    end

    def verify_restored_runtime(state, errors)
      rollback_action(errors, 'original runtime state verification') do
        verify_instance_active(
          state,
          instance_public_key: state.fetch(:original_instance_public_key),
          peer_public_key: state.fetch(:original_peer).fetch('pubkey'),
          state_label: 'restored'
        )
      end
    end

    def rotation_error(error, rollback_required, rollback_errors)
      message = "opnsense wireguard rotation failed: #{IntegrationError.describe(error)}"
      Error.safe("#{message}#{rollback_status(rollback_required, rollback_errors)}")
    end

    def rollback_status(rollback_required, rollback_errors)
      return "; rollback incomplete: #{rollback_errors.join('; ')}" if rollback_errors.any?
      return '; rollback completed' if rollback_required

      ''
    end

    def with_lock
      File.open(@lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        acquired = lock.flock(File::LOCK_EX | File::LOCK_NB)
        raise Busy.safe('another opnsense wireguard rotation is already in progress') unless acquired

        yield
      end
    rescue SystemCallError
      raise Error.safe('could not secure the opnsense wireguard rotation lock'), cause: nil
    end

    def validate_uuid(uuid, label)
      value = uuid.to_s
      return value.downcase if value.match?(Service::Opnsense::OPN_UUID)

      raise Error.safe("#{label} selection is invalid")
    end

    def normalized_fields(record, fields)
      fields.to_h do |field|
        invalid_rollback_field!(field) unless record.key?(field)

        [field, normalize_restore_value(field, record.fetch(field))]
      end
    end

    def normalize_restore_value(field, value)
      return '' if value.nil?
      return normalize_restore_networks(value) if field == 'tunneladdress'
      return value.to_s if field == 'serverport' && value.is_a?(Integer)
      return value if value.is_a?(String)

      invalid_rollback_field!(field)
    end

    def normalize_restore_networks(value)
      if value.is_a?(Hash)
        unless value.values.all? { |entry| entry.is_a?(Hash) && [0, 1, '0', '1'].include?(entry['selected']) }
          invalid_rollback_field!('tunneladdress')
        end

        value = selected_values(value).join(',')
      end
      invalid_rollback_field!('tunneladdress') unless value.is_a?(String)

      value.split(',', -1).map(&:strip).join(',')
    end

    def selected_values(value)
      return value.to_s.split(',').map(&:strip).reject(&:empty?) unless value.is_a?(Hash)

      value.filter_map do |key, details|
        key if details.is_a?(Hash) && details['selected'].to_i == 1
      end
    end

    def enabled?(value)
      %w[1 true checked on enabled].include?(value.to_s.downcase)
    end

    def opnsense_list(value)
      value.to_s.split(',').map(&:strip).reject(&:empty?).join(',')
    end
  end
end
