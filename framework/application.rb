require 'rack/protection/path_traversal'
require_relative 'authentication_config'
require_relative 'cache_policy'
require_relative 'security_headers'

module Framework
  # Builds qbop's Rack middleware stack around its Sinatra and Grape apps.
  class Application
    def self.build(session_secret_path: 'data/session_secret.txt', auth_config: AuthenticationConfig.new)
      session_secret = SessionSecret.load_or_create(session_secret_path)
      web = web_app(session_secret, auth_config)
      api = CachePolicy.new(API)

      router = lambda do |env|
        path = env.fetch('PATH_INFO', '')
        app = path == '/api' || path.start_with?('/api/') ? api : web
        app.call(env)
      end
      SecurityHeaders.new(router, auth_config: auth_config)
    end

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
