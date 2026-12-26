module Framework
  # Only actual files served by Sinatra retain their public asset caching policy.
  class CachePolicy
    POLICY = 'private, no-store'.freeze
    COMPATIBLE = %w[no-cache must-revalidate proxy-revalidate no-transform max-age=0 s-maxage=0].freeze

    def initialize(app)
      @app = app
    end

    def call(env)
      status, headers, body = @app.call(env)
      return [status, headers, body] if env['sinatra.static_file']

      # Do not enumerate or wrap the response body (in particular /events).
      headers = Rack::Headers[headers]
      existing = headers['cache-control'].to_s.downcase.split(',').map(&:strip)
      headers['cache-control'] = [POLICY, *(existing & COMPATIBLE)].join(', ')
      [status, headers, body]
    end
  end
end
