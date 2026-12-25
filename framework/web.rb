require_relative '../service/port_source'
require_relative 'authentication_config'
require_relative 'event_stream'
require_relative '../service/integration_migration'
require_relative '../service/opnsense'
require_relative '../service/proton_wireguard'
require_relative '../service/proton_wireguard_rotation'
require_relative '../service/settings_presentation'
require_relative '../service/synchronization_configuration'

module Framework
  # The Web class is a Sinatra application that provides qbop's web UI routes.
  class Web < Sinatra::Application # rubocop:disable Metrics/ClassLength
    mime_type :webmanifest, 'application/manifest+json'

    WIREGUARD_IMPORT_UNAVAILABLE = 'proton wireguard import requires opnsense integration.'.freeze
    SETTINGS_VALUE_UNAVAILABLE = Object.new.freeze
    private_constant :SETTINGS_VALUE_UNAVAILABLE

    before do
      unless public_asset_request? || public_authentication_request? || !web_auth_enabled?
        authentication = request.env.fetch('rodauth')
        DB[:accounts].count.zero? ? redirect('/setup') : authentication.require_authentication
      end

      if request.post? && csrf_mutation_request?
        authentication = request.env.fetch('rodauth')
        halt 403 unless authentication.scope.valid_csrf?
      end

      update = Notification.select(:info, :active).where(name: 'update_available').first
      @recent_tag = update&.info
      @update_available = Service::Helpers.new.release_build? && (update&.active || false)
    end

    get '/' do
      @live_updates = true
      load_status
      erb :index
    end

    get '/partials/status' do
      load_status
      erb :_status, layout: false
    end

    get '/events' do
      content_type 'text/event-stream'
      headers 'Cache-Control' => 'no-cache', 'X-Accel-Buffering' => 'no'
      session_check = request.env['qbop.session_check']
      halt 200, EventStream::SESSION_ENDED if web_auth_enabled? && !session_check.respond_to?(:call)

      halt 200 if request.head?

      subscriber = Events.subscribe
      halt 503, { 'Retry-After' => '3' }, 'Live updates are busy; reconnect shortly.' unless subscriber

      body EventStream.new(subscriber, session_check: session_check)
    end

    get '/api-docs' do
      erb :api_docs
    end

    get '/api-keys' do
      @new_api_key = request.session.delete(:new_api_key)
      @api_key_error = request.session.delete(:api_key_error)
      request.env['qbop.record_activity'] = false if @api_key_error
      @api_keys = ApiKey.reverse_order(:created_at, :id).all

      erb :api_keys
    end

    get '/settings' do
      @settings_page = true
      @settings_notice = request.session.delete(:settings_notice)
      @settings_error = request.session.delete(:settings_error)
      request.env['qbop.record_activity'] = false if @settings_error
      @running_tls_verification = Service::IntegrationSynchronization.running_tls_verification
      Setting.db.transaction do
        @settings_sections = settings_presentation.sections
        @integration_revisions = settings_service.integration_revisions
        @previous_integrations = settings_service.previous_integrations
      end

      erb :settings
    end

    post '/settings/:key' do
      entry = settings_entry
      if entry.environment_override?
        request.session[:settings_error] = "#{entry.label} is managed by environment and cannot be edited here."
        redirect '/settings', 303
      end

      if entry.redacted_url? && params['value'].to_s.strip.empty?
        settings_service.check_integration_revision!(entry.key, settings_revision(entry))
        request.session[:settings_notice] = "#{entry.label} unchanged."
      else
        changed = settings_effective_value_changed?(entry) do
          settings_service.set(entry.key, params['value'], revision: settings_revision(entry))
        end
        request.session[:settings_notice] = settings_success_message(entry, 'saved', changed: changed)
      end
      activity_succeeded!
      redirect '/settings', 303
    rescue Service::Settings::ValidationError, Service::IntegrationDestinations::StaleRevision => e
      request.session[:settings_error] = e.message
      redirect '/settings', 303
    rescue Service::Settings::ConfigurationError
      request.session[:settings_error] = 'Credential could not be saved. Check the qbop configuration and try again.'
      redirect '/settings', 303
    end

    post '/settings/:key/delete' do
      entry = settings_entry
      halt 404, 'No qbop override is stored for this setting.' unless entry.database_value_present?

      changed = settings_effective_value_changed?(entry) do
        settings_service.delete(entry.key, revision: settings_revision(entry))
      end
      request.session[:settings_notice] = settings_success_message(entry, 'cleared', changed: changed)
      activity_succeeded!
      redirect '/settings', 303
    rescue Service::Settings::ValidationError => e
      request.session[:settings_error] = e.message
      redirect '/settings', 303
    end

    post '/settings/integrations/:address' do
      address = integration_address_key
      revision = params['destination_revision'].to_s
      unless params['confirm_destination'] == 'yes'
        raise Service::Settings::ValidationError, 'Confirm the integration destination to continue.'
      end

      request.session[:settings_notice] = change_integration(address, revision)
      activity_succeeded!
      redirect '/settings', 303
    rescue Service::Settings::ValidationError, Service::IntegrationError => e
      request.session[:settings_error] = e.message
      redirect '/settings', 303
    rescue Sequel::DatabaseError, Service::Settings::ConfigurationError
      request.session[:settings_error] = 'Integration settings could not be changed. Check the qbop configuration.'
      redirect '/settings', 303
    end

    get '/account' do
      halt 404 unless web_auth_enabled?

      authentication = request.env.fetch('rodauth')
      @account_email = authentication.account!.fetch(:email)
      notice = authentication.flash.delete(authentication.flash_notice_key)
      account_notices = [authentication.change_login_notice_flash, authentication.change_password_notice_flash]
      @account_notice = notice if account_notices.include?(notice)
      @account_error = authentication.flash.delete(authentication.flash_error_key)
      request.env['qbop.record_activity'] = false if @account_error

      erb :account
    end

    get '/oidc/error' do
      halt 404 unless authentication_config.oidc_active?

      request.env['qbop.record_activity'] = false
      authentication = request.env.fetch('rodauth')
      @oidc_error = authentication.flash.delete(authentication.flash_error_key)
      @oidc_error ||= Framework::Authentication::OIDC_FAILURE_MESSAGE
      @auth_config = authentication_config

      erb :oidc_error
    end

    get '/logged-out' do
      halt 404 unless authentication_config.oidc_active?

      erb :logged_out
    end

    post '/api-keys' do
      input = request.POST
      issued_key = ApiKey.issue(input['name'], scope: input.fetch('scope', ApiKey::DEFAULT_SCOPE))
      request.session[:new_api_key] = issued_key.token
      activity_succeeded!
      redirect '/api-keys', 303
    rescue ApiKey::InvalidName, ApiKey::InvalidScope => e
      request.session[:api_key_error] = e.message
      redirect '/api-keys', 303
    end

    post '/api-keys/:id/delete' do
      halt 404 unless params['id'].match?(/\A[1-9][0-9]*\z/)

      api_key = ApiKey[params['id'].to_i]
      halt 404 unless api_key

      api_key.delete
      activity_succeeded!
      redirect '/api-keys', 303
    end

    get '/tools' do
      load_wireguard_targets
      erb :tools
    end

    post '/wireguard-import' do # rubocop:disable Metrics/BlockLength
      if request.GET.keys.intersect?(%w[wireguardconfig wireguardfile])
        halt 422, 'configuration must be provided in the request body'
      end

      begin
        input = request.POST
        @wireguard_instance_uuid = input['wireguardinstance'].to_s.strip
        @wireguard_peer_uuid = input['wireguardpeer'].to_s.strip
        helpers = Service::Helpers.new
        result = helpers.with_wireguard_config(expected_revision: input['destination_revision'].to_s) do |config|
          wireguard = Service::ProtonWireguard.new.import(wireguard_config_input(input))
          Service::ProtonWireguardRotation.new(config).rotate(
            wireguard,
            instance_uuid: @wireguard_instance_uuid,
            peer_uuid: @wireguard_peer_uuid,
            rename_peer: helpers.true?(input['wireguardrenamepeer'])
          ) { Source[name: 'opnsense']&.invalidate_opnsense_acknowledgment }
        end
        @wireguard_result = "updated instance #{result[:instance_name]} and peer #{result[:peer_name]}"
        activity_succeeded!
      rescue Service::IntegrationDestinations::Disabled
        @wireguard_import_unavailable = WIREGUARD_IMPORT_UNAVAILABLE
      rescue Service::IntegrationDestinations::StaleRevision, Service::ProtonWireguardRotation::Busy,
             Service::IntegrationSynchronization::Busy => e
        conflict = true
        status 409
        initialize_unloaded_wireguard_targets
        @wireguard_error = Service::IntegrationError.describe(e)
      rescue Service::IntegrationError => e
        @wireguard_error = Service::IntegrationError.describe(e)
      ensure
        load_wireguard_targets unless conflict || @wireguard_import_unavailable
      end

      erb :tools
    end

    post '/pubkey' do
      halt 422, 'private key must be provided in the request body' if request.GET.key?('privatekey')

      helpers = Service::Helpers.new

      private_key = request.POST['privatekey']
      @public_key = helpers.generate_wg_public_key(private_key.strip) if private_key.is_a?(String)
      @public_key ||= 'error generating public key'
      activity_succeeded! if Service::Helpers::WIREGUARD_PUBLIC_KEY_FORMAT.match?(@public_key)

      initialize_unloaded_wireguard_targets
      erb :tools
    end

    post '/public-ip' do
      helpers = Service::Helpers.new

      service = helpers.public_ip_provider(params['select'])
      address = helpers.get_public_ip(service) if service
      @public_ip = service ? "#{service} -> #{address}" : 'unknown provider'
      activity_succeeded! if address && address != Service::Helpers::PUBLIC_IP_LOOKUP_ERROR

      initialize_unloaded_wireguard_targets
      erb :tools
    end

    get '/logs' do
      @live_updates = true
      load_logs
      erb :logs
    end

    get '/partials/logs' do
      load_logs
      erb :_logs, layout: false
    end

    get '/history' do
      @live_updates = true
      load_history
      erb :history
    end

    get '/partials/history' do
      load_history
      erb :_history, layout: false
    end

    get '/about' do # rubocop:disable Metrics/BlockLength
      helpers = Service::Helpers.new

      @app_version = helpers.app_version
      @app_commit = helpers.commit_sha
      @short_app_commit = helpers.short_commit_sha
      @build_date = helpers.build_date
      @release_build = helpers.release_build?
      @main_build = helpers.main_build?
      @schema_version = helpers.get_db_version
      @ruby_version = "#{RUBY_VERSION} (p#{RUBY_PATCHLEVEL})"
      @uptime = helpers.seconds_to_s(Framework::Uptime.uptime_seconds)
      @start_time = Framework::Uptime.started_at
      @repo_url = 'https://github.com/clajiness/qbop'

      @ui_mode = settings_service.value(:ui_mode)
      @loop_freq = settings_service.value(:loop_freq)
      @required_attempts = settings_service.value(:required_attempts)
      @log_lines = helpers.validate_log_lines(nil)
      @log_reverse = helpers.true?(settings_service.value(:log_reverse))
      @log_to_stdout = helpers.true?(settings_service.value(:log_to_stdout))
      @port_source_name = Service::SynchronizationConfiguration.configured_port_source(
        port_source: settings_service.value(:port_source)
      )
      @credential_masks = Service::Settings::DIAGNOSTIC_MASKS
      @gluetun_addr = helpers.redact_url_credentials(settings_service.value(:gluetun_addr))
      @gluetun_ssl_verify = settings_service.value(:gluetun_ssl_verify)
      @proton_gateway = settings_service.value(:proton_gateway)
      @opn_skip = helpers.true?(settings_service.value(:opnsense_skip))
      @opn_interface_addr = helpers.redact_url_credentials(settings_service.value(:opnsense_interface_addr))
      @opn_alias_name = settings_service.value(:opnsense_alias_name)
      @opn_proton_alias_name = ENV['OPN_PROTON_ALIAS_NAME']
      @opn_ssl_verify = settings_service.value(:opnsense_ssl_verify)
      @qbit_skip = helpers.true?(settings_service.value(:qbit_skip))
      @qbit_addr = helpers.redact_url_credentials(settings_service.value(:qbit_addr))
      @qbit_ssl_verify = settings_service.value(:qbit_ssl_verify)
      auth_config = authentication_config
      @web_auth_enabled = auth_config.web_auth_enabled?
      @oidc_enabled = auth_config.oidc_enabled?
      @oidc_issuer = helpers.redact_url_credentials(auth_config.oidc_issuer)
      @oidc_client_id = auth_config.oidc_client_id
      @oidc_client_secret = '***'
      @oidc_public_url = helpers.redact_url_credentials(auth_config.oidc_public_url)
      @oidc_auto_redirect = auth_config.oidc_auto_redirect?
      @local_login_enabled = auth_config.local_login_enabled?

      @gemfile = helpers.gemfile_to_a

      erb :about
    end

    private

    def activity_succeeded!
      request.env['qbop.activity_succeeded'] = true
    end

    def h(value)
      Rack::Utils.escape_html(value)
    end

    def settings_service
      @settings_service ||= Service::Settings.new
    end

    def settings_presentation
      @settings_presentation ||= Service::SettingsPresentation.new(settings: settings_service)
    end

    def settings_entry
      settings_presentation.find(params['key']) || halt(404, 'Setting not found.')
    end

    def settings_revision(entry)
      params['destination_revision'].to_s if Service::IntegrationDestinations.address_key(entry.key)
    end

    def integration_address_key
      Service::IntegrationDestinations::CREDENTIALS.keys.find { |key| key.to_s == params['address'] } ||
        halt(404, 'Integration not found.')
    end

    def change_integration(address, revision)
      if params['action'] == 'discard'
        settings_service.discard_previous_integration!(address, revision:)
        return 'Previous integration settings discarded.'
      end
      Service::IntegrationMigration.new(settings_service).migrate(
        address,
        revision:, url: params['address_value'], credentials: params,
        reuse: params['reuse_credentials'] == 'yes', restore: params['action'] == 'restore'
      )
      'Integration destination confirmed. Restart qbop to apply it to synchronization.'
    end

    def settings_effective_value_changed?(entry)
      previous = settings_effective_value(entry)
      yield
      current = settings_effective_value(entry)
      previous.equal?(SETTINGS_VALUE_UNAVAILABLE) || current.equal?(SETTINGS_VALUE_UNAVAILABLE) || previous != current
    end

    def settings_effective_value(entry)
      value = settings_service.value(entry.key)
      entry.metadata.input_type == :boolean ? Service::Helpers.new.true?(value) : value
    rescue Service::Settings::ConfigurationError
      # Unreadable existing credentials must still be replaceable or clearable.
      SETTINGS_VALUE_UNAVAILABLE
    end

    def settings_success_message(entry, action, changed:)
      message = "#{entry.label} #{action}."
      return message unless entry.restart_required? && changed
      return "#{message} Restart qbop to apply this change to browser sessions." if entry.session_limit?

      "#{message} Restart qbop to apply this change to the running synchronization job."
    end

    def settings_request?
      request.path_info == '/settings' || request.path_info.start_with?('/settings/')
    end

    def load_status # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
      helpers = Service::Helpers.new
      stats = Stat.by_source_name

      config = Service::SynchronizationConfiguration.current(settings_service)
      @worker, @health = Service::SynchronizationConfiguration.health_status(config) { opnsense_status_source }
      configured = Service::SynchronizationConfiguration.resolve(settings_service)
      @synchronization_restart_required = config.source_or_skip_changed?(configured)
      @configured_port_source = configured.port_source
      @port_source_name = config.port_source
      @port_stats = stats[@port_source_name] || Stat::Snapshot.new(
        source_id: nil, source_name: @port_source_name, current_port: nil, same_port: 0,
        updated_at: nil, last_checked: nil
      )
      @qbit_stats = stats['qbit']

      @port_delta = helpers.time_delta_to_s(@port_stats.last_checked, @port_stats.updated_at)
      @qbit_delta = helpers.time_delta_to_s(@qbit_stats.last_checked, @qbit_stats.updated_at)

      @port_longest_time_on_same_port = helpers.seconds_to_s(@port_stats.same_port)
      @opn_longest_time_on_same_port = helpers.seconds_to_s(stats['opnsense']&.same_port || 0)
      @qbit_longest_time_on_same_port = helpers.seconds_to_s(@qbit_stats.same_port)

      @qbit_attention = qbit_attention if @health['qbit'] == 503
      load_opnsense_status(helpers) unless @health['opnsense'] == 'skipped'
    end

    def opnsense_status_source
      return @opnsense_status_source if defined?(@opnsense_status_source)

      @opnsense_status_source = Service::SynchronizationConfiguration.opnsense_status_source(settings_service)
    end

    def load_opnsense_status(helpers)
      target = opnsense_status_source
      @opn_stats = target&.opnsense_status_stat || Stat::Snapshot.new(
        source_id: nil, source_name: 'opnsense', current_port: 0, same_port: 0, updated_at: nil, last_checked: nil
      )
      @opn_delta = helpers.time_delta_to_s(@opn_stats.last_checked, @opn_stats.updated_at)
      @opn_saved_port = target&.opnsense_saved_port
      @opn_attention = opnsense_attention(target) if @health['opnsense'] == 503
    end

    def opnsense_attention(target)
      return 'Waiting for a saved alias read.' unless target

      port = @port_stats.current_port
      transition = PortTransition.latest_for_port(port, @port_source_name, target: target.counter.opnsense_target)
      return 'Alias reconciliation failed.' if transition&.sync_status('opnsense') == 'error'
      return 'Alias apply pending.' if port && target.pending_apply_port == port

      'Waiting for current alias reconciliation.'
    end

    def qbit_attention
      transition = PortTransition.latest_for_port(@port_stats.current_port, @port_source_name)
      case transition&.sync_status('qbit')
      when 'pending' then 'Port sync pending.'
      when 'error' then 'Port sync failed.'
      else 'Waiting for current port reconciliation.'
      end
    end

    def port_source_attention
      case @worker
      when :starting then 'Waiting for the synchronization worker to start.'
      when :configuration_error then 'Correct the configuration and restart qbop.'
      when :retrying then 'The synchronization worker is retrying.'
      when :stopped then 'The synchronization worker is stopped.'
      else 'Waiting for a fresh forwarded port.'
      end
    end

    def load_logs
      helpers = Service::Helpers.new

      @log_lines = helpers.validate_log_lines(params['lines'])
      @log_direction = helpers.format_log_direction(
        params['direction'], default_reverse: helpers.true?(settings_service.value(:log_reverse))
      )
      log_reverse = @log_direction == 'desc'
      @output = helpers.log_lines_to_a(@log_lines, log_reverse)
    end

    def load_history
      helpers = Service::Helpers.new
      page = helpers.validate_page(params['page'])
      per_page = helpers.validate_history_page_size(params['per_page'])

      @pagination = PortTransition.paginate(page: page, per_page: per_page)
    end

    def public_asset_request?
      request.path_info.start_with?('/css/', '/images/', '/js/')
    end

    def public_authentication_request?
      [AuthenticationConfig::OIDC_FAILURE_PATH, AuthenticationConfig::LOGGED_OUT_PATH].include?(request.path_info)
    end

    def wireguard_config_input(input)
      upload = input['wireguardfile']
      if upload.is_a?(Hash)
        tempfile = upload[:tempfile] || upload['tempfile']
        if tempfile.respond_to?(:read)
          tempfile.rewind if tempfile.respond_to?(:rewind)
          return tempfile.read(Service::ProtonWireguard::MAX_CONFIG_BYTES + 1)
        end
      end

      input['wireguardconfig']
    end

    def load_wireguard_targets
      @wireguard_targets = { instances: [], peers: [] }
      if opnsense_skipped?
        @wireguard_import_unavailable = WIREGUARD_IMPORT_UNAVAILABLE
        return
      end

      config, @wireguard_revision = Service::Helpers.new.wireguard_connection
      @wireguard_targets = Service::Opnsense.new(config).wireguard_targets
    rescue Service::IntegrationError => e
      @wireguard_targets_error = Service::IntegrationError.describe(e)
    end

    def initialize_unloaded_wireguard_targets
      @wireguard_targets = { instances: [], peers: [] }
      if opnsense_skipped?
        @wireguard_import_unavailable = WIREGUARD_IMPORT_UNAVAILABLE
      else
        @wireguard_targets_not_loaded = true
      end
    end

    def opnsense_skipped?
      Service::Helpers.new.true?(settings_service.value(:opnsense_skip))
    end

    def csrf_mutation_request?
      request.path_info == '/wireguard-import' || api_key_mutation_request? || settings_request?
    end

    def api_key_mutation_request?
      request.path_info == '/api-keys' || request.path_info.start_with?('/api-keys/')
    end

    def web_auth_enabled?
      authentication_config.web_auth_enabled?
    end

    def authentication_config
      request.env.fetch('qbop.auth_config')
    end
  end
end
