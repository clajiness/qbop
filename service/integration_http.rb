require_relative 'integration_url'
require_relative 'helpers'

module Service
  # Builds fixed-destination Net::HTTP clients without redirect middleware.
  module IntegrationHttp
    TLS_OPTIONS = { verify: true, verify_hostname: true }.freeze
    UNVERIFIED_TLS_OPTIONS = { verify: false, verify_hostname: false }.freeze
    TLS_OPT_OUTS = { 'GLUETUN_ADDR' => 'GLUETUN_SSL_VERIFY', 'OPN_INTERFACE_ADDR' => 'OPN_SSL_VERIFY',
                     'QBIT_ADDR' => 'QBIT_SSL_VERIFY' }.freeze
    private_constant :UNVERIFIED_TLS_OPTIONS, :TLS_OPT_OUTS

    @warning_lock = Mutex.new
    @warned_settings = {}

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
      ssl = tls_options(base, setting, verify)
      base.user = nil
      Faraday.new(url: base.to_s, ssl:, request: timeout) do |faraday|
        faraday.use DestinationGuard, base
        yield faraday if block_given?
        faraday.adapter :net_http
      end
    end

    def self.tls_options(base, setting, verify)
      opt_out = TLS_OPT_OUTS[setting]
      return TLS_OPTIONS unless opt_out && base.scheme == 'https' && verify == false

      @warning_lock.synchronize do
        unless @warned_settings[opt_out]
          warn_unverified_tls(opt_out)
          @warned_settings[opt_out] = true
        end
      end
      UNVERIFIED_TLS_OPTIONS
    end
    private_class_method :tls_options

    def self.warn_unverified_tls(opt_out)
      message = "#{opt_out}=false disables HTTPS certificate verification. Credentials can be intercepted."
      tls_warning_logger.warn(message)
    rescue SystemCallError, IOError
      warn(message)
    end
    private_class_method :warn_unverified_tls

    def self.tls_warning_logger
      @tls_warning_logger ||= Helpers.new.logger_instance
    end
    private_class_method :tls_warning_logger
  end
end
