require 'mustermann'
require_relative 'oidc_authentication'
require_relative 'event_stream'

module Framework
  # Rejects browser-authentication routes that are disabled for this process.
  class AuthenticationRoutes
    LOCAL_SESSION_METHODS = %w[password create_account].freeze
    EVENTS_PATH = Mustermann.new('/events')
    PASSIVE_PATH = Mustermann.new('/events', '/partials/status', '/partials/history', '/partials/logs')
    ASSET_PREFIXES = %w[/css/ /js/ /images/].freeze
    MANUAL_LOGIN = '/login?manual=1'.freeze

    def initialize(config)
      @config = config
    end

    def guard!(request, authentication)
      path = request.path_info
      if public_asset_path?(path)
        skip_cookie(request)
        return
      end

      guard_session!(request, authentication)
      guard_setup!(request, path)
      guard_account!(request, path)
      guard_local_login!(request, path)
      guard_oidc!(request, path)
    end

    private

    def guard_session!(request, authentication)
      passive = passive_request?(request)
      skip_cookie(request) if passive
      return unless @config.web_auth_enabled?

      if authentication.logged_in?
        guard_signed_in!(request, authentication, passive)
      elsif passive && !DB[:accounts].empty?
        require_login!(request)
      end
    end

    def guard_signed_in!(request, authentication, passive)
      check = authentication.qbop_session_check if valid_session_method?(authentication)
      if check&.call
        request.env['qbop.session_check'] = check
        request.env['qbop.record_activity'] = !passive && interactive_request?(request)
        return
      end

      authentication.clear_session unless passive
      require_login!(request)
    end

    def interactive_request?(request)
      mode = request.env['HTTP_SEC_FETCH_MODE']
      !request.head? && request.env['HTTP_HX_REQUEST'] != 'true' && (!mode || mode == 'navigate')
    end

    def passive_request?(request) = PASSIVE_PATH === request.path_info && (request.get? || request.head?)

    def public_asset_path?(path)
      # Only canonical asset paths bypass auth. Sinatra can normalize other paths downstream.
      path.start_with?(*ASSET_PREFIXES) && path.match?(%r{\A/[a-z0-9_./-]+\z}i) && !path.include?('..')
    end

    def skip_cookie(request) = request.env['rack.session.options']&.[]=(:skip, true)

    def require_login!(request)
      if EVENTS_PATH === request.path_info && request.get? &&
         request.env['HTTP_ACCEPT'].to_s.include?('text/event-stream')
        headers = { 'content-type' => 'text/event-stream', 'x-accel-buffering' => 'no', 'cache-control' => 'no-cache' }
        request.halt [200, headers, [EventStream::SESSION_ENDED]]
      end

      request.redirect(@config.oidc_auto_redirect_active? ? MANUAL_LOGIN : '/login')
    end

    def valid_session_method?(authentication)
      case single_session_method(authentication)
      when *LOCAL_SESSION_METHODS
        @config.local_login_enabled?
      when 'autologin'
        valid_setup_session?(authentication)
      when 'omniauth'
        valid_oidc_session?(authentication)
      else
        false
      end
    end

    def single_session_method(authentication)
      methods = authentication.authenticated_by
      methods.first if methods.is_a?(Array) && methods.length == 1
    end

    def valid_setup_session?(authentication)
      @config.local_login_enabled? && authentication.autologin_type == 'create_account'
    end

    def valid_oidc_session?(authentication)
      @config.oidc_active? &&
        authentication.session[OidcSessionConfiguration::ISSUER_SESSION_KEY] == @config.oidc_issuer
    end

    def guard_setup!(request, path)
      return unless path == '/setup'
      return if @config.web_auth_enabled? && DB[:accounts].count.zero?

      request.halt [404, {}, []]
    end

    def guard_account!(request, path)
      return unless path == '/account' || path.start_with?('/account/')

      request.halt [404, {}, []] unless @config.web_auth_enabled?
    end

    def guard_local_login!(request, path)
      return unless path == '/login' && request.post?

      request.halt [404, {}, []] unless @config.local_login_enabled?
    end

    def guard_oidc!(request, path)
      oidc_path = OidcAuthentication::REQUEST_PATH
      return unless path == oidc_path || path.start_with?("#{oidc_path}/")

      request.halt [404, {}, []] unless @config.oidc_active?
      request.redirect('/setup') if path == oidc_path && DB[:accounts].count.zero?
    end
  end
end
