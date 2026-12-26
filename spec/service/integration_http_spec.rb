require 'tempfile'
require 'webmock/rspec'
require_relative '../support/integration_http_fixture'
require_relative '../../service/gluetun'
require_relative '../../service/opnsense'
require_relative '../../service/qbit'

RSpec.describe 'Integration HTTP transport' do # rubocop:disable Metrics/BlockLength
  let(:fixtures) { [] }
  let(:ca) { issue_certificate('Synthetic fixture root', serial: 1) }
  let(:tls) do
    cert, key = issue_certificate('localhost', serial: 2, issuer: ca)
    OpenSSL::SSL::SSLContext.new.tap do |context|
      context.cert = cert
      context.key = key
    end
  end

  around do |example|
    original = ENV['SSL_CERT_FILE']
    WebMock.disable_net_connect!(allow: %w[localhost 127.0.0.1])
    example.run
  ensure
    ENV['SSL_CERT_FILE'] = original
    WebMock.disable_net_connect!
  end

  after { fixtures.reverse_each(&:close) }

  def issue_certificate(name, serial:, issuer: nil) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
    key = OpenSSL::PKey::EC.generate('prime256v1')
    certificate = OpenSSL::X509::Certificate.new
    certificate.version = 2
    certificate.serial = serial
    certificate.subject = OpenSSL::X509::Name.new([['CN', name]])
    certificate.issuer = issuer ? issuer.first.subject : certificate.subject
    certificate.public_key = key
    certificate.not_before = Time.now - 60
    certificate.not_after = Time.now + 3600
    extensions = OpenSSL::X509::ExtensionFactory.new
    certificate.add_extension(extensions.create_extension('basicConstraints', issuer ? 'CA:FALSE' : 'CA:TRUE', true))
    certificate.add_extension(extensions.create_extension('subjectAltName', "DNS:#{name}")) if issuer
    certificate.sign(issuer ? issuer.last : key, OpenSSL::Digest.new('SHA256'))
    [certificate, key]
  end

  def with_trusted_ca(certificate = ca.first)
    Tempfile.create('qbop-test-ca') do |file|
      file.write(certificate.to_pem)
      file.flush
      ENV['SSL_CERT_FILE'] = file.path
      yield
    end
  end

  def fixture(tls: nil, &handler)
    IntegrationHttpFixture.new(tls:, &handler).tap { |server| fixtures << server }
  end

  def gluetun(url, **settings)
    Service::Gluetun.new(gluetun_addr: url, gluetun_api_key: 'synthetic-gluetun-key', **settings)
  end

  def qbit(url, **settings)
    Service::Qbit.new(qbit_addr: url, qbit_user: 'synthetic-user', qbit_pass: 'synthetic-password', **settings)
  end

  def opnsense(url, **settings)
    Service::Opnsense.new(opnsense_interface_addr: url, opnsense_alias_name: '_VPN_Port_1',
                          opnsense_api_key: 'synthetic-opn-key', opnsense_api_secret: 'synthetic-opn-secret',
                          **settings)
  end

  it 'trusts a configured private CA and keeps the verified API request under its proxy prefix' do
    server = fixture(tls:) { [200, {}, '{"port":51820}'] }

    with_trusted_ca { expect(gluetun("#{server.url}/proxy/control").current_port).to eq(51_820) }

    request = server.requests.pop(true)
    expect(request[:target]).to eq('/proxy/control/v1/portforward')
    expect(request[:headers]['x-api-key']).to eq('synthetic-gluetun-key')
  end

  it 'rejects a chain signed by an untrusted CA before sending credentials' do
    server = fixture(tls:) { [200, {}, '{"listen_port":51820}'] }
    unrelated_ca, = issue_certificate('Unrelated fixture root', serial: 3)

    with_trusted_ca(unrelated_ca) do
      expect { qbit(server.url, qbit_api_key: 'synthetic-bearer').qbt_app_preferences }.to raise_error(Faraday::SSLError)
    end
    expect(server.requests).to be_empty
  end

  it 'rejects a trusted certificate with a mismatched hostname before sending credentials' do
    server = fixture(tls:) { [200, {}, '{"rows":[]}'] }

    with_trusted_ca do
      expect { opnsense(server.url('127.0.0.1')).wireguard_runtime }
        .to raise_error(Service::Opnsense::WireguardImportError, /TLS connection failed/)
    end
    expect(server.requests).to be_empty
  end

  it 'honors explicit opt-outs for all three HTTPS integrations' do
    server = fixture(tls:) { [200, {}, '{"port":51820,"listen_port":51820,"rows":[]}'] }
    unrelated_ca, = issue_certificate('Unrelated fixture root', serial: 3)
    address = "#{server.url('127.0.0.1')}/proxy"

    with_trusted_ca(unrelated_ca) do
      expect(gluetun(address, gluetun_ssl_verify: false).current_port).to eq(51_820)
      expect(opnsense(address, opnsense_ssl_verify: false).wireguard_runtime).to eq([])
      expect(qbit(address, qbit_ssl_verify: false, qbit_api_key: 'synthetic-bearer').qbt_app_preferences).to eq(51_820)
    end
    expect(3.times.map { server.requests.pop(true)[:target] }).to eq(
      %w[/proxy/v1/portforward /proxy/api/wireguard/service/show?rowCount=-1 /proxy/api/v2/app/preferences]
    )
  end

  it 'warns once per opted-out HTTPS integration across recreated clients and omits the URL' do
    transport = Service::IntegrationHttp.dup
    transport.instance_variable_set(:@warned_settings, {})
    stub_const('Service::IntegrationHttp', transport)
    warning = 'GLUETUN_SSL_VERIFY=false disables HTTPS certificate verification. Credentials can be intercepted.'
    logger = instance_double(Logger)
    allow(Service::IntegrationHttp).to receive(:tls_warning_logger).and_return(logger)
    expect(logger).to receive(:warn).with(warning).once

    gluetun('http://private-host', gluetun_ssl_verify: false)
    2.times { gluetun('https://user:password@private-host/private-path', gluetun_ssl_verify: false) }
  end

  it 'keeps verification enabled for GitHub without an integration opt-out' do
    client = Service::IntegrationHttp.connection(
      'https://api.github.com', setting: 'GitHub API address', timeout: {}, verify: false
    )
    expect(client.ssl.verify).to be(true)
    expect(client.ssl.verify_hostname).to be(true)
  end

  it 'keeps OPNsense Basic authentication and WireGuard API requests under an explicit HTTP proxy prefix' do
    server = fixture { [200, {}, '{"rows":[]}'] }

    expect(opnsense("#{server.url}/router/").wireguard_runtime).to eq([])

    request = server.requests.pop(true)
    expect(request[:target]).to eq('/router/api/wireguard/service/show?rowCount=-1')
    expect(request[:headers]['authorization']).to eq(Faraday::Utils.basic_header_from('synthetic-opn-key',
                                                                                      'synthetic-opn-secret'))
  end

  it 'does not follow an HTTPS redirect to plaintext with an API key' do
    receiver = fixture { [200, {}, '{"port":51820}'] }
    server = fixture(tls:) { [302, { 'Location' => "#{receiver.url}/v1/portforward" }, ''] }

    expect { gluetun(server.url, gluetun_ssl_verify: false).current_port }
      .to raise_error(Service::Gluetun::PortError, /HTTP 302/)

    expect(server.requests.pop(true)[:headers]['x-api-key']).to eq('synthetic-gluetun-key')
    expect(receiver.requests).to be_empty
  end

  it 'does not replay an OPNsense write and its Basic authorization to another HTTPS origin' do
    receiver = fixture(tls:) { [200, {}, '{"result":"ok"}'] }
    server = fixture(tls:) { [307, { 'Location' => "#{receiver.url}/api/wireguard/service/reconfigure" }, ''] }

    with_trusted_ca do
      expect { opnsense(server.url).reconfigure_wireguard }
        .to raise_error(Service::Opnsense::WireguardImportError, /HTTP 307.*unexpected redirect/)
    end

    expect(server.requests.pop(true)[:headers]).to have_key('authorization')
    expect(receiver.requests).to be_empty
  end

  it 'does not replay credentials on a same-origin redirect or cache a cookie from the redirect' do
    server = fixture { [307, { 'Location' => '/different', 'Set-Cookie' => 'SID=redirect-cookie' }, ''] }
    client = qbit("#{server.url}/torrent")

    expect { client.qbt_app_preferences }.to raise_error(Service::IntegrationError, /HTTP 307/)
    expect { client.qbt_app_set_preferences(51_820) }.to raise_error(Service::IntegrationError, /HTTP 307/)

    2.times do
      request = server.requests.pop(true)
      expect(request[:target]).to eq('/torrent/api/v2/auth/login')
      expect(request[:body]).to eq('username=synthetic-user&password=synthetic-password')
      expect(request[:headers]).not_to have_key('cookie')
    end
    expect(server.requests).to be_empty
  end

  it 'keeps a qBittorrent session under its original base URL after the input configuration changes' do
    server = fixture do |request|
      headers = request[:target].end_with?('/login') ? { 'Set-Cookie' => 'SID=first-session; HttpOnly' } : {}
      [200, headers, '{"listen_port":51820}']
    end
    receiver = fixture { [200, {}, '{"listen_port":51821}'] }
    config = { qbit_addr: "#{server.url}/torrent", qbit_user: 'old-user', qbit_pass: 'old-password' }
    client = Service::Qbit.new(config)

    expect(client.qbt_app_preferences).to eq(51_820)
    config[:qbit_addr].replace(receiver.url)
    config[:qbit_pass].replace('new-password')
    expect(client.qbt_app_set_preferences(51_821).status).to eq(200)

    expect(server.requests.pop(true)[:target]).to eq('/torrent/api/v2/auth/login')
    expect(server.requests.pop(true)[:headers]['cookie']).to eq('SID=first-session')
    expect(server.requests.pop(true)[:headers]['cookie']).to eq('SID=first-session')
    expect(receiver.requests).to be_empty
  end

  it 'rejects an absolute request URL and requests outside the configured prefix before sending a header' do
    server = fixture { [200, {}, ''] }
    receiver = fixture { [200, {}, ''] }
    connection = Service::IntegrationHttp.connection("#{server.url}/proxy", setting: 'TEST_ADDR', timeout: {})
    connection.headers['Authorization'] = 'Bearer synthetic-token'

    ["#{receiver.url}/proxy/api", '/different/api'].each do |url|
      expect { connection.get(url) }.to raise_error(Service::IntegrationError, /destination did not match/)
    end

    expect(server.requests).to be_empty
    expect(receiver.requests).to be_empty
  end

  it 'does not forward a qBittorrent session cookie to a different origin' do
    receiver = fixture { [200, {}, '{"listen_port":51820}'] }
    server = fixture do |request|
      if request[:target].end_with?('/login')
        [200, { 'Set-Cookie' => 'SID=fixture-session; HttpOnly' }, '']
      else
        [302, { 'Location' => "#{receiver.url}/api/v2/app/preferences" }, '']
      end
    end

    expect { qbit(server.url).qbt_app_preferences }.to raise_error(Service::IntegrationError, /HTTP 302/)

    expect(server.requests.pop(true)[:target]).to eq('/api/v2/auth/login')
    expect(server.requests.pop(true)[:headers]['cookie']).to eq('SID=fixture-session')
    expect(receiver.requests).to be_empty
  end

  it 'rejects malformed runtime URLs for all three integrations before building the HTTP client' do
    expect(Faraday).not_to receive(:new)

    %w[https://service: https://%73ervice https://service/%2e%2e/private https://service?key=secret].each do |address|
      [method(:gluetun), method(:opnsense), method(:qbit)].each do |build|
        expect { build.call(address) }.to raise_error(Service::IntegrationError) do |error|
          expect(error.full_message).not_to include(address, 'key=secret')
          expect(error.cause).to be_nil
        end
      end
    end
  end
end
