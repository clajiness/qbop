require_relative 'integration_http'

module Service
  # Observes a single forwarded port through Gluetun's control API.
  class Gluetun
    REQUEST_TIMEOUT = { open_timeout: 5, timeout: 10 }.freeze

    class PortError < IntegrationError; end

    class ConfigurationError < PortError
      include IntegrationError::InvalidConfiguration
    end

    def initialize(config)
      @conn = faraday_conn(config)
    rescue PortError
      raise
    rescue IntegrationError::InvalidConfiguration => e
      raise ConfigurationError.safe(IntegrationError.describe(e)), cause: nil
    rescue IntegrationError => e
      raise PortError.safe(IntegrationError.describe(e)), cause: nil
    rescue StandardError => e
      raise PortError.safe("Gluetun configuration failed (#{e.class})"), cause: nil
    end

    def name
      'gluetun'
    end

    def current_port
      response = @conn.get('v1/portforward')
      unless response.status.between?(200, 299)
        raise PortError.safe("Gluetun control API returned HTTP #{response.status}")
      end

      parse_port(response.body)
    rescue PortError
      raise
    rescue StandardError => e
      # Client errors and their causes may contain credentials or request details.
      raise PortError.safe("Gluetun control API request failed (#{e.class})"), cause: nil
    end

    private

    def faraday_conn(config)
      IntegrationHttp.connection(
        config[:gluetun_addr],
        setting: 'GLUETUN_ADDR', timeout: REQUEST_TIMEOUT, verify: config[:gluetun_ssl_verify], allow_userinfo: true
      ) do |faraday|
        authenticate(faraday, config)
      end
    end

    def authenticate(faraday, config)
      api_key, user, password = config.values_at(:gluetun_api_key, :gluetun_user, :gluetun_pass)
      if !api_key.to_s.strip.empty?
        validate_credential(api_key, 'GLUETUN_API_KEY')
        faraday.headers['X-API-Key'] = api_key.dup.freeze
      else
        authenticate_basic(faraday, user, password)
      end
    end

    def authenticate_basic(faraday, user, password)
      user_blank = blank_credential?(user)
      password_blank = blank_credential?(password)
      return if user_blank && password_blank

      if user_blank || password_blank
        raise ConfigurationError.safe('GLUETUN_USER and GLUETUN_PASS must both be configured for Basic authentication')
      end

      validate_credential(user, 'GLUETUN_USER')
      validate_credential(password, 'GLUETUN_PASS')
      faraday.headers['Authorization'] = Faraday::Utils.basic_header_from(user, password)
    end

    def blank_credential?(value)
      value.nil? || (value.is_a?(String) && value.valid_encoding? && value.strip.empty?)
    end

    def validate_credential(value, setting)
      return if value.is_a?(String) && value.valid_encoding? && !value.match?(/[[:cntrl:]]/)

      raise ConfigurationError.safe("#{setting} must be a string without control characters")
    end

    def single_port_list?(ports, port)
      ports.is_a?(Array) && ports.size == 1 && ports.first.is_a?(Integer) && ports.first == port
    end

    def parse_port(body)
      validate_port(JSON.parse(body))
    rescue JSON::ParserError
      raise PortError.safe('Gluetun control API returned malformed JSON'), cause: nil
    end

    def validate_port(result)
      port = result['port'] if result.is_a?(Hash)
      unless port.is_a?(Integer) && port.between?(1, 65_535)
        raise PortError.safe('Gluetun response did not contain a valid integer port in 1-65535')
      end
      if result.key?('ports') && !single_port_list?(result['ports'], port)
        raise PortError.safe('Gluetun response must contain exactly one forwarded port')
      end

      port
    end
  end
end
