require 'bundler/setup'
Bundler.require(:default)

require 'webmock/rspec'

require_relative '../../service/opnsense'

RSpec.describe Service::Opnsense do # rubocop:disable Metrics/BlockLength
  let(:request_class) do
    Class.new(Struct.new(:headers, :body, :url_path, :params, :options)) do
      def initialize
        super({}, nil, nil, {}, Faraday::RequestOptions.new)
      end

      def url(path)
        self.url_path = path
      end
    end
  end

  let(:conn) { instance_double(Faraday::Connection) }
  let(:request) { request_class.new }
  let(:config) do
    {
      opnsense_interface_addr: 'https://opnsense.local',
      opnsense_api_key: 'test_api_key',
      opnsense_api_secret: 'test_api_secret',
      opnsense_alias_name: 'test_alias',
      opnsense_ssl_verify: true
    }
  end

  let(:instance_uuid) { '11111111-1111-4111-8111-111111111111' }
  let(:peer_uuid) { '22222222-2222-4222-8222-222222222222' }
  let(:other_instance_uuid) { '33333333-3333-4333-8333-333333333333' }
  let(:alias_uuid) { 'abcdef12-3456-4789-abcd-0123456789ab' }

  it 'passes SSL verification config to Faraday' do
    allow(Faraday).to receive(:new).and_return(conn)

    described_class.new(config)

    expect(Faraday).to have_received(:new).with(
      url: 'https://opnsense.local',
      ssl: { verify: true, verify_hostname: true },
      request: described_class::REQUEST_TIMEOUT
    )
  end

  it 'uses lowercase product names in missing-configuration errors' do
    missing_config = config.merge(
      opnsense_interface_addr: nil,
      opnsense_api_key: nil,
      opnsense_api_secret: nil
    )

    expect { described_class.new(missing_config).validate_wireguard_config }
      .to raise_error(
        described_class::WireguardImportError,
        'missing opnsense configuration: OPN_INTERFACE_ADDR, OPN_API_KEY, OPN_API_SECRET'
      )
  end

  it 'returns an alias UUID' do
    response = instance_double(Faraday::Response, status: 200, body: { uuid: alias_uuid }.to_json)

    allow(Faraday).to receive(:new).and_return(conn)
    allow(conn).to receive(:get).and_yield(request).and_return(response)

    uuid = described_class.new(config).get_alias_uuid

    expect(request.url_path).to eq('api/firewall/alias/get_alias_uuid/test_alias')
    expect(uuid).to eq(alias_uuid)
  end

  it 'accepts OPNsense aliases with a leading underscore, mixed case and numbers under a proxy prefix' do
    config.merge!(opnsense_interface_addr: 'https://opnsense.local/firewall', opnsense_alias_name: '_VPN_Port_1')
    lookup = stub_request(:get, 'https://opnsense.local/firewall/api/firewall/alias/get_alias_uuid/_VPN_Port_1')
             .to_return(body: { uuid: alias_uuid.upcase }.to_json)

    expect(described_class.new(config).get_alias_uuid).to eq(alias_uuid.upcase)
    expect(lookup).to have_been_requested.once
  end

  it 'rejects malformed alias names before issuing an API request' do
    allow(Faraday).to receive(:new).and_return(conn)
    expect(conn).not_to receive(:get)

    [nil, '', '.', 'bad/name', 'bad%2fname', 'bad?query', 'bad#fragment', "bad\nname", 'a' * 32].each do |name|
      client = described_class.new(config.merge(opnsense_alias_name: name))
      expect { client.get_alias_uuid }.to raise_error(Service::IntegrationError, /valid OPNsense alias name/)
    end
  end

  it 'rejects malformed alias UUIDs from a successful lookup without exposing the result' do
    lookup = stub_request(:get, 'https://opnsense.local/api/firewall/alias/get_alias_uuid/test_alias')
    [nil, 123, 'private/uuid'].each do |uuid|
      lookup.to_return(body: { uuid: uuid }.to_json)
      expect { described_class.new(config).get_alias_uuid }
        .to raise_error(Service::IntegrationError, 'opnsense alias UUID is missing or invalid')
    end
  end

  it 'rejects malformed alias UUIDs before read or update requests' do
    allow(Faraday).to receive(:new).and_return(conn)
    expect(conn).not_to receive(:get)
    expect(conn).not_to receive(:post)
    client = described_class.new(config)

    [nil, '', 'not-a-uuid', '../private', '%2fprivate', "#{alias_uuid}?query"].each do |uuid|
      expect { client.get_alias_value(uuid) }.to raise_error(Service::IntegrationError, /UUID is missing or invalid/)
      expect { client.set_alias_value(51_820, uuid) }
        .to raise_error(described_class::AliasUpdateError, /UUID is missing or invalid/)
    end
  end

  it 'returns an alias value' do
    aliases = { alias: { alias_uuid => { content: { '0' => { value: '54321' } } } } }
    response = instance_double(Faraday::Response, status: 200, body: { alias: { aliases: aliases } }.to_json)

    allow(Faraday).to receive(:new).and_return(conn)
    allow(conn).to receive(:get).and_yield(request).and_return(response)

    value = described_class.new(config).get_alias_value(alias_uuid)

    expect(request.url_path).to eq('api/firewall/alias/get')
    expect(value).to eq(54_321)
  end

  it 'reads a single saved alias port in string or integer form for post-apply verification' do
    read = stub_request(:get, 'https://opnsense.local/api/firewall/alias/get')
    client = described_class.new(config)

    ['54321', 54_321].each do |value|
      content = { '0' => { value: } }
      read.to_return(body: { alias: { aliases: { alias: { alias_uuid => { content: } } } } }.to_json)
      expect(client.get_alias_value(alias_uuid, exact_port: true)).to eq(54_321)
    end
  end

  it 'rejects malformed or ambiguous saved alias content during verification without exposing it' do
    read = stub_request(:get, 'https://opnsense.local/api/firewall/alias/get')
    client = described_class.new(config)
    invalid_values = [nil, {}, { '0' => '54321' }, { '0' => { value: '54321-private-content' } },
                      { '0' => { value: 54_321.0 } }, { '0' => { value: '65536' } },
                      { '0' => { value: '54321' }, '1' => { value: '54322' } }]

    invalid_values.each do |content|
      read.to_return(body: { alias: { aliases: { alias: { alias_uuid => { content: } } } } }.to_json)
      expect { client.get_alias_value(alias_uuid, exact_port: true) }
        .to raise_error(Service::IntegrationError, 'OPNsense alias read did not return exactly one valid port')
    end
  end

  [302, 400, 401, 403, 404, 429, 500, 503].each do |status|
    it "reports HTTP #{status} before parsing an alias response" do
      stub_request(:get, 'https://opnsense.local/api/firewall/alias/get')
        .to_return(status: status, body: 'private-content', headers: { 'Location' => 'https://private-redirect.test' })
      client = described_class.new(config)
      expect { client.get_alias_value(alias_uuid) }.to raise_error(Service::IntegrationError) do |error|
        expect(error.message).to include('alias', "HTTP #{status}")
        expect(error.message).to include('unexpected redirect') if status == 302
        expect(error.full_message).not_to include('private-', 'test_api_secret', 'Authorization')
        expect(error.cause).to be_nil
      end
    end
  end

  it 'keeps malformed successful alias reads out of the exception chain' do
    stub_request(:get, 'https://opnsense.local/api/firewall/alias/get_alias_uuid/test_alias')
      .to_return(body: '{"uuid":"private-body')
    expect { described_class.new(config).get_alias_uuid }.to raise_error(Service::IntegrationError) do |error|
      expect(error.message).to include('alias', 'invalid JSON')
      expect(error.full_message).not_to include('private-body')
      expect(error.cause).to be_nil
    end
  end

  it 'identifies a rejected WireGuard operation without its URL or body' do
    stub_request(:post, 'https://opnsense.local/api/wireguard/service/reconfigure')
      .to_return(status: 403, body: 'private-validation')
    expect { described_class.new(config).reconfigure_wireguard }
      .to raise_error(described_class::WireguardImportError) do |error|
        expect(error.message).to include('apply', 'wireguard', 'HTTP 403')
        expect(error.full_message).not_to include('private-validation', '/api/wireguard/')
      end
  end

  it 'sets an alias value' do
    response = instance_double(Faraday::Response, status: 200, body: '{"result":"saved"}')

    allow(Faraday).to receive(:new).and_return(conn)
    allow(conn).to receive(:post).and_yield(request).and_return(response)

    result = described_class.new(config).set_alias_value(54_321, alias_uuid)

    expect(result).to eq(response)
    expect(request.url_path).to eq("api/firewall/alias/set_item/#{alias_uuid}")
    expect(request.headers['Content-Type']).to eq('application/json')
    expect(request.body).to eq({ 'alias': { 'content': 54_321 } }.to_json)
  end

  it 'rejects an alias update reported as failed in a successful HTTP response' do
    response = instance_double(
      Faraday::Response,
      status: 200,
      body: '{"result":"failed","validations":{"alias.content":"downstream-secret"}}'
    )
    allow(Faraday).to receive(:new).and_return(conn)
    allow(conn).to receive(:post).and_yield(request).and_return(response)

    expect { described_class.new(config).set_alias_value(54_321, alias_uuid) }
      .to raise_error(described_class::AliasUpdateError, 'opnsense rejected the alias update')
  end

  it 'rejects a malformed alias-update response body' do
    response = instance_double(Faraday::Response, status: 200, body: 'not json')
    allow(Faraday).to receive(:new).and_return(conn)
    allow(conn).to receive(:post).and_yield(request).and_return(response)

    expect { described_class.new(config).set_alias_value(54_321, alias_uuid) }
      .to raise_error(described_class::AliasUpdateError, /alias update failed: invalid JSON response/)
  end

  it 'rejects an unexpected alias-update response body' do
    response = instance_double(Faraday::Response, status: 200, body: '[]')
    allow(Faraday).to receive(:new).and_return(conn)
    allow(conn).to receive(:post).and_yield(request).and_return(response)

    expect { described_class.new(config).set_alias_value(54_321, alias_uuid) }
      .to raise_error(described_class::AliasUpdateError, /unexpected response/)
  end

  it 'rejects a non-successful alias-update HTTP response' do
    response = instance_double(Faraday::Response, status: 422, body: '{"result":"failed"}')
    allow(Faraday).to receive(:new).and_return(conn)
    allow(conn).to receive(:post).and_yield(request).and_return(response)

    expect { described_class.new(config).set_alias_value(54_321, alias_uuid) }
      .to raise_error(described_class::AliasUpdateError, /HTTP 422/)
  end

  it 'applies alias changes' do
    response = instance_double(Faraday::Response)

    allow(Faraday).to receive(:new).and_return(conn)
    allow(conn).to receive(:post).and_yield(request).and_return(response)

    expect(described_class.new(config).apply_changes).to eq(response)
    expect(request.url_path).to eq('api/firewall/alias/reconfigure')
  end

  it 'applies endpoint-specific timeouts without changing the connection timeout or retrying HTTP requests' do
    connections = []
    allow(Net::HTTP).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap { |http| connections << http }
    end
    base = 'https://opnsense.local/api'
    stub_request(:get, "#{base}/firewall/alias/get_alias_uuid/test_alias").to_return(body: { uuid: alias_uuid }.to_json)
    stub_request(:post, "#{base}/firewall/alias/reconfigure").to_return(body: '{"status":"ok"}')
    stub_request(:post, "#{base}/firewall/alias/set_item/#{alias_uuid}").to_return(body: '{"result":"saved"}')
    stub_request(:get, "#{base}/wireguard/service/show").with(query: { rowCount: '-1' }).to_return(body: '{"rows":[]}')
    stub_request(:post, "#{base}/wireguard/service/reconfigure").to_return(body: '{"result":"ok"}')

    client = described_class.new(config)
    client.get_alias_uuid
    client.apply_changes
    client.set_alias_value(54_321, alias_uuid)
    client.wireguard_runtime
    client.reconfigure_wireguard

    expect(connections.map { |http| [http.open_timeout, http.read_timeout, http.write_timeout, http.max_retries] })
      .to eq([[5, 10, 10, 0], [5, 60, 60, 0], [5, 10, 10, 0], [5, 30, 30, 0], [5, 300, 300, 0]])
  end

  it 'surfaces a reconfigure timeout after a single POST' do
    reconfigure = stub_request(:post, 'https://opnsense.local/api/firewall/alias/reconfigure').to_raise(Net::ReadTimeout)

    expect { described_class.new(config).apply_changes }.to raise_error(Faraday::TimeoutError)
    expect(reconfigure).to have_been_requested.once
  end

  it 'reports a failed WireGuard save without echoing results, validation details or submitted keys' do
    stub_request(:post, "https://opnsense.local/api/wireguard/server/set_server/#{instance_uuid}")
      .to_return(body: { result: 'private-result', validations: { privkey: 'private-validation' } }.to_json)

    expect { described_class.new(config).save_wireguard_instance(instance_uuid, 'privkey' => 'private-submitted') }
      .to raise_error(described_class::WireguardImportError) do |error|
        expect(error.message).to include('could not update the wireguard instance')
        expect(error.full_message).not_to include('private-', instance_uuid)
      end
  end

  it 'returns all WireGuard runtime records' do
    records = [
      { 'if' => 'wg0', 'type' => 'interface', 'public-key' => 'instance-public-key' },
      { 'if' => 'wg0', 'type' => 'peer', 'public-key' => 'peer-public-key' }
    ]
    runtime = stub_request(:get, 'https://opnsense.local/api/wireguard/service/show')
              .with(query: { 'rowCount' => '-1' })
              .to_return(status: 200, body: { 'rows' => records }.to_json)

    result = described_class.new(config).wireguard_runtime

    expect(result).to eq(records)
    expect(runtime).to have_been_requested.once
  end

  it 'lists selectable WireGuard instances and peers' do
    stub_request(:get, 'https://opnsense.local/api/wireguard/server/search_server')
      .with(query: { 'rowCount' => '-1' })
      .to_return(
        status: 200,
        body: {
          'rows' => [
            { 'uuid' => instance_uuid, 'name' => 'z-instance', 'interface' => 'wg1' },
            { 'uuid' => other_instance_uuid, 'name' => 'a-instance', 'interface' => 'wg0' }
          ]
        }.to_json
      )
    stub_request(:get, 'https://opnsense.local/api/wireguard/client/search_client')
      .with(query: { 'rowCount' => '-1' })
      .to_return(
        status: 200,
        body: { 'rows' => [{ 'uuid' => peer_uuid, 'name' => 'proton-peer' }] }.to_json
      )

    result = described_class.new(config).wireguard_targets

    expect(result[:instances].map { |instance| instance[:name] }).to eq(%w[a-instance z-instance])
    expect(result[:peers]).to eq([{ uuid: peer_uuid, name: 'proton-peer' }])
  end
end
