require 'bundler/setup'
Bundler.require(:default)

require 'base64'
require 'cgi'
require 'rack/mock'
require 'rack/urlmap'
require 'tmpdir'
require 'uri'
require_relative '../support/database_helper'
SpecDatabase.reset!

require_relative '../../service/helpers'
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
Framework::Web.set :public_folder, File.expand_path('../../public', __dir__)
Framework::Web.set :static, true

# Maintains a Rack cookie jar while exercising the complete qbop application.
class ApplicationSessionClient
  def initialize(app)
    @request = Rack::MockRequest.new(app)
  end

  def get(path, headers = {})
    record_cookie(@request.get(path, request_headers.merge(headers)))
  end

  def post(path, params = {}, headers = {})
    record_cookie(
      @request.post(
        path,
        request_headers.merge(
          headers,
          'CONTENT_TYPE' => 'application/x-www-form-urlencoded',
          input: Rack::Utils.build_query(params)
        )
      )
    )
  end

  private

  def request_headers
    @cookie ? { 'HTTP_COOKIE' => @cookie } : {}
  end

  def record_cookie(response)
    if (set_cookie = response.get_header('set-cookie'))
      @cookie = set_cookie.split(';', 2).first
    end
    response
  end
end

RSpec.describe Framework::Application do # rubocop:disable Metrics/BlockLength
  def csrf_token(response)
    CGI.unescapeHTML(response.body.match(/name="_csrf" value="([^"]+)"/)[1])
  end

  def csrf_token_for(response, action)
    form = response.body.match(%r{<form action="#{Regexp.escape(action)}" method="post".*?</form>}m)[0]
    CGI.unescapeHTML(form.match(/name="_csrf" value="([^"]+)"/)[1])
  end

  def app
    described_class.build(session_secret_path: File.join(Dir.mktmpdir, 'session_secret.txt'))
  end

  def basic_auth(username = 'existing-user', password = 'existing-password')
    "Basic #{Base64.strict_encode64("#{username}:#{password}")}"
  end

  def bearer_auth(token)
    { 'HTTP_AUTHORIZATION' => "Bearer #{token}" }
  end

  def create_account
    Framework::Authentication.rodauth.create_account(
      login: 'admin@example.com', password: 'correct horse battery staple'
    )
  end

  def login(client, email: 'admin@example.com', password: 'correct horse battery staple')
    login_page = client.get('/login')
    client.post(
      '/login',
      login: email, password: password, _csrf: csrf_token(login_page)
    )
  end

  def change_email(client, page, email: 'new-admin@example.com')
    client.post(
      '/account/change-email',
      login: email,
      password: 'correct horse battery staple',
      _csrf: csrf_token_for(page, '/account/change-email')
    )
  end

  def change_password(client, page, password: 'even better horse battery staple')
    client.post(
      '/account/change-password',
      password: 'correct horse battery staple',
      'new-password': password,
      'password-confirm': password,
      _csrf: csrf_token_for(page, '/account/change-password')
    )
  end

  def redirect_path(response)
    URI(response['location']).path
  end

  def expect_security_headers(response, referrer: 'no-referrer')
    expect(response.headers).to include(
      'content-security-policy' => Framework::SecurityHeaders::POLICY,
      'x-content-type-options' => 'nosniff', 'x-frame-options' => 'DENY',
      'referrer-policy' => referrer,
      'permissions-policy' => 'camera=(), microphone=(), geolocation=(), payment=(), usb=()'
    )
    expect(response.headers.keys).not_to include('content-security-policy-report-only', 'x-xss-protection')
  end

  it 'rejects new browser and API mutations at the Rack boundary during shutdown' do
    stub_const('Framework::Lifecycle::INSTANCE', Framework::Lifecycle.new)
    stub_const('Framework::Events::INSTANCE', Framework::Events.new)
    Dir.mktmpdir do |dir|
      client = Rack::MockRequest.new(described_class.build(session_secret_path: File.join(dir, 'session_secret.txt')))
      token = ApiKey.issue('operator', scope: 'wireguard').token
      Framework::Lifecycle::INSTANCE.shutdown

      expect(ApiKey).not_to receive(:authenticate)
      expect(Service::ProtonWireguardRotation).not_to receive(:new)
      response = client.post('/api/tools/wireguard-import', bearer_auth(token))
      expect(response.status).to eq(503)
      expect(response.headers['cache-control']).to eq('private, no-store')
      expect(client.post('/settings/loop_freq').status).to eq(503)
      expect(client.get('/auth/openid_connect/callback').status).to eq(503)
      expect(client.get('/healthz', 'REMOTE_ADDR' => '127.0.0.1').status).to eq(503)
    end
  end

  around do |example|
    keys = %w[
      WEB_AUTH_ENABLED WEB_SESSION_IDLE_SECONDS WEB_SESSION_MAX_AGE_SECONDS
      BASIC_AUTH_ENABLED BASIC_AUTH_USER BASIC_AUTH_PASS
      OIDC_ENABLED OIDC_AUTO_REDIRECT LOCAL_LOGIN_ENABLED OIDC_ISSUER
      OIDC_CLIENT_ID OIDC_CLIENT_SECRET OIDC_PUBLIC_URL OPN_SKIP CSP_MODE
    ]
    original_env = keys.to_h { |key| [key, ENV[key]] }
    keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    keys.each { |key| original_env[key].nil? ? ENV.delete(key) : ENV[key] = original_env[key] }
  end

  before do
    SpecDatabase.reset!
    %w[proton opnsense qbit].each do |name|
      source = Source.create(name: name)
      Stat.create(source_id: source.id, current_port: 12_345, same_port: 60, last_checked: Time.now)
    end
  end

  it 'directs a fresh installation to setup' do
    request = Rack::MockRequest.new(app)
    response = request.get('/')

    expect(response.status).to eq(302)
    expect_security_headers(response)
    expect(redirect_path(response)).to eq('/setup')
    expect(response['cache-control']).to eq('private, no-store')
    setup = request.get('/setup')
    expect(setup.status).to eq(200)
    expect_security_headers(setup, referrer: 'same-origin')
    expect(setup['cache-control']).to eq('private, no-store')
  end

  it 'serves a credential-free loopback probe independently of authenticated readiness' do
    client = Rack::MockRequest.new(app)

    %w[127.0.0.1 ::1].each do |address|
      response = client.get('/healthz', 'REMOTE_ADDR' => address)
      expect(response.status).to eq(204)
      expect(response.body).to be_empty
      expect(response['cache-control']).to eq('private, no-store')
      expect(response['set-cookie']).to be_nil
    end
    expect(client.post('/healthz', 'REMOTE_ADDR' => '127.0.0.1').status).to eq(404)
    expect(client.get('/healthz', 'REMOTE_ADDR' => '192.0.2.1', 'HTTP_X_FORWARDED_FOR' => '127.0.0.1').status)
      .to eq(404)
    expect(client.get('/api/health', 'REMOTE_ADDR' => '127.0.0.1').status).to eq(401)
  end

  %w[enforce report-only].each do |mode|
    it "keeps the OIDC issuer out of liveness responses in #{mode} CSP mode" do
      issuer = 'https://private-idp.example.test'
      ENV.update(
        'OIDC_ENABLED' => 'true', 'OIDC_ISSUER' => "#{issuer}/oidc", 'OIDC_CLIENT_ID' => 'fixture',
        'OIDC_CLIENT_SECRET' => 'fixture-secret', 'OIDC_PUBLIC_URL' => 'https://qbop.example.test', 'CSP_MODE' => mode
      )
      client = Rack::MockRequest.new(app)

      [['127.0.0.1', 204], ['192.0.2.1', 404]].each do |address, status|
        response = client.get('/healthz', 'REMOTE_ADDR' => address)
        expect(response.status).to eq(status)
        expect(response.body).to be_empty
        expect(response.headers).to eq('cache-control' => 'private, no-store')
      end

      browser = client.get('/setup')
      header = Framework::SecurityHeaders::CSP_HEADERS.fetch(mode)
      expect(browser[header]).to eq("#{Framework::SecurityHeaders::POLICY} #{issuer}")
      expect(browser['x-frame-options']).to eq('DENY')
    end
  end

  it 'protects browser, authentication, API and error responses across the full stack' do
    create_account
    ENV['OPN_SKIP'] = 'true'
    client = ApplicationSessionClient.new(app)
    login_page = client.get('/login')
    expect_security_headers(login_page, referrer: 'same-origin')
    expect(login_page['cache-control']).to eq('private, no-store')
    redirect = login(client)
    expect_security_headers(redirect)
    expect(redirect['cache-control']).to eq('private, no-store')
    %w[/ /settings /account /api-keys /history /logs /about /tools].each do |path|
      page = client.get(path)
      expect(page.status).to eq(200)
      expect_security_headers(page, referrer: 'same-origin')
      expect(page.body).not_to match(/<style\b|<script\b(?! src=)|\s(?:style|on\w+)=/i)
      expect(page['cache-control']).to eq('private, no-store')
    end

    token = ApiKey.issue('cache test').token
    [[client.get('/api/about', bearer_auth(token)), 200], [client.get('/api/about'), 401],
     [client.post('/api-keys', name: 'invalid csrf'), 403], [client.get('/missing'), 404]].each do |response, status|
      expect(response.status).to eq(status)
      expect_security_headers(response, referrer: [403, 404].include?(status) ? 'same-origin' : 'no-referrer')
      expect(response['cache-control']).to eq('private, no-store')
    end
  end

  it 'switches only CSP to reporting and rejects unknown modes at startup' do
    ENV['CSP_MODE'] = 'report-only'
    response = Rack::MockRequest.new(app).get('/setup')
    expect(response['content-security-policy-report-only']).to eq(Framework::SecurityHeaders::POLICY)
    expect(response['content-security-policy']).to be_nil
    expect(response['x-frame-options']).to eq('DENY')
    expect(response['cache-control']).to eq('private, no-store')

    ENV['CSP_MODE'] = 'disabled'
    expect { app }.to raise_error(ArgumentError, /CSP_MODE must be enforce or report-only/)
  end

  it 'restricts browser resources to local assets and embedded images without OIDC' do
    ENV['OIDC_ISSUER'] = 'https://inactive.example.org'
    response = Rack::MockRequest.new(app).get('/setup')
    expect(response['content-security-policy'].split('; ')).to contain_exactly(
      "default-src 'self'", "script-src 'self'", "script-src-attr 'none'", "style-src 'self'",
      "style-src-attr 'none'", "img-src 'self' data:", "font-src 'self'", "connect-src 'self'",
      "object-src 'none'", "base-uri 'none'", "frame-ancestors 'none'", "form-action 'self'",
      "manifest-src 'self'", "frame-src 'none'", "worker-src 'none'"
    )
  end

  it 'compares the complete HTML media type case-insensitively for form origin checks' do
    downstream = ->(env) { [200, { 'Content-Type' => env.fetch('type') }, []] }
    policy = Framework::SecurityHeaders.new(downstream, auth_config: Framework::AuthenticationConfig.new)
    html = policy.call('type' => 'Text/HTML ; charset=utf-8')
    other = policy.call('type' => 'text/html-extra')
    expect(html[1]['referrer-policy']).to eq('same-origin')
    expect(other[1]['referrer-policy']).to eq('no-referrer')
  end

  it 'normalizes existing security headers without consuming a stream or changing unrelated headers' do
    body = double('stream')
    headers = { 'X-Frame-Options' => 'SAMEORIGIN', 'X-Content-Type-Options' => 'nosniff',
                'Cache-Control' => 'no-cache', 'X-Accel-Buffering' => 'no' }.freeze
    policy = Framework::SecurityHeaders.new(->(_env) { [200, headers, body] },
                                            auth_config: Framework::AuthenticationConfig.new)
    _, result, stream = policy.call({})
    expect(result.to_h).to include(
      'x-frame-options' => 'DENY', 'cache-control' => 'no-cache', 'x-accel-buffering' => 'no'
    )
    expect(result.keys.map(&:downcase).uniq.size).to eq(result.size)
    expect(stream).to equal(body)
  end

  it 'serves local manifests with a JSON MIME type and the HTMX indicator styles without login' do
    request = Rack::MockRequest.new(app)
    %w[light dark].each do |theme|
      manifest = request.get("/images/#{theme}/site.webmanifest")
      expect_security_headers(manifest)
      expect(manifest['content-type']).to start_with('application/manifest+json')
      expect(JSON.parse(manifest.body).fetch('icons')).not_to be_empty
    end
    css = request.get('/css/navigation.css')
    expect_security_headers(css)
    expect(css.body).to include('.htmx-indicator {', '.htmx-request .htmx-indicator,', '.htmx-request.htmx-indicator {')
    expect(css.body).to include('visibility: hidden', 'visibility: visible', 'transition: opacity 200ms ease-in')
  end

  it 'keeps compatible cache directives once without touching the streaming body' do
    headers = { 'Cache-Control' => 'public, max-age=300, no-store, No-Cache, must-revalidate, no-transform' }.freeze
    body = double('stream')
    policy = Framework::CachePolicy.new(->(_env) { [200, headers, body] })
    _, result, stream = policy.call({})

    expect(result.to_h).to eq('cache-control' => 'private, no-store, no-cache, must-revalidate, no-transform')
    expect(stream).to equal(body)
  end

  it 'leaves the cache headers of files served by Sinatra alone' do
    request = Rack::MockRequest.new(app)
    %w[/css/dark.css /images/dark/favicon-dark.ico
       /images/dark/apple-touch-icon-dark.png].each do |path|
      response = request.get(path)
      expect(response.status).to eq(200)
      expect(response['cache-control'].to_s).not_to include('no-store')
    end
  end

  it 'creates and authenticates the administrator through the real application stack' do
    client = ApplicationSessionClient.new(app)
    setup_page = client.get('/setup')
    setup_response = client.post(
      '/setup',
      login: 'admin@example.com',
      password: 'correct horse battery staple',
      'password-confirm': 'correct horse battery staple',
      _csrf: csrf_token(setup_page)
    )
    home = client.get('/')

    expect(setup_response.status).to eq(302)
    expect(redirect_path(setup_response)).to eq('/')
    expect(home.status).to eq(200)
    expect(home.body).to include('protonvpn', 'action="/logout"', 'sign out')
    expect(home.body).not_to include('href="/account"')
    expect(DB[:accounts].count).to eq(1)
    expect(client.get('/setup').status).to eq(404)
  end

  it 'requires login after an account has been provisioned' do
    create_account
    request = Rack::MockRequest.new(app)
    response = request.get('/history')

    expect(response.status).to eq(302)
    expect(redirect_path(response)).to eq('/login')
    expect(response['hx-redirect']).to be_nil
  end

  it 'protects SSE and every partial with browser login even when an API key is supplied' do
    create_account
    token = ApiKey.issue('live route test').token
    request = Rack::MockRequest.new(app)
    expect(Framework::Events).not_to receive(:subscribe)

    %w[/events /partials/status /partials/history /partials/logs].each do |path|
      [{}, bearer_auth(token)].each do |headers|
        response = request.get(path, headers)
        expect(response.status).to eq(302)
        expect(redirect_path(response)).to eq('/login')
        expect(response.body).not_to include('current port:', 'event: refresh')
      end
    end
  end

  it 'serves authenticated SSE and partials through the real session middleware' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    allow(Framework::EventStream).to receive(:new).and_wrap_original do |original, subscriber, **options|
      subscriber.close
      original.call(subscriber, **options)
    end

    response = client.get('/events')
    expect(response.status).to eq(200)
    expect_security_headers(response)
    expect(response['content-type']).to start_with('text/event-stream')
    expect(response['cache-control']).to eq('private, no-store, no-cache')
    expect(response['x-accel-buffering']).to eq('no')
    expect(response['content-length']).to be_nil
    expect(response['set-cookie']).to be_nil
    expect(response.body).to eq("retry: 3000\nevent: refresh\ndata: \n\n")

    %w[status history logs].each do |region|
      partial = client.get("/partials/#{region}", 'HTTP_HX_REQUEST' => 'true')
      expect(partial.status).to eq(200)
      expect_security_headers(partial, referrer: 'same-origin')
      expect(partial['cache-control']).to eq('private, no-store')
      expect(partial['hx-redirect']).to be_nil
      expect(partial['set-cookie']).to be_nil
      expect(partial.body).not_to include('<!doctype')
    end
  end

  it 'leaves activity and browser state alone for successful and denied passive requests' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    sessions = DB[:account_active_session_keys]
    sessions.update(last_use: Sequel.lit("datetime(CURRENT_TIMESTAMP, '-10 seconds')"))
    previous = sessions.get(:last_use)
    2.times do
      partial = client.get('/partials/status', 'HTTP_HX_REQUEST' => 'true')
      expect(partial.status).to eq(200)
      expect(partial['set-cookie']).to be_nil
    end
    expect(client.get('/js/live-session.js')['set-cookie']).to be_nil
    expect(sessions.get(:last_use)).to eq(previous)
    expect(client.get('/account').status).to eq(200)
    expect(sessions.get(:last_use)).to be > previous

    sessions.delete
    response = client.get('/partials/status', 'HTTP_HX_REQUEST' => 'true')
    expect(response.headers).to include('hx-redirect' => '/login')
    expect(response['set-cookie']).to be_nil
    expect(redirect_path(client.get('/login'))).to eq('/login')
    page = client.get('/login')
    expect(client.get('/partials/status')['set-cookie']).to be_nil
    expect(client.post('/login', login: 'admin@example.com', password: 'correct horse battery staple',
                                 _csrf: csrf_token(page)).status).to eq(302)
  end

  def mounted_event_stream(browser_app, cookie, path)
    mounted = Rack::URLMap.new('/qbop' => browser_app)
    env = Rack::MockRequest.env_for(path, 'HTTP_COOKIE' => cookie, 'HTTP_ACCEPT' => 'text/event-stream')
    mounted.call(env)
  end

  describe 'mounted SSE' do # rubocop:disable Metrics/BlockLength
    let(:browser_app) { app }
    let(:sessions) { DB[:account_active_session_keys] }
    let(:events) { Framework::Events.new }
    let(:subscription) { events.subscribe }
    let(:cookie) { login(ApplicationSessionClient.new(browser_app))['set-cookie'].split(';', 2).first }

    before do
      create_account
      cookie
      sessions.update(last_use: Sequel.lit("datetime(CURRENT_TIMESTAMP, '-10 seconds')"))
      expect(Framework::Events).to receive(:subscribe).once.and_return(subscription)
      expect(Framework::Events).to receive(:unsubscribe).with(subscription) { events.unsubscribe(subscription) }
    end

    { 'revoked' => '/qbop/events', 'expired' => '/qbop/live/../events' }.each do |ended, path|
      it "releases the original subscription when the session is #{ended}" do
        previous = sessions.get(:last_use)
        status, headers, body = mounted_event_stream(browser_app, cookie, path)
        expect(status).to eq(200)
        expect(headers['set-cookie']).to be_nil
        expect(sessions.get(:last_use)).to eq(previous)

        frames = []
        body.each do |frame|
          frames << frame
          break if frames.length == 2

          if ended == 'revoked'
            sessions.delete
          else
            sessions.update(last_use: Sequel.lit("datetime(CURRENT_TIMESTAMP, '-1 day')"))
          end
          events.publish(:status_changed)
        end
        expect(frames).to eq(["retry: 3000\nevent: refresh\ndata: \n\n", Framework::EventStream::SESSION_ENDED])
        expect(subscription.take(timeout: 0)).to be_nil
      end
    end
  end

  it 'ends an authenticated SSE request without subscribing if no validator is installed' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    allow_any_instance_of(Framework::AuthenticationRoutes).to receive(:guard!)
    expect(Framework::Events).not_to receive(:subscribe)

    response = client.get('/events', 'HTTP_ACCEPT' => 'text/event-stream')
    expect(response.status).to eq(200)
    expect(response.body).to eq(Framework::EventStream::SESSION_ENDED)
  end

  it 'only renews idle time after a routed request passes CSRF checks' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    page = client.get('/account')
    sessions = DB[:account_active_session_keys]
    sessions.update(last_use: Sequel.lit("datetime(CURRENT_TIMESTAMP, '-10 seconds')"))
    previous = sessions.get(:last_use)

    expect(client.post('/account/change-password').status).to eq(403)
    expect(sessions.get(:last_use)).to eq(previous)
    expect(client.post('/api-keys', name: 'missing CSRF').status).to eq(403)
    expect(sessions.get(:last_use)).to eq(previous)
    expect(client.get('/missing').status).to eq(404)
    expect(sessions.get(:last_use)).to eq(previous)
    expect(change_email(client, page).status).to eq(302)
    expect(sessions.get(:last_use)).to be > previous
  end

  it 'renews idle time for a successful settings save and preserves the deadline on validation errors' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    path = '/settings/log_lines'
    page = client.get('/settings')
    sessions = DB[:account_active_session_keys]
    sessions.update(last_use: Sequel.lit("datetime(CURRENT_TIMESTAMP, '-10 seconds')"))
    previous = sessions.get(:last_use)

    rejected = client.post(path, value: 'invalid', _csrf: csrf_token_for(page, path))
    expect(rejected.status).to eq(303)
    expect(sessions.get(:last_use)).to eq(previous)
    error_page = client.get(redirect_path(rejected))
    expect(error_page.body).to include('LOG_LINES must be a complete integer')
    expect(sessions.get(:last_use)).to eq(previous)

    expect(client.post(path, value: '75', _csrf: csrf_token_for(error_page, path)).status).to eq(303)
    expect(Service::Settings.new.value(:log_lines)).to eq('75')
    expect(sessions.get(:last_use)).to be > previous
  end

  it 'renews idle time only when a tool submission produces a result' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    helpers = Service::Helpers
    expect_any_instance_of(helpers).not_to receive(:get_public_ip)
    allow_any_instance_of(helpers).to receive(:generate_wg_public_key)
      .with('invalid').and_return('error generating public key')
    allow_any_instance_of(helpers).to receive(:generate_wg_public_key)
      .with('valid').and_return("#{'A' * 43}=")
    sessions = DB[:account_active_session_keys]
    sessions.update(last_use: Sequel.lit("datetime(CURRENT_TIMESTAMP, '-10 seconds')"))
    previous = sessions.get(:last_use)

    expect(client.post('/public-ip', select: 'invalid').body).to include('unknown provider')
    expect(sessions.get(:last_use)).to eq(previous)
    expect(client.post('/pubkey', privatekey: 'invalid').body).to include('error generating public key')
    expect(sessions.get(:last_use)).to eq(previous)
    expect(client.post('/pubkey', privatekey: 'valid').status).to eq(200)
    expect(sessions.get(:last_use)).to be > previous
  end

  it 'does not renew a session that expires or is revoked during a successful request' do
    create_account
    browser_app = app
    sessions = DB[:account_active_session_keys]
    expired = '2000-01-01 00:00:00'
    transition = -> { sessions.update(last_use: expired) }
    allow(Framework::Web).to receive(:call).and_wrap_original do |original, env|
      original.call(env).tap { transition.call if env['PATH_INFO'] == '/account' }
    end

    client = ApplicationSessionClient.new(browser_app)
    login(client)
    expect(client.get('/account').status).to eq(200)
    expect(sessions.where(last_use: expired).count).to eq(1)

    transition = -> { sessions.delete }
    client = ApplicationSessionClient.new(browser_app)
    login(client)
    expect(client.get('/account').status).to eq(200)
    expect(sessions).to be_empty
  end

  it 'denies protected Rodauth and SSE requests once the active row is removed' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    page = client.get('/account')
    DB[:account_active_session_keys].delete
    event_source = client.get('/events', 'HTTP_ACCEPT' => 'text/event-stream')
    expect(event_source.body).to eq(Framework::EventStream::SESSION_ENDED)
    expect(event_source['set-cookie']).to be_nil
    expect(redirect_path(change_password(client, page))).to eq('/login')
    expect(DB[:account_active_session_keys]).to be_empty
  end

  %i[last_use created_at].each do |expiration_column|
    it "keeps #{expiration_column} expiry and revocation in force after restarting with both limits disabled" do
      create_account
      Dir.mktmpdir do |dir|
        secret = File.join(dir, 'session_secret.txt')
        browser_app = described_class.build(session_secret_path: secret)
        sessions = DB[:account_active_session_keys]
        expired = login(ApplicationSessionClient.new(browser_app))['set-cookie'].split(';').first
        expired_id = sessions.get(:session_id)
        revoked = login(ApplicationSessionClient.new(browser_app))['set-cookie'].split(';').first
        sessions.exclude(session_id: expired_id).delete
        live = login(ApplicationSessionClient.new(browser_app))['set-cookie'].split(';').first
        sessions.where(session_id: expired_id).update(expiration_column => '2000-01-01 00:00:00')

        settings = Service::Settings.new
        Service::Settings::SESSION_LIMIT_KEYS.each { |key| settings.set(key, 0) }
        before_restart = Rack::MockRequest.new(browser_app).get('/account', 'HTTP_COOKIE' => expired)
        expect(redirect_path(before_restart)).to eq('/login')
        expect(sessions.count).to eq(2)

        restarted = Rack::MockRequest.new(described_class.build(session_secret_path: secret))
        [expired, revoked].each do |cookie|
          expect(redirect_path(restarted.get('/account', 'HTTP_COOKIE' => cookie))).to eq('/login')
        end
        expect(sessions.update(expiration_column => '2000-01-01 00:00:00')).to eq(1)
        expect(restarted.get('/account', 'HTTP_COOKIE' => live).status).to eq(200)
      end
    end
  end

  it 'requires sign-in when existing active rows have no previous session policy' do
    create_account
    Dir.mktmpdir do |dir|
      secret = File.join(dir, 'session_secret.txt')
      browser_app = described_class.build(session_secret_path: secret)
      cookie = login(ApplicationSessionClient.new(browser_app))['set-cookie'].split(';').first
      Setting.where(name: Framework::ActiveSessions::POLICY_SETTING).delete

      restarted = Rack::MockRequest.new(described_class.build(session_secret_path: secret))
      expect(redirect_path(restarted.get('/account', 'HTTP_COOKIE' => cookie))).to eq('/login')
      expect(DB[:account_active_session_keys]).to be_empty
    end
  end

  it 'denies a pre-upgrade browser cookie without a native active session' do
    create_account
    Dir.mktmpdir do |dir|
      secret_path = File.join(dir, 'secret')
      secret = Framework::SessionSecret.load_or_create(secret_path)
      legacy = Framework::SessionMiddleware.new(
        lambda do |env|
          env.fetch('rack.session').update('account_id' => DB[:accounts].get(:id), 'authenticated_by' => ['password'])
          [200, {}, []]
        end,
        secret: secret
      )
      response = Rack::MockRequest.new(legacy).get('/')
      browser_app = described_class.build(session_secret_path: secret_path)
      request = Rack::MockRequest.new(browser_app)
      account = request.get('/account', 'HTTP_COOKIE' => response['set-cookie'].split(';').first)
      expect(redirect_path(account)).to eq('/login')
      expect(DB[:account_active_session_keys]).to be_empty
    end
  end

  def delayed_partial(browser_app, ready, release)
    wrapped = lambda do |env|
      response = browser_app.call(env)
      if env['PATH_INFO'] == '/partials/status'
        ready << true
        raise 'test response was never released' unless release.pop(timeout: 3)
      end
      response
    end
    ApplicationSessionClient.new(wrapped)
  end

  [true, false].each do |authenticated|
    it "keeps a delayed #{authenticated ? 'authenticated' : 'anonymous'} passive response from replacing the session" do
      create_account
      ready = Queue.new
      release = Queue.new
      client = delayed_partial(app, ready, release)
      login(client) if authenticated
      partial = Thread.new { client.get('/partials/status', 'HTTP_HX_REQUEST' => 'true') }
      expect(ready.pop(timeout: 3)).to be(true)
      if authenticated
        client.post('/logout', _csrf: csrf_token(client.get('/logout')))
      else
        login(client)
      end
      release << true
      expect(partial.value['set-cookie']).to be_nil
      expect(client.get('/account').status).to eq(authenticated ? 302 : 200)
    ensure
      release << true
      partial&.join(4)
    end
  end

  { 'enabled' => nil, 'disabled' => '0' }.each do |expiration, limit|
    it "revokes signed-out and password-change sessions with expiration #{expiration}" do
      ENV.update('WEB_SESSION_IDLE_SECONDS' => limit, 'WEB_SESSION_MAX_AGE_SECONDS' => limit)
      create_account
      browser_app = app
      current, other = Array.new(2) { ApplicationSessionClient.new(browser_app) }
      [current, other].each { |client| login(client) }
      sessions = DB[:account_active_session_keys]
      expect(sessions.count).to eq(2)
      if limit
        old = Sequel.lit("datetime(CURRENT_TIMESTAMP, '-1 day')")
        sessions.update(created_at: old, last_use: old)
        expect(current.get('/partials/status').status).to eq(200)
        expect(other.get('/account').status).to eq(200)
      end
      other.post('/logout', _csrf: csrf_token(other.get('/logout')))
      expect(DB[:account_active_session_keys].count).to eq(1)
      expect(current.get('/account').status).to eq(200)

      login(other)
      expect(change_password(current, current.get('/account')).status).to eq(302)
      expect(DB[:account_active_session_keys].count).to eq(1)
      expect(current.get('/account').status).to eq(200)
      expect(redirect_path(other.get('/account'))).to eq('/login')
    end
  end

  it 'redirects unauthenticated HTMX requests without a swappable login body or API-key access' do
    create_account
    token = ApiKey.issue('HTMX is browser-only').token
    client = Rack::MockRequest.new(app)

    %w[/partials/status /partials/history /partials/logs /history /account].each do |path|
      [{}, bearer_auth(token), { 'HTTP_COOKIE' => 'qbop.session=expired' }].each do |headers|
        response = client.get(path, headers.merge('HTTP_HX_REQUEST' => 'true'))

        expect(response.status).to eq(204)
        expect_security_headers(response)
        expect(response['hx-redirect']).to eq('/login')
        expect(response['cache-control']).to eq('private, no-store')
        expect(response['location']).to be_nil
        expect(response.body).to be_empty
      end
    end
  end

  it 'navigates an HTMX client to login after its browser session is cleared' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    expect(client.get('/partials/status', 'HTTP_HX_REQUEST' => 'true').status).to eq(200)

    logout = client.get('/logout')
    client.post('/logout', _csrf: csrf_token(logout))
    response = client.get('/partials/status', 'HTTP_HX_REQUEST' => 'true')

    expect(response.status).to eq(204)
    expect(response['hx-redirect']).to eq('/login')
    expect(response.body).to be_empty
    expect(client.get('/history')['location']).to eq('/login')
    expect(client.get('/events')['location']).to eq('/login')
  end

  it 'serves every script and stylesheet before login without making live routes public' do
    request = Rack::MockRequest.new(app)
    Dir['public/{js,css}/**/*.{css,js}'].each do |file|
      response = request.get(file.delete_prefix('public'))
      expect(response.status).to eq(200)
      expect(response['content-type']).to include(file.end_with?('.js') ? 'javascript' : 'text/css')
      expect(response['cache-control'].to_s).not_to include('no-store')
      expect(response.body.b).to eq(File.binread(file))
    end
    expect(redirect_path(request.get('/events'))).to eq('/setup')
  end

  it 'loads the pinned scripts with restricted HTMX settings and applies theme overrides after terminal.css' do
    assets = JSON.parse(File.read('.github/frontend-assets.json'))
    paths = assets.transform_values { |asset| asset.fetch('path').delete_prefix('public') }
    page = Rack::MockRequest.new(app).get('/setup').body
    expect(page.scan(/<script src="([^"]+)" defer>/).flatten).to eq(paths.values_at('htmx.org', 'htmx-ext-sse'))
    config = JSON.parse(page[/name="htmx-config" content='([^']+)'/, 1])
    expect(config).to include('allowEval' => false, 'allowScriptTags' => false, 'selfRequestsOnly' => true)
    expect(config).to include('historyCacheSize' => 0, 'includeIndicatorStyles' => false)
    expect(page).not_to match(/<style\b|<script\b(?! src=)|\s(?:style|on\w+)=/i)
    expect(page.scan(/rel="stylesheet" href="([^"]+)"/).flatten)
      .to eq([paths.fetch('terminal.css'), '/css/dark.css', '/css/navigation.css'])
  end

  it 'provides a minimal account page only to authenticated users' do
    create_account
    anonymous = Rack::MockRequest.new(app)
    anonymous_response = anonymous.get('/account')

    expect(anonymous_response.status).to eq(302)
    expect(redirect_path(anonymous_response)).to eq('/login')

    client = ApplicationSessionClient.new(app)
    login(client)
    account_page = client.get('/account')

    expect(account_page.status).to eq(200)
    expect(account_page.body).to include(
      '<h4><em>account</em></h4>',
      'current email: admin@example.com',
      '<legend>change email</legend>',
      '<legend>change password</legend>',
      'action="/account/change-email"',
      'action="/account/change-password"'
    )
    expect(account_page.body).not_to include('href="/account"')
    expect(account_page.body).not_to include('style=')

    about_page = client.get('/about')
    expect(about_page.body).not_to include('<h4><em>account</em></h4>', 'href="/account"', 'href="/api-keys"')
  end

  it 'links to account and API key management below Settings configuration' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)

    page = client.get('/settings')
    expect(page.status).to eq(200)
    configuration, account = page.body.split(%r{<hr>\s*<h4><em>account</em></h4>}, 2)
    expect(configuration).to include('class="settings-section"')
    expect(account).not_to include('class="settings-section"')
    expect(account).to include('<a href="/account">manage email and password</a>',
                               '<a href="/api-keys">create and manage api keys</a>')
    expect(client.get('/account').body).to include('current email: admin@example.com')
    expect(client.get('/api-keys').body).to include('<legend>create api key</legend>')
  end

  it 'renders the shared navigation with the current section active' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)

    {
      '/' => ['stats', '/'],
      '/history' => ['history', '/history'],
      '/api-docs' => ['api docs', '/api-docs'],
      '/api-keys' => ['settings', '/settings'],
      '/account' => ['settings', '/settings'],
      '/tools' => ['tools', '/tools'],
      '/logs' => ['logs', '/logs'],
      '/about' => ['about', '/about'],
      '/settings' => ['settings', '/settings']
    }.each do |path, (label, href)|
      response = client.get(path)

      expect(response.status).to eq(200)
      expect(response.body.scan('<div class="terminal-nav">').length).to eq(1)
      menus = response.body.scan(%r{<nav class="terminal-menu[^"]*"[^>]*>(.*?)</nav>}m).flatten
      expect(menus.size).to eq(2)
      menus.each do |menu|
        expect(menu).to include("class=\"menu-item active\" href=\"#{href}\">#{label}</a>")
        expect(menu.scan('menu-item active').size).to eq(1)
      end
    end
  end

  it 'renders every navigation action in a closed mobile disclosure and preserves protected POST sign out' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    page = client.get('/settings')
    desktop = page.body[%r{<nav class="terminal-menu nav-desktop"[^>]*>(.*?)</nav>}m, 1]
    mobile = page.body[%r{<details class="nav-mobile">\s*<summary>menu</summary>(.*?)</details>}m, 1]
    expected_links = [['/', 'stats'], ['/history', 'history'], ['/tools', 'tools'], ['/logs', 'logs'],
                      ['/api-docs', 'api docs'], ['/settings', 'settings'], ['/about', 'about']]

    expect(page.body).to include('/css/navigation.css')
    [desktop, mobile].each do |menu|
      expect(menu).not_to be_nil
      expect(menu.scan(%r{<a class="menu-item(?: active)?" href="([^"]+)">([^<]+)</a>})).to eq(expected_links)
      expect(menu).to include('action="/logout" method="post"', 'type="submit">sign out</button>')
      expect(menu).not_to include('href="/logout"')
      expect(menu.index('href="/about"')).to be < menu.index('action="/logout"')
      expect(menu).to match(/name="_csrf" value="[^"]+"/)
    end
    expect(client.post('/logout').status).to eq(403)
    expect(client.get('/settings').status).to eq(200)

    mobile_token = CGI.unescapeHTML(mobile.match(/name="_csrf" value="([^"]+)"/)[1])
    logout = client.post('/logout', _csrf: mobile_token)
    expect(logout.status).to eq(302)
    expect(redirect_path(logout)).to eq('/login')
    expect(redirect_path(client.get('/settings'))).to eq('/login')
  end

  it 'protects the OPNsense WireGuard import with browser CSRF validation' do
    Service::Settings.new.set(:opnsense_interface_addr, 'https://firewall.test')
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    allow_any_instance_of(Service::Opnsense).to receive(:wireguard_targets).and_return(
      instances: [], peers: []
    )
    tools_page = client.get('/tools')

    expect(tools_page.status).to eq(200)
    expect(tools_page['cache-control']).to include('no-store')
    expect(csrf_token_for(tools_page, '/wireguard-import')).not_to be_empty
    expect(client.post('/wireguard-import').status).to eq(403)
  end

  it 'changes both credentials while preserving the current browser session' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    account_page = client.get('/account')
    sessions = DB[:account_active_session_keys]
    earlier = Sequel.lit("datetime(CURRENT_TIMESTAMP, '-10 seconds')")
    sessions.update(last_use: earlier)
    previous = sessions.get(:last_use)

    email_response = change_email(client, account_page)
    expect(email_response.status).to eq(302)
    expect(redirect_path(email_response)).to eq('/account')
    expect(sessions.get(:last_use)).to be > previous

    account_page = client.get('/account')
    sessions.update(last_use: earlier)
    previous = sessions.get(:last_use)
    password_response = change_password(client, account_page)

    expect(password_response.status).to eq(302)
    expect(redirect_path(password_response)).to eq('/account')
    expect(sessions.get(:last_use)).to be > previous
    expect(client.get('/account').body).to include('current email: new-admin@example.com')

    account_page = client.get('/account')
    logout_response = client.post('/logout', _csrf: csrf_token_for(account_page, '/logout'))
    expect(logout_response.status).to eq(302)
    relogin = login(client, email: 'new-admin@example.com', password: 'even better horse battery staple')
    expect(relogin.status).to eq(302)
  end

  it 'returns an incorrect email-change password to the account page once' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    account_page = client.get('/account')
    expect(account_page.body).not_to include('you have been logged in')
    failed_change = client.post(
      '/account/change-email',
      login: 'new-admin@example.com',
      password: 'incorrect password',
      _csrf: csrf_token_for(account_page, '/account/change-email')
    )

    expect(failed_change.status).to eq(302)
    expect(redirect_path(failed_change)).to eq('/account')
    error_page = client.get('/account')
    expect(error_page.body).to include('invalid password', '<legend>change email</legend>')
    expect(error_page.body).not_to include('email changed successfully', 'back to account')
    expect(client.get('/account').body).not_to include('invalid password')
  end

  it 'returns an invalid email to the account page once' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    account_page = client.get('/account')
    invalid_email = client.post(
      '/account/change-email',
      login: '',
      password: 'correct horse battery staple',
      _csrf: csrf_token_for(account_page, '/account/change-email')
    )
    expect(invalid_email.status).to eq(302)
    expect(redirect_path(invalid_email)).to eq('/account')
    error_page = client.get('/account')
    expect(error_page.body).to include('invalid email: minimum 3 characters')
    expect(client.get('/account').body).not_to include('invalid email: minimum 3 characters')
  end

  it 'shows the email-change success message once' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    account_page = client.get('/account')
    response = change_email(client, account_page)

    expect(response.status).to eq(302)
    expect(redirect_path(response)).to eq('/account')
    expect(client.get('/account').body).to include('email changed successfully')
    expect(client.get('/account').body).not_to include('email changed successfully')
  end

  it 'returns an incorrect password-change password to the account page once' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    account_page = client.get('/account')
    sessions = DB[:account_active_session_keys]
    sessions.update(last_use: Sequel.lit("datetime(CURRENT_TIMESTAMP, '-10 seconds')"))
    previous = sessions.get(:last_use)
    failed_change = client.post(
      '/account/change-password',
      password: 'incorrect password',
      'new-password': 'even better horse battery staple',
      'password-confirm': 'even better horse battery staple',
      _csrf: csrf_token_for(account_page, '/account/change-password')
    )

    expect(failed_change.status).to eq(302)
    expect(redirect_path(failed_change)).to eq('/account')
    expect(sessions.get(:last_use)).to eq(previous)
    error_page = client.get('/account')
    expect(error_page.body).to include('invalid password', '<legend>change password</legend>')
    expect(error_page.body).not_to include('password changed successfully', 'back to account')
    expect(sessions.get(:last_use)).to eq(previous)
    expect(client.get('/account').body).not_to include('invalid password')
  end

  it 'returns a password-confirmation mismatch to the account page once' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    account_page = client.get('/account')
    mismatch = client.post(
      '/account/change-password',
      password: 'correct horse battery staple',
      'new-password': 'even better horse battery staple',
      'password-confirm': 'something else entirely',
      _csrf: csrf_token_for(account_page, '/account/change-password')
    )
    expect(mismatch.status).to eq(302)
    expect(redirect_path(mismatch)).to eq('/account')
    error_page = client.get('/account')
    expect(error_page.body).to include('passwords do not match')
    expect(client.get('/account').body).not_to include('passwords do not match')
  end

  it 'shows the password-change success message once' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    account_page = client.get('/account')
    response = change_password(client, account_page)

    expect(response.status).to eq(302)
    expect(redirect_path(response)).to eq('/account')
    expect(client.get('/account').body).to include('password changed successfully')
    expect(client.get('/account').body).not_to include('password changed successfully')
  end

  it 'redirects direct account mutation GETs without rendering standalone forms' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)

    ['/account/change-email', '/account/change-password'].each do |path|
      response = client.get(path)

      expect(response.status).to eq(302)
      expect(redirect_path(response)).to eq('/account')
      expect(response.body).not_to include('<form', 'back to account')
      account_page = client.get(redirect_path(response))
      expect(account_page.body.scan(/class="menu-item active" href="([^"]+)"/).flatten).to eq(%w[/settings /settings])
    end
  end

  it 'allows login, logout, and then requires login again' do
    create_account
    client = ApplicationSessionClient.new(app)
    login_page = client.get('/login')
    invalid_login = client.post(
      '/login',
      login: 'admin@example.com', password: 'incorrect password', _csrf: csrf_token(login_page)
    )
    login_page = client.get('/login')
    login_response = client.post(
      '/login',
      login: 'admin@example.com', password: 'correct horse battery staple', _csrf: csrf_token(login_page)
    )
    home = client.get('/')
    logout_response = client.post('/logout', _csrf: csrf_token(home))
    protected_response = client.get('/')

    expect(invalid_login.status).to eq(401)
    expect(login_response.status).to eq(302)
    expect(redirect_path(login_response)).to eq('/')
    expect(home.status).to eq(200)
    expect(logout_response.status).to eq(302)
    expect(redirect_path(logout_response)).to eq('/login')
    expect(protected_response.status).to eq(302)
    expect(redirect_path(protected_response)).to eq('/login')
  end

  it 'serves authentication page assets without a session' do
    request = Rack::MockRequest.new(app)

    expect(request.get('/css/dark.css').status).to eq(200)
    expect(request.get('/images/dark/favicon-dark.svg').status).to eq(200)
  end

  it 'does not expose OIDC completion pages when OIDC is disabled' do
    request = Rack::MockRequest.new(app)

    expect(request.get('/oidc/error').status).to eq(404)
    expect(request.get('/logged-out').status).to eq(404)
  end

  it 'makes inactive browser providers irrelevant when web authentication is disabled' do
    ENV['WEB_AUTH_ENABLED'] = 'false'
    ENV['OIDC_ENABLED'] = 'true'
    ENV['LOCAL_LOGIN_ENABLED'] = 'false'
    request = Rack::MockRequest.new(app)
    home = request.get('/')
    settings_page = request.get('/settings')

    expect(home.status).to eq(200)
    expect(home.body).not_to include('action="/logout"', 'sign out')
    expect(settings_page.body).not_to include('href="/account"')
    expect(settings_page.body).to include('<h4><em>account</em></h4>', 'href="/api-keys"')
    [[settings_page, '/settings'], [request.get('/api-keys'), '/settings'],
     [request.get('/api-docs'), '/api-docs']].each do |page, active_href|
      expect(page.status).to eq(200)
      expect(page.body.scan(/class="menu-item active" href="([^"]+)"/).flatten).to eq([active_href, active_href])
    end
    expect(request.get('/history').status).to eq(200)
    expect(request.get('/setup').status).to eq(404)
    expect(request.post('/setup').status).to eq(404)
    expect(request.get('/account').status).to eq(404)
    expect(request.get('/account/change-email').status).to eq(404)
    expect(request.post('/account/change-email').status).to eq(404)
    expect(request.get('/account/change-password').status).to eq(404)
    expect(request.post('/account/change-password').status).to eq(404)
    expect(request.get('/api/stats').status).to eq(401)
    expect(DB[:accounts].count).to eq(0)
  end

  it 'hides authenticated controls after restarting with web authentication disabled' do
    create_account
    secret_path = File.join(Dir.mktmpdir, 'session_secret.txt')
    enabled_app = described_class.build(session_secret_path: secret_path)
    client = ApplicationSessionClient.new(enabled_app)
    login_page = client.get('/login')
    client.post(
      '/login',
      login: 'admin@example.com', password: 'correct horse battery staple', _csrf: csrf_token(login_page)
    )

    ENV['WEB_AUTH_ENABLED'] = 'false'
    disabled_app = described_class.build(session_secret_path: secret_path)
    client.instance_variable_set(:@request, Rack::MockRequest.new(disabled_app))
    home = client.get('/')
    settings_page = client.get('/settings')

    expect(home.status).to eq(200)
    expect(home.body).not_to include('action="/logout"', 'sign out')
    expect(settings_page.body).not_to include('href="/account"')
    expect(settings_page.body).to include('<h4><em>account</em></h4>', 'href="/api-keys"')
  end

  it 'always requires an API key independently of browser authentication' do
    issued_key = ApiKey.issue('application spec')
    request = Rack::MockRequest.new(app)
    SpecDatabase.observe_opnsense_status!

    expect(request.get('/api/stats').status).to eq(401)
    expect(request.get('/api/stats', bearer_auth(issued_key.token)).status).to eq(200)
    expect(request.get('/api/health').status).to eq(401)
    expect(request.get('/api/health', bearer_auth(issued_key.token)).status).to eq(503)

    ENV['WEB_AUTH_ENABLED'] = 'false'
    request = Rack::MockRequest.new(app)

    expect(request.get('/').status).to eq(200)
    expect(request.get('/api/stats').status).to eq(401)
    expect(request.get('/api/stats', bearer_auth(issued_key.token)).status).to eq(200)
  end

  it 'ignores removed Basic Auth configuration and rejects Basic credentials' do
    ENV['BASIC_AUTH_ENABLED'] = 'true'
    ENV['BASIC_AUTH_USER'] = 'existing-user'
    ENV['BASIC_AUTH_PASS'] = 'existing-password'
    issued_key = ApiKey.issue('application spec')
    request = Rack::MockRequest.new(app)

    expect(request.get('/api/stats').status).to eq(401)
    expect(request.get('/api/stats', 'HTTP_AUTHORIZATION' => basic_auth('wrong', 'credentials')).status).to eq(401)
    expect(request.get('/api/stats', 'HTTP_AUTHORIZATION' => basic_auth).status).to eq(401)
    expect(request.get('/api/stats', bearer_auth(issued_key.token)).status).to eq(200)
  end

  it 'routes API paths directly to Grape instead of the browser stack' do
    issued_key = ApiKey.issue('application spec')
    expect(Framework::Web).not_to receive(:call)

    response = Rack::MockRequest.new(app).get('/api/stats', bearer_auth(issued_key.token))

    expect(response.status).to eq(200)
    expect(response.headers).not_to include('set-cookie')
  end

  it 'does not accept a Rodauth browser session as API authentication' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)

    response = client.get('/api/stats')

    expect(response.status).to eq(401)
    expect(response.headers).not_to include('set-cookie')
  end

  it 'keeps similarly named web paths out of the API stack' do
    ENV['WEB_AUTH_ENABLED'] = 'false'
    request = Rack::MockRequest.new(app)

    expect(request.get('/api').status).to eq(404)
    expect(request.get('/api/missing').status).to eq(404)
    expect(request.get('/api/stats').status).to eq(401)
    expect(request.get('/api-docs').status).to eq(200)
    api_keys = request.get('/api-keys')
    expect(api_keys.status).to eq(200)
    expect(api_keys['cache-control']).to include('no-store')
    expect(request.get('/apiculture').status).to eq(404)
  end

  it 'protects API documentation and key management with browser authentication' do
    create_account
    client = ApplicationSessionClient.new(app)

    ['/api-docs', '/api-keys'].each do |path|
      response = client.get(path)
      expect(response.status).to eq(302)
      expect(redirect_path(response)).to eq('/login')
    end
  end

  it 'renders API documentation without embedded key-management controls or endpoint links' do # rubocop:disable Metrics/BlockLength
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    issued_key = ApiKey.issue('existing client')
    docs_page = client.get('/api-docs')

    expect(docs_page.body).to include(
      'api reference', '/api/health', 'Authorization: Bearer &lt;api-key&gt;', 'href="/api-keys"',
      'POST</strong> <code>/api/tools/pubkey</code>', 'protonvpn', 'opnsense', 'qbittorrent', 'wireguard', 'ruby',
      'opnsense timestamps in history record completed configuration work',
      'acknowledged reconfigure and matching saved alias readback', 'the running firewall port is unknown',
      'is the historical maximum in seconds. qbop retains this record across opnsense destination and alias changes.'
    )
    expect(docs_page.body).not_to include(
      'action="/api-keys"', 'action="/api-docs/keys"',
      issued_key.api_key.token_prefix, '<legend>create api key</legend>', '>revoke</button>',
      'GET</strong> <code>/api/tools/pubkey</code>', 'ProtonVPN', 'OPNsense', 'qBittorrent', 'WireGuard', 'Ruby'
    )
    expect(docs_page.body).not_to match(%r{href="/api(?:/|")})
    documented_endpoints = {
      'GET' => %w[/api/stats /api/health /api/notifications /api/about /api/logs /api/history
                  /api/tools/public-ip /api/tools/wireguard-targets],
      'POST' => %w[/api/tools/pubkey /api/tools/wireguard-import]
    }
    documented_endpoints.each do |method, paths|
      paths.each { |path| expect(docs_page.body).to include("<strong>#{method}</strong> <code>#{path}</code>") }
    end
    expect(docs_page.body.scan(%r{</fieldset>\s*<br>}).length).to eq(8)
  end

  it 'renders API key management without adding it to the primary navigation' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    issued_key = ApiKey.issue('existing client')
    keys_page = client.get('/api-keys')

    expect(keys_page.status).to eq(200)
    expect(keys_page['cache-control']).to include('no-store')
    expect(keys_page.body).to include(
      '<h4><em>api keys</em></h4>', 'action="/api-keys"', issued_key.api_key.token_prefix,
      '<option value="read" selected>', '<option value="wireguard">', '<option value="both">', '<td>read</td>'
    )
    expect(keys_page.body.scan('href="/api-keys"').length).to eq(0)
    expect(keys_page.body.scan('href="/api-docs">api docs</a>').length).to eq(2)
  end

  it 'leaves idle time unchanged after API key creation is rejected' do
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    creation_path = '/api-keys'
    page = client.get(creation_path)
    sessions = DB[:account_active_session_keys]
    sessions.update(last_use: Sequel.lit("datetime(CURRENT_TIMESTAMP, '-10 seconds')"))
    previous = sessions.get(:last_use)
    rejected = client.post(creation_path, name: ' ', _csrf: csrf_token_for(page, creation_path))
    expect(rejected.status).to eq(303)
    expect(sessions.get(:last_use)).to eq(previous)
    error_page = client.get(redirect_path(rejected))
    expect(error_page.body).to include('name is required')
    expect(sessions.get(:last_use)).to eq(previous)
  end

  it 'creates an API key with CSRF and displays its secret exactly once' do # rubocop:disable Metrics/BlockLength
    create_account
    client = ApplicationSessionClient.new(app)
    login(client)
    page = client.get('/api-keys')

    expect(client.post('/api-keys', name: 'home assistant').status).to eq(403)
    expect(ApiKey.count).to eq(0)

    creation_path = '/api-keys'
    fields = { name: 'home assistant', scope: 'wireguard', _csrf: csrf_token_for(page, creation_path) }
    creation = client.post(creation_path, **fields)
    expect(creation.status).to eq(303)
    expect(redirect_path(creation)).to eq('/api-keys')
    expect(creation['cache-control']).to eq('private, no-store')

    secret_page = client.get(redirect_path(creation))
    token = secret_page.body[/qbop_[0-9a-f]{64}/]
    api_key = ApiKey.first

    expect(secret_page.status).to eq(200)
    expect(secret_page['cache-control']).to eq('private, no-store')
    expect(secret_page.body).to include('copy this api key now. it will not be shown again.')
    expect(token).not_to be_nil
    expect(api_key.name).to eq('home assistant')
    expect(api_key.scope).to eq('wireguard')
    expect(api_key.token_digest).to eq(Digest::SHA256.hexdigest(token))
    expect(api_key.values.values).not_to include(token)
    expect(creation['set-cookie']).not_to include(token)

    later_page = client.get('/api-keys')
    expect(later_page.body).to include("#{api_key.token_prefix}...", '<td>wireguard</td>')
    expect(later_page.body).not_to include(token)
  end

  it 'rejects empty names and escapes key names in the list' do
    ENV['WEB_AUTH_ENABLED'] = 'false'
    client = ApplicationSessionClient.new(app)
    page = client.get('/api-keys')
    creation_path = '/api-keys'
    response = client.post(creation_path, name: '   ', _csrf: csrf_token_for(page, creation_path))
    error_page = client.get(redirect_path(response))

    expect(error_page.body).to include('name is required')
    expect(ApiKey.count).to eq(0)

    name = '<script>alert(1)</script>'
    response = client.post(creation_path, name: name, _csrf: csrf_token_for(error_page, creation_path))
    key_page = client.get(redirect_path(response))

    expect(key_page.body).to include('&lt;script&gt;alert(1)&lt;/script&gt;')
    expect(key_page.body).not_to include(name)
  end

  it 'revokes one key with CSRF without affecting another key' do
    ENV['WEB_AUTH_ENABLED'] = 'false'
    client = ApplicationSessionClient.new(app)
    first = ApiKey.issue('first client')
    second = ApiKey.issue('second client')
    page = client.get('/api-keys')
    delete_path = "/api-keys/#{first.api_key.id}/delete"

    expect(client.get(delete_path).status).to eq(404)
    expect(client.post(delete_path).status).to eq(403)
    expect(ApiKey[first.api_key.id]).not_to be_nil

    response = client.post(delete_path, _csrf: csrf_token_for(page, delete_path))
    request = Rack::MockRequest.new(app)

    expect(response.status).to eq(303)
    expect(redirect_path(response)).to eq('/api-keys')
    expect(ApiKey[first.api_key.id]).to be_nil
    expect(ApiKey[second.api_key.id]).not_to be_nil
    keys_page = client.get(redirect_path(response))
    expect(keys_page.body).not_to include('first client')
    expect(keys_page.body.scan(/class="menu-item active" href="([^"]+)"/).flatten).to eq(%w[/settings /settings])
    expect(request.get('/api/stats', bearer_auth(first.token)).status).to eq(401)
    expect(request.get('/api/stats', bearer_auth(second.token)).status).to eq(200)
  end

  it 'does not expose the old API Docs key-management routes' do
    ENV['WEB_AUTH_ENABLED'] = 'false'
    request = Rack::MockRequest.new(app)

    expect(request.get('/api-docs/keys').status).to eq(404)
    expect(request.post('/api-docs/keys').status).to eq(404)
    expect(request.post('/api-docs/keys/1/delete').status).to eq(404)
  end

  it 'does not expose the former authentication routes' do
    ENV['WEB_AUTH_ENABLED'] = 'false'
    request = Rack::MockRequest.new(app)

    expect(request.get('/auth/login').status).to eq(404)
    expect(request.get('/auth/logout').status).to eq(404)
    expect(request.get('/auth/create-account').status).to eq(404)
    expect(request.post('/auth/create-account').status).to eq(404)
  end
end
