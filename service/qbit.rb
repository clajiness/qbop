require_relative 'integration_http'

module Service
  # Qbit is a class responsible for interacting with the qBittorrent Web API.
  class Qbit
    REQUEST_TIMEOUT = { open_timeout: 5, timeout: 10 }.freeze

    def initialize(config)
      @config = config.slice(:qbit_user, :qbit_pass, :qbit_api_key).transform_values { |value| value.dup.freeze }.freeze
      @conn = IntegrationHttp.connection(config[:qbit_addr], setting: 'QBIT_ADDR', timeout: REQUEST_TIMEOUT,
                                                             verify: config[:qbit_ssl_verify])
    rescue IntegrationError::InvalidConfiguration
      raise
    rescue StandardError => e
      raise IntegrationError.safe("qBittorrent configuration failed: #{IntegrationError.describe(e)}"), cause: nil
    end

    def qbt_auth_login # rubocop:disable Metrics/MethodLength
      response = @conn.post do |req|
        req.url 'api/v2/auth/login'
        req.headers['Content-Type'] = 'application/x-www-form-urlencoded'
        req.body = URI.encode_www_form(
          {
            'username': @config[:qbit_user],
            'password': @config[:qbit_pass]
          }
        )
      end

      IntegrationError.check_status!(response, 'qBittorrent login')
      cookie = response['set-cookie'].to_s[%r{\A(?!.*[\r\n])(?:SID|QBT_SID_[0-9]+)=[A-Za-z0-9._~+/=-]+(?=;|\z)}]
      return cookie if cookie

      raise IntegrationError.safe('qBittorrent login failed: no session cookie returned, check credentials')
    end

    def qbt_app_preferences
      @auth_headers = nil
      headers = auth_headers
      response = @conn.get do |req|
        req.url 'api/v2/app/preferences'
        authenticate(req, headers)
      end

      port = IntegrationError.json_object(response, 'qBittorrent preferences read')['listen_port']
      @auth_headers = headers
      port
    end

    def qbt_app_set_preferences(forwarded_port)
      @conn.post do |req|
        req.url 'api/v2/app/setPreferences'
        authenticate(req, @auth_headers || auth_headers)
        req.headers['Content-Type'] = 'application/x-www-form-urlencoded'
        req.body = URI.encode_www_form({ 'json': JSON.generate(listen_port: forwarded_port.to_i) })
      end
    end

    private

    def authenticate(req, headers)
      headers.each do |key, value|
        req.headers[key] = value
      end
    end

    def auth_headers
      if !@config[:qbit_api_key].to_s.strip.empty?
        { 'Authorization' => "Bearer #{@config[:qbit_api_key]}" }
      else
        { 'Cookie' => qbt_auth_login }
      end
    end
  end
end
