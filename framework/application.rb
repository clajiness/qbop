require 'rack/protection/path_traversal'
require_relative 'authentication_config'
require_relative 'cache_policy'
require_relative 'lifecycle'
require_relative 'security_headers'

module Framework
  # Builds qbop's Rack middleware stack around its Sinatra and Grape apps.
  class Application
    def self.build(session_secret_path: 'data/session_secret.txt', auth_config: AuthenticationConfig.new)
      session_secret = SessionSecret.load_or_create(session_secret_path)
      web = web_app(session_secret, auth_config)
      api = CachePolicy.new(API)

      app = SecurityHeaders.new(router(web, api), auth_config: auth_config)
      # Keep the probe independent of browser policy, including the configured OIDC origin.
      ->(env) { env['PATH_INFO'] == '/healthz' ? liveness_response(env) : app.call(env) }
    end

    def self.router(web, api)
      lambda do |env|
        path = env.fetch('PATH_INFO', '')
        app = path == '/api' || path.start_with?('/api/') ? api : web
        if Lifecycle::INSTANCE.stopping?
          shutdown_response(app == api)
        else
          app.call(env)
        end
      end
    end
    private_class_method :router

    def self.liveness_response(env)
      local = %w[127.0.0.1 ::1].include?(env['REMOTE_ADDR'])
      probe = %w[GET HEAD].include?(env['REQUEST_METHOD'])
      status = if local && probe
                 Lifecycle::INSTANCE.stopping? ? 503 : 204
               else
                 404
               end
      [status, { 'cache-control' => CachePolicy::POLICY }, []]
    end
    private_class_method :liveness_response

    def self.shutdown_response(api)
      content_type, body = if api
                             ['application/json', '{"error":"qbop is shutting down"}']
                           else
                             ['text/plain', 'qbop is shutting down']
                           end
      [503, { 'content-type' => content_type, 'cache-control' => 'private, no-store' }, [body]]
    end
    private_class_method :shutdown_response

    def self.web_app(session_secret, auth_config)
      Rack::Builder.new do
        use SessionMiddleware, secret: session_secret, force_secure: auth_config.force_secure_cookie?
        use CachePolicy
        # Use the same path normalization as Sinatra before classifying browser requests.
        use Rack::Protection::PathTraversal
        use Authentication, config: auth_config, session_secret: session_secret
        run Web
      end.to_app
    end
    private_class_method :web_app
  end
end
