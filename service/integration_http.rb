require_relative 'integration_url'

module Service
  # Builds fixed-destination Net::HTTP clients without redirect middleware.
  module IntegrationHttp
    TLS_OPTIONS = { verify: true, verify_hostname: true }.freeze

    # Check the final URL before the adapter can send any credentials.
    class DestinationGuard < Faraday::Middleware
      def initialize(app, base)
        super(app)
        @origin = IntegrationUrl.origin(base).freeze
        @path_prefix = "#{base.path.delete_suffix('/')}/".freeze
      end

      def on_request(env)
        url = env.url
        return if allowed_url?(url)

        raise IntegrationError.safe('integration request destination did not match its configured base URL')
      end

      private

      def allowed_url?(url)
        url.is_a?(URI::HTTP) && IntegrationUrl.origin(url) == @origin && !url.userinfo &&
          url.path.start_with?(@path_prefix) && IntegrationUrl.valid_path?(url.path)
      end
    end

    def self.connection(address, setting:, timeout:, verify: nil, allow_userinfo: false)
      base = IntegrationUrl.parse(address, setting:, allow_userinfo:)
      if base.scheme == 'https' && verify == false
        raise IntegrationError::ConfigurationError.safe("#{setting} requires TLS verification for HTTPS")
      end

      base.user = nil
      Faraday.new(url: base.to_s, ssl: TLS_OPTIONS, request: timeout) do |faraday|
        faraday.use DestinationGuard, base
        yield faraday if block_given?
        faraday.adapter :net_http
      end
    end
  end
end
