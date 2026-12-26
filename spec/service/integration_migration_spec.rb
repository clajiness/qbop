require 'webmock/rspec'
require_relative '../support/database_helper'
require_relative '../support/settings_secret_helper'
require_relative '../support/integration_http_fixture'
require_relative '../../service/integration_migration'
require_relative '../../service/helpers'

RSpec.describe Service::IntegrationMigration do # rubocop:disable Metrics/BlockLength
  include_context 'encrypted settings'

  let(:fixtures) { [] }
  let(:qbit_key) { :qbit_addr }
  let(:opnsense_key) { :opnsense_interface_addr }

  around do |example|
    WebMock.disable_net_connect!(allow: '127.0.0.1')
    example.run
  ensure
    WebMock.disable_net_connect!
  end

  before { SpecDatabase.reset! }
  after { fixtures.reverse_each(&:close) }

  def fixture(&handler)
    server = IntegrationHttpFixture.new(&handler)
    fixtures << server
    server
  end

  def url(server, path = '') = "#{server.url('127.0.0.1')}#{path}"

  def configure_qbit(address, credential = 'old-synthetic-key')
    settings.set(qbit_key, address)
    settings.set(:qbit_api_key, credential)
  end

  def migrate_qbit(address, revision: settings.integration_revision(qbit_key), **options)
    described_class.new(settings).migrate(qbit_key, revision:, url: address, **{
      credentials: { 'qbit_api_key' => 'new-synthetic-key' }, reuse: false
    }.merge(options))
  end

  def reset_to_legacy(address)
    Setting.where(name: Service::IntegrationDestinations.binding_key(address)).delete
  end

  it 'keeps the effective legacy root when the saved qBittorrent URL already contained a prefix' do
    server = fixture { [200, {}, '{"listen_port":51820}'] }
    configure_qbit(url(server, '/legacy-prefix'))
    reset_to_legacy(qbit_key)

    config, = settings.integration_connection(qbit_key)
    expect(Service::Qbit.new(config).qbt_app_preferences).to eq(51_820)
    expect(server.requests.pop(true)[:target]).to eq('/api/v2/app/preferences')
    expect(settings.value(qbit_key)).to eq(url(server, '/legacy-prefix'))
    expect(settings.integration_connection(qbit_key).first[:qbit_addr]).to eq(url(server))
    legacy = Service::IntegrationSynchronization.capture { config }

    migrate_qbit('', credentials: {}, reuse: true)
    expect { Service::IntegrationSynchronization.run(qbit_key, legacy) { nil } }
      .to raise_error(Service::IntegrationError, /Restart qbop/)
    config, = settings.integration_connection(qbit_key)
    Service::Qbit.new(config).qbt_app_preferences
    expect(2.times.map { server.requests.pop(true)[:target] }).to all(eq('/legacy-prefix/api/v2/app/preferences'))

    expanded = Service::IntegrationSynchronization.capture { config }
    migrate_qbit('', credentials: {}, restore: true)
    expect { Service::IntegrationSynchronization.run(qbit_key, expanded) { nil } }
      .to raise_error(Service::IntegrationError, /Restart qbop/)
    config, = settings.integration_connection(qbit_key)
    Service::Qbit.new(config).qbt_app_preferences
    expect(2.times.map { server.requests.pop(true)[:target] }).to all(eq('/api/v2/app/preferences'))
  end

  it 'preserves a legacy Gluetun prefix and rejects a first-run ENV address that differs from the saved destination' do
    old = fixture { [200, {}, '{"port":51820}'] }
    candidate = fixture { [200, {}, '{"port":51820}'] }
    settings.set(:gluetun_addr, url(old, '/control'))
    settings.set(:gluetun_api_key, 'synthetic-gluetun-key')
    reset_to_legacy(:gluetun_addr)
    ENV['GLUETUN_ADDR'] = url(candidate, '/other')

    expect { settings.integration_connection(:gluetun_addr) }.to raise_error(Service::IntegrationError, /confirmation/)
    expect(candidate.requests).to be_empty
    expect(Setting[name: Service::IntegrationDestinations.binding_key(:gluetun_addr)]).to be_nil

    ENV.delete('GLUETUN_ADDR')
    config, = settings.integration_connection(:gluetun_addr)
    expect(Service::Gluetun.new(config).current_port).to eq(51_820)
    expect(old.requests.pop(true)[:target]).to eq('/control/v1/portforward')
  end

  it 'does not bind legacy saved OPNsense credentials to a new ENV firewall and retains the old request root' do
    original = fixture { [200, {}, '{"rows":[]}'] }
    replacement = fixture { [200, {}, '{"rows":[]}'] }
    settings.set(opnsense_key, url(original, '/legacy-prefix'))
    settings.set(:opnsense_api_key, 'original-key')
    settings.set(:opnsense_api_secret, 'original-secret')
    reset_to_legacy(opnsense_key)
    ENV['OPN_INTERFACE_ADDR'] = url(replacement, '/candidate')

    expect { Service::Helpers.new.wireguard_config }.to raise_error(Service::IntegrationError, /confirmation/)
    expect(replacement.requests).to be_empty

    ENV.delete('OPN_INTERFACE_ADDR')
    Service::Opnsense.new(Service::Helpers.new.wireguard_config).wireguard_targets
    expect(original.requests.pop(true)[:target]).to eq('/api/wireguard/server/search_server?rowCount=-1')
  end

  it 'retains the old encrypted credentials on failed validation and restores them after a successful move' do
    old = fixture { [200, {}, '{"listen_port":51820}'] }
    fails = fixture { [401, {}, 'synthetic response detail'] }
    candidate = fixture { [200, {}, '{"listen_port":51821}'] }
    configure_qbit(url(old))
    rows = settings.integration_storage(qbit_key)

    expect { migrate_qbit(url(fails)) }.to raise_error(Service::Settings::ValidationError, /HTTP 401/)
    expect(settings.integration_storage(qbit_key)).to eq(rows)

    migrate_qbit(url(candidate, '/torrent'))
    expect(settings.value(:qbit_api_key)).to eq('new-synthetic-key')
    request = candidate.requests.pop(true)
    expect(request[:headers]['authorization']).to eq('Bearer new-synthetic-key')
    expect(request[:target]).to eq('/torrent/api/v2/app/preferences')

    migrate_qbit('', restore: true)
    expect(settings.value(:qbit_api_key)).to eq('old-synthetic-key')
    expect(old.requests.pop(true)[:headers]['authorization']).to eq('Bearer old-synthetic-key')
  end

  it 'migrates and restores HTTPS destinations with verification opted out while requiring confirmation' do
    old = 'https://old-qbit.test/old'
    candidate = 'https://candidate-qbit.test/new'
    configure_qbit(old)
    settings.set(:qbit_ssl_verify, false)
    candidate_probe = stub_request(:get, "#{candidate}/api/v2/app/preferences")
                      .with(headers: { 'Authorization' => 'Bearer env-synthetic-key' })
                      .to_return(body: '{"listen_port":51821}')
    old_probe = stub_request(:get, "#{old}/api/v2/app/preferences")
                .with(headers: { 'Authorization' => 'Bearer old-synthetic-key' })
                .to_return(body: '{"listen_port":51820}')
    ENV.update('QBIT_ADDR' => candidate, 'QBIT_API_KEY' => 'env-synthetic-key')

    expect { settings.integration_connection(qbit_key) }.to raise_error(Service::IntegrationError, /confirmation/)
    expect { migrate_qbit('', credentials: {}) }.to raise_error(Service::Settings::ValidationError, /Confirm the ENV/)
    expect(candidate_probe).not_to have_been_requested

    migrate_qbit('', credentials: {}, reuse: true)
    expect(candidate_probe).to have_been_requested.once
    expect(settings.integration_connection(qbit_key).first[:qbit_ssl_verify]).to be(false)

    ENV.delete('QBIT_ADDR')
    ENV.delete('QBIT_API_KEY')
    migrate_qbit('', restore: true)
    expect(old_probe).to have_been_requested.once
    expect(settings.integration_connection(qbit_key).first.values_at(:qbit_addr, :qbit_ssl_verify)).to eq([old, false])
  end

  it 'confirms a changed ENV address and ENV credentials without removing them or rewriting saved values' do
    old = fixture { [200, {}, '{"listen_port":51820}'] }
    candidate = fixture { [200, {}, '{"listen_port":51821}'] }
    configure_qbit(url(old))
    ENV.update('QBIT_ADDR' => url(candidate, '/torrent'), 'QBIT_API_KEY' => 'env-synthetic-key')

    expect { settings.integration_connection(qbit_key) }.to raise_error(Service::IntegrationError, /confirmation/)
    expect { migrate_qbit('', credentials: {}) }.to raise_error(Service::Settings::ValidationError, /Confirm the ENV/)
    expect(candidate.requests).to be_empty

    migrate_qbit('', credentials: {}, reuse: true)
    config, = settings.integration_connection(qbit_key)
    expect(config.values_at(:qbit_addr, :qbit_api_key)).to eq([ENV['QBIT_ADDR'], ENV['QBIT_API_KEY']])
    expect(Setting[name: 'qbit_addr'].value).to eq(url(old))
    expect(candidate.requests.pop(true)[:headers]['authorization']).to eq('Bearer env-synthetic-key')

    expect { migrate_qbit('', restore: true) }.to raise_error(Service::Settings::ValidationError, /Confirm the ENV/)
    expect { migrate_qbit('', restore: true, reuse: true) }
      .to raise_error(Service::Settings::ValidationError, /previous ENV address/)
    ENV.delete('QBIT_ADDR')
    ENV.delete('QBIT_API_KEY')
    migrate_qbit('', restore: true)
    expect(old.requests.pop(true)[:headers]['authorization']).to eq('Bearer old-synthetic-key')
  end

  it 'rejects stale activation if an integration setting changes while the loopback probe is in flight' do
    started = Queue.new
    resume = Queue.new
    candidate = fixture do
      started << true
      resume.pop
      [200, {}, '{"listen_port":51820}']
    end
    configure_qbit('http://127.0.0.1:1')
    revision = settings.integration_revision(qbit_key)
    worker = Thread.new do
      migrate_qbit(url(candidate), revision:)
    rescue Service::Settings::ValidationError => e
      e
    end
    Timeout.timeout(5) { started.pop }
    Service::Settings.new(encryption_key_path: key_path).set(:qbit_api_key, 'concurrent-synthetic-key')
    resume << true

    expect(Timeout.timeout(5) { worker.value }.message).to include('Integration settings changed')
    config, = settings.integration_connection(qbit_key)
    expect(config.values_at(:qbit_addr, :qbit_api_key))
      .to eq(['http://127.0.0.1:1', 'concurrent-synthetic-key'])
    expect(settings.previous_integrations).to be_empty
  ensure
    resume << true
    worker&.kill&.join
  end

  it 'preserves compressed IPv6 and equivalent escapes while retaining case and distinct path segments' do
    configure_qbit('https://[::1]/tenant/%7econtrol')
    settings.set(qbit_key, 'HTTPS://[0:0:0:0:0:0:0:1]:443/tenant/~control/')
    expect(settings.integration_connection(qbit_key).first[:qbit_addr]).to include('/tenant/~control/')
    %w[/tenant/~Control /tenant/~control/other].each do |path|
      expect { settings.set(qbit_key, "https://[::1]#{path}") }.to raise_error(Service::Settings::ValidationError)
    end
    identity = ->(path) { Service::IntegrationDestinations.identity(qbit_key, "https://[::1]#{path}") }
    expect(identity.call('/tenant/%2B')).not_to eq(identity.call('/tenant/+'))
  end

  it 'keeps an in-flight WireGuard operation pinned and defers activation and settings edits on that firewall' do # rubocop:disable Metrics/BlockLength
    started = Queue.new
    resume = Queue.new
    uuid = '11111111-1111-4111-8111-111111111111'
    original = fixture do |request|
      if request[:target].include?('get_server')
        started << true
        resume.pop
        [200, {}, '{"server":{"name":"synthetic-instance"}}']
      else
        [200, {}, '{"result":"saved"}']
      end
    end
    replacement = fixture { [200, {}, '{"rows":[]}'] }
    settings.set(opnsense_key, url(original))
    settings.set(:opnsense_api_key, 'original-key')
    settings.set(:opnsense_api_secret, 'original-secret')
    revision = settings.integration_revision(opnsense_key)
    operation = Thread.new do
      Service::Helpers.new.with_wireguard_config(expected_revision: revision) do |config|
        client = Service::Opnsense.new(config)
        original_instance = client.wireguard_instance(uuid)
        client.save_wireguard_instance(uuid, original_instance)
      end
    end
    Timeout.timeout(5) { started.pop }

    migrate = lambda do
      described_class.new(settings).migrate(
        opnsense_key,
        revision:, url: url(replacement), reuse: false,
        credentials: { 'opnsense_api_key' => 'replacement-key', 'opnsense_api_secret' => 'replacement-secret' }
      )
    end
    expect(&migrate).to raise_error(Service::Settings::ValidationError, /OPNsense is busy/)
    expect { settings.set(:opnsense_api_key, 'concurrent-key', revision:) }
      .to raise_error(Service::Settings::ValidationError, /OPNsense is busy/)
    expect(settings.integration_revision(opnsense_key)).to eq(revision)
    settings.set(qbit_key, 'https://unrelated.test')
    expect(settings.value(qbit_key)).to eq('https://unrelated.test')
    resume << true
    Timeout.timeout(5) { operation.value }
    migrate.call

    old_reads_and_writes = 2.times.map { original.requests.pop(true) }
    expect(old_reads_and_writes.map { |request| request[:method] }).to eq(%w[GET POST])
    expect(old_reads_and_writes.map { |request| request[:headers]['authorization'] })
      .to all(eq(Faraday::Utils.basic_header_from('original-key', 'original-secret')))
    expect(4.times.map { replacement.requests.pop(true)[:method] }).to all(eq('GET'))
    expect do
      Service::Helpers.new.with_wireguard_config(expected_revision: revision) { raise 'stale import admitted' }
    end
      .to raise_error(Service::IntegrationDestinations::StaleRevision)
  ensure
    resume << true
    operation&.kill&.join
  end
end
