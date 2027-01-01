require 'bundler/setup'
Bundler.require(:default)

require 'rack/mock'
require 'stringio'
require_relative '../support/database_helper'
require_relative '../support/settings_secret_helper'
require_relative '../../service/helpers'
require_relative '../../framework/uptime'
require_relative '../../framework/web'
require_relative '../../framework/api'
require_relative '../../framework/cache_policy'

SpecDatabase.reset!
Framework::Web.set :environment, :test
Framework::Web.set :run, false
Framework::Web.set :views, File.expand_path('../../views', __dir__)

RSpec.describe Framework::Web do # rubocop:disable Metrics/BlockLength
  let(:worker_health) { Service::SynchronizationHealth.new }

  def web_request
    @web_request ||= Rack::MockRequest.new(lambda do |env|
      env['qbop.auth_config'] = Framework::AuthenticationConfig.new
      scope = double('rodauth scope', valid_csrf?: true)
      rodauth = double('rodauth', scope: scope, logged_in?: false)
      allow(rodauth).to receive(:csrf_tag).and_return('')
      env['rodauth'] = rodauth
      Framework::CachePolicy.new(described_class).call(env)
    end)
  end

  def api_health
    token = (@health_token ||= ApiKey.issue('dashboard health', scope: 'read').token)
    api = Rack::MockRequest.new(Framework::API).get('/api/health', 'HTTP_AUTHORIZATION' => "Bearer #{token}")
    JSON.parse(api.body).fetch('health')
  end

  def expect_dashboard_readiness(source, opnsense, qbit, path: '/partials/status')
    expect(api_health).to eq('protonvpn' => source, 'opnsense' => opnsense, 'qbit' => qbit)

    colors = { 200 => 'green', 503 => 'red', 'skipped' => 'gray' }
    dashboard = web_request.get(path)
    indicators = dashboard.body.scan(/class="(green|red|gray)-dot" role="img" aria-label="[^"]+"/).flatten
    expect(indicators)
      .to eq([source, opnsense, qbit].map { |check| colors.fetch(check) })
    dashboard
  end

  around do |example| # rubocop:disable Metrics/BlockLength
    source_env_keys = %w[PORT_SOURCE GLUETUN_ADDR GLUETUN_API_KEY GLUETUN_USER GLUETUN_PASS
                         OPN_ALIAS_NAME OPN_PROTON_ALIAS_NAME QBIT_SKIP UI_MODE REQUIRED_ATTEMPTS
                         LOG_LINES LOG_REVERSE LOG_TO_STDOUT GLUETUN_SSL_VERIFY OPN_INTERFACE_ADDR
                         OPN_SSL_VERIFY QBIT_ADDR QBIT_SSL_VERIFY QBIT_USER]
    source_env = source_env_keys.to_h { |key| [key, ENV[key]] }
    source_env_keys.each { |key| ENV.delete(key) }
    version = ENV['VERSION']
    commit_sha = ENV['COMMIT_SHA']
    build_date = ENV['BUILD_DATE']
    web_auth_enabled = ENV['WEB_AUTH_ENABLED']
    opnsense_skip = ENV['OPN_SKIP']
    loop_freq = ENV['LOOP_FREQ']
    proton_gateway = ENV['PROTON_GATEWAY']
    ENV.delete('VERSION')
    ENV.delete('COMMIT_SHA')
    ENV.delete('BUILD_DATE')
    ENV.delete('OPN_SKIP')
    ENV.delete('LOOP_FREQ')
    ENV.delete('PROTON_GATEWAY')
    ENV['WEB_AUTH_ENABLED'] = 'false'
    example.run
  ensure
    source_env_keys.each { |key| source_env[key].nil? ? ENV.delete(key) : ENV[key] = source_env[key] }
    version.nil? ? ENV.delete('VERSION') : ENV['VERSION'] = version
    commit_sha.nil? ? ENV.delete('COMMIT_SHA') : ENV['COMMIT_SHA'] = commit_sha
    build_date.nil? ? ENV.delete('BUILD_DATE') : ENV['BUILD_DATE'] = build_date
    web_auth_enabled.nil? ? ENV.delete('WEB_AUTH_ENABLED') : ENV['WEB_AUTH_ENABLED'] = web_auth_enabled
    opnsense_skip.nil? ? ENV.delete('OPN_SKIP') : ENV['OPN_SKIP'] = opnsense_skip
    loop_freq.nil? ? ENV.delete('LOOP_FREQ') : ENV['LOOP_FREQ'] = loop_freq
    proton_gateway.nil? ? ENV.delete('PROTON_GATEWAY') : ENV['PROTON_GATEWAY'] = proton_gateway
  end

  before do
    SpecDatabase.reset!
    stub_const('Service::SynchronizationHealth::INSTANCE', worker_health)
    %w[proton opnsense qbit].each do |name|
      source = Source.create(name: name)
      Stat.create(source_id: source.id, current_port: 12_345, same_port: 60)
    end
  end

  context 'encrypted database credentials' do # rubocop:disable Metrics/BlockLength
    include_context 'encrypted settings'

    it 'keeps all database credentials and encryption material out of About HTML' do
      values = SpecSettingsSecrets::CREDENTIALS.keys.to_h { |key| [key, "database-private-#{key}"] }
      values.each { |key, value| settings.set(key, value) }

      response = web_request.get('/about')

      expect(response.status).to eq(200)
      expect(response.body).to include('GLUETUN_API_KEY: ***', 'GLUETUN_USER: ***', 'GLUETUN_PASS: ***',
                                       'OPN_API_KEY: ***', 'OPN_API_SECRET: ***', 'QBIT_API_KEY: ***', 'QBIT_PASS: ***')
      forbidden = values.values + Setting.select_map(:value) + [File.read(key_path)]
      expect(response.body).not_to include(*forbidden, 'enc:v1:')
    end

    it 'masks the username even when the environment overrides a database value' do
      settings.set(:qbit_user, 'database-private-username')
      ENV['QBIT_USER'] = 'legacy-visible-env-user'

      response = web_request.get('/about')

      expect(response.body).to include('QBIT_USER: ***')
      expect(response.body).not_to include('database-private-username', 'legacy-visible-env-user')
    end

    it 'renders About and dynamic log display settings without decrypting broken credentials' do
      Setting.create(name: 'qbit_pass', value: 'enc:v1:private-malformed-ciphertext')
      settings.set(:ui_mode, 'light')
      settings.set(:log_lines, 75)
      settings.set(:log_reverse, true)
      allow_any_instance_of(Service::Helpers).to receive(:log_lines_to_a).with(75, true).and_return(['newest'])
      expect(Service::SettingsEncryption).not_to receive(:new)

      about = web_request.get('/about')
      expect(about.status).to eq(200)
      expect(about.body).to include('/css/light.css', 'QBIT_PASS: ***')
      %w[/logs /partials/logs].each do |path|
        response = web_request.get(path)
        expect(response.status).to eq(200)
        expect(response.body).to include('last 75 lines of log output, newest first')
        expect(response.body).not_to include('private-malformed-ciphertext', 'enc:v1:')
      end
    end
  end

  it 'escapes persisted gateway and alias markup on About without restricting their values' do
    markup = '<em>example</em>'
    Service::Settings.new.set(:proton_gateway, markup)
    Service::Settings.new.set(:opnsense_alias_name, markup)

    response = web_request.get('/about')

    expect(response.status).to eq(200)
    expect(response.body).to include('<em>configuration</em>', 'PROTON_GATEWAY: &lt;em&gt;example&lt;/em&gt;',
                                     'OPN_ALIAS_NAME: &lt;em&gt;example&lt;/em&gt;')
    expect(response.body).not_to include(markup, '<em>env variables</em>')
    expect(Setting[name: 'proton_gateway'].value).to eq(markup)
  end

  it 'escapes other legacy configuration strings rendered on About' do
    ENV.update('UI_MODE' => '<em>theme</em>', 'OPN_PROTON_ALIAS_NAME' => '<em>alias</em>',
               'QBIT_USER' => '<em>username</em>', 'OPN_INTERFACE_ADDR' => 'http://firewall/<em>path</em>',
               'QBIT_ADDR' => 'http://qbit/<em>path</em>')

    response = web_request.get('/about')

    expect(response.status).to eq(200)
    expect(response.body).to include('UI_MODE: &lt;em&gt;theme&lt;/em&gt;',
                                     'OPN_PROTON_ALIAS_NAME: &lt;em&gt;alias&lt;/em&gt;',
                                     'QBIT_USER: ***',
                                     'OPN_INTERFACE_ADDR: [invalid URL]',
                                     'QBIT_ADDR: [invalid URL]')
  end

  it 'shows effective stored settings on about and applies the stored UI mode to the layout' do
    settings = Service::Settings.new
    { ui_mode: 'light', loop_freq: 30, required_attempts: 5, proton_gateway: '10.7.0.1',
      log_lines: 75, log_reverse: true, log_to_stdout: true, gluetun_addr: 'https://gluetun/control/',
      gluetun_ssl_verify: true, opnsense_skip: true, opnsense_interface_addr: 'https://firewall/',
      opnsense_alias_name: 'stored_alias', opnsense_ssl_verify: true, qbit_skip: true,
      qbit_addr: 'http://qbit:8080/', qbit_ssl_verify: true }.each { |key, value| settings.set(key, value) }

    response = web_request.get('/about')

    expect(response.status).to eq(200)
    expect(response.body).to include(
      '/css/light.css', '/images/light/favicon-light.ico', 'UI_MODE: light', 'LOOP_FREQ: 30',
      'REQUIRED_ATTEMPTS: 5', 'PROTON_GATEWAY: 10.7.0.1', 'LOG_LINES: 75', 'LOG_REVERSE: true',
      'LOG_TO_STDOUT: true', 'GLUETUN_ADDR: https://gluetun/control/', 'GLUETUN_SSL_VERIFY: true',
      'OPN_SKIP: true', 'OPN_INTERFACE_ADDR: https://firewall/', 'OPN_ALIAS_NAME: stored_alias',
      'OPN_SSL_VERIFY: true', 'QBIT_SKIP: true', 'QBIT_ADDR: http://qbit:8080/', 'QBIT_SSL_VERIFY: true',
      'GLUETUN_API_KEY: ***', 'OPN_API_SECRET: ***', 'QBIT_PASS: ***', 'OIDC_CLIENT_SECRET: ***'
    )
    expect(Setting.count).to eq(16)
  end

  it 'honors stored skip settings in status rendering' do
    settings = Service::Settings.new
    settings.set(:opnsense_skip, true)
    settings.set(:qbit_skip, true)

    disabled_section = lambda do |name|
      %r{<em>#{name}</em>\s*<span class="gray-dot"[^>]+></span>\s*</h4>\s*<blockquote>\s*disabled\s*</blockquote>}
    end
    %w[/ /partials/status].each do |path|
      response = web_request.get(path)
      expect(response.body).to match(disabled_section.call('opnsense')).and match(disabled_section.call('qbittorrent'))
    end
    settings.set(:qbit_skip, false)
    response = web_request.get('/partials/status')
    expect(response.body).to match(disabled_section.call('opnsense'))
    expect(response.body).not_to match(disabled_section.call('qbittorrent'))
  end

  it 'uses stored log defaults for the page and live partial' do
    settings = Service::Settings.new
    settings.set(:log_lines, 75)
    settings.set(:log_reverse, true)
    allow_any_instance_of(Service::Helpers).to receive(:log_lines_to_a).with(75, true).and_return(['newest'])

    response = web_request.get('/logs')
    expect(response.body).to include('last 75 lines of log output, newest first', 'newest')
    expect(web_request.get('/partials/logs').body).to include('last 75 lines of log output, newest first')
  end

  it 'honors a stored OPNsense skip setting in tools without constructing a client' do
    Service::Settings.new.set(:opnsense_skip, true)
    expect(Service::Opnsense).not_to receive(:new)

    expect(web_request.get('/tools').body).to include(Framework::Web::WIREGUARD_IMPORT_UNAVAILABLE)
    expect(web_request.post('/wireguard-import').body).to include(Framework::Web::WIREGUARD_IMPORT_UNAVAILABLE)
  end

  it 'rejects a browser import when OPNsense is disabled before the integration lock is acquired' do
    settings = Service::Settings.new
    settings.set(:opnsense_skip, true)
    revision = settings.integration_revision(:opnsense_interface_addr)
    settings.delete(:opnsense_skip)
    helper = allow_any_instance_of(Service::Helpers)
    helper.to receive(:with_wireguard_config).and_wrap_original do |import, **args, &block|
      settings.set(:opnsense_skip, true)
      import.call(**args, &block)
    end
    expect(Service::ProtonWireguard).not_to receive(:new)
    expect(Service::Opnsense).not_to receive(:new)

    input = URI.encode_www_form(wireguardconfig: 'synthetic-config', destination_revision: revision)
    response = web_request.post('/wireguard-import', input:)

    expect(response.status).to eq(200)
    expect(response.body).to include(Framework::Web::WIREGUARD_IMPORT_UNAVAILABLE)
  end

  it 'renders the stats page without an update notification row' do
    response = web_request.get('/')

    expect(response.status).to eq(200)
    expect(response.body).to include('protonvpn')
    expect(response.body).to include('unknown')
  end

  %w[light dark].each do |theme|
    it "renders accessible readiness indicators in the #{theme} theme" do
      ENV.update('UI_MODE' => theme, 'OPN_SKIP' => 'true')
      worker_health.worker = :running
      worker_health.observed(12_345, at: Framework::Lifecycle.clock)

      page = expect_dashboard_readiness(200, 'skipped', 503, path: '/')
      expect(page.body).to include("/css/#{theme}.css", 'aria-label="Disabled"', 'aria-label="Not ready"',
                                   'aria-label="Forwarded port ready"', 'sse:status_changed, sse:refresh')
      expect(File.read(File.expand_path("../../public/css/#{theme}.css", __dir__)))
        .to match(/\.gray-dot\s*\{\s*background-color:/)
    end
  end

  it 'waits for current-process reconciliation on startup and restart despite persisted success' do
    target = SpecDatabase.observe_opnsense_status!
    target.set_pending_apply(12_345, [])
    target.complete_opnsense_apply(12_345)
    Stat.dataset.update(last_checked: Time.now)
    worker_health.worker = :starting
    expect_dashboard_readiness(503, 503, 503, path: '/')

    worker_health.worker = :running
    worker_health.observed(12_345, at: Framework::Lifecycle.clock)
    expect_dashboard_readiness(200, 503, 503)

    worker_health.reconciled(:opnsense, 12_345)
    worker_health.reconciled(:qbit, 12_345)
    ready = expect_dashboard_readiness(200, 200, 200)
    expect(ready.body).to include('aria-label="Saved alias reconciled"', 'aria-label="Forwarded port synchronized"')
    expect(ready.body).not_to include('apply: acknowledged', 'sync: synced', 'View logs', 'running port:')

    worker_health.worker = :starting
    expect_dashboard_readiness(503, 503, 503)
    worker_health.worker = :running
    worker_health.observed(12_345, at: Framework::Lifecycle.clock)
    expect_dashboard_readiness(200, 503, 503)
  end

  it 'refreshes readiness as the forwarded port changes, expires and recovers' do
    now = 100
    allow(Framework::Lifecycle).to receive(:clock) { now }
    SpecDatabase.observe_opnsense_status!
    worker_health.worker = :running
    worker_health.observed(12_345, at: now)
    worker_health.reconciled(:opnsense, 12_345)
    worker_health.reconciled(:qbit, 12_345)
    expect_dashboard_readiness(200, 200, 200, path: '/')

    worker_health.observed(23_456, at: now)
    expect_dashboard_readiness(200, 503, 503)
    worker_health.reconciled(:qbit, 23_456)
    expect_dashboard_readiness(200, 503, 200)

    now += Service::Proton::LEASE_SECONDS
    expect_dashboard_readiness(503, 503, 503)
    worker_health.observed(23_456, at: now)
    expect_dashboard_readiness(200, 503, 200)
    worker_health.reconciled(:opnsense, 23_456)
    expect_dashboard_readiness(200, 200, 200)
  end

  it 'renders Gluetun status from its own state and synchronization history' do
    ENV['PORT_SOURCE'] = 'gluetun'
    source = Source.create(name: 'gluetun')
    Stat.create(source_id: source.id, current_port: 51_820, same_port: 60, last_checked: Time.now)
    PortTransition.record_transition(
      previous_port: 12_345, new_port: 51_820, source_name: 'gluetun',
      opnsense_skipped: false, qbit_skipped: false
    )
    PortTransition.record_transition(
      previous_port: 12_345, new_port: 51_820, opnsense_skipped: true, qbit_skipped: true
    )

    response = web_request.get('/')

    expect(response.status).to eq(200)
    expect(response.body).to include('<em>gluetun</em>', 'current port: 51820', 'Port sync pending.')
    expect(response.body).not_to include('<em>protonvpn</em>', 'sync: skipped')
    expect(web_request.get('/history').body).to include('<th>source</th>', '<td>gluetun</td>', '<td>proton</td>')
  end

  [%w[proton gluetun], %w[gluetun proton]].each do |selected, other| # rubocop:disable Metrics/BlockLength
    it "shows pending target work over old synced #{selected} history across outages and completion" do # rubocop:disable Metrics/BlockLength
      ENV['PORT_SOURCE'] = selected
      Source.find_or_create(name: 'gluetun').tap(&:seed_tables)
      source = Source[name: selected]
      source.set_current_port(23_456)
      old_history = PortTransition.record_transition(
        previous_port: 12_345, new_port: 23_456, source_name: selected,
        opnsense_skipped: false, qbit_skipped: false
      )
      PortTransition.mark_synced('opnsense', 23_456, source_name: selected)
      PortTransition.mark_synced('qbit', 23_456, source_name: selected)
      old_values = old_history.refresh.values.dup
      pending_history = PortTransition.record_transition(
        previous_port: 34_567, new_port: 23_456, source_name: other,
        opnsense_skipped: false, qbit_skipped: false
      )
      PortTransition.mark_error('opnsense', 23_456, source_name: other)
      target = SpecDatabase.observe_opnsense_status!
      target.observe_opnsense_saved_port(34_567)
      target.set_pending_apply(23_456, [pending_history.id])

      response = web_request.get('/partials/status')
      expect(response.status).to eq(200)
      expect(response.body.split('<em>opnsense</em>').last.split('<em>qbittorrent</em>').first)
        .to include('alias port: 34567', 'Alias apply pending.')
      expect(response.body.split('<em>qbittorrent</em>').last).to include('Waiting for current port reconciliation.')
      expect(old_history.refresh.values).to eq(old_values)

      # Acquisition outages leave the last assignment and pending target intact.
      source.stat.update(last_checked: Time.now - 10_000)
      expect(web_request.get('/partials/status').body).to include('Alias apply pending.')
      expect(Source[name: 'opnsense'].pending_apply_port).to eq(23_456)

      PortTransition.mark_opnsense_apply_acknowledged(23_456, transition_ids: target.pending_apply_transition_ids)
      target.complete_opnsense_apply(23_456)
      response = web_request.get('/partials/status')
      expect(response.body).to include('alias port: 23456', 'Waiting for current alias reconciliation.')
      expect(response.body).not_to include('Alias apply pending.')
      expect(old_history.refresh.values).to eq(old_values)
    end
  end

  it 'shows pending apply work even when the selected source has no transition history' do
    target = SpecDatabase.observe_opnsense_status!
    target.set_pending_apply(Source[name: 'proton'].get_current_port, [])

    expect(web_request.get('/partials/status').body).to include('Alias apply pending.')
  end

  it 'reports the current port failure while preserving an older recovery marker' do
    target = SpecDatabase.observe_opnsense_status!
    scope = target.counter.opnsense_target
    older = PortTransition.record_transition(
      previous_port: 12_345, new_port: 23_456, opnsense_skipped: false, qbit_skipped: false, opnsense_target: scope
    )
    current = PortTransition.record_transition(
      previous_port: 23_456, new_port: 34_567, opnsense_skipped: false, qbit_skipped: false, opnsense_target: scope
    )
    Source[name: 'proton'].set_current_port(current.new_port)
    target.observe_opnsense_saved_port(older.new_port)
    target.set_pending_apply(older.new_port, [older.id])
    target.stage_opnsense_save(current.new_port, current.id)
    PortTransition.mark_error('opnsense', current.new_port, target: scope)

    response = expect_dashboard_readiness(503, 503, 503)
    expect(response.body).to include('alias port: 23456', 'Alias reconciliation failed.')
    expect(response.body).not_to include('Alias apply pending.')
    expect(target.refresh.pending_apply_port).to eq(older.new_port)
    expect(target.pending_apply_transition_ids).to eq([older.id])
    expect(target.unresolved_opnsense_save_ids(current.new_port)).to eq([current.id])
    expect(older.refresh.sync_status('opnsense')).to eq('pending')
    expect(current.refresh.sync_status('opnsense')).to eq('error')
  end

  it 'ignores pending work and failures for other ports or OPNsense targets' do
    target = SpecDatabase.observe_opnsense_status!
    target.set_pending_apply(23_456, [])
    PortTransition.record_transition(previous_port: 23_456, new_port: 12_345, opnsense_skipped: false,
                                     qbit_skipped: false, opnsense_target: 'different-target')
    PortTransition.mark_error('opnsense', 12_345, target: 'different-target')

    response = web_request.get('/partials/status')
    expect(response.body).to include('Waiting for current alias reconciliation.')
    expect(response.body).not_to include('Alias apply pending.', 'Alias reconciliation failed.')
  end

  it 'masks Gluetun credentials on the about page' do
    ENV.update('GLUETUN_API_KEY' => 'secret-key', 'GLUETUN_USER' => 'secret-user', 'GLUETUN_PASS' => 'secret-pass',
               'GLUETUN_ADDR' => 'http://secret-user:secret-pass@gluetun:8000/control')
    response = web_request.get('/about')

    expect(response.body).to include('PORT_SOURCE: proton', 'GLUETUN_API_KEY: ***', 'GLUETUN_SSL_VERIFY: true',
                                     'GLUETUN_ADDR: http://***@gluetun:8000/control')
    expect(response.body).not_to include(ENV['GLUETUN_ADDR'], 'secret-key', 'secret-user', 'secret-pass')
  end

  [
    'http://secret-user:secret-pass word@gluetun:8000/control',
    'http:/secret-user:secret-pass@gluetun:8000/control',
    'http:///secret-user:secret-pass@/control',
    'ftp://secret-user:secret-pass@gluetun:8000/control',
    'secret-user:secret-pass@gluetun:8000/control',
    'http://secret-user:secret-pass@gluetun:0/control',
    'http://secret-user:secret-pass@gluetun:65536/control',
    'http://secret-user:secret-pass@gluetun:999999/control',
    'http://secret-user:secret-pass@gluetun:8000/control?api_key=query-secret',
    'http://secret-user:secret-pass@gluetun:8000/control#fragment-secret',
    'http://gluetun:8000/control?',
    'http://gluetun:8000/control#'
  ].each do |address|
    it "hides rejected Gluetun addresses on the about page: #{address}" do
      ENV['GLUETUN_ADDR'] = address
      response = web_request.get('/about')

      expect(response.status).to eq(200)
      expect(response.body).to include('GLUETUN_ADDR: [invalid URL]')
      expect(response.body).not_to include(address, 'secret-user', 'secret-pass', 'query-secret', 'fragment-secret')
    end
  end

  %w[http://gluetun:8000 http://gluetun https://gluetun https://gluetun:8000/control/
     http://gluetun:1/control/ https://gluetun:65535/control/].each do |address|
    it "preserves supported Gluetun addresses on the about page: #{address}" do
      ENV['GLUETUN_ADDR'] = address

      expect(web_request.get('/about').body).to include("GLUETUN_ADDR: #{address}")
    end
  end

  ['preferred_alias', '  '].each do |preferred|
    it "displays the effective alias with preferred #{preferred.inspect} while retaining legacy configuration" do
      ENV['OPN_ALIAS_NAME'] = preferred
      ENV['OPN_PROTON_ALIAS_NAME'] = 'legacy_alias'
      expected = preferred == 'preferred_alias' ? preferred : 'legacy_alias'

      expect(web_request.get('/about').body).to include(
        "OPN_ALIAS_NAME: #{expected}", 'OPN_PROTON_ALIAS_NAME: legacy_alias'
      )
    end
  end

  it 'ignores legacy refresh parameters and enables live status updates' do
    response = web_request.get('/?refresh=5')

    expect(response.status).to eq(200)
    expect(response.body).not_to include('http-equiv="refresh"', 'auto-refresh', 'name="refresh"')
  end

  it 'encodes build and release text separately from GitHub path components' do
    value = %q(v1/a?b&c" hx-get="/example"><em>')
    ENV['VERSION'] = 'v2.6.0'
    ENV['COMMIT_SHA'] = ENV['BUILD_DATE'] = value
    Notification.create(name: 'update_available', info: value, active: true)
    about = web_request.get('/about').body
    tag = "https://github.com/clajiness/qbop/releases/tag/#{URI.encode_uri_component(value)}"
    expect(about.scan(tag).size).to eq(2)
    expect(about).to include("/commit/#{URI.encode_uri_component(value)}", "built: #{Rack::Utils.escape_html(value)}")
    expect(about).not_to include(value, 'hx-get="/example"', '&amp;amp;')
    ENV['VERSION'] = value
    expect(web_request.get('/about').body).to include("#{Rack::Utils.escape_html(value)}<br>")
  end

  it 'escapes source names in the dashboard, live partials and history without escaping markup' do
    value = '<b hx-get="/example">A & B</b>'
    allow(Service::PortSource).to receive(:name).and_return(value)
    DB[:port_transitions].insert(source_name: value, new_port: 12_345, detected_at: Time.now)
    %w[/ /partials/status /history /partials/history].each do |path|
      page = web_request.get(path).body
      expect(page).to include(Rack::Utils.escape_html(value))
      expect(page).not_to include(value, '&amp;amp;')
      expect(page).to include('<span class="red-dot" role="img"') unless path.include?('history')
    end
  end

  it 'escapes WireGuard options as text and quoted attributes' do
    Service::Settings.new.set(:opnsense_interface_addr, 'https://firewall.test')
    value = 'A & B" hx-get="/example"><em>'
    targets = { instances: [{ uuid: value, name: value, interface: 'wg0' }], peers: [{ uuid: value, name: value }] }
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_return(targets)
    page = web_request.get('/tools').body
    expect(page.scan(Rack::Utils.escape_html(value)).size).to eq(4)
    expect(page).not_to include(value, 'hx-get="/example"', '&amp;amp;')
  end

  it 'renders update notification details when present' do
    ENV['VERSION'] = 'v2.6.0'
    Notification.create(name: 'update_available', info: 'v2.7.0', active: true)

    response = web_request.get('/about')

    expect(response.status).to eq(200)
    expect(response.body).to include(
      '<div class="terminal-alert terminal-alert-primary">' \
      '<a href="https://github.com/clajiness/qbop/releases" target="_blank">an update is available:</a> ' \
      '<a href="https://github.com/clajiness/qbop/releases/tag/v2.7.0" target="_blank">v2.7.0</a></div>'
    )
    expect(response.body).to match(
      %r{<h4><em>image</em></h4>\s*<blockquote>\s*commit:\s*unknown\s*<br>\s*built: unknown\s*</blockquote>}
    )
    expect(response.body).not_to include('BASIC_AUTH_ENABLED', 'BASIC_AUTH_USER', 'BASIC_AUTH_PASS')
  end

  it 'keeps About essentials visible with diagnostics in a closed native disclosure' do
    response = web_request.get('/about')
    overview, details = response.body.split('<details class="about-technical-details">')
    headings = overview.scan(%r{<h4><em>(.*?)</em></h4>}).flatten

    expect(headings).to eq(['app version', 'image', 'app uptime', 'github repo'])
    expect(response.body).not_to include('href="/account"', 'href="/api-keys"')
    expect(details).to match(%r{\A\s*<summary>technical details</summary>})
    expect(details.scan(%r{<h4><em>(.*?)</em></h4>}).flatten)
      .to eq(['schema version', 'ruby version', 'configuration', 'ruby gemfile'])
    expect(details[%r{<pre>(.*?)</pre>\s*</details>}m, 1])
      .to eq(Rack::Utils.escape_html(File.read('Gemfile').rstrip))
  end

  it 'always shows authentication defaults while masking secrets' do
    response = web_request.get('/about')

    expect(response.body).to include(
      'WEB_AUTH_ENABLED: false',
      'OIDC_ENABLED: false',
      'OIDC_ISSUER: <br>',
      'OIDC_CLIENT_ID: <br>',
      'OIDC_CLIENT_SECRET: ***',
      'OIDC_PUBLIC_URL: <br>',
      'OIDC_AUTO_REDIRECT: false',
      'LOCAL_LOGIN_ENABLED: true'
    )
  end

  it 'renders main build identity without a release status' do
    ENV['VERSION'] = 'main'
    ENV['COMMIT_SHA'] = '0123456789abcdef'
    ENV['BUILD_DATE'] = '2026-08-11T12:34:56Z'
    Notification.create(name: 'update_available', info: 'v2.7.0', active: true)

    response = web_request.get('/about')

    expect(response.status).to eq(200)
    expect(response.body).to include('tracking main')
    expect(response.body.scan('<h4><em>image</em></h4>').length).to eq(1)
    expect(response.body).to match(
      %r{
        <h4><em>image</em></h4>\s*
        <blockquote>\s*commit:\s*<a [^>]+>0123456789ab</a>\s*
        <br>\s*built:\s*2026-08-11T12:34:56Z\s*</blockquote>
      }x
    )
    expect(response.body).not_to include('an update is available')
  end

  it 'renders current server uptime on each About page load without a refresh button' do
    allow(Framework::Uptime).to receive(:uptime_seconds).and_return(90_061, 90_063)

    response = web_request.get('/about')

    expect(response.status).to eq(200)
    expect(response.body).to include('1d, 1h, 1m, 1s')
    expect(response.body).not_to include('window.location.reload', '>refresh</button>')
    expect(response.body).not_to include('uptime.js', 'data-uptime-seconds', 'sse-connect=', 'http-equiv="refresh"')
    expect(web_request.get('/about').body).to include('1d, 1h, 1m, 3s')
  end

  def wireguard_revision
    Service::Settings.new.integration_revision(:opnsense_interface_addr)
  end

  it 'renders the tools page' do
    Service::Settings.new.set(:opnsense_interface_addr, 'https://firewall.test')
    targets = {
      instances: [{ uuid: '11111111-1111-4111-8111-111111111111', name: 'proton-instance', interface: 'wg0' }],
      peers: [{ uuid: '22222222-2222-4222-8222-222222222222', name: 'proton-peer' }]
    }
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_return(targets)

    response = web_request.get('/tools')
    card_headers = response.body.scan(%r{<header>(.*?)</header>}).flatten

    expect(response.status).to eq(200)
    expect(card_headers.first(3)).to eq(
      ['import protonvpn wireguard config', 'generate wireguard public key', 'get public ip address']
    )
    expect(response.body).to include('proton-instance - wg0', 'proton-peer', 'update a dedicated opnsense instance')
    expect(response.body).to include(
      'id="wireguardrenamepeer"',
      'rename peer to match new proton server',
      "uses proton's server identifier to generate a name such as",
      '<code>Proton_US-IL661</code>'
    )
    checkbox = response.body[/<input[^>]+id="wireguardrenamepeer"[^>]*>/]
    expect(checkbox).not_to include('disabled', 'checked')
    expect(response.body).not_to include(
      'protonPeerName', 'FileReader', 'wireguardrenamepeerlabel',
      'reload tools to use the wireguard importer'
    )
  end

  it 'keeps the tools page available without loading WireGuard targets when OPNsense is skipped' do
    ENV['OPN_SKIP'] = 'true'
    expect_any_instance_of(Service::Opnsense).not_to receive(:wireguard_targets)

    response = web_request.get('/tools')

    expect(response.status).to eq(200)
    expect(response.body).to include(
      'proton wireguard import requires opnsense integration.',
      'generate wireguard public key',
      'get public ip address'
    )
    expect(response.body).not_to include('id="wgimportform"')
    expect(response.body).not_to include('reload tools to use the wireguard importer')
  end

  it 'does not process a WireGuard import when OPNsense is skipped' do
    ENV['OPN_SKIP'] = 'true'
    submitted_config = '[Interface] distinctive-skipped-private-config-value'
    expect_any_instance_of(Service::Opnsense).not_to receive(:wireguard_targets)
    expect_any_instance_of(Service::ProtonWireguard).not_to receive(:import)
    expect(Service::ProtonWireguardRotation).not_to receive(:new)

    response = web_request.post(
      '/wireguard-import', input: URI.encode_www_form(wireguardconfig: submitted_config,
                                                      destination_revision: wireguard_revision)
    )

    expect(response.status).to eq(200)
    expect(response.body).to include('proton wireguard import requires opnsense integration.')
    expect(response.body).not_to include('distinctive-skipped-private-config-value')
  end

  it 'keeps the tools page available when WireGuard target loading fails' do
    Service::Settings.new.set(:opnsense_interface_addr, 'https://firewall.test')
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_raise(
      Service::Opnsense::WireguardImportError, 'downstream-private-details'
    )

    response = web_request.get('/tools')

    expect(response.status).to eq(200)
    expect(response.body).to include(
      'integration request failed',
      'generate wireguard public key',
      'get public ip address'
    )
    expect(response.body).not_to include('id="wgimportform"', 'downstream-private-details')
    expect(response.body).not_to include('reload tools to use the wireguard importer')
  end

  it 'updates the selected OPNsense WireGuard instance and peer synchronously' do # rubocop:disable Metrics/BlockLength
    Service::Settings.new.set(:opnsense_interface_addr, 'https://firewall.test')
    instance_uuid = '11111111-1111-4111-8111-111111111111'
    peer_uuid = '22222222-2222-4222-8222-222222222222'
    parsed = {
      instance: {}, peer: {}, metadata: { proton_server_identifier: 'US-IL#661' }
    }
    targets = {
      instances: [{ uuid: instance_uuid, name: 'proton-instance', interface: 'wg0' }],
      peers: [{ uuid: peer_uuid, name: 'proton-peer' }]
    }
    submitted_config = 'uploaded distinctive-rename-private-config-value'
    allow_any_instance_of(Service::ProtonWireguard).to receive(:import).with(submitted_config).and_return(parsed)
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_return(targets)
    rotation = instance_double(Service::ProtonWireguardRotation)
    allow(Service::ProtonWireguardRotation).to receive(:new).and_return(rotation)
    expect(rotation).to receive(:rotate).with(
      parsed,
      instance_uuid: instance_uuid,
      peer_uuid: peer_uuid,
      rename_peer: true
    ).and_return(instance_name: 'proton-instance', peer_name: 'Proton_US-IL661')

    uploaded = Rack::Multipart::UploadedFile.new(
      nil, 'text/plain', false, filename: 'proton.conf', io: StringIO.new(submitted_config)
    )
    multipart = Rack::Multipart.build_multipart(
      {
        wireguardconfig: 'stale pasted config',
        wireguardfile: uploaded,
        destination_revision: wireguard_revision,
        wireguardinstance: instance_uuid,
        wireguardpeer: peer_uuid,
        wireguardrenamepeer: 'true'
      }
    )
    response = web_request.post(
      '/wireguard-import',
      'CONTENT_TYPE' => "multipart/form-data; boundary=#{Rack::Multipart::MULTIPART_BOUNDARY}",
      input: multipart
    )

    expect(response.status).to eq(200)
    expect(response.body).to include('updated instance proton-instance and peer Proton_US-IL661')
    expect(response.body).to include("value=\"#{instance_uuid}\" selected", "value=\"#{peer_uuid}\" selected")
    expect(response.body).not_to include('distinctive-rename-private-config-value', 'stale pasted config')
  end

  it 'does not render a pasted private configuration after a parsing failure' do
    submitted_config = "[Interface]\nPrivateKey = distinctive-private-config-value"
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_return(instances: [], peers: [])

    response = web_request.post(
      '/wireguard-import', input: URI.encode_www_form(wireguardconfig: submitted_config,
                                                      destination_revision: wireguard_revision)
    )

    expect(response.status).to eq(200)
    expect(response.body).to include('missing Address')
    expect(response.body).not_to include('distinctive-private-config-value')
  end

  it 'rejects private configuration and private keys supplied through the browser query string' do
    expect(Service::ProtonWireguard).not_to receive(:new)
    expect(Service::Opnsense).not_to receive(:new)
    expect_any_instance_of(Service::Helpers).not_to receive(:generate_wg_public_key)

    requests = {
      '/wireguard-import?wireguardconfig=synthetic-query-secret' => 'wireguardconfig=body-value',
      '/wireguard-import?wireguardfile=synthetic-query-secret' => 'wireguardconfig=body-value',
      '/pubkey?privatekey=synthetic-query-secret' => 'privatekey=body-value'
    }
    requests.each do |path, body|
      response = web_request.post(path, input: body)
      expect(response.status).to eq(422)
      expect(response['cache-control']).to eq('private, no-store')
      expect(response.body).not_to include('synthetic-query-secret', 'body-value')
    end
  end

  it 'enforces the same 16 KiB configuration limit for uploaded files and pasted text' do
    Service::Settings.new.set(:opnsense_interface_addr, 'https://firewall.test')
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_return(instances: [], peers: [])
    expect(Service::ProtonWireguardRotation).not_to receive(:new)
    config = 'x' * (Service::ProtonWireguard::MAX_CONFIG_BYTES + 1)
    form = { destination_revision: wireguard_revision }
    upload = Rack::Multipart::UploadedFile.new(
      nil, 'text/plain', false, filename: 'proton.conf', io: StringIO.new(config)
    )
    multipart = Rack::Multipart.build_multipart(form.merge(wireguardfile: upload))

    content_type = "multipart/form-data; boundary=#{Rack::Multipart::MULTIPART_BOUNDARY}"
    responses = [
      web_request.post('/wireguard-import', input: URI.encode_www_form(form.merge(wireguardconfig: config))),
      web_request.post('/wireguard-import', input: multipart, 'CONTENT_TYPE' => content_type)
    ]
    responses.each do |response|
      expect(response.body).to include('configuration exceeds 16384 bytes')
      expect(response.body).not_to include(config)
    end
  end

  it 'does not render a pasted private configuration after a successful rename' do # rubocop:disable Metrics/BlockLength
    Service::Settings.new.set(:opnsense_interface_addr, 'https://firewall.test')
    target = Source[name: 'opnsense'].tap(&:seed_tables)
    target.select_opnsense_target('active-alias')
    target.set_pending_apply(23_456, [])
    target.complete_opnsense_apply(23_456)
    submitted_config = '[Interface] distinctive-success-private-config-value'
    instance_uuid = '11111111-1111-4111-8111-111111111111'
    peer_uuid = '22222222-2222-4222-8222-222222222222'
    parsed = {
      instance: {}, peer: {}, metadata: { proton_server_identifier: 'SE#108' }
    }
    allow_any_instance_of(Service::ProtonWireguard).to receive(:import).with(submitted_config).and_return(parsed)
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_return(instances: [], peers: [])
    rotation = instance_double(Service::ProtonWireguardRotation)
    allow(Service::ProtonWireguardRotation).to receive(:new).and_return(rotation)
    expect(rotation).to receive(:rotate).with(
      parsed,
      instance_uuid: instance_uuid,
      peer_uuid: peer_uuid,
      rename_peer: true
    ).and_yield.and_return(instance_name: 'proton-instance', peer_name: 'Proton_SE108')

    response = web_request.post(
      '/wireguard-import',
      input: URI.encode_www_form(
        wireguardconfig: submitted_config,
        destination_revision: wireguard_revision,
        wireguardinstance: instance_uuid,
        wireguardpeer: peer_uuid,
        wireguardrenamepeer: 'true'
      )
    )

    expect(response.status).to eq(200)
    expect(response.body).to include('updated instance proton-instance and peer Proton_SE108')
    expect(response.body).not_to include('distinctive-success-private-config-value')
    expect(Source[name: 'opnsense'].opnsense_acknowledged_port).to be_nil
  end

  it 'does not render a pasted private configuration after a rotation failure' do
    submitted_config = '[Interface] distinctive-rotation-private-config-value'
    allow_any_instance_of(Service::ProtonWireguard).to receive(:import).and_return(instance: {}, peer: {})
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_return(instances: [], peers: [])
    rotation = instance_double(Service::ProtonWireguardRotation)
    allow(Service::ProtonWireguardRotation).to receive(:new).and_return(rotation)
    allow(rotation).to receive(:rotate).and_raise(
      Service::ProtonWireguardRotation::Error.safe('rotation failed; rollback completed')
    )

    response = web_request.post(
      '/wireguard-import', input: URI.encode_www_form(wireguardconfig: submitted_config,
                                                      destination_revision: wireguard_revision)
    )

    expect(response.status).to eq(200)
    expect(response.body).to include('rotation failed; rollback completed')
    expect(response.body).not_to include('distinctive-rotation-private-config-value')
  end

  it 'returns conflict when another WireGuard rotation is in progress' do
    submitted_config = '[Interface] distinctive-busy-private-config-value'
    targets = { instances: [], peers: [] }
    allow_any_instance_of(Service::ProtonWireguard).to receive(:import).and_return(
      instance: {}, peer: {}
    )
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_return(targets)
    rotation = instance_double(Service::ProtonWireguardRotation)
    allow(Service::ProtonWireguardRotation).to receive(:new).and_return(rotation)
    allow(rotation).to receive(:rotate)
      .and_raise(Service::ProtonWireguardRotation::Busy.safe('another rotation is already in progress'))

    response = web_request.post(
      '/wireguard-import', input: URI.encode_www_form(wireguardconfig: submitted_config,
                                                      destination_revision: wireguard_revision)
    )

    expect(response.status).to eq(409)
    expect(response.body).to include('another rotation is already in progress')
    expect(response.body).not_to include('distinctive-busy-private-config-value')
  end

  it 'renders public key tool results without loading WireGuard targets' do
    expect(Service::Opnsense).not_to receive(:new)
    allow_any_instance_of(Service::Helpers).to receive(:generate_wg_public_key).and_return('public-key')

    response = web_request.post('/pubkey', input: 'privatekey=private-key')

    expect(response.status).to eq(200)
    expect(response.body).to include('public-key')
    expect(response.body).to include('href="/tools">reload tools to use the wireguard importer</a>')
    expect(response.body).not_to include('could not load OPNsense WireGuard targets')
  end

  it 'renders public key and public IP results without loading targets when OPNsense is skipped' do
    ENV['OPN_SKIP'] = 'true'
    expect(Service::Opnsense).not_to receive(:new)
    allow_any_instance_of(Service::Helpers).to receive(:generate_wg_public_key).and_return('public-key')
    allow_any_instance_of(Service::Helpers).to receive(:get_public_ip).and_return('192.0.2.1')

    public_key_response = web_request.post('/pubkey', input: 'privatekey=private-key')
    public_ip_response = web_request.post('/public-ip', input: 'select=akamai')

    expect(public_key_response.status).to eq(200)
    expect(public_key_response.body).to include('public-key')
    expect(public_key_response.body).to include('proton wireguard import requires opnsense integration.')
    expect(public_key_response.body).not_to include('reload tools to use the wireguard importer')
    expect(public_ip_response.status).to eq(200)
    expect(public_ip_response.body).to include('akamai -&gt; 192.0.2.1')
    expect(public_ip_response.body).to include('proton wireguard import requires opnsense integration.')
    expect(public_ip_response.body).not_to include('reload tools to use the wireguard importer')
  end

  it 'renders public IP tool results without loading WireGuard targets' do
    expect(Service::Opnsense).not_to receive(:new)
    allow_any_instance_of(Service::Helpers).to receive(:get_public_ip).and_return('192.0.2.1')

    response = web_request.post('/public-ip', input: 'select=akamai')

    expect(response.status).to eq(200)
    expect(response.body).to include('akamai -&gt; 192.0.2.1')
    expect(response.body).to include('href="/tools">reload tools to use the wireguard importer</a>')
    expect(response.body).not_to include('could not load OPNsense WireGuard targets')
  end

  it 'allowlists public IP providers without reflecting invalid input' do
    expect_any_instance_of(Service::Helpers).not_to receive(:get_public_ip)
    provider = '"><script>provider()</script><input value="'

    invalid_provider_response = web_request.post(
      '/public-ip', input: URI.encode_www_form(select: provider)
    )

    expect(invalid_provider_response.body).to include('value="unknown provider"')
    expect(invalid_provider_response.body).not_to include(provider, '<script>provider()</script>')
  end

  it 'escapes both dynamic tool-result attributes' do
    allow_any_instance_of(Service::Helpers).to receive(:generate_wg_public_key)
      .and_return('"><script>key()</script>')
    allow_any_instance_of(Service::Helpers).to receive(:get_public_ip)
      .and_return('"><script>address()</script>')
    key_response = web_request.post('/pubkey', input: 'privatekey=private-key')
    public_ip_response = web_request.post('/public-ip', input: 'select=akamai')

    expect(key_response.body).to include('&quot;&gt;&lt;script&gt;key()&lt;/script&gt;')
    expect(key_response.body).not_to include('<script>key()</script>')
    expect(public_ip_response.body).to include('akamai -&gt; &quot;&gt;&lt;script&gt;address()&lt;/script&gt;')
    expect(public_ip_response.body).not_to include('<script>address()</script>')
  end

  it 'shows normalized loop frequency and Proton gateway defaults on the About page' do
    ENV['LOOP_FREQ'] = 'invalid'
    ENV['PROTON_GATEWAY'] = ''

    response = web_request.get('/about')

    expect(response.body).to include('LOOP_FREQ: 45', 'PROTON_GATEWAY: 10.2.0.1')
  end

  it 'renders logs' do
    allow_any_instance_of(Service::Helpers).to receive(:log_lines_to_a).and_return(['log line'])

    response = web_request.get('/logs')

    expect(response.status).to eq(200)
    expect(response.body).to include('log line')
  end

  it 'renders complete live pages without requiring HTMX request headers' do
    script = JSON.parse(File.read('.github/frontend-assets.json')).fetch('htmx.org').fetch('path')
    { '/' => 'status', '/history' => 'history', '/logs' => 'logs' }.each do |path, region|
      response = web_request.get(path)

      expect(response.status).to eq(200)
      expect(response.body).to include('<!doctype html>', script.delete_prefix('public'))
      expect(response.body.scan('sse-connect="/events"').length).to eq(1)
      trigger = {
        'status' => 'sse:status_changed, sse:refresh, every 15s',
        'history' => 'sse:history_changed, sse:refresh',
        'logs' => 'sse:refresh'
      }.fetch(region)
      expect(response.body).to include("hx-trigger=\"#{trigger}\"")
      expect(response.body).not_to include('http-equiv="refresh"', 'name="refresh"', 'window.location.reload')
    end
    expect(web_request.get('/about').body).not_to include('sse-connect=')
  end

  it 'queues only the latest dashboard refresh when the timer and SSE events overlap' do
    page = web_request.get('/')
    region = page.body[/<div id="status"[^>]*>/m]
    expect(region).to include('hx-get="/partials/status"', 'hx-sync="this:queue last"')
  end

  it 'renders current status and synchronization progress as an uncached partial' do
    transition = PortTransition.record_transition(
      previous_port: 11_111, new_port: 12_345, opnsense_skipped: false, qbit_skipped: false
    )
    pending = web_request.get('/partials/status')
    expect(pending.body).to include(
      'alias port: unknown', 'Waiting for a saved alias read.', 'last updated: unknown', 'Port sync pending.'
    )
    expect(pending.body).not_to include('running port:', 'last configuration update:')

    target = SpecDatabase.observe_opnsense_status!
    target.set_pending_apply(transition.new_port, [transition.id])
    PortTransition.mark_opnsense_apply_acknowledged(transition.new_port, transition_ids: [transition.id])
    target.complete_opnsense_apply(transition.new_port)
    response = web_request.get('/partials/status')
    expect(response.status).to eq(200)
    expect(response['cache-control']).to eq('private, no-store')
    expect(response.body).to include(
      'alias port: 12345', 'Waiting for current alias reconciliation.', 'Port sync pending.'
    )
    expect(response.body).not_to include('<!doctype', '<script', 'terminal-nav', '<form')

    PortTransition.mark_error('qbit', transition.new_port)
    expect(web_request.get('/partials/status').body).to include('Port sync failed.')
    PortTransition.mark_synced('qbit', transition.new_port)
    expect(web_request.get('/partials/status').body).to include('Waiting for current port reconciliation.',
                                                                'Waiting for current alias reconciliation.')
  end

  it 'keeps log count and ordering in live requests and escapes logged HTML' do
    allow_any_instance_of(Service::Helpers).to receive(:log_lines_to_a).with(500, true)
                                                                       .and_return(['<script>alert(1)</script>'])
    page = web_request.get('/logs?lines=500&direction=desc')
    expect(page.body).to include('hx-get="/partials/logs?lines=500&amp;direction=desc"')
    log_changes = page.body[/<div hidden[^>]*>/m]
    log_region = page.body[/<div id="logs"[^>]*>/m]
    # Reset the delay on each event so the refresh includes the final writes in a burst.
    expect(log_changes).to include('hx-trigger="sse:logs_changed delay:500ms"', 'hx-target="#logs"')
    expect(log_region).to include('hx-trigger="sse:refresh"')
    expect(log_region).not_to include('delay:', 'throttle:')
    expect(page.body).to include('&lt;script&gt;alert(1)&lt;/script&gt;')
    live = web_request.get('/partials/logs?lines=500&direction=desc')
    expect(live.body).to include('&lt;script&gt;alert(1)&lt;/script&gt;')
    expect(live.body).not_to include('<script>', '&amp;lt;')
    expect(page.body.index('<form')).to be < page.body.index('id="logs"')

    allow_any_instance_of(Service::Helpers).to receive(:log_lines_to_a).with(500, false).and_return(['oldest'])
    partial = web_request.get('/partials/logs?lines=500&direction=asc')
    expect(partial.status).to eq(200)
    expect(partial['cache-control']).to eq('private, no-store')
    expect(partial.body).to include('last 500 lines of log output, oldest first', 'oldest')
    expect(partial.body).not_to include('<!doctype', '<form')
  end

  it 'keeps the selected history page and page size when records change' do
    60.times do |index|
      PortTransition.record_transition(
        previous_port: index + 10_000, new_port: index + 10_001,
        opnsense_skipped: false, qbit_skipped: false, detected_at: Time.at(index)
      )
    end
    page = web_request.get('/history?page=2&per_page=50')
    expect(page.body).to include('hx-get="/partials/history?page=2&amp;per_page=50"')
    expect(page.body.index('<form')).to be < page.body.index('id="history"')

    PortTransition.record_transition(
      previous_port: 10_060, new_port: 10_061, opnsense_skipped: false, qbit_skipped: false
    )
    partial = web_request.get('/partials/history?page=2&per_page=50')
    expect(partial.status).to eq(200)
    expect(partial['cache-control']).to eq('private, no-store')
    expect(partial.body).to include('showing 51&ndash;61 of 61', 'page 2 of 2', '/history?page=1&per_page=50')
    expect(partial.body).not_to include('<!doctype', '<form', 'refresh=')
  end

  it 'returns a retryable response at the SSE subscriber limit' do
    allow(Framework::Events).to receive(:subscribe).and_return(nil)
    response = web_request.get('/events')

    expect(response.status).to eq(503)
    expect(response['retry-after']).to eq('3')
  end

  it 'does not subscribe on a HEAD request' do
    expect(Framework::Events).not_to receive(:subscribe)
    expect(web_request.head('/events').status).to eq(200)
  end

  it 'renders logs with query string controls' do
    expect_any_instance_of(Service::Helpers).to receive(:log_lines_to_a).with(500, true).and_return(['new log'])

    response = web_request.get('/logs?lines=500&direction=desc&refresh=5')

    expect(response.status).to eq(200)
    expect(response.body).to include('new log')
    expect(response.body).not_to include('http-equiv="refresh"', 'auto-refresh', 'name="refresh"')
    expect(response.body).to include('last 500 lines of log output, newest first')
  end

  it 'renders an empty port transition history' do
    response = web_request.get('/history')

    expect(response.status).to eq(200)
    expect(response.body).to include('port transition history')
    expect(response.body).to include('no port transitions have been recorded yet')
  end

  it 'renders paginated port transitions with familiar controls' do
    30.times do |index|
      PortTransition.record_transition(
        previous_port: index + 10_000,
        new_port: index + 10_001,
        opnsense_skipped: false,
        qbit_skipped: index.zero?,
        detected_at: Time.at(index)
      )
    end

    response = web_request.get('/history?page=2&per_page=25&refresh=5')

    expect(response.status).to eq(200)
    expect(response.body).to include('showing 26&ndash;30 of 30 transitions, newest first')
    expect(response.body).to include('page 2 of 2')
    expect(response.body).to include('previous')
    expect(response.body).to include(
      '<span class="pagination-current" aria-current="page"><span aria-hidden="true">[</span>2' \
      '<span aria-hidden="true">]</span></span>'
    )
    expect(response.body).to include('<a class="pagination-link" href="/history?page=1')
    expect(response.body).to include('skipped')
    expect(response.body).to include('value="25" selected')
    expect(response.body).not_to include('http-equiv="refresh"', 'auto-refresh', 'name="refresh"')
    expect(response.body).to include('/history?page=1&per_page=25')
    expect(response.body).to include('hx-get="/partials/history?page=2&amp;per_page=25"')
  end

  it 'renders successful timestamps without redundant status text and labels other states' do
    synced = PortTransition.record_transition(
      previous_port: 12_345, new_port: 23_456, opnsense_skipped: false, qbit_skipped: false
    )
    errored = PortTransition.record_transition(
      previous_port: 23_456, new_port: 34_567, opnsense_skipped: false, qbit_skipped: false
    )
    mixed = PortTransition.record_transition(
      previous_port: 34_567, new_port: 45_678, opnsense_skipped: false, qbit_skipped: false
    )
    PortTransition.record_transition(
      previous_port: 45_678, new_port: 56_789, opnsense_skipped: true, qbit_skipped: true
    )
    PortTransition.mark_synced('opnsense', synced.new_port, at: Time.at(10))
    PortTransition.mark_synced('qbit', synced.new_port, at: Time.at(11))
    PortTransition.mark_error('opnsense', errored.new_port, at: Time.at(12))
    PortTransition.mark_synced('opnsense', mixed.new_port, at: Time.at(13))
    PortTransition.mark_error('qbit', mixed.new_port, at: Time.at(14))

    response = web_request.get('/history')

    expect(response.body).to include("<td>#{synced.refresh.opnsense_synced_at}</td>")
    expect(response.body).to include("<td>#{synced.qbit_synced_at}</td>")
    expect(response.body).to include('<th>opnsense</th>', '<td>pending</td>', '<td>error</td>', '<td>skipped</td>')
    expect(response.body).not_to include('opnsense configuration</th>', 'The running firewall port is unknown.')
    expect(response.body).not_to match(%r{<td>\s*synced\s*</td>})
  end

  it 'constrains invalid history pagination parameters' do
    PortTransition.record_transition(
      previous_port: 12_345,
      new_port: 23_456,
      opnsense_skipped: false,
      qbit_skipped: false
    )

    response = web_request.get('/history?page=999&per_page=500')

    expect(response.status).to eq(200)
    expect(response.body).to include('showing 1&ndash;1 of 1 transitions')
    expect(response.body).to include('page 1 of 1')
    expect(response.body).to include('value="25" selected')
  end

  it 'windows long pagination while keeping nearby, first, and last pages' do
    500.times do |index|
      PortTransition.create(
        previous_port: index + 10_000,
        new_port: index + 10_001,
        detected_at: Time.at(index),
        opnsense_skipped: false,
        qbit_skipped: false
      )
    end

    response = web_request.get('/history?page=10&per_page=25')

    expect(response.status).to eq(200)
    expect(response.body.scan('class="pagination-gap"').length).to eq(2)
    expect(response.body).to include('href="/history?page=1&', 'href="/history?page=8&', 'href="/history?page=9&')
    expect(response.body).to include('href="/history?page=11&', 'href="/history?page=12&', 'href="/history?page=20&')
    expect(response.body).to include(
      '<span class="pagination-current" aria-current="page"><span aria-hidden="true">[</span>10' \
      '<span aria-hidden="true">]</span></span>'
    )
    expect(response.body).not_to include('href="/history?page=7&', 'href="/history?page=13&')
  end
end
