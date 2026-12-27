require 'bundler/setup'
Bundler.require(:default)
require 'cgi'
require 'rack/mock'
require 'stringio'
require 'uri'
require 'webmock/rspec'
require_relative '../support/database_helper'
require_relative '../support/settings_secret_helper'
SpecDatabase.reset!
require_relative '../../service/helpers'
require_relative '../../service/qbit'
require_relative '../../service/seed'
require_relative '../../jobs/qbop'
require_relative '../../framework/uptime'
require_relative '../../framework/web'
require_relative '../../framework/api'
require_relative '../../framework/session_secret'
require_relative '../../framework/session_middleware'
require_relative '../../framework/authentication'
require_relative '../../framework/application'

Framework::Web.set :environment, :test
Framework::Web.set :run, false
Framework::Web.set :views, File.expand_path('../../views', __dir__)

# Exercises real sessions, route-bound CSRF tokens, and formatted HTTP access logging.
class SettingsSessionClient
  attr_reader :session, :access_log, :errors

  def initialize(app)
    @access_log = StringIO.new
    @errors = StringIO.new
    observer = lambda do |env|
      response = app.call(env)
      @session = env['rack.session'].to_hash
      @authentication = env['rodauth']
      response
    end
    @request = Rack::MockRequest.new(Rack::CommonLogger.new(observer, @access_log))
  end

  def get(path)
    record_cookie(@request.get(path, headers))
  end

  def post(path, params = {})
    record_cookie(@request.post(path, headers.merge(
                                        'CONTENT_TYPE' => 'application/x-www-form-urlencoded',
                                        input: Rack::Utils.build_query(params)
                                      )))
  end

  def token_for(path)
    CGI.unescapeHTML(@authentication.csrf_tag(path)[/name="_csrf" value="([^"]+)"/, 1])
  end

  private

  def headers
    { 'rack.errors' => @errors }.tap { |values| values['HTTP_COOKIE'] = @cookie if @cookie }
  end

  def record_cookie(response)
    @cookie = response['set-cookie'].split(';', 2).first if response['set-cookie']
    response
  end
end

RSpec.describe 'Browser Settings workflow' do # rubocop:disable Metrics/BlockLength
  include_context 'encrypted settings'

  let(:worker_health) { Service::SynchronizationHealth.new }

  around do |example|
    names = %w[WEB_AUTH_ENABLED WEB_SESSION_IDLE_SECONDS WEB_SESSION_MAX_AGE_SECONDS
               LOCAL_LOGIN_ENABLED OIDC_ENABLED OIDC_ISSUER OIDC_CLIENT_ID OIDC_CLIENT_SECRET
               OIDC_PUBLIC_URL OIDC_AUTO_REDIRECT]
    original = names.to_h { |name| [name, ENV[name]] }
    names.each { |name| ENV.delete(name) }
    example.run
  ensure
    original.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  before do
    SpecDatabase.reset!
    stub_const('Service::SynchronizationHealth::INSTANCE', worker_health)
    Framework::Authentication.rodauth.create_account(login: 'admin@example.com',
                                                     password: 'correct horse battery staple')
    @app = Framework::Application.build(session_secret_path: File.join(File.dirname(key_path), 'session_secret.txt'))
    @client = SettingsSessionClient.new(@app)
    login_page = @client.get('/login')
    token = CGI.unescapeHTML(login_page.body[/name="_csrf" value="([^"]+)"/, 1])
    @client.post('/login', login: 'admin@example.com', password: 'correct horse battery staple', _csrf: token)
  end

  it 'protects stored and overriding credentials across browser and API diagnostics without decryption' do
    secrets = SpecSettingsSecrets::CREDENTIALS.flat_map do |key, (env_name, _)|
      stored = "stored-private-#{key}"
      settings.set(key, stored)
      ENV[env_name] = "override-private-#{key}"
      [stored, ENV.fetch(env_name)]
    end
    secrets << File.read(key_path) << File.read(File.join(File.dirname(key_path), 'session_secret.txt'))
    Service::Seed.new
    expect(Service::SettingsEncryption).not_to receive(:new)

    responses = %w[/settings /about].map { |path| @client.get(path) }
    responses.concat(%w[/api/about /api/stats].map { |path| status_api_get(path) })
    expect(responses.map(&:status)).to all(eq(200))
    health = status_api_get('/api/health')
    expect(health.status).to eq(503) # No checks have run yet.
    (responses << health).each do |response|
      expect(response.body).not_to include(*secrets, @status_api_token, 'enc:v1:')
    end
  end

  it 'sanitizes legacy URLs consistently without changing integration addresses' do
    ENV['OPN_INTERFACE_ADDR'] = 'https://private%40user:private%2Fpass@[2001:db8::1]:8443/proxy/'
    ENV['QBIT_ADDR'] = 'http://192.0.2.1:8080/?token=private-query#private-fragment'
    ENV['GLUETUN_ADDR'] = 'https://private-user:private-pass@gluetun:8000/control/'
    [@client.get('/settings'), @client.get('/about'), status_api_get('/api/about')].each do |response|
      expect(response.status).to eq(200)
      expect(response.body).to include('https://***@[2001:db8::1]:8443/proxy/', '[invalid URL]',
                                       'https://***@gluetun:8000/control/')
      expect(response.body).not_to include('private%40user', 'private%2Fpass', 'private-query', 'private-fragment',
                                           'private-user', 'private-pass')
    end
    expect(Service::Helpers.new.env_variables).to include(
      opnsense_interface_addr: ENV.fetch('OPN_INTERFACE_ADDR'), qbit_addr: ENV.fetch('QBIT_ADDR'),
      gluetun_addr: ENV.fetch('GLUETUN_ADDR')
    )
  end

  it 'rejects ambiguous URL authorities in every diagnostic response' do
    ENV.update('GLUETUN_ADDR' => 'https://user%3Aprivate-gluetun-marker%40gateway.test/',
               'OPN_INTERFACE_ADDR' => 'http://host;token=private-opn-marker/',
               'QBIT_ADDR' => 'https://user%3Aprivate-qbit-marker%40gateway.test:8443/proxy/')
    [@client.get('/settings'), @client.get('/about'), status_api_get('/api/about')].each do |response|
      expect(response.status).to eq(200)
      expect(response.body).not_to include('private-gluetun-marker', 'private-opn-marker', 'private-qbit-marker')
      expect(response.body.scan('[invalid URL]').length).to be >= 3
    end
  end

  it 'keeps a masked proxy URL on blank submission and permits replacement and removal' do
    original = 'https://gateway.example/region-one/private-vpn-marker/'
    expect_settings_redirect(save(:gluetun_addr, original))
    page = @client.get('/settings')
    expect_settings_notice(page, :gluetun_addr, 'saved', restart: true)
    entry = card(page, :gluetun_addr)
    expect(entry).to include('Current value:', 'https://gateway.example/[redacted]', 'Replacement URL')
    expect([page.body, page.headers, @client.session].inspect).not_to include('private-vpn-marker')
    field = entry[/<input [^>]*type="url"[^>]*>/]
    expect(field).not_to include('required', '[redacted]')
    value = field[/value="([^"]*)"/, 1]
    expect(value).to eq('')

    path = '/settings/gluetun_addr'
    expect_settings_redirect(@client.post(path, value: value, _csrf: token(page, path),
                                                destination_revision: form_revision(page, path)))
    expect(@client.get('/settings').body).to include('GLUETUN_ADDR unchanged.')
    expect(Setting[name: 'gluetun_addr'].value).to eq(original)
    expect(Service::Helpers.new.env_variables[:gluetun_addr]).to eq(original)

    expect_settings_redirect(save(:gluetun_addr, 'https://replacement.test/control/'))
    expect(Service::Settings.new.value(:gluetun_addr)).to eq('https://replacement.test/control/')
    expect_settings_redirect(clear(:gluetun_addr))
    expect(Setting[name: 'gluetun_addr']).to be_nil
    expect(Service::Settings.new.value(:gluetun_addr)).to eq('http://gluetun:8000')
  end

  %w[tenant%5Bredacted%5Dinfo %5Bredacted%5D-extra].each do |segment|
    it "preserves a legitimate Gluetun proxy identifier containing #{segment}" do
      address = "https://gateway.example/proxy/#{segment}/"
      expect_settings_redirect(save(:gluetun_addr, address))
      expect(Setting[name: 'gluetun_addr']&.value).to eq(address)
      page = @client.get('/settings')
      expect(card(page, :gluetun_addr)).to include('https://gateway.example/[redacted]')
      expect(page.body).not_to include(segment)
    end
  end

  it 'never stores a diagnostic URL placeholder when a replacement is submitted' do
    original = 'https://gateway.example/private-path/'
    settings.set(:gluetun_addr, original)
    ['[invalid URL]', 'https://gateway.example/[redacted]', 'https://***@gateway.example/control/',
     'https://gateway.example/%5Bredacted%5D'].each do |placeholder|
      expect_settings_redirect(save(:gluetun_addr, placeholder))
      expect(@client.get('/settings').body).to include('GLUETUN_ADDR must be')
      expect(Setting[name: 'gluetun_addr'].value).to eq(original)
    end
  end

  %i[opnsense_interface_addr qbit_addr].each do |key|
    it "preserves masked legacy #{key} until explicitly replaced" do
      original = 'https://private-legacy-user:private-legacy-password@integration.test/'
      Setting.create(name: key.to_s, value: original)
      page = @client.get('/settings')
      expect(page.body).not_to include('private-legacy-')
      expect(card(page, key)).to include('https://***@integration.test/', 'Replacement URL', 'value=""')
      expect_settings_redirect(save(key, ''))
      expect(Service::Settings.new.value(key)).to eq(original)
      expect_settings_redirect(save(key, 'https://replacement.test/'))
      expect(Service::Settings.new.value(key)).to eq('https://replacement.test/')
    end
  end

  it 'reports WireGuard target failures without forwarding downstream messages to browser or API' do
    settings.set(:opnsense_interface_addr, 'https://firewall.test')
    settings.set(:opnsense_api_key, 'private-key')
    settings.set(:opnsense_api_secret, 'private-secret')
    url = 'https://firewall.test/api/wireguard/server/search_server?rowCount=-1'
    stub_request(:get, url).to_return(status: 401, body: 'private-response').times(2)
                           .then.to_return(body: 'private-malformed').times(2)
                           .then.to_raise(Faraday::TimeoutError.new('private-timeout'))
    ['HTTP 401', 'invalid JSON response', 'connection timed out'].each do |diagnostic|
      page = @client.get('/tools')
      api = status_api_get('/api/tools/wireguard-targets')
      expect(page.status).to eq(200)
      expect(api.status).to eq(422)
      [page, api].each do |response|
        expect(response.body).to include(diagnostic)
        expect(response.body).not_to include('private-', @status_api_token)
        expect(response['cache-control']).to eq('private, no-store')
      end
    end
  end

  def settings_rows
    Setting.exclude(name: Framework::ActiveSessions::POLICY_SETTING)
  end

  def card(response, key)
    response.body[%r{<fieldset class="setting-card[^"]*" id="setting-card-#{Regexp.escape(key.to_s)}">.*?</fieldset>}m]
  end

  def token(response, path)
    form = response.body[%r{<form action="#{Regexp.escape(path)}" method="post".*?</form>}m]
    CGI.unescapeHTML(form[/name="_csrf" value="([^"]+)"/, 1])
  end

  def form_revision(response, path)
    form = response.body[%r{<form action="#{Regexp.escape(path)}" method="post".*?</form>}m]
    form[/name="destination_revision" value="([^"]+)"/, 1]
  end

  def save(key, value)
    page = @client.get('/settings')
    path = "/settings/#{key}"
    @client.post(path, value: value, _csrf: token(page, path), destination_revision: form_revision(page, path))
  end

  def clear(key)
    page = @client.get('/settings')
    path = "/settings/#{key}/delete"
    @client.post(path, _csrf: token(page, path), destination_revision: form_revision(page, path))
  end

  it 'rejects a credential form that was opened before a destination change' do
    settings.set(:qbit_addr, 'https://old-qbit.test')
    old_page = @client.get('/settings')
    path = '/settings/qbit_api_key'
    settings.set(:qbit_addr, 'https://new-qbit.test')

    response = @client.post(path, value: 'synthetic-old-destination-key', _csrf: token(old_page, path),
                                  destination_revision: form_revision(old_page, path))

    expect_settings_redirect(response)
    expect(@client.get('/settings').body).to include('Integration settings changed')
    expect(Setting[name: 'qbit_api_key']).to be_nil
  end

  it 'rejects a stale importer form before parsing its private configuration or calling the new firewall' do
    settings.set(:opnsense_interface_addr, 'https://old-firewall.test')
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_return(instances: [], peers: [])
    page = @client.get('/tools')
    path = '/wireguard-import'
    settings.set(:opnsense_interface_addr, 'https://new-firewall.test')
    expect(Service::ProtonWireguard).not_to receive(:new)
    expect(Service::Opnsense).not_to receive(:new)

    response = @client.post(path, wireguardconfig: 'synthetic-private-profile', _csrf: token(page, path),
                                  destination_revision: form_revision(page, path))

    expect(response.status).to eq(409)
    expect(response.body).to include('Integration settings changed')
    expect(response.body).not_to include('synthetic-private-profile')
  end

  it 'does not probe or persist a cancelled destination confirmation' do
    page = @client.get('/settings')
    path = '/settings/integrations/qbit_addr'
    expect(Service::Qbit).not_to receive(:new)

    response = @client.post(path, address_value: 'https://new-qbit.test', qbit_api_key: 'synthetic-key',
                                  _csrf: token(page, path), destination_revision: form_revision(page, path))

    expect_settings_redirect(response)
    expect(@client.get('/settings').body).to include('Confirm the integration destination')
    expect(settings_rows).to be_empty
  end

  it 'activates a validated destination without clearing saved credentials first' do
    settings.set(:qbit_addr, 'https://old-qbit.test')
    settings.set(:qbit_api_key, 'synthetic-original-key')
    page = @client.get('/settings')
    path = '/settings/integrations/qbit_addr'
    probe = stub_request(:get, 'https://new-qbit.test/torrent/api/v2/app/preferences')
            .with(headers: { 'Authorization' => 'Bearer synthetic-replacement-key' })
            .to_return(body: '{"listen_port":51820}')

    response = @client.post(path, address_value: 'https://new-qbit.test/torrent', confirm_destination: 'yes',
                                  qbit_api_key: 'synthetic-replacement-key', _csrf: token(page, path),
                                  destination_revision: form_revision(page, path), action: 'migrate')

    expect_settings_redirect(response)
    expect(probe).to have_been_requested.once
    expect(settings.previous_integrations).to eq(qbit_addr: 'https')
    page = @client.get('/settings')
    expect(page.body).to include('Integration destination confirmed')
    expect(page.body).not_to include('synthetic-replacement-key', 'synthetic-original-key', 'enc:v1:')
    expect(page.body).to include('The restore probe verifies the HTTPS certificate and hostname.')
  end

  it 'warns when a restore probe uses the current TLS opt-out and rejects stale verification confirmation' do
    settings.set(:qbit_addr, 'https://old-qbit.test')
    settings.set(:qbit_api_key, 'synthetic-old-key')
    candidate = 'https://new-qbit.test'
    stub_request(:get, "#{candidate}/api/v2/app/preferences").to_return(body: '{"listen_port":51820}')
    Service::IntegrationMigration.new(settings).migrate(:qbit_addr, revision: settings.integration_revision(:qbit_addr),
                                                                    url: candidate, credentials: {}, reuse: true)
    path = '/settings/integrations/qbit_addr'
    page = @client.get('/settings')

    ENV['QBIT_SSL_VERIFY'] = 'false'
    unchecked = @client.get('/settings')
    expect(unchecked.body).to include('The restore probe uses unverified HTTPS.')
    expect(unchecked.body).not_to include('The restore probe verifies the HTTPS certificate and hostname.')

    old_probe = stub_request(:get, 'https://old-qbit.test/api/v2/app/preferences')
    response = @client.post(path, action: 'restore', confirm_destination: 'yes', _csrf: token(page, path),
                                  destination_revision: form_revision(page, path))
    expect_settings_redirect(response)
    expect(@client.get('/settings').body).to include('Integration settings changed')
    expect(old_probe).not_to have_been_requested
  end

  it 'keeps the running worker TLS warning and legacy API flag until restart enables verification' do
    settings.set(:port_source, 'gluetun')
    settings.set(:gluetun_addr, 'https://gluetun.test')
    settings.set(:gluetun_ssl_verify, false)
    %i[opnsense_skip qbit_skip].each { |key| settings.set(key, true) }
    source_request = stub_request(:get, 'https://gluetun.test/v1/portforward').to_return(body: '{"port":51820}')
    job = start_synchronization

    expect_settings_redirect(save(:gluetun_ssl_verify, 'true'))
    job.send(:run_loop_iteration)
    expect(source_request).to have_been_requested.once
    page = @client.get('/settings')
    expect(page.body).to include('The running worker uses unverified HTTPS for GLUETUN_SSL_VERIFY',
                                 'Restart qbop to enable HTTPS certificate verification for GLUETUN_SSL_VERIFY')
    expect(card(page, :gluetun_ssl_verify)).to include('Configured verification: <strong>enabled</strong>',
                                                       'Running verification: <strong>disabled</strong>')
    expect_about_gluetun_tls(configured: true, running: false)

    start_synchronization
    page = @client.get('/settings')
    expect(page.body).not_to include('The running worker uses unverified HTTPS')
    expect(card(page, :gluetun_ssl_verify)).not_to include('Running verification:')
    expect_about_gluetun_tls(configured: true, running: true)

    settings.set(:port_source, 'proton')
    start_synchronization
    expect(card(@client.get('/settings'), :gluetun_ssl_verify)).to include('Running verification: unavailable.')
    expect_about_gluetun_tls(configured: true, running: nil)
  end

  it 'reports the configured TLS opt-out before restart and warns when the restarted worker uses it' do
    settings.set(:port_source, 'gluetun')
    settings.set(:gluetun_addr, 'https://gluetun.test')
    settings.set(:gluetun_ssl_verify, true)
    %i[opnsense_skip qbit_skip].each { |key| settings.set(key, true) }
    source_request = stub_request(:get, 'https://gluetun.test/v1/portforward').to_return(body: '{"port":51820}')
    job = start_synchronization
    expect_about_gluetun_tls(configured: true, running: true)

    expect_settings_redirect(save(:gluetun_ssl_verify, 'false'))
    job.send(:run_loop_iteration)
    page = @client.get('/settings')
    expect(page.body).to include('HTTPS certificate verification is configured off for GLUETUN_SSL_VERIFY')
    expect(page.body).not_to include('The running worker uses unverified HTTPS')
    expect(card(page, :gluetun_ssl_verify)).to include('Configured verification: <strong>disabled</strong>',
                                                       'Running verification: <strong>enabled</strong>')
    expect_about_gluetun_tls(configured: false, running: true)

    start_synchronization.send(:run_loop_iteration)
    expect(source_request).to have_been_requested.twice
    page = @client.get('/settings')
    expect(page.body).to include('The running worker uses unverified HTTPS for GLUETUN_SSL_VERIFY')
    expect(card(page, :gluetun_ssl_verify)).not_to include('Running verification:')
    expect_about_gluetun_tls(configured: false, running: false)
  end

  def expect_about_gluetun_tls(configured:, running:)
    about = JSON.parse(status_api_get('/api/about').body)
    flag = 'gluetun_ssl_verify'
    expect(about.dig('tls_verification', flag)).to eq('configured' => configured, 'running' => running)
    expect(about.dig('env_variables', flag)).to eq(running.nil? ? configured : running)
  end

  context 'with a running synchronization job' do # rubocop:disable Metrics/BlockLength
    let(:migration_path) { '/settings/integrations/qbit_addr' }
    let(:old_qbit_url) { 'https://old-qbit.test' }
    let(:old_qbit_api) { "#{old_qbit_url}/api/v2" }
    let(:new_qbit_api) { 'https://new-qbit.test/api/v2' }
    let(:old_qbit_auth) { { 'Authorization' => 'Bearer old-fixture-key' } }
    let(:source_request) do
      stub_request(:get, 'http://gluetun:8000/v1/portforward').to_return(body: '{"port":51820}')
    end

    before do
      settings.set(:port_source, 'gluetun')
      settings.set(:required_attempts, 1)
      settings.set(:qbit_addr, old_qbit_url)
      settings.set(:qbit_api_key, 'old-fixture-key')
      apply_response = double(status: 200, body: '{"status":"ok"}')
      firewall = instance_double(Service::Opnsense, get_alias_uuid: 'alias-uuid',
                                                    get_alias_value: 51_820, apply_changes: apply_response)
      allow(Service::Opnsense).to receive(:new).and_return(firewall)
      @firewall = firewall
      @old_read = stub_request(:get, "#{old_qbit_api}/app/preferences")
                  .with(headers: old_qbit_auth).to_return(body: '{"listen_port":12345}')
      @old_write = stub_request(:post, "#{old_qbit_api}/app/setPreferences")
                   .with(headers: old_qbit_auth).to_return(status: 200)
      source_request
      @job = start_synchronization
      @job.send(:run_loop_iteration)
    end

    def submit_qbit_migration(confirm: 'yes', address: 'https://new-qbit.test', key: 'new-fixture-key')
      page = @client.get('/settings')
      @client.post(migration_path, address_value: address, confirm_destination: confirm,
                                   qbit_api_key: key, _csrf: token(page, migration_path),
                                   destination_revision: form_revision(page, migration_path), action: 'migrate')
    end

    it 'suspends only the migrated integration until restart' do
      candidate = stub_request(:get, "#{new_qbit_api}/app/preferences").to_return(body: '{"listen_port":12345}')
      candidate_write = stub_request(:post, "#{new_qbit_api}/app/setPreferences").to_return(status: 200)
      expect_settings_redirect(submit_qbit_migration(key: 'old-fixture-key'))

      @job.send(:run_loop_iteration)

      expect(@old_read).to have_been_requested.once
      expect(@old_write).to have_been_requested.once
      expect(source_request).to have_been_requested.twice
      expect(@firewall).to have_received(:get_alias_uuid).twice
      expect(candidate).to have_been_requested.once
      expect(candidate_write).not_to have_been_requested

      start_synchronization.send(:run_loop_iteration)
      expect(candidate).to have_been_requested.twice
      expect(candidate_write).to have_been_requested.once
      expect(@firewall).to have_received(:apply_changes).once
    end

    it 'continues synchronization after failed and cancelled migrations' do
      candidate = stub_request(:get, "#{new_qbit_api}/app/preferences").to_return(status: 401)
      expect_settings_redirect(submit_qbit_migration)
      expect(@client.get('/settings').body).to include('Integration migration failed')
      @job.send(:run_loop_iteration)
      expect(@old_write).to have_been_requested.twice

      expect_settings_redirect(submit_qbit_migration(confirm: ''))
      expect(@client.get('/settings').body).to include('Confirm the integration destination')
      @job.send(:run_loop_iteration)
      expect(@old_read).to have_been_requested.times(3)
      expect(@old_write).to have_been_requested.times(3)
      expect(candidate).to have_been_requested.once
    end

    {
      'the same URL' => %w[https://old-qbit.test https://old-qbit.test],
      'a trailing slash' => %w[https://old-qbit.test/torrent https://old-qbit.test/torrent/],
      'different hostname case' => %w[https://old-qbit.test https://OLD-QBIT.test],
      'an explicit default port' => %w[https://old-qbit.test https://old-qbit.test:443],
      'an expanded IPv6 address' => %w[https://[2001:db8::1] https://[2001:db8:0:0:0:0:0:1]]
    }.each do |description, (running_url, candidate_url)|
      context "when confirming #{description}" do
        let(:old_qbit_url) { running_url }

        it 'continues synchronization at the same destination' do
          stub_request(:get, "#{candidate_url.delete_suffix('/')}/api/v2/app/preferences")
            .with(headers: old_qbit_auth).to_return(body: '{"listen_port":12345}')
          expect_settings_redirect(submit_qbit_migration(address: candidate_url, key: 'old-fixture-key'))
          expect(@client.get('/settings').body).to include('Integration destination confirmed')

          @job.send(:run_loop_iteration)

          expect(@old_write).to have_been_requested.twice
        end
      end
    end

    it 'suspends qBittorrent after activating new credentials at the same destination' do
      new_auth = { 'Authorization' => 'Bearer new-fixture-key' }
      candidate = stub_request(:get, "#{old_qbit_api}/app/preferences")
                  .with(headers: new_auth).to_return(body: '{"listen_port":12345}')
      candidate_write = stub_request(:post, "#{old_qbit_api}/app/setPreferences")
                        .with(headers: new_auth).to_return(status: 200)
      expect_settings_redirect(submit_qbit_migration(address: old_qbit_url))
      expect(@client.get('/settings').body).to include('Integration destination confirmed')

      @job.send(:run_loop_iteration)
      expect(@old_read).to have_been_requested.once
      expect(@old_write).to have_been_requested.once
      expect(candidate).to have_been_requested.once
      expect(candidate_write).not_to have_been_requested
      expect(@firewall).to have_received(:get_alias_uuid).twice

      start_synchronization.send(:run_loop_iteration)
      expect(candidate).to have_been_requested.twice
      expect(candidate_write).to have_been_requested.once
    end

    it 'suspends qBittorrent after activation with a changed skip setting' do
      settings.set(:qbit_skip, true)
      expect_settings_redirect(submit_qbit_migration(address: old_qbit_url, key: 'old-fixture-key'))
      expect(@client.get('/settings').body).to include('Integration destination confirmed')

      @job.send(:run_loop_iteration)
      expect(@old_read).to have_been_requested.twice
      expect(@old_write).to have_been_requested.once
      expect(@firewall).to have_received(:get_alias_uuid).twice

      start_synchronization.send(:run_loop_iteration)
      expect(@old_read).to have_been_requested.twice
      expect(@firewall).to have_received(:get_alias_uuid).exactly(3).times
    end

    it 'stops using the old port source and its port after migrating a running Gluetun integration' do
      candidate = stub_request(:get, 'https://new-gluetun.test/v1/portforward').to_return(body: '{"port":23456}')
      page = @client.get('/settings')
      path = '/settings/integrations/gluetun_addr'
      response = @client.post(path, address_value: 'https://new-gluetun.test', confirm_destination: 'yes',
                                    _csrf: token(page, path), destination_revision: form_revision(page, path),
                                    action: 'migrate')
      expect_settings_redirect(response)

      @job.send(:run_loop_iteration)
      expect(source_request).to have_been_requested.once
      expect(@old_write).to have_been_requested.once
      expect(@firewall).to have_received(:get_alias_uuid).once
      expect(candidate).to have_been_requested.once

      allow(@firewall).to receive(:get_alias_value).and_return(23_456)
      start_synchronization.send(:run_loop_iteration)
      expect(candidate).to have_been_requested.twice
      expect(Source[name: 'gluetun'].get_current_port).to eq(23_456)
    end
  end

  context 'with an unconfirmed ENV Gluetun destination' do # rubocop:disable Metrics/BlockLength
    around do |example|
      ENV.update('PORT_SOURCE' => 'gluetun', 'GLUETUN_ADDR' => 'https://gluetun.test/control',
                 'GLUETUN_API_KEY' => 'gluetun-fixture-key', 'OPN_SKIP' => 'true', 'QBIT_SKIP' => 'true')
      example.run
    end

    it 'pauses synchronization and keeps Settings available for recovery' do # rubocop:disable Metrics/BlockLength
      probe = stub_request(:get, 'https://gluetun.test/control/v1/portforward')
              .with(headers: { 'X-API-Key' => 'gluetun-fixture-key' }).to_return(body: '{"port":51820}')
      log = StringIO.new
      allow_any_instance_of(Service::Helpers).to receive(:logger_instance).and_return(Logger.new(log))
      Service::Seed.new
      job = Qbop.allocate
      job.perform
      expect(JSON.parse(status_api_get('/api/health').body)['worker']).to eq('configuration_error')
      expect(log.string).to include('GLUETUN_ADDR needs destination confirmation in Settings.')
      expect(log.string).not_to include('gluetun-fixture-key')
      expect(probe).not_to have_been_requested

      path = '/settings/integrations/gluetun_addr'
      page = @client.get('/settings')
      expect(page.status).to eq(200)
      expect(page.body).to include('Confirm or move this integration')
      expect(page.body).not_to include('gluetun-fixture-key')
      response = @client.post(path, confirm_destination: 'yes', reuse_credentials: 'yes',
                                    _csrf: token(page, path), destination_revision: form_revision(page, path),
                                    action: 'migrate')
      expect_settings_redirect(response)
      expect(@client.get('/settings').body).to include('Integration destination confirmed')

      start_synchronization.send(:run_loop_iteration)
      expect(probe).to have_been_requested.twice
      expect(Source[name: 'gluetun'].get_current_port).to eq(51_820)
    end
  end

  def expect_settings_redirect(response)
    expect(response.status).to eq(303)
    expect(URI(response['location'])).to have_attributes(path: '/settings', query: nil)
    expect(response['cache-control']).to include('no-store')
  end

  def expect_settings_notice(page, key, action, restart:)
    notice = page.body[%r{<div class="terminal-alert terminal-alert-primary" role="status">.*?</div>}m]
    expect(notice).to include("#{Service::Settings.new.metadata(key).label} #{action}.")
    expect(notice.include?('Restart qbop to apply this change')).to eq(restart)
  end

  def start_synchronization
    Service::Seed.new
    allow_any_instance_of(Service::Helpers).to receive(:logger_instance).and_return(Logger.new(StringIO.new))
    Qbop.allocate.tap do |job|
      worker_health.worker = :starting
      job.send(:initialize_dependencies)
      worker_health.worker = :running
    end
  end

  def record_recent_sync(port, targets: %i[opnsense qbit])
    worker_health.observed(port, at: Framework::Lifecycle.clock)
    targets.each { |target| worker_health.reconciled(target, port) }
  end

  def status_api_get(path)
    @status_api_token ||= ApiKey.issue('status regression', scope: 'both').token
    Rack::MockRequest.new(@app).get(path, 'HTTP_AUTHORIZATION' => "Bearer #{@status_api_token}")
  end

  context 'OPNsense status for a replacement target' do # rubocop:disable Metrics/BlockLength
    let(:original_address) { 'https://original-firewall.test' }
    let(:original_alias) { 'original_alias' }
    let(:original_uuid) { '11111111-1111-4111-8111-111111111111' }
    let(:replacement_uuid) { '22222222-2222-4222-8222-222222222222' }
    let(:opnsense_record) { 43_200 }

    def alias_content(uuid, port = '51820')
      JSON.generate(alias: { aliases: { alias: { uuid => { content: { '0' => { value: port } } } } } })
    end

    def expect_unobserved_opnsense_status # rubocop:disable Metrics/AbcSize
      page = @client.get('/partials/status')
      expect(page.body).to include('alias port: unknown', 'Waiting for a saved alias read.')
      expect(page.body).not_to include('Saved alias reconciled', 'Alias apply pending.', 'alias port: 51820')
      stats = JSON.parse(status_api_get('/api/stats').body)
      expect(stats.dig('stats', 'opnsense')).to eq(
        'current_port' => 0, 'last_changed' => nil, 'last_checked' => nil, 'delta' => 'unknown', 'connected' => false
      )
      health = status_api_get('/api/health')
      expect(health.status).to eq(503)
      expect(JSON.parse(health.body).dig('health', 'opnsense')).to eq(503)
    end

    def expect_historical_opnsense_record
      page = @client.get('/partials/status')
      expect(page.body).to include('opnsense: 0d, 12h, 0m, 0s<br>')
      stats = JSON.parse(status_api_get('/api/stats').body)
      expect(stats.dig('records', 'longest_time_on_same_port', 'opnsense')).to be(opnsense_record)
    end

    before do
      settings.set(:port_source, 'gluetun')
      settings.set(:qbit_skip, true)
      settings.set(:opnsense_interface_addr, original_address)
      settings.set(:opnsense_alias_name, original_alias)
      stub_request(:get, 'http://gluetun:8000/v1/portforward').to_return(body: '{"port":51820}')
      stub_request(:get, "#{original_address}/api/firewall/alias/get_alias_uuid/#{original_alias}")
        .to_return(body: JSON.generate(uuid: original_uuid))
      stub_request(:get, "#{original_address}/api/firewall/alias/get").to_return(body: alias_content(original_uuid))
      stub_request(:post, "#{original_address}/api/firewall/alias/reconfigure").to_return(body: '{"status":"ok"}')
      start_synchronization.send(:run_loop_iteration)
      Source[name: 'opnsense'].stat.update(same_port: opnsense_record)
    end

    it 'keeps same-target freshness but hides status when that alias resolves to a different UUID' do
      WebMock.reset_executed_requests!
      reconfigure = stub_request(:post, "#{original_address}/api/firewall/alias/reconfigure")
      restarted = start_synchronization
      expect_unobserved_opnsense_status
      expect_historical_opnsense_record
      restarted.send(:run_loop_iteration)
      expect(@client.get('/partials/status').body).to include('Saved alias reconciled')
      expect(reconfigure).not_to have_been_requested

      stub_request(:get, "#{original_address}/api/firewall/alias/get").to_timeout
      restarted.send(:run_loop_iteration)
      expect(@client.get('/partials/status').body).to include('Saved alias reconciled')
      expect(status_api_get('/api/health').status).to eq(200)

      stub_request(:get, "#{original_address}/api/firewall/alias/get_alias_uuid/#{original_alias}")
        .to_return(body: JSON.generate(uuid: replacement_uuid))
      restarted.send(:run_loop_iteration)
      expect_unobserved_opnsense_status
      expect(reconfigure).not_to have_been_requested
    end

    replacements = { opnsense_alias_name: 'replacement_alias', opnsense_interface_addr: 'https://replacement-firewall.test' }
    replacements.each do |key, value|
      it "withholds status after changing #{key} until the replacement alias is readable" do # rubocop:disable Metrics/BlockLength
        expect(@client.get('/partials/status').body).to include('alias port: 51820', 'Saved alias reconciled')
        expect_historical_opnsense_record
        expect_settings_redirect(save(key, value))
        expect_unobserved_opnsense_status
        expect_historical_opnsense_record
        WebMock.reset_executed_requests!

        target = Source[name: 'opnsense']
        history = PortTransition.first
        original_history = history.values.dup
        original_scope = target.counter.opnsense_target
        target.set_pending_apply(51_820, [history.id])

        configured = Service::Settings.new
        address = configured.value(:opnsense_interface_addr)
        alias_name = configured.value(:opnsense_alias_name)
        resolve = stub_request(:get, "#{address}/api/firewall/alias/get_alias_uuid/#{alias_name}")
                  .to_return(status: 404).then.to_return(body: JSON.generate(uuid: replacement_uuid))
        read = stub_request(:get, "#{address}/api/firewall/alias/get")
               .to_return(body: '{"alias":{}}').then.to_return(body: alias_content(replacement_uuid, '56789'))
        apply = stub_request(:post, "#{address}/api/firewall/alias/reconfigure")
                .to_return(status: 500).then.to_return(body: '{"status":"ok"}')
        restarted = start_synchronization
        expect_unobserved_opnsense_status
        restarted.send(:run_loop_iteration)
        expect_unobserved_opnsense_status
        expect_historical_opnsense_record
        expect(read).not_to have_been_requested
        restarted.send(:run_loop_iteration)
        expect_unobserved_opnsense_status
        expect_historical_opnsense_record
        expect(resolve).to have_been_requested.twice
        expect(read).to have_been_requested.once
        expect(apply).not_to have_been_requested
        expect(Source[name: 'opnsense'].pending_apply_transition_ids).to eq([history.id])

        stub_request(:get, 'http://gluetun:8000/v1/portforward').to_return(body: '{"port":56789}')
        now = 100
        allow(Framework::Lifecycle).to receive(:clock) { now }
        restarted.send(:run_loop_iteration)
        expect(@client.get('/partials/status').body).to include('alias port: 56789', 'Alias reconciliation failed.')
        stats = JSON.parse(status_api_get('/api/stats').body)
        expect(stats.dig('stats', 'opnsense')).to include(
          'current_port' => 56_789, 'last_changed' => nil, 'connected' => true
        )
        expect_historical_opnsense_record
        now += 59
        restarted.send(:run_loop_iteration)
        expect(@client.get('/partials/status').body).to include('alias port: 56789', 'Alias reconciliation failed.')
        expect(apply).to have_been_requested.once

        now += 1
        restarted.send(:run_loop_iteration)
        expect(@client.get('/partials/status').body).to include('alias port: 56789', 'Saved alias reconciled')
        expect_historical_opnsense_record
        expect(status_api_get('/api/health').status).to eq(200)
        expect(apply).to have_been_requested.twice
        expect(history.refresh.values).to eq(original_history)
        inactive = JSON.parse(Source[name: 'opnsense'].counter.opnsense_inactive_pending_applies)
        expect(inactive[original_scope]).to eq([51_820, [history.id]])
      end
    end
  end

  def make_credential_unreadable(failure)
    settings.set(:gluetun_api_key, 'private-recovery-credential')
    forbidden = ['private-recovery-credential', Setting[name: 'gluetun_api_key'].value, File.read(key_path)]
    case failure
    when :malformed
      Setting[name: 'gluetun_api_key'].update(value: 'enc:v1:private-malformed-ciphertext')
    when :missing_key then File.unlink(key_path)
    when :corrupt_key then File.write(key_path, 'private-corrupt-key')
    end
    forbidden + ['private-malformed-ciphertext', 'private-corrupt-key', 'enc:v1:']
  end

  it 'renders all 25 settings with five settings-table queries including the theme lookup' do
    output = StringIO.new
    logger = Logger.new(output)
    DB.loggers << logger

    page = @client.get('/settings')

    expect(page.status).to eq(200)
    expect(page.body.scan('id="setting-card-').size).to eq(27)
    expect(output.string.lines.count { |line| line.match?(/SELECT.*FROM [`"\[]?settings/i) }).to eq(5)
  ensure
    DB.loggers.delete(logger)
  end

  context 'WireGuard configuration isolation' do # rubocop:disable Metrics/BlockLength
    let(:opnsense_connection) do
      { opnsense_interface_addr: 'https://firewall', opnsense_ssl_verify: true,
        opnsense_api_key: 'opn-private-key', opnsense_api_secret: 'opn-private-secret' }
    end

    before do
      opnsense_connection.each { |key, value| settings.set(key, value) }
      (SpecSettingsSecrets::CREDENTIALS.keys - %i[opnsense_api_key opnsense_api_secret]).each do |key|
        Setting.create(name: key.to_s, value: 'enc:v1:unreadable-unrelated-credential')
      end
    end

    def wireguard_api_import
      @status_api_token ||= ApiKey.issue('WireGuard regression', scope: 'both').token
      revision = settings.integration_revision(:opnsense_interface_addr)
      Rack::MockRequest.new(@app).post(
        '/api/tools/wireguard-import',
        'HTTP_AUTHORIZATION' => "Bearer #{@status_api_token}", 'CONTENT_TYPE' => 'application/json',
        input: { config: 'test-wireguard-input', instance_uuid: 'instance', peer_uuid: 'peer',
                 rename_peer: true, destination_revision: revision }.to_json
      )
    end

    def expect_working_wireguard(connection) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
      requests = %w[server/search_server client/search_client].map do |path|
        stub_request(:get, "#{connection[:opnsense_interface_addr]}/api/wireguard/#{path}?rowCount=-1")
          .with(basic_auth: connection.values_at(:opnsense_api_key, :opnsense_api_secret))
          .to_return(body: '{"rows":[]}')
      end
      expect(Service::Opnsense).to receive(:new).with(connection).exactly(3).times.and_call_original
      parsed = { instance: {}, peer: {} }
      allow_any_instance_of(Service::ProtonWireguard).to receive(:import).with('test-wireguard-input')
                                                                         .and_return(parsed)
      rotation = instance_double(Service::ProtonWireguardRotation)
      expect(Service::ProtonWireguardRotation).to receive(:new).with(connection).twice.and_return(rotation)
      expect(rotation).to receive(:rotate).with(parsed, instance_uuid: 'instance', peer_uuid: 'peer', rename_peer: true)
                                          .twice.and_return(instance_name: 'proton-instance', peer_name: 'proton-peer')

      page = @client.get('/tools')
      expect(page.status).to eq(200)
      imported = @client.post('/wireguard-import', wireguardconfig: 'test-wireguard-input',
                                                   wireguardinstance: 'instance', wireguardpeer: 'peer',
                                                   wireguardrenamepeer: 'true',
                                                   destination_revision: form_revision(page, '/wireguard-import'),
                                                   _csrf: @client.token_for('/wireguard-import'))
      expect(imported.status).to eq(200)
      expect(imported.body).to include('updated instance proton-instance and peer proton-peer')
      targets = status_api_get('/api/tools/wireguard-targets')
      expect(targets.status).to eq(200)
      expect(JSON.parse(targets.body)).to include('wireguard_targets' => { 'instances' => [], 'peers' => [] })
      api_imported = wireguard_api_import
      expect(api_imported.status).to eq(200)
      expect(JSON.parse(api_imported.body)).to eq(
        'wireguard_import' => { 'instance_name' => 'proton-instance', 'peer_name' => 'proton-peer' }
      )
      [page, imported, targets, api_imported].each do |response|
        expect(response.body).not_to include(connection[:opnsense_api_key], connection[:opnsense_api_secret],
                                             'unreadable-unrelated-credential', 'enc:v1:', 'test-wireguard-input')
      end
      requests.each { |request| expect(request).to have_been_requested.times(3) }
    end

    it 'uses only the required encrypted OPNsense credentials for web and API tools' do
      expect_working_wireguard(opnsense_connection)
    end

    %i[missing_key corrupt_key].each do |failure|
      it "uses authoritative ENV connection values without key access despite #{failure}" do
        ENV.update('OPN_INTERFACE_ADDR' => 'https://firewall', 'OPN_SSL_VERIFY' => 'TRUE',
                   'OPN_API_KEY' => 'env-private-key', 'OPN_API_SECRET' => 'env-private-secret')
        failure == :missing_key ? File.unlink(key_path) : File.write(key_path, 'corrupt-private-key-file')
        expect(Service::SettingsEncryption).not_to receive(:new)
        expect(Service::SettingsEncryptionKey).not_to receive(:new)

        expect_working_wireguard(opnsense_interface_addr: 'https://firewall', opnsense_ssl_verify: true,
                                 opnsense_api_key: 'env-private-key', opnsense_api_secret: 'env-private-secret')

        if failure == :missing_key
          expect(File.exist?(key_path)).to be(false)
        else
          expect(File.read(key_path)).to eq('corrupt-private-key-file')
        end
      end
    end

    %i[opnsense_api_key opnsense_api_secret missing_key corrupt_key].each do |failure| # rubocop:disable Metrics/BlockLength
      it "fails closed before client construction for required credential failure #{failure}" do # rubocop:disable Metrics/BlockLength
        forbidden = Setting.select_map(:value) + [File.read(key_path), 'opn-private-key', 'opn-private-secret']
        case failure
        when :missing_key then File.unlink(key_path)
        when :corrupt_key then File.write(key_path, 'corrupt-private-key-file')
        else Setting[name: failure.to_s].update(value: 'enc:v1:unreadable-required-credential')
        end
        allow_any_instance_of(Service::ProtonWireguard).to receive(:import).and_return(instance: {}, peer: {})
        expect(Service::Opnsense).not_to receive(:new)
        expect(Service::ProtonWireguardRotation).not_to receive(:new)
        expect(@client.get('/settings').status).to eq(200)
        csrf = @client.token_for('/wireguard-import')
        revision = settings.integration_revision(:opnsense_interface_addr)
        operations = [
          -> { @client.get('/tools') },
          lambda {
            @client.post('/wireguard-import', wireguardconfig: 'test-wireguard-input', _csrf: csrf,
                                              destination_revision: revision)
          },
          -> { status_api_get('/api/tools/wireguard-targets') },
          -> { wireguard_api_import }
        ]
        operations.each do |operation|
          expect(&operation).to raise_error(Service::Settings::ConfigurationError) do |error|
            expect(error.cause).to be_nil
            expect(error.full_message).not_to include(*forbidden, 'unreadable-required-credential',
                                                      'corrupt-private-key-file', 'enc:v1:')
          end
        end
      end
    end

    it 'keeps disabled responses, login, Bearer authentication and CSRF checks ahead of credential reads' do
      settings.set(:opnsense_skip, true)
      File.unlink(key_path)
      expect(Service::SettingsEncryption).not_to receive(:new)
      expect(Service::Opnsense).not_to receive(:new)
      expect(Service::ProtonWireguard).not_to receive(:new)
      expect(Service::ProtonWireguardRotation).not_to receive(:new)
      anonymous = SettingsSessionClient.new(@app)
      expect(URI(anonymous.get('/tools')['location']).path).to eq('/login')
      expect(URI(anonymous.post('/wireguard-import')['location']).path).to eq('/login')
      expect(@client.post('/wireguard-import').status).to eq(403)
      unauthenticated = Rack::MockRequest.new(@app)
      expect(unauthenticated.get('/api/tools/wireguard-targets').status).to eq(401)
      expect(unauthenticated.post('/api/tools/wireguard-import').status).to eq(401)
      expect(@client.get('/tools').body).to include(Framework::Web::WIREGUARD_IMPORT_UNAVAILABLE)
      response = @client.post('/wireguard-import', _csrf: @client.token_for('/wireguard-import'))
      expect(response.status).to eq(200)
      expect(response.body).to include(Framework::Web::WIREGUARD_IMPORT_UNAVAILABLE)
      [status_api_get('/api/tools/wireguard-targets'), wireguard_api_import].each do |result|
        expect(result.status).to eq(503)
        expect(JSON.parse(result.body)).to eq('error' => Framework::API::WIREGUARD_IMPORT_UNAVAILABLE)
      end
    end
  end

  context 'running loop frequency' do # rubocop:disable Metrics/BlockLength
    before do
      now = Time.now
      allow(Time).to receive(:now).and_return(now)
    end

    def expect_running_freshness(connected) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
      SpecDatabase.observe_opnsense_status!
      %w[/ /partials/status].each do |path|
        response = @client.get(path)
        expect(response.status).to eq(200)
        expect(response.body.scan('class="red-dot"').size).to eq(3)
        expect(response.body).not_to include('Saved synchronization settings require a restart')
      end
      health = status_api_get('/api/health')
      expect(health.status).to eq(503)
      expect(JSON.parse(health.body)).to eq(
        'port_source' => 'proton', 'worker' => 'running',
        'health' => %w[protonvpn opnsense qbit].to_h { |source| [source, 503] }
      )
      stats = status_api_get('/api/stats')
      expect(stats.status).to eq(200)
      body = JSON.parse(stats.body)
      expect(body['stats'].values.map { |source| source.fetch('connected') }).to eq([connected] * 3)
      expect(body).not_to have_key('configured_port_source')
      expect(body).not_to have_key('restart_required')
    end

    it 'uses the captured polling interval for live health until restart' do
      settings.set(:opnsense_skip, true)
      settings.set(:qbit_skip, true)
      now = 100
      allow(Framework::Lifecycle).to receive(:clock) { now }
      start_synchronization
      record_recent_sync(12_345)
      now += 20

      expect_settings_redirect(save(:loop_freq, '1'))
      expect(status_api_get('/api/health').status).to eq(200)

      start_synchronization
      expect(status_api_get('/api/health').status).to eq(503)
      record_recent_sync(12_345)
      expect(status_api_get('/api/health').status).to eq(200)
      now += 4
      expect(status_api_get('/api/health').status).to eq(503)
    end

    [
      ['1', 20, true, false], ['3600', 200, false, true], [' +0045 ', 20, true, true]
    ].each do |value, age, before, after|
      it "keeps running freshness after saving #{value.strip}, then applies it after restart" do
        job = start_synchronization
        original_config = job.instance_variable_get(:@config).dup
        client_variables = %i[@port_source @opnsense @qbit]
        original_clients = client_variables.map { |variable| job.instance_variable_get(variable) }
        DB[:stats].update(last_checked: Time.now - age)
        expect_running_freshness(before)
        expect(Qbop).not_to receive(:perform_async)

        expect_settings_redirect(save(:loop_freq, value))

        expect(Service::Settings.new.value(:loop_freq)).to eq(Integer(value, 10))
        about = status_api_get('/api/about')
        expect(JSON.parse(about.body).dig('env_variables', 'loop_freq')).to eq(Integer(value, 10))
        expect_running_freshness(before)
        expect(job.instance_variable_get(:@config)).to eq(original_config)
        expect(client_variables.map { |variable| job.instance_variable_get(variable) }).to eq(original_clients)

        restarted = start_synchronization
        expect(restarted.instance_variable_get(:@config)[:loop_freq]).to eq(Integer(value, 10))
        expect_running_freshness(after)
      end
    end

    [[1, 20, false], [3600, 200, true]].each do |frequency, age, connected|
      it "keeps running freshness after clearing #{frequency} until restart restores the default" do
        settings.set(:loop_freq, frequency)
        job = start_synchronization
        DB[:stats].update(last_checked: Time.now - age)
        expect_running_freshness(connected)

        expect_settings_redirect(clear(:loop_freq))

        expect(Setting[name: 'loop_freq']).to be_nil
        expect(Service::Settings.new.value(:loop_freq)).to eq(45)
        expect(job.instance_variable_get(:@config)[:loop_freq]).to eq(frequency)
        expect_running_freshness(connected)

        restarted = start_synchronization
        expect(restarted.instance_variable_get(:@config)[:loop_freq]).to eq(45)
        expect_running_freshness(!connected)
      end
    end
  end

  %i[malformed missing_key corrupt_key].each do |failure| # rubocop:disable Metrics/BlockLength
    it "permits cold startup, fresh login and Settings recovery with #{failure} credentials" do # rubocop:disable Metrics/BlockLength
      forbidden = make_credential_unreadable(failure)
      key_before = File.binread(key_path) if File.exist?(key_path)
      allow(Service::SettingsEncryption).to receive(:new).and_call_original
      settings.set(:ui_mode, 'light')
      Service::Seed.new
      expect(Source[name: 'proton']).not_to be_nil
      @app = Framework::Application.build(session_secret_path: File.join(File.dirname(key_path), 'session_secret.txt'))
      @client = SettingsSessionClient.new(@app)

      login = @client.get('/login')
      expect(login.status).to eq(200)
      expect(login.body).to include('/css/light.css')
      csrf = CGI.unescapeHTML(login.body[/name="_csrf" value="([^"]+)"/, 1])
      response = @client.post('/login', login: 'admin@example.com', password: 'correct horse battery staple',
                                        _csrf: csrf)
      expect(response.status).to eq(302)
      expect(@client.get('/').status).to eq(200)
      expect(status_api_get('/api/health').status).to eq(503)
      page = @client.get('/settings')
      expect(page.status).to eq(200)
      expect(card(page, :gluetun_api_key)).to include('Configured in qbop', 'type="password"')
      expect(Service::SettingsEncryption).not_to have_received(:new)
      [login.body, page.body, @client.session.inspect, @client.access_log.string,
       @client.errors.string].each do |output|
        expect(output).not_to include(*forbidden)
      end
      if key_before
        expect(File.binread(key_path)).to eq(key_before)
      else
        expect(File.exist?(key_path)).to be(false)
      end

      if failure == :malformed
        expect_settings_redirect(save(:gluetun_api_key, 'private-replacement-credential'))
        expect(Service::Settings.new.value(:gluetun_api_key)).to eq('private-replacement-credential')
      else
        stored = Setting[name: 'gluetun_api_key'].value
        expect_settings_redirect(save(:gluetun_api_key, 'private-replacement-credential'))
        expect(Setting[name: 'gluetun_api_key'].value).to eq(stored)
        expect(@client.get('/settings').body).to include('Credential could not be saved.')
      end
      expect_settings_redirect(clear(:gluetun_api_key))
      expect(Setting[name: 'gluetun_api_key']).to be_nil
      page = @client.get('/settings')
      expect(page.status).to eq(200)
      [page.body, @client.session.inspect, @client.access_log.string, @client.errors.string].each do |output|
        expect(output).not_to include(*forbidden, 'private-replacement-credential')
      end
    end
  end

  [%w[proton gluetun], %w[gluetun proton]].each do |initial, target| # rubocop:disable Metrics/BlockLength
    [false, true].each do |target_has_statistics| # rubocop:disable Metrics/BlockLength
      it "keeps #{initial} status after saving #{target}, with target statistics #{target_has_statistics}" do # rubocop:disable Metrics/BlockLength
        settings.set(:port_source, initial)
        job = start_synchronization
        original_config = job.instance_variable_get(:@config).dup
        Source[name: initial].stat.update(current_port: 12_345)
        DB[:stats].update(last_checked: Time.now)
        SpecDatabase.observe_opnsense_status!
        record_recent_sync(12_345)
        expect(Source[name: target]).to be_nil
        Source.create(name: target).seed_tables if target_has_statistics
        expect(Qbop).not_to receive(:perform_async)

        expect_settings_redirect(save(:port_source, target))

        %w[/ /partials/status].each do |path|
          response = @client.get(path)
          expect(response.status).to eq(200)
          expect(response.body).to include("Configured port source: #{target}.", 'current port: 12345',
                                           "Showing #{initial} statistics until qbop restarts.")
        end
        health = status_api_get('/api/health')
        expect(health.status).to eq(200)
        expect(JSON.parse(health.body)).to include('port_source' => initial, 'configured_port_source' => target,
                                                   'restart_required' => true,
                                                   'health' => { 'protonvpn' => 200, 'opnsense' => 200, 'qbit' => 200 })
        stats = status_api_get('/api/stats')
        expect(stats.status).to eq(200)
        expect(JSON.parse(stats.body).dig('stats', 'protonvpn', 'current_port')).to eq(12_345)
        expect(job.instance_variable_get(:@config)).to eq(original_config)
        expect(job.instance_variable_get(:@port_source).name).to eq(initial)
        expect(Source[name: target]).to be_nil unless target_has_statistics

        start_synchronization
        Source[name: target].stat.update(current_port: 51_820)
        DB[:stats].update(last_checked: Time.now)
        SpecDatabase.observe_opnsense_status!
        record_recent_sync(51_820)
        response = @client.get('/')
        expect(response.status).to eq(200)
        expect(response.body).to include('current port: 51820')
        expect(response.body).not_to include('Saved synchronization settings require a restart')
        health = status_api_get('/api/health')
        expect(health.status).to eq(200)
        expect(JSON.parse(health.body)).to include('port_source' => target)
        expect(JSON.parse(health.body).keys).to contain_exactly('port_source', 'health', 'worker')
      end
    end
  end

  {
    opnsense_skip: %w[OPN_SKIP opnsense opnsense], qbit_skip: %w[QBIT_SKIP qbit qbittorrent]
  }.each do |key, (label, source, name)| # rubocop:disable Metrics/BlockLength
    [false, true].each do |initial|
      it "keeps startup #{label}=#{initial} in status and health until restart" do
        settings.set(key, initial)
        start_synchronization
        DB[:stats].update(last_checked: Time.now)
        SpecDatabase.observe_opnsense_status!
        Source[name: source].stat.update(last_checked: Time.now - 10_000)
        record_recent_sync(12_345, targets: %i[opnsense qbit] - [source.to_sym])

        expect_settings_redirect(save(key, (!initial).to_s))

        page = @client.get('/partials/status')
        expect(page.status).to eq(200)
        expect(page.body).to include('Saved synchronization settings require a restart')
        disabled = %r{<em>#{name}</em>\s*<span class="gray-dot"[^>]+></span>\s*</h4>\s*<blockquote>\s*disabled}
        expect(page.body.match?(disabled)).to eq(initial)
        health = status_api_get('/api/health')
        expect(health.status).to eq(initial ? 200 : 503)
        expect(JSON.parse(health.body).dig('health', source)).to eq(initial ? 'skipped' : 503)
        expect(JSON.parse(health.body)['restart_required']).to be(true)

        start_synchronization
        SpecDatabase.observe_opnsense_status!
        record_recent_sync(12_345, targets: %i[opnsense qbit] - [source.to_sym])
        health = status_api_get('/api/health')
        expect(health.status).to eq(initial ? 503 : 200)
        expect(JSON.parse(health.body).dig('health', source)).to eq(initial ? 503 : 'skipped')
        expect(JSON.parse(health.body)).not_to have_key('restart_required')
      end
    end
  end

  it 'uses the existing browser login and setup requirements for the page and both POST routes' do
    anonymous = SettingsSessionClient.new(@app)
    [anonymous.get('/settings'), anonymous.post('/settings/loop_freq', value: '60'),
     anonymous.post('/settings/loop_freq/delete')].each do |response|
      expect(response.status).to eq(302)
      expect(URI(response['location']).path).to eq('/login')
    end
    expect(settings_rows).to be_empty
    DB[:account_password_hashes].delete
    DB[:accounts].delete
    expect(URI(anonymous.get('/settings')['location']).path).to eq('/setup')
  end

  it 'renders authenticated settings and exposes only the browser session limits from authentication settings' do
    page = @client.get('/settings')

    expect(page.status).to eq(200)
    expect(page['cache-control']).to include('no-store')
    expect(page.body).to include('class="menu-item active" href="/settings">settings</a>', '/css/settings.css')
    expect(page.body.scan('id="setting-card-').size).to eq(27)
    expect(card(page, :loop_freq)).to include('<strong>Default</strong>', 'type="number"', 'value="45"', 'min="1"')
    expect(card(page, :port_source)).to include('<select', 'value="proton" selected', 'value="gluetun"')
    expect(card(page, :qbit_skip)).to include('<select', 'value="true"', 'value="false" selected')
    expect(card(page, :qbit_addr)).to include('Not configured', 'type="url"')
    expect(page.body).not_to include('WEB_AUTH_ENABLED', 'LOCAL_LOGIN_ENABLED', 'OIDC_',
                                     '/settings/opn_proton_alias_name')
    expect(settings_rows).to be_empty
    expect(File.exist?(key_path)).to be(false)
  end

  it 'saves and clears both session limits with restart notices and explicit disabled states' do
    idle = :web_session_idle_seconds
    max_age = :web_session_max_age_seconds
    page = @client.get('/settings')
    expect(card(page, idle)).to include('Default', 'value="1800"', 'min="0"', 'Restart required', 'inactivity')
    expect(card(page, max_age)).to include('Default', 'value="43200"', 'min="0"', 'even during activity')

    expect_settings_redirect(save(idle, '0'))
    page = @client.get('/settings')
    expect(page.body).to include('WEB_SESSION_IDLE_SECONDS is configured off',
                                 'Restart qbop to apply this change to browser sessions.')
    expect(card(page, idle)).to include('Configured in qbop', 'value="0"')
    expect_settings_redirect(save(max_age, '0'))
    expect(Service::Settings.new.session_limits).to eq([0, 0])
    expect(@client.get('/settings').body).to include('Both browser session limits are configured off')

    expect_settings_redirect(clear(idle))
    expect_settings_redirect(clear(max_age))
    expect(Service::Settings.new.session_limits).to eq([1800, 43_200])
  end

  it 'rejects invalid session writes and clears that would leave an invalid combination' do
    idle = :web_session_idle_seconds
    max_age = :web_session_max_age_seconds
    %w[-1 1.5 invalid].each do |value|
      expect_settings_redirect(save(idle, value))
      expect(@client.get('/settings').body).to include('WEB_SESSION_IDLE_SECONDS must be a complete integer')
    end
    expect_settings_redirect(save(max_age, '120'))
    expect(@client.get('/settings').body).to include('WEB_SESSION_IDLE_SECONDS must not exceed')
    expect(Setting[name: max_age.to_s]).to be_nil

    expect_settings_redirect(save(idle, '120'))
    expect_settings_redirect(save(max_age, '120'))
    expect_settings_redirect(clear(idle))
    expect(@client.get('/settings').body).to include('WEB_SESSION_IDLE_SECONDS must not exceed')
    expect(Service::Settings.new.session_limits).to eq([120, 120])
  end

  it 'recovers from an invalid ENV fallback and moves the idle limit while keeping the pair valid' do
    app_secret = File.join(File.dirname(key_path), 'session_secret.txt')
    ENV['WEB_SESSION_IDLE_SECONDS'] = '120'
    settings.set(:web_session_max_age_seconds, 120)
    Framework::Application.build(session_secret_path: app_secret)

    ENV.delete('WEB_SESSION_IDLE_SECONDS')
    expect { Framework::Application.build(session_secret_path: app_secret) }
      .to raise_error(Service::Settings::ValidationError, /must not exceed/)
    ENV['WEB_SESSION_IDLE_SECONDS'] = '120'
    Framework::Application.build(session_secret_path: app_secret)

    expect_settings_redirect(save(:web_session_max_age_seconds, '1800'))
    ENV.delete('WEB_SESSION_IDLE_SECONDS')
    Framework::Application.build(session_secret_path: app_secret)
    expect(Service::Settings.new.session_limits).to eq([1800, 1800])

    expect_settings_redirect(save(:web_session_idle_seconds, '120'))
    expect_settings_redirect(save(:web_session_max_age_seconds, '120'))
    Framework::Application.build(session_secret_path: app_secret)
    expect(Service::Settings.new.session_limits).to eq([120, 120])
  end

  it 'honors zero from ENV, locks both managed controls, and clears inactive saved values' do
    idle = :web_session_idle_seconds
    max_age = :web_session_max_age_seconds
    settings.set(idle, 120)
    settings.set(max_age, 120)
    ENV.update('WEB_SESSION_IDLE_SECONDS' => '0', 'WEB_SESSION_MAX_AGE_SECONDS' => '60')
    page = @client.get('/settings')
    expect(card(page, idle)).to include('Managed by environment: WEB_SESSION_IDLE_SECONDS', 'value="0"', ' disabled')
    expect(card(page, max_age)).to include('Managed by environment: WEB_SESSION_MAX_AGE_SECONDS',
                                           'value="60"', ' disabled')

    expect_settings_redirect(save(idle, '15'))
    expect(@client.get('/settings').body).to include('WEB_SESSION_IDLE_SECONDS is managed by environment')
    expect(Setting[name: idle.to_s].value).to eq('120')
    expect_settings_redirect(clear(max_age))
    expect(Setting[name: max_age.to_s]).to be_nil
    expect(Service::Settings.new.session_limits).to eq([0, 60])
  end

  { gluetun_ssl_verify: 'GLUETUN_SSL_VERIFY', opnsense_ssl_verify: 'OPN_SSL_VERIFY',
    qbit_ssl_verify: 'QBIT_SSL_VERIFY' }.each do |key, name|
    it "warns visibly when #{name} is disabled in Settings or ENV" do
      expect(card(@client.get('/settings'), key)).to include('value="true" selected')
      expect_settings_redirect(save(key, 'false'))
      page = @client.get('/settings')
      expect(page.body).to include("HTTPS certificate verification is configured off for #{name}")
      warning_position = page.body.index('HTTPS certificate verification is configured off')
      expect(warning_position).to be < page.body.index('<details class="settings-section"')
      expect(card(page, key)).to include('value="false" selected')

      ENV[name] = 'true'
      expect(@client.get('/settings').body).not_to include('HTTPS certificate verification is configured off')
      ENV[name] = 'false'
      expect(@client.get('/settings').body).to include("HTTPS certificate verification is configured off for #{name}")

      ENV.delete(name)
      expect_settings_redirect(save(key, 'true'))
      expect(@client.get('/settings').body).not_to include('HTTPS certificate verification is configured off')
    end
  end

  it 'groups every setting inside native collapsible sections that are initially closed' do
    page = @client.get('/settings')
    sections = page.body.scan(%r{<details\sclass="settings-section"([^>]*)>\s*
                                 <summary\sclass="settings-section-summary">([^<]+)</summary>(.*?)</details>}mx)
    expected = {
      'Application' => %w[ui_mode loop_freq required_attempts port_source],
      'Browser sessions' => %w[web_session_idle_seconds web_session_max_age_seconds],
      'ProtonVPN' => %w[proton_gateway],
      'Gluetun' => %w[gluetun_addr gluetun_api_key gluetun_user gluetun_pass gluetun_ssl_verify],
      'OPNsense' => %w[opnsense_skip opnsense_interface_addr opnsense_api_key opnsense_api_secret
                       opnsense_alias_name opnsense_ssl_verify],
      'qBittorrent' => %w[qbit_skip qbit_addr qbit_api_key qbit_user qbit_pass qbit_ssl_verify],
      'Logging' => %w[log_lines log_reverse log_to_stdout]
    }

    expect(sections.map { |_, name, _| name }).to eq(expected.keys)
    sections.each do |attributes, name, content|
      expect(attributes).not_to include(' open')
      expect(content.scan(/id="setting-card-([^"]+)"/).flatten).to eq(expected.fetch(name))
    end
  end

  it 'groups settings in named fieldsets with accessible inline editors without duplicate editable values' do
    settings.set(:opnsense_alias_name, 'forwarded_port')
    page = @client.get('/settings')

    %i[loop_freq ui_mode opnsense_alias_name].each do |key|
      entry = card(page, key)
      form = entry[%r{<form action="/settings/#{key}".*?</form>}m]
      expect(entry).to match(%r{\A<fieldset[^>]*>\s*<legend>#{settings.metadata(key).label}</legend>})
      expect(entry).to include('class="setting-meta"')
      expect(form).to include('class="setting-form form-group"', 'class="setting-editor',
                              "<label for=\"setting-#{key}\" class=\"setting-label-hidden\">", '>Save</button>')
      expect(entry).not_to include('Current value:')
    end
    expect(card(page, :loop_freq)).to include('<strong>Default</strong>', 'Restart required', 'value="45"')
    expect(card(page, :ui_mode)).not_to include('Restart required')
    expect(card(page, :opnsense_alias_name)).to include('Configured in qbop', 'value="forwarded_port"',
                                                        '/settings/opnsense_alias_name/delete')
  end

  it 'shows a stored non-secret value as configured in qbop with a separate clear form' do
    settings.set(:qbit_addr, 'http://qbit:8080')

    entry = card(@client.get('/settings'), :qbit_addr)

    expect(entry).to include('Configured in qbop', 'value="http://qbit:8080"', '/settings/qbit_addr/delete')
    expect(entry).not_to include(' disabled', 'placeholder=', 'New credential', 'Replacement credential')
  end

  { qbit_addr: ['QBIT_ADDR', 'http://environment-qbit:8080'], qbit_skip: %w[QBIT_SKIP false],
    qbit_ssl_verify: %w[QBIT_SSL_VERIFY false] }.each do |key, (name, value)|
    it "renders authoritative #{name} as read-only, including meaningful false booleans" do
      ENV[name] = value

      entry = card(@client.get('/settings'), key)

      expect(entry).to include("Managed by environment: #{name}", ' disabled')
      expect(entry).to include('Current value:') if key == :qbit_addr
      expect(entry).not_to include("/settings/#{key}/delete")
    end
  end

  it 'keeps ignorable blank placeholders editable and identifies the actual winning alias ENV' do
    ENV.update('QBIT_ADDR' => ' ', 'UI_MODE' => '', 'OPN_ALIAS_NAME' => ' ', 'OPN_PROTON_ALIAS_NAME' => 'legacy_alias')
    page = @client.get('/settings')

    %i[qbit_addr ui_mode].each do |key|
      expect(card(page, key)).not_to include('Managed by environment', ' required disabled', 'type="submit" disabled')
    end
    expect(card(page, :opnsense_alias_name)).to include('Managed by environment: OPN_PROTON_ALIAS_NAME', ' disabled')
  end

  it 'renders blank authoritative PORT_SOURCE as managed and invalid without failing the page' do
    ENV['PORT_SOURCE'] = ''

    page = @client.get('/settings')

    expect(page.status).to eq(200)
    expect(card(page, :port_source)).to include('Managed by environment: PORT_SOURCE', ' disabled',
                                                'PORT_SOURCE must be proton or gluetun')
  end

  it 'shows an inactive stored override underneath ENV without revealing that stored value' do
    settings.set(:qbit_addr, 'http://private-inactive-qbit:8080')
    ENV['QBIT_ADDR'] = 'http://environment-qbit:8080'

    entry = card(@client.get('/settings'), :qbit_addr)

    expect(entry).to include('Managed by environment: QBIT_ADDR', 'Saved override is inactive.',
                             'value="http://environment-qbit:8080"', '/settings/qbit_addr/delete')
    expect(entry).not_to include('private-inactive-qbit')
  end

  it 'redacts credentials embedded in legacy ENV URLs and hides unsupported URL query material' do
    ENV['GLUETUN_ADDR'] = 'http://private-url-user:private-url-password@gluetun:8000/control'
    ENV['QBIT_ADDR'] = 'http://qbit:8080/?token=private-query-token'

    page = @client.get('/settings')

    expect(card(page, :gluetun_addr)).to include('http://***@gluetun:8000/control')
    expect(card(page, :qbit_addr)).to include('[invalid URL]')
    expect(page.body).not_to include('private-url-user', 'private-url-password', 'private-query-token')
  end

  { loop_freq: [' +0060 ', '60'], required_attempts: %w[05 5], ui_mode: [' LIGHT ', 'light'],
    log_reverse: %w[TRUE true] }.each do |key, (input, stored)|
    it "saves #{key} canonically through service validation and redirects without submitted values" do
      response = save(key, input)

      expect_settings_redirect(response)
      expect(Setting[name: key.to_s].value).to eq(stored)
      expect(response['location']).not_to include(input)
      page = @client.get('/settings')
      expect(page.body).to include("#{key.to_s.upcase} saved.")
      expect(@client.get('/settings').body).not_to include("#{key.to_s.upcase} saved.")
    end
  end

  it 'shows static validation errors after redirect and never reflects an invalid submitted value' do
    submitted = '<script>invalid-private-input</script>'

    response = save(:loop_freq, submitted)

    expect_settings_redirect(response)
    expect(settings_rows).to be_empty
    expect(@client.get('/settings').body).to include('LOOP_FREQ must be a complete integer greater than 0.')
    expect(@client.session.inspect).not_to include(submitted, 'invalid-private-input')
    expect(@client.access_log.string).not_to include(submitted, 'invalid-private-input')
  end

  %w[unknown opn_proton_alias_name oidc_client_secret web_auth_enabled].each do |key|
    it "rejects #{key} with a safe 404 even with valid CSRF" do
      @client.get('/settings')
      path = "/settings/#{key}"
      response = @client.post(path, value: 'private-input', _csrf: @client.token_for(path))

      expect(response.status).to eq(404)
      expect(response.body).to eq('Setting not found.')
      expect(response['cache-control']).to include('no-store')
      expect(settings_rows).to be_empty
    end
  end

  it 'enforces ENV management server-side and permits clearing only the inactive DB override' do
    settings.set(:qbit_addr, 'http://stored-qbit:8080')
    settings.set(:loop_freq, 60)
    ENV['QBIT_ADDR'] = 'http://environment-qbit:8080'

    response = save(:qbit_addr, 'http://attempted-qbit:8080')

    expect_settings_redirect(response)
    expect(Setting[name: 'qbit_addr'].value).to eq('http://stored-qbit:8080')
    expect(@client.get('/settings').body).to include('QBIT_ADDR is managed by environment and cannot be edited here.')
    expect_settings_redirect(clear(:qbit_addr))
    expect(Setting[name: 'qbit_addr']).to be_nil
    expect(Setting[name: 'loop_freq'].value).to eq('60')
    expect(Service::Settings.new.value(:qbit_addr)).to eq('http://environment-qbit:8080')
    expect(ENV['QBIT_ADDR']).to eq('http://environment-qbit:8080')
  end

  it 'clears a DB override back to its default and requires an existing row to clear' do
    settings.set(:loop_freq, 60)

    expect_settings_redirect(clear(:loop_freq))
    expect(Service::Settings.new.value(:loop_freq)).to eq(45)
    page = @client.get('/settings')
    expect(card(page, :loop_freq)).not_to include('/settings/loop_freq/delete')
    path = '/settings/loop_freq/delete'
    expect(@client.post(path, _csrf: @client.token_for(path)).status).to eq(404)
    expect(@client.get('/settings/loop_freq/delete').status).to eq(404)
  end

  it 'leaves unconfigured credential fields empty without saved-value placeholders' do
    page = @client.get('/settings')

    SpecSettingsSecrets::CREDENTIALS.each_key do |key|
      expect(card(page, key)).to include('>New credential</label>')
      field = card(page, key)[/<input id="setting-#{key}"[^>]*>/]
      expect(field).not_to include('value=', 'placeholder=')
    end
  end

  it 'renders all eight credentials with placeholders only when managed by qbop without reading ciphertext' do
    values = SpecSettingsSecrets::CREDENTIALS.keys.to_h { |key| [key, "database-private-#{key}"] }
    values.each { |key, value| settings.set(key, value) }
    stored = Setting.select_map(:value)
    key_material = File.read(key_path)
    File.unlink(key_path)
    expect(Service::SettingsEncryption).not_to receive(:new)
    page = @client.get('/settings')

    expect(page.status).to eq(200)
    values.each_key do |key|
      entry = card(page, key)
      field = entry[/<input id="setting-#{key}"[^>]*>/]
      expect(entry).to include('Configured in qbop', '>Replacement credential</label>')
      expect(field).to include('type="password"', 'autocomplete="new-password"', 'placeholder="***"')
      expect(field).not_to include('value=')
    end
    SpecSettingsSecrets::CREDENTIALS.each_value { |name, _| ENV[name] = "env-private-#{name}" }
    page = @client.get('/settings')
    SpecSettingsSecrets::CREDENTIALS.each do |key, (name, _)|
      expect(card(page, key)).to include("Managed by environment: #{name}", 'Saved override is inactive.',
                                         '>New credential</label>')
      field = card(page, key)[/<input id="setting-#{key}"[^>]*>/]
      expect(field).not_to include('value=', 'placeholder=')
    end
    expect(page.body).not_to include(*values.values, *stored, key_material, 'enc:v1:', 'env-private-')
  end

  it 'renders malformed DB secrets as configured without decrypting them' do
    Setting.create(name: 'qbit_pass', value: 'private-malformed-ciphertext')
    expect(Service::SettingsEncryption).not_to receive(:new)

    page = @client.get('/settings')

    expect(page.status).to eq(200)
    expect(card(page, :qbit_pass)).to include('Configured in qbop')
    expect(page.body).not_to include('private-malformed-ciphertext')
  end

  it 'encrypts a submitted secret, preserves spaces, and keeps HTML, flash, logs and About/API output safe' do
    value = ' new-private-qbit-password '
    response = save(:qbit_pass, value)

    expect_settings_redirect(response)
    stored = Setting[name: 'qbit_pass'].value
    expect(stored).to start_with('enc:v1:')
    expect(stored).not_to include(value)
    expect(Service::Settings.new.value(:qbit_pass)).to eq(value)
    expect(@client.session.inspect).not_to include(value, stored)
    page = @client.get('/settings')
    expect(page.body).not_to include(value, stored)
    expect(page.body).to include('QBIT_PASS saved.', 'Restart qbop to apply this change')
    expect(@client.access_log.string).not_to include(value, stored)
    expect(@client.errors.string).not_to include(value, stored)
    expect(@client.get('/about').body).to include('QBIT_PASS: ***')
    api_key = ApiKey.issue('settings compatibility test')
    about = Rack::MockRequest.new(@app).get('/api/about', 'HTTP_AUTHORIZATION' => "Bearer #{api_key.token}")
    expect(JSON.parse(about.body)['env_variables']['qbit_pass']).to eq('***')
    expect(about.body).not_to include(value, stored, 'environment_override', 'database_value_present')
  end

  ['', ' ', "submitted-private-secret\n"].each do |input|
    it 'rejects blank or invalid secret replacement without overwriting or leaking the existing credential' do
      settings.set(:qbit_pass, 'existing-private-password')
      stored = Setting[name: 'qbit_pass'].value

      response = save(:qbit_pass, input)

      expect_settings_redirect(response)
      expect(Setting[name: 'qbit_pass'].value).to eq(stored)
      expect(@client.session.inspect).not_to include('submitted-private-secret', 'existing-private-password', stored)
      page = @client.get('/settings')
      expect(page.body).to include('QBIT_PASS must be a valid, nonblank string without control characters.')
      expect(page.body).not_to include('submitted-private-secret', 'existing-private-password', stored)
      expect(@client.access_log.string).not_to include('submitted-private-secret', 'existing-private-password')
    end
  end

  it 'rejects replacement of ENV-managed secrets and clears an inactive DB secret without altering ENV auth' do
    settings.set(:gluetun_api_key, 'database-private-key')
    settings.set(:qbit_pass, 'database-private-password')
    key_material = File.read(key_path)
    ciphertext = Setting[name: 'gluetun_api_key'].value
    ENV['GLUETUN_API_KEY'] = 'environment-private-key'

    expect_settings_redirect(save(:gluetun_api_key, 'attempted-private-key'))
    expect(Setting[name: 'gluetun_api_key'].value).to eq(ciphertext)
    expect_settings_redirect(clear(:gluetun_api_key))
    expect(Setting[name: 'gluetun_api_key']).to be_nil
    expect(Service::Helpers.new.env_variables[:gluetun_api_key]).to eq('environment-private-key')
    expect(Service::Settings.new.value(:qbit_pass)).to eq('database-private-password')
    expect(File.read(key_path)).to eq(key_material)
    expect_settings_redirect(clear(:qbit_pass))
    expect(settings_rows.select_map(:name)).to eq(['integration_destination_gluetun_addr'])
    expect(File.read(key_path)).to eq(key_material)
  end

  it 'handles credential storage failures through PRG with a static error and no key-management details' do
    settings.set(:qbit_pass, 'existing-private-password')
    File.unlink(key_path)

    response = save(:gluetun_api_key, 'submitted-private-key')

    expect_settings_redirect(response)
    page = @client.get('/settings')
    expect(page.body).to include('Credential could not be saved.')
    expect(page.body).not_to include('submitted-private-key', 'existing-private-password', 'encryption key', key_path)
    expect(@client.session.inspect).not_to include('submitted-private-key')
    expect(File.exist?(key_path)).to be(false)
  end

  it 'escapes user-controlled ENV, DB and flash text in HTML and attributes' do
    value = '"><script>alert("xss")</script>'
    settings.set(:opnsense_alias_name, value)
    ENV['PROTON_GATEWAY'] = value
    page = @client.get('/settings')

    expect(card(page, :opnsense_alias_name)).to include(Rack::Utils.escape_html(value))
    expect(card(page, :proton_gateway)).to include(Rack::Utils.escape_html(value))
    expect(page.body).not_to include(value, '<script>alert(')
    allow_any_instance_of(Service::Settings).to receive(:set)
      .and_raise(Service::Settings::ValidationError, '<unsafe-error>')
    response = save(:loop_freq, 'invalid')
    expect_settings_redirect(response)
    page = @client.get('/settings')
    expect(page.body).to include('&lt;unsafe-error&gt;')
    expect(page.body).not_to include('<unsafe-error>')
  end

  it 'shows restart notices for job settings on save and clear, without restarting jobs or probing clients' do
    expect(Qbop).not_to receive(:perform_async)
    [Service::Gluetun, Service::Opnsense, Service::Qbit].each { |client| expect(client).not_to receive(:new) }

    expect_settings_redirect(save(:loop_freq, '60'))
    expect(@client.get('/settings').body).to include('LOOP_FREQ saved. Restart qbop to apply this change')
    expect_settings_redirect(clear(:loop_freq))
    expect(@client.get('/settings').body).to include('LOOP_FREQ cleared. Restart qbop to apply this change')
    expect_settings_redirect(save(:ui_mode, 'light'))
    page = @client.get('/settings')
    notice = page.body[%r{<div class="terminal-alert terminal-alert-primary" role="status">.*?</div>}m]
    expect(notice).to include('UI_MODE saved.')
    expect(notice).not_to include('Restart')
    expect(page.body).to include('/css/light.css')
  end

  { loop_freq: [' +0045 ', '45'], port_source: %w[proton proton],
    qbit_skip: %w[FALSE false] }.each do |key, (input, stored)|
    it "pins the unchanged #{key} default and clears it without a restart notice" do
      original = Service::Settings.new.value(key)
      expect(card(@client.get('/settings'), key)).to include('<strong>Default</strong>')

      expect_settings_redirect(save(key, input))
      expect(Setting[name: key.to_s].value).to eq(stored)
      expect(Service::Settings.new.resolve(key)).to have_attributes(value: original, source: :database)
      page = @client.get('/settings')
      expect_settings_notice(page, key, 'saved', restart: false)
      expect(card(page, key)).to include('Configured in qbop', '/delete', 'Restart required')

      expect_settings_redirect(clear(key))
      expect(Setting[name: key.to_s]).to be_nil
      expect(Service::Settings.new.resolve(key)).to have_attributes(value: original, source: :default)
      page = @client.get('/settings')
      expect_settings_notice(page, key, 'cleared', restart: false)
      expect(card(page, key)).to include('<strong>Default</strong>', 'Restart required')
      expect(card(page, key)).not_to include('/delete')
    end
  end

  it 'compares normalized numeric values when replacing an existing override' do
    settings.set(:loop_freq, 60)

    expect_settings_redirect(save(:loop_freq, ' +0060 '))

    expect(Setting[name: 'loop_freq'].value).to eq('60')
    expect_settings_notice(@client.get('/settings'), :loop_freq, 'saved', restart: false)
  end

  { opnsense_interface_addr: ['OPN_INTERFACE_ADDR', '', 'http://opnsense', true],
    opnsense_skip: ['OPN_SKIP', ' ', 'false', false] }.each do |key, (name, fallback, stored, restart)|
    it "compares the effective #{key} value when clearing to a legacy blank ENV fallback" do
      ENV[name] = fallback
      settings.set(key, stored)
      expect(Service::Settings.new.resolve(key).source).to eq(:database)

      expect_settings_redirect(clear(key))

      expect(Setting[name: key.to_s]).to be_nil
      expect(Service::Settings.new.resolve(key)).to have_attributes(value: fallback, source: :environment)
      expect(ENV[name]).to eq(fallback)
      expect_settings_notice(@client.get('/settings'), key, 'cleared', restart: restart)
    end
  end

  ['http://environment-qbit:8080', 'http://different-stored-qbit:8080'].each do |stored|
    it 'omits restart notices when clearing an inactive override leaves authoritative ENV unchanged' do
      settings.set(:qbit_addr, stored)
      ENV['QBIT_ADDR'] = 'http://environment-qbit:8080'

      expect_settings_redirect(clear(:qbit_addr))

      expect(Setting[name: 'qbit_addr']).to be_nil
      expect(Service::Settings.new.value(:qbit_addr)).to eq('http://environment-qbit:8080')
      expect(ENV['QBIT_ADDR']).to eq('http://environment-qbit:8080')
      expect_settings_notice(@client.get('/settings'), :qbit_addr, 'cleared', restart: false)
    end
  end

  { log_lines: '75', log_reverse: 'true' }.each do |key, input|
    it "omits restart notices when saving or clearing a changed dynamic #{key} value" do
      expect_settings_redirect(save(key, input))
      expect_settings_notice(@client.get('/settings'), key, 'saved', restart: false)
      expect_settings_redirect(clear(key))
      expect_settings_notice(@client.get('/settings'), key, 'cleared', restart: false)
    end
  end

  { ' existing-private-password ' => false, ' different-private-password ' => true }.each do |input, restart|
    it 'compares secret replacements without exposing current or submitted plaintext' do
      previous = ' existing-private-password '
      settings.set(:qbit_pass, previous)
      previous_ciphertext = Setting[name: 'qbit_pass'].value

      response = save(:qbit_pass, input)

      expect_settings_redirect(response)
      ciphertext = Setting[name: 'qbit_pass'].value
      expect(ciphertext).to start_with('enc:v1:')
      expect(ciphertext).not_to include(input)
      expect(Service::Settings.new.value(:qbit_pass)).to eq(input)
      page = @client.get('/settings')
      expect_settings_notice(page, :qbit_pass, 'saved', restart: restart)
      [response.body, page.body, @client.session.inspect, @client.access_log.string,
       @client.errors.string].each do |output|
        expect(output).not_to include(previous, input, previous_ciphertext, ciphertext)
      end
    end
  end

  %w[environment-private-password different-stored-private-password].each do |stored|
    it 'clears an inactive secret without decrypting it or claiming the effective ENV credential changed' do
      settings.set(:qbit_pass, stored)
      ENV['QBIT_PASS'] = 'environment-private-password'
      File.unlink(key_path)
      expect(Service::SettingsEncryption).not_to receive(:new)

      response = clear(:qbit_pass)

      expect_settings_redirect(response)
      expect(Setting[name: 'qbit_pass']).to be_nil
      expect(Service::Settings.new.value(:qbit_pass)).to eq('environment-private-password')
      expect(ENV['QBIT_PASS']).to eq('environment-private-password')
      page = @client.get('/settings')
      expect_settings_notice(page, :qbit_pass, 'cleared', restart: false)
      [response.body, page.body, @client.session.inspect, @client.access_log.string, @client.errors.string]
        .each { |output| expect(output).not_to include(stored, 'environment-private-password') }
    end
  end

  [nil, ' '].each do |fallback|
    it 'shows a restart notice when clearing a secret changes its effective value to absent or legacy blank ENV' do
      ENV['QBIT_PASS'] = fallback if fallback
      previous = 'private-password-to-clear'
      settings.set(:qbit_pass, previous)
      ciphertext = Setting[name: 'qbit_pass'].value

      response = clear(:qbit_pass)

      expect_settings_redirect(response)
      expect(Setting[name: 'qbit_pass']).to be_nil
      expect(Service::Settings.new.value(:qbit_pass)).to eq(fallback)
      expect(ENV['QBIT_PASS']).to eq(fallback)
      page = @client.get('/settings')
      expect_settings_notice(page, :qbit_pass, 'cleared', restart: true)
      [response.body, page.body, @client.session.inspect, @client.access_log.string,
       @client.errors.string].each do |output|
        expect(output).not_to include(previous, ciphertext)
      end
    end
  end

  it 'permits replacing and clearing unreadable secrets without exposing comparison failures' do
    settings.set(:qbit_pass, 'old-private-password')
    Setting[name: 'qbit_pass'].update(value: 'private-malformed-ciphertext')

    expect_settings_redirect(save(:qbit_pass, 'replacement-private-password'))
    expect(Service::Settings.new.value(:qbit_pass)).to eq('replacement-private-password')
    expect_settings_notice(@client.get('/settings'), :qbit_pass, 'saved', restart: true)
    Setting[name: 'qbit_pass'].update(value: 'private-malformed-ciphertext')
    expect_settings_redirect(clear(:qbit_pass))
    expect(Setting[name: 'qbit_pass']).to be_nil
    page = @client.get('/settings')
    expect_settings_notice(page, :qbit_pass, 'cleared', restart: true)
    [page.body, @client.session.inspect, @client.access_log.string, @client.errors.string].each do |output|
      expect(output).not_to include('old-private-password', 'replacement-private-password',
                                    'private-malformed-ciphertext', 'could not be decrypted')
    end
  end

  it 'requires valid path-bound CSRF for both mutations, including when browser authentication is disabled' do
    settings.set(:loop_freq, 60)
    page = @client.get('/settings')
    save_path = '/settings/loop_freq'
    clear_path = '/settings/loop_freq/delete'
    [[save_path, { value: '90' }], [clear_path, {}]].each do |path, params|
      [nil, 'invalid-token', token(page, '/settings/ui_mode')].each do |csrf|
        response = @client.post(path, params.merge(_csrf: csrf))
        expect(response.status).to eq(403)
        expect(response['cache-control']).to include('no-store')
        expect(Setting[name: 'loop_freq'].value).to eq('60')
      end
    end
    expect_settings_redirect(@client.post(save_path, value: '90', _csrf: token(page, save_path)))
    ENV['WEB_AUTH_ENABLED'] = 'false'
    open_app = Framework::Application.build(session_secret_path: File.join(File.dirname(key_path),
                                                                           'session_secret.txt'))
    open_client = SettingsSessionClient.new(open_app)
    open_page = open_client.get('/settings')
    expect(open_page.status).to eq(200)
    expect(open_client.post(clear_path).status).to eq(403)
    expect_settings_redirect(open_client.post(clear_path, _csrf: token(open_page, clear_path)))
    expect(Setting[name: 'loop_freq']).to be_nil
  end
end
