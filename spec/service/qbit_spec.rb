require 'bundler/setup'
Bundler.require(:default)

require 'webmock/rspec'
require_relative '../../service/qbit'

RSpec.describe Service::Qbit do # rubocop:disable Metrics/BlockLength
  let(:request_class) do
    Class.new(Struct.new(:headers, :body, :url_path)) do
      def initialize
        super({}, nil, nil)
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
      qbit_addr: 'https://qbittorrent.local',
      qbit_user: 'test_user',
      qbit_pass: 'test_pass',
      qbit_ssl_verify: true
    }
  end

  before do
    allow(Faraday).to receive(:new).and_return(conn)
  end

  it 'passes SSL verification and timeout config to Faraday' do
    described_class.new(config)

    expect(Faraday).to have_received(:new).with(
      url: 'https://qbittorrent.local',
      ssl: { verify: true, verify_hostname: true },
      request: described_class::REQUEST_TIMEOUT
    )
  end

  context 'HTTP responses' do
    before { allow(Faraday).to receive(:new).and_call_original }

    it 'rejects a failed login even if it sets a cookie' do
      stub_request(:post, 'https://qbittorrent.local/api/v2/auth/login')
        .to_return(status: 403, headers: { 'Set-Cookie' => 'SID=private-cookie' }, body: 'private-denial')
      expect { described_class.new(config).qbt_auth_login }.to raise_error(Service::IntegrationError) do |error|
        expect(error.message).to include('login failed', 'HTTP 403')
        expect(error.full_message).not_to include('private-', 'test_pass')
      end
    end

    it 'discards malformed preference bodies and their parser causes' do
      config[:qbit_api_key] = 'private-key'
      stub_request(:get, 'https://qbittorrent.local/api/v2/app/preferences').to_return(body: '{"private-body')
      expect { described_class.new(config).qbt_app_preferences }.to raise_error(Service::IntegrationError) do |error|
        expect(error.message).to include('preferences', 'invalid JSON')
        expect(error.full_message).not_to include('private-')
        expect(error.cause).to be_nil
      end
    end
  end

  it 'reuses the modern session cookie for preferences reads and writes' do
    allow(Faraday).to receive(:new).and_call_original
    login = stub_request(:post, 'https://qbittorrent.local/api/v2/auth/login')
            .to_return(status: 204, headers: { 'Set-Cookie' => 'QBT_SID_8080=test_sid; Path=/; HttpOnly' })
    headers = { 'Cookie' => 'QBT_SID_8080=test_sid' }
    read = stub_request(:get, 'https://qbittorrent.local/api/v2/app/preferences')
           .with(headers: headers).to_return(body: '{"listen_port": 12345}')
    write = stub_request(:post, 'https://qbittorrent.local/api/v2/app/setPreferences').with(headers: headers)

    qbit = described_class.new(config)
    expect(qbit.qbt_app_preferences).to eq(12_345)
    qbit.qbt_app_set_preferences(54_321)

    expect(login).to have_been_requested.once
    expect(read).to have_been_requested.once
    expect(write).to have_been_requested.once
  end

  describe '#qbt_auth_login' do # rubocop:disable Metrics/BlockLength
    it 'reports a login failure without the response body or request credentials' do
      response = Faraday::Response.new(status: 403, response_headers: {}, body: 'private-login-detail')
      allow(conn).to receive(:post).and_yield(request).and_return(response)

      expect { described_class.new(config).qbt_auth_login }.to raise_error(Service::IntegrationError) do |error|
        expect(error.message).to include('login failed', 'HTTP 403', 'check credentials')
        expect(error.full_message).not_to include('private-login-detail', 'test_user', 'test_pass')
      end
    end

    it 'returns the legacy qBittorrent session cookie' do
      response = Faraday::Response.new(status: 200, response_headers: { 'set-cookie' => 'SID=test_sid; HttpOnly' })

      allow(conn).to receive(:post).and_yield(request).and_return(response)

      cookie = described_class.new(config).qbt_auth_login

      expect(request.url_path).to eq('api/v2/auth/login')
      expect(request.headers['Content-Type']).to eq('application/x-www-form-urlencoded')
      expect(request.body).to eq('username=test_user&password=test_pass')
      expect(cookie).to eq('SID=test_sid')
    end

    %w[8080 80 49152].each do |port|
      it "returns the modern session cookie for WebUI port #{port}" do
        config[:qbit_addr] = 'https://qbittorrent.local:8443'
        cookie = "QBT_SID_#{port}=test_sid._~+/=-"
        response = Faraday::Response.new(status: 204, response_headers: { 'set-cookie' => cookie })
        allow(conn).to receive(:post).and_yield(request).and_return(response)

        expect(described_class.new(config).qbt_auth_login).to eq(cookie)
      end
    end

    {
      'a missing cookie' => nil,
      'an unrelated cookie name' => 'OTHER=private-cookie',
      'a modern name without a port' => 'QBT_SID_=private-cookie',
      'a modern name with a nonnumeric port' => 'QBT_SID_80x0=private-cookie',
      'a modern name with a signed port' => 'QBT_SID_-8080=private-cookie',
      'an empty value' => 'QBT_SID_8080=; HttpOnly',
      'an invalid value character' => 'QBT_SID_8080=private-cookie%00',
      'a leading space' => ' QBT_SID_8080=private-cookie',
      'a space before the attribute separator' => 'QBT_SID_8080=private-cookie ; HttpOnly',
      'a comma as the cookie separator' => 'QBT_SID_8080=private-cookie, OTHER=second',
      'a session cookie after another cookie' => 'OTHER=first; QBT_SID_8080=private-cookie',
      'a header injection in the value' => "QBT_SID_8080=private-cookie\r\nX-Injected: value",
      'a header injection after an attribute' => "QBT_SID_8080=private-cookie; HttpOnly\r\nX-Injected: value",
      'a trailing newline' => "QBT_SID_8080=private-cookie\n"
    }.each do |description, cookie|
      it "safely rejects #{description}" do
        headers = cookie ? { 'set-cookie' => cookie } : {}
        response = Faraday::Response.new(status: 200, response_headers: headers, body: 'private-login-detail')
        allow(conn).to receive(:post).and_yield(request).and_return(response)

        expect { described_class.new(config).qbt_auth_login }.to raise_error(Service::IntegrationError) do |error|
          expect(error.message).to include('no session cookie returned', 'check credentials')
          expect(error.full_message).not_to include('private-', 'test_user', 'test_pass', 'X-Injected')
        end
      end
    end
  end

  describe '#qbt_app_preferences' do # rubocop:disable Metrics/BlockLength
    it 'uses bearer authentication when an API key is configured' do
      config[:qbit_api_key] = 'qbt_test_key'
      response = instance_double(Faraday::Response, status: 200, body: '{"listen_port": 12345}')

      allow(conn).to receive(:get).and_yield(request).and_return(response)

      qbit = described_class.new(config)
      expect(qbit).not_to receive(:qbt_auth_login)

      expect(qbit.qbt_app_preferences).to eq(12_345)
      expect(request.url_path).to eq('api/v2/app/preferences')
      expect(request.headers['Authorization']).to eq('Bearer qbt_test_key')
      expect(request.headers).not_to have_key('Cookie')
    end

    it 'uses cookie authentication when no API key is configured' do
      response = instance_double(Faraday::Response, status: 200, body: '{"listen_port": 12345}')

      allow(conn).to receive(:get).and_yield(request).and_return(response)

      qbit = described_class.new(config)
      allow(qbit).to receive(:qbt_auth_login).and_return('SID=test_sid')

      expect(qbit.qbt_app_preferences).to eq(12_345)
      expect(request.headers['Cookie']).to eq('SID=test_sid')
      expect(request.headers).not_to have_key('Authorization')
    end

    it 'uses username and password authentication when the API key is blank' do
      config[:qbit_api_key] = '  '
      response = instance_double(Faraday::Response, status: 200, body: '{"listen_port": 12345}')
      allow(conn).to receive(:get).and_yield(request).and_return(response)

      qbit = described_class.new(config)
      allow(qbit).to receive(:qbt_auth_login).and_return('SID=test_sid')

      expect(qbit.qbt_app_preferences).to eq(12_345)
      expect(request.headers['Cookie']).to eq('SID=test_sid')
      expect(request.headers).not_to have_key('Authorization')
    end
  end

  describe '#qbt_app_set_preferences' do
    it 'uses bearer authentication when setting preferences with an API key' do
      config[:qbit_api_key] = 'qbt_test_key'
      response = instance_double(Faraday::Response)

      allow(conn).to receive(:post).and_yield(request).and_return(response)

      described_class.new(config).qbt_app_set_preferences(54_321)

      expect(request.url_path).to eq('api/v2/app/setPreferences')
      expect(request.headers['Authorization']).to eq('Bearer qbt_test_key')
      expect(request.headers).not_to have_key('Cookie')
      expect(request.headers['Content-Type']).to eq('application/x-www-form-urlencoded')
      expect(request.body).to eq('json=%7B%22listen_port%22%3A54321%7D')
    end
  end
end
