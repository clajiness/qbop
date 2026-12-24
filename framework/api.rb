require_relative '../service/port_source'
require_relative '../service/synchronization_configuration'
require_relative '../service/synchronization_health'

require_relative '../service/opnsense'
require_relative '../service/proton_wireguard'
require_relative '../service/proton_wireguard_rotation'

module Framework
  # This class defines an API using the Grape framework.
  # It sets the response format to JSON and prefixes all routes with '/api'.
  class API < Grape::API # rubocop:disable Metrics/ClassLength
    WIREGUARD_IMPORT_UNAVAILABLE =
      'proton wireguard import is unavailable because opnsense integration is disabled.'.freeze

    format :json
    prefix :api

    helpers do # rubocop:disable Metrics/BlockLength
      def authenticate_api_key!
        authorization = headers['Authorization']
        token = authorization&.match(/\ABearer[ \t]+(\S+)\z/i)&.captures&.first
        api_key = ApiKey.authenticate(token)
        error!({ 'error' => 'unauthorized' }, 401, 'WWW-Authenticate' => 'Bearer realm="qbop"') unless api_key

        # Grape handles automatic OPTIONS and method rejection without executing a route.
        return if env.key?(Grape::Env::GRAPE_ALLOWED_METHODS) || api_key.allows?(route_setting(:api_key_scope))

        error!({ 'error' => 'insufficient scope' }, 403)
      end

      def require_wireguard_import_available!
        return unless Service::Helpers.new.true?(Service::Settings.new.value(:opnsense_skip))

        error!({ 'error' => WIREGUARD_IMPORT_UNAVAILABLE }, 503)
      end

      def synchronization_configuration
        @synchronization_settings ||= Service::Settings.new
        @synchronization_configuration ||= Service::SynchronizationConfiguration.current(@synchronization_settings)
      end

      def synchronization_pending_metadata
        current = synchronization_configuration
        configured = Service::SynchronizationConfiguration.resolve(@synchronization_settings)
        return {} unless current.source_or_skip_changed?(configured)

        { 'configured_port_source' => configured.port_source, 'restart_required' => true }
      end

      def integration_tls_verification(settings)
        running = Service::IntegrationSynchronization.running_tls_verification
        { gluetun_ssl_verify: :gluetun_ssl_verify, opn_ssl_verify: :opnsense_ssl_verify,
          qbit_ssl_verify: :qbit_ssl_verify }.transform_values do |key|
          { configured: settings.value(key), running: running[key] }
        end
      end

      def derive_wireguard_public_key! # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
        if request.GET.keys.intersect?(%w[private_key private-key])
          error!({ 'error' => 'private_key must be provided in the JSON request body' }, 422)
        end

        private_key = request.POST['private_key']
        private_key = private_key.strip if private_key.is_a?(String)
        error!({ 'error' => 'private_key is required' }, 422) if private_key.nil? || private_key == ''
        unless Service::ProtonWireguard.valid_key?(private_key)
          error!({ 'error' => 'private_key is not a valid wireguard key' }, 422)
        end

        public_key = Service::Helpers.new.generate_wg_public_key(private_key)
        return public_key if Service::ProtonWireguard.valid_key?(public_key)

        error!({ 'error' => 'could not derive wireguard public key' }, 422)
      end
    end

    before { authenticate_api_key! }

    route_setting :api_key_scope, 'read'
    get '/stats' do # rubocop:disable Metrics/BlockLength
      helpers = Service::Helpers.new
      stats = Stat.by_source_name

      config = synchronization_configuration
      port_source = config.port_source
      @port_stats = stats[port_source]
      opnsense = Service::SynchronizationConfiguration.opnsense_status_source(@synchronization_settings)
      @opn_stats = opnsense&.opnsense_status_stat
      @qbit_stats = stats['qbit']

      { 'port_source' => port_source,
        'stats' => {
          'protonvpn' => {
            'current_port': @port_stats&.current_port,
            'last_changed': @port_stats&.updated_at,
            'last_checked': @port_stats&.last_checked,
            'delta': helpers.time_delta(@port_stats&.last_checked, @port_stats&.updated_at),
            'connected': helpers.connected_to_service?(@port_stats&.last_checked, loop_frequency: config.loop_freq)
          },
          'opnsense' => {
            'current_port': @opn_stats&.current_port || 0,
            'last_changed': @opn_stats&.updated_at,
            'last_checked': @opn_stats&.last_checked,
            'delta': helpers.time_delta(@opn_stats&.last_checked, @opn_stats&.updated_at),
            'connected': helpers.connected_to_service?(@opn_stats&.last_checked, loop_frequency: config.loop_freq)
          },
          'qbit' => {
            'current_port': @qbit_stats.current_port,
            'last_changed': @qbit_stats.updated_at,
            'last_checked': @qbit_stats.last_checked,
            'delta': helpers.time_delta(@qbit_stats.last_checked, @qbit_stats.updated_at),
            'connected': helpers.connected_to_service?(@qbit_stats.last_checked, loop_frequency: config.loop_freq)
          }
        },
        'records' => {
          'longest_time_on_same_port' => {
            'proton': @port_stats&.same_port,
            'opnsense': stats['opnsense']&.same_port || 0,
            'qbit': @qbit_stats.same_port
          }
        } }.merge(synchronization_pending_metadata)
    end

    route_setting :api_key_scope, 'wireguard'
    post '/tools/pubkey' do
      status 200
      {
        'public_key' => derive_wireguard_public_key!
      }
    end

    route_setting :api_key_scope, 'wireguard'
    get '/tools/wireguard-targets' do
      require_wireguard_import_available!
      config, revision = Service::Helpers.new.wireguard_connection
      targets = Service::Opnsense.new(config).wireguard_targets

      { 'wireguard_targets' => targets, 'destination_revision' => revision }
    rescue Service::IntegrationError => e
      error!({ 'error' => Service::IntegrationError.describe(e) }, 422)
    end

    route_setting :api_key_scope, 'wireguard'
    post '/tools/wireguard-import' do
      error!({ 'error' => 'config must be provided in the request body' }, 422) if request.GET.key?('config')

      input = request.POST
      helpers = Service::Helpers.new
      result = helpers.with_wireguard_config(expected_revision: input['destination_revision'].to_s) do |config|
        wireguard = Service::ProtonWireguard.new.import(input['config'])
        Service::ProtonWireguardRotation.new(config).rotate(
          wireguard,
          instance_uuid: input['instance_uuid'].to_s.strip,
          peer_uuid: input['peer_uuid'].to_s.strip,
          rename_peer: helpers.true?(input['rename_peer'])
        ) { Source[name: 'opnsense']&.invalidate_opnsense_acknowledgment }
      end

      status 200
      { 'wireguard_import' => result }
    rescue Service::IntegrationDestinations::Disabled
      error!({ 'error' => WIREGUARD_IMPORT_UNAVAILABLE }, 503)
    rescue Service::ProtonWireguardRotation::Busy, Service::IntegrationSynchronization::Busy,
           Service::IntegrationDestinations::StaleRevision => e
      error!({ 'error' => Service::IntegrationError.describe(e) }, 409)
    rescue Service::IntegrationError => e
      error!({ 'error' => Service::IntegrationError.describe(e) }, 422)
    end

    route_setting :api_key_scope, 'read'
    get '/tools/public-ip' do
      helpers = Service::Helpers.new
      service = params['service']&.strip&.downcase
      public_ip = helpers.get_public_ip(service)&.strip

      if public_ip == 'unknown provider'
        {
          'service' => service,
          'public_ip' => 'Unknown provider - Please use Akamai, Cloudflare, Google, or OpenDNS'
        }
      else
        {
          'service' => service,
          'public_ip' => public_ip
        }
      end
    end

    route_setting :api_key_scope, 'read'
    get '/logs' do
      helpers = Service::Helpers.new

      log_line_count = helpers.validate_log_lines(params['lines'])
      log_direction = helpers.format_log_direction(
        params['direction'],
        default_reverse: helpers.true?(Service::Settings.new.value(:log_reverse))
      )
      log_lines = helpers.log_lines_to_a(log_line_count, log_direction == 'desc')

      { 'log_lines' => log_lines.map(&:strip) }
    end

    route_setting :api_key_scope, 'read'
    get '/history' do # rubocop:disable Metrics/BlockLength
      helpers = Service::Helpers.new
      page = helpers.validate_page(params['page'])
      per_page = helpers.validate_history_page_size(params['per_page'])
      pagination = PortTransition.paginate(page: page, per_page: per_page)

      history = pagination.records.map do |transition|
        {
          'id' => transition.id,
          'source' => transition.source_name,
          'previous_port' => transition.previous_port,
          'new_port' => transition.new_port,
          'detected_at' => transition.detected_at,
          'opnsense' => {
            'status' => transition.sync_status('opnsense'),
            'synced_at' => transition.opnsense_synced_at
          },
          'qbit' => {
            'status' => transition.sync_status('qbit'),
            'synced_at' => transition.qbit_synced_at
          }
        }
      end

      { 'history' => history,
        'pagination' => {
          'total_records' => pagination.total_records,
          'current_page' => pagination.current_page,
          'per_page' => pagination.per_page,
          'total_pages' => pagination.total_pages,
          'from' => pagination.from,
          'to' => pagination.to
        } }
    end

    # Keep legacy env_variables representations for fields that report raw ENV values.
    route_setting :api_key_scope, 'read'
    get '/about' do # rubocop:disable Metrics/BlockLength
      helpers = Service::Helpers.new
      settings = Service::Settings.new
      tls = integration_tls_verification(settings)

      { 'about' => {
          app_version: helpers.app_version,
          commit_sha: helpers.commit_sha,
          build_date: helpers.build_date,
          schema_version: helpers.get_db_version,
          ruby_version: "#{RUBY_VERSION} (p#{RUBY_PATCHLEVEL})",
          start_time: Framework::Uptime.started_at,
          uptime: Framework::Uptime.uptime_seconds.to_i
        },
        'tls_verification' => tls,
        'env_variables' => {
          **Service::Settings::DIAGNOSTIC_MASKS,
          **tls.transform_values { |mode| mode[:running].nil? ? mode[:configured] : mode[:running] },
          'ui_mode': ENV['UI_MODE'],
          'loop_freq': settings.value(:loop_freq),
          'required_attempts': ENV['REQUIRED_ATTEMPTS'],
          'log_lines': ENV['LOG_LINES'],
          'log_reverse': helpers.true?(ENV['LOG_REVERSE']),
          'log_to_stdout': helpers.true?(ENV['LOG_TO_STDOUT']),
          'port_source': Service::SynchronizationConfiguration.configured_port_source(
            port_source: settings.value(:port_source)
          ),
          'gluetun_addr': helpers.redact_url_credentials(settings.value(:gluetun_addr)),
          'proton_gateway': settings.value(:proton_gateway),
          'opn_skip': helpers.true?(ENV['OPN_SKIP']),
          'opn_interface_addr': helpers.redact_url_credentials(ENV['OPN_INTERFACE_ADDR']),
          'opn_alias_name': settings.value(:opnsense_alias_name),
          'opn_proton_alias_name': ENV['OPN_PROTON_ALIAS_NAME'],
          'qbit_skip': helpers.true?(ENV['QBIT_SKIP']),
          'qbit_addr': helpers.redact_url_credentials(ENV['QBIT_ADDR'])
        } }
    end

    route_setting :api_key_scope, 'read'
    get '/health' do
      config = synchronization_configuration
      worker, health = Service::SynchronizationHealth::INSTANCE.status(config)
      if health['opnsense'] == 200 &&
         !Service::SynchronizationConfiguration.opnsense_status_source(@synchronization_settings)
        health['opnsense'] = 503
      end
      status health.value?(503) ? 503 : 200

      { 'port_source' => config.port_source, 'worker' => worker.to_s, 'health' => health }
        .merge(synchronization_pending_metadata)
    end

    route_setting :api_key_scope, 'read'
    get '/notifications' do
      notification = Notification[name: 'update_available']

      { 'notifications' => {
        'name' => 'update_available',
        'info' => notification&.info,
        'active' => notification&.active || false
      } }
    end
  end
end
