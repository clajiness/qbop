require_relative 'active_sessions'
require_relative 'authentication_config'
require_relative 'authentication_routes'
require_relative 'oidc_http_configuration'
require_relative 'oidc_logger'
require_relative 'rodauth_configuration'
require_relative 'session_secret'

module Framework
  # Builds Rodauth middleware for qbop's optional browser authentication methods.
  class Authentication
    OIDC_REQUEST_PATH = OidcAuthentication::REQUEST_PATH
    OIDC_UNAUTHORIZED_MESSAGE = OidcAuthentication::UNAUTHORIZED_MESSAGE
    OIDC_FAILURE_MESSAGE = OidcAuthentication::FAILURE_MESSAGE

    def self.new(app, config: AuthenticationConfig.new, session_secret: nil)
      sessions = ActiveSessions.load(apply: config.web_auth_enabled?)
      authentication = roda_app(config, session_secret, sessions:).new(app)
      ->(env) { authenticate(authentication, env) }
    end

    def self.authenticate(app, env)
      response = app.call(env)
      record_activity(env, response.first)
      htmx_login_redirect(env, response)
    rescue Sequel::DatabaseError
      env['rack.session.options']&.[]=(:skip, true)
      [503, { 'retry-after' => '3' }, []]
    end
    private_class_method :authenticate

    def self.record_activity(env, status)
      return unless env['qbop.record_activity'] && !env['sinatra.static_file'] && activity_succeeded?(env, status)

      env.fetch('qbop.session_check').call(touch: true)
    rescue Sequel::DatabaseError
      # A failed idle renewal must not turn a completed request into a retryable error.
      nil
    end
    private_class_method :record_activity

    def self.activity_succeeded?(env, status)
      return status.between?(200, 399) if env['qbop.activity_succeeded']

      env['REQUEST_METHOD'] == 'GET' && status.between?(200, 299)
    end
    private_class_method :activity_succeeded?

    # XHR follows a 302 before HTMX can inspect it, which would swap login HTML
    # into a live region. An empty 204 lets HX-Redirect navigate the whole page.
    def self.htmx_login_redirect(env, response)
      status, headers, body = response
      login_path = headers['location']
      return response unless env['HTTP_HX_REQUEST'] == 'true' && status == 302 &&
                             ['/login', AuthenticationRoutes::MANUAL_LOGIN].include?(login_path)

      body.close if body.respond_to?(:close)
      headers = headers.except('location', 'content-type', 'content-length')
      [204, headers.merge('hx-redirect' => login_path), []]
    end
    private_class_method :htmx_login_redirect

    def self.rodauth(config: AuthenticationConfig.new, session_secret: nil)
      # Internal requests can revoke sessions and never issue or validate a browser cookie.
      roda_app(config, session_secret, sessions: ActiveSessions.new(0, 0)).rodauth
    end

    def self.roda_app(config, session_secret, sessions:)
      require_oidc_features if config.oidc_active?

      app = Class.new(Roda)
      app.plugin :middleware
      session_secret ||= SessionSecret.load_or_create('data/session_secret.txt')
      configure_rodauth(app, config, sessions, session_secret)
      app.plugin :route_csrf, csrf_failure: :empty_403 # rubocop:disable Naming/VariableNumber
      configure_routes(app, config)
      app
    end

    def self.require_oidc_features
      require 'omniauth_openid_connect'
      require 'rodauth/features/omniauth'
      OidcHttpConfiguration.configure!
      OmniAuth.config.logger = OidcLogger.new(OmniAuth.config.logger) unless OmniAuth.config.logger.is_a?(OidcLogger)
    end
    private_class_method :require_oidc_features

    def self.configure_rodauth(app, config, sessions, session_secret)
      app.plugin :rodauth do
        RodauthConfiguration.configure(self, config, sessions, session_secret)
        OidcAuthentication.configure(self, config) if config.oidc_active?
      end
    end
    private_class_method :configure_rodauth

    def self.configure_routes(app, config)
      routes = AuthenticationRoutes.new(config)
      app.route do |r|
        authentication = rodauth
        env['rodauth'] = authentication
        env['qbop.auth_config'] = config
        routes.guard!(r, authentication)
        r.rodauth
      end
    end
    private_class_method :configure_routes
  end
end
