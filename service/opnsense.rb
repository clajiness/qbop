require_relative 'integration_http'

module Service
  # The Opnsense class provides methods to interact with the OPNsense firewall API.
  class Opnsense # rubocop:disable Metrics/ClassLength
    REQUEST_TIMEOUT = { open_timeout: 5, timeout: 10 }.freeze
    ALIAS_RECONFIGURE_TIMEOUT = 60
    WIREGUARD_API_TIMEOUT = 30
    WIREGUARD_RECONFIGURE_TIMEOUT = 300
    OPN_UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
    ALIAS_NAME = /\A(?:[a-z]|(?:[a-z][a-z0-9_]|_[a-z0-9])[a-z0-9_]{0,29})\z/i

    class WireguardImportError < IntegrationError; end

    class MissingConfiguration < WireguardImportError
      include IntegrationError::InvalidConfiguration
    end

    class AliasUpdateError < IntegrationError; end

    def initialize(config)
      @config = config.slice(:opnsense_interface_addr, :opnsense_api_key, :opnsense_api_secret, :opnsense_alias_name)
                      .transform_values { |value| value.dup.freeze }.freeze
      validate_wireguard_config if @config[:opnsense_interface_addr].to_s.empty?
      @conn = faraday_conn(config)
    rescue WireguardImportError, IntegrationError::InvalidConfiguration
      raise
    rescue StandardError => e
      raise IntegrationError.safe("opnsense configuration failed: #{IntegrationError.describe(e)}"), cause: nil
    end

    def get_alias_uuid
      name = @config[:opnsense_alias_name]
      unless name.is_a?(String) && name.ascii_only? && ALIAS_NAME.match?(name)
        raise IntegrationError.safe('OPN_ALIAS_NAME must be a valid OPNsense alias name')
      end

      response = @conn.get do |req|
        req.url "api/firewall/alias/get_alias_uuid/#{name}"
      end

      uuid = IntegrationError.json_object(response, 'opnsense alias UUID lookup')['uuid']
      validate_alias_uuid!(uuid, IntegrationError)
      uuid
    end

    def get_alias_value(uuid, exact_port: false)
      validate_alias_uuid!(uuid, IntegrationError)
      response = @conn.get do |req|
        req.url 'api/firewall/alias/get'
      end

      result = IntegrationError.json_object(response, 'opnsense alias read')
      path = ['alias', 'aliases', 'alias', uuid, 'content']
      alias_content = path.reduce(result) { |node, key| node[key] if node.is_a?(Hash) }
      return exact_alias_port(alias_content) if exact_port

      alias_content.values[0]['value'].to_i
    end

    def set_alias_value(forwarded_port, uuid)
      validate_alias_uuid!(uuid, AliasUpdateError)
      response = @conn.post do |req|
        req.url "api/firewall/alias/set_item/#{uuid}"
        req.headers['Content-Type'] = 'application/json'
        req.body = { 'alias': { 'content': forwarded_port } }.to_json
      end

      result = AliasUpdateError.json_object(response, 'opnsense alias update')
      return response if result['result'] == 'saved'

      raise AliasUpdateError.safe('opnsense rejected the alias update')
    end

    def apply_changes
      @conn.post do |req|
        req.url 'api/firewall/alias/reconfigure'
        req.options.timeout = ALIAS_RECONFIGURE_TIMEOUT
      end
    end

    def wireguard_targets
      validate_wireguard_config

      {
        instances: wireguard_target_records('server'),
        peers: wireguard_target_records('client')
      }
    rescue WireguardImportError
      raise
    rescue StandardError => e
      message = "could not load opnsense wireguard targets: #{IntegrationError.describe(e)}"
      raise WireguardImportError.safe(message), cause: nil
    end

    def validate_wireguard_config
      settings = {
        'OPN_INTERFACE_ADDR' => @config[:opnsense_interface_addr],
        'OPN_API_KEY' => @config[:opnsense_api_key],
        'OPN_API_SECRET' => @config[:opnsense_api_secret]
      }
      missing = settings.filter_map { |name, value| name if value.to_s.strip.empty? }
      return if missing.empty?

      raise MissingConfiguration.safe("missing opnsense configuration: #{missing.join(', ')}")
    end

    def wireguard_instance(uuid)
      get_wireguard_record('server', uuid)
    end

    def wireguard_peer(uuid)
      get_wireguard_record('client', uuid)
    end

    def save_wireguard_instance(uuid, payload)
      action = 'update the wireguard instance'
      response = request_json(
        :post, "api/wireguard/server/set_server/#{uuid}", action:, payload: { 'server' => payload }
      )
      expect_result(response, 'saved', action)
    end

    def save_wireguard_peer(uuid, payload)
      action = 'update the wireguard peer'
      response = request_json(
        :post, "api/wireguard/client/set_client/#{uuid}", action:, payload: { 'client' => payload }
      )
      expect_result(response, 'saved', action)
    end

    def reconfigure_wireguard
      action = 'apply the wireguard configuration'
      response = request_json(
        :post,
        'api/wireguard/service/reconfigure',
        action:, timeout: WIREGUARD_RECONFIGURE_TIMEOUT
      )
      expect_result(response, 'ok', action)
    end

    def wireguard_runtime
      response = request_json(
        :get, 'api/wireguard/service/show', action: 'read wireguard runtime', query: { 'rowCount' => '-1' }
      )
      records = response['rows']
      return records if records.is_a?(Array)

      raise WireguardImportError.safe('opnsense did not return wireguard runtime records')
    end

    private

    def exact_alias_port(content)
      entry = content.values.first if content.is_a?(Hash) && content.size == 1
      value = entry['value'] if entry.is_a?(Hash)
      port = value.to_i if value.to_s.match?(/\A[0-9]{1,5}\z/)
      return port if port&.between?(1, 65_535)

      raise IntegrationError.safe('OPNsense alias read did not return exactly one valid port')
    end

    def validate_alias_uuid!(uuid, error_class)
      return if uuid.is_a?(String) && uuid.ascii_only? && OPN_UUID.match?(uuid)

      raise error_class.safe('opnsense alias UUID is missing or invalid')
    end

    def wireguard_target_records(type)
      endpoint = type == 'server' ? 'search_server' : 'search_client'
      response = request_json(
        :get, "api/wireguard/#{type}/#{endpoint}",
        action: "list wireguard #{type} targets", query: { 'rowCount' => '-1' }
      )
      records = response.fetch('rows', []).filter_map { |row| wireguard_target_record(type, row) }
      records.sort_by { |record| record[:name].downcase }
    end

    def wireguard_target_record(type, row)
      return unless row['uuid'].to_s.match?(OPN_UUID) && !row['name'].to_s.empty?

      record = { uuid: row['uuid'], name: row['name'] }
      record[:interface] = row['interface'] if type == 'server' && !row['interface'].to_s.empty?
      record
    end

    def get_wireguard_record(type, uuid)
      endpoint = type == 'server' ? 'get_server' : 'get_client'
      subject = type == 'server' ? 'instance' : 'peer'
      response = request_json(:get, "api/wireguard/#{type}/#{endpoint}/#{uuid}", action: "read wireguard #{subject}")
      response.fetch(type) do
        raise WireguardImportError.safe("opnsense did not return the existing #{subject}")
      end
    end

    def request_json(method, path, action:, **options)
      response = wireguard_request(method, path, **options)
      WireguardImportError.json_object(response, "opnsense request to #{action}")
    rescue Faraday::Error, Timeout::Error, SocketError => e
      raise WireguardImportError.safe("opnsense could not #{action}: #{IntegrationError.describe(e)}"), cause: nil
    end

    def wireguard_request(method, path, payload: nil, query: nil, timeout: WIREGUARD_API_TIMEOUT)
      @conn.public_send(method) do |req|
        req.url path
        req.params.update(query) if query
        req.options.timeout = timeout
        if payload
          req.headers['Content-Type'] = 'application/json'
          req.body = payload.to_json
        end
      end
    end

    def expect_result(response, expected, action)
      return if response['result'] == expected

      raise WireguardImportError.safe("opnsense could not #{action}")
    end

    def faraday_conn(config)
      IntegrationHttp.connection(
        @config[:opnsense_interface_addr],
        setting: 'OPN_INTERFACE_ADDR', verify: config[:opnsense_ssl_verify], timeout: REQUEST_TIMEOUT
      ) do |faraday|
        key, secret = @config.values_at(:opnsense_api_key, :opnsense_api_secret)
        faraday.headers['Authorization'] = Faraday::Utils.basic_header_from(key, secret)
      end
    end
  end
end
