require 'bundler/setup'
Bundler.require(:default)

require_relative '../../framework/authentication_config'

RSpec.describe Framework::AuthenticationConfig do # rubocop:disable Metrics/BlockLength
  def config(overrides = {})
    described_class.new(overrides.transform_keys(&:to_s))
  end

  it 'preserves qbop 3.0 authentication defaults' do
    value = config

    expect(value.web_auth_enabled?).to be(true)
    expect(value.oidc_enabled?).to be(false)
    expect(value.oidc_active?).to be(false)
    expect(value.oidc_auto_redirect?).to be(false)
    expect(value.oidc_auto_redirect_active?).to be(false)
    expect(value.local_login_enabled?).to be(true)
  end

  it 'gives enabled local recovery precedence over automatic OIDC redirect' do
    oidc = {
      OIDC_ENABLED: 'true', OIDC_ISSUER: 'https://id.example.com',
      OIDC_CLIENT_ID: 'qbop', OIDC_CLIENT_SECRET: 'secret',
      OIDC_PUBLIC_URL: 'https://qbop.example.com', OIDC_AUTO_REDIRECT: 'true'
    }
    recovery = config(oidc.merge(LOCAL_LOGIN_ENABLED: 'true'))
    oidc_only = config(oidc.merge(LOCAL_LOGIN_ENABLED: 'false'))

    expect(recovery.oidc_auto_redirect?).to be(true)
    expect(recovery.oidc_auto_redirect_active?).to be(false)
    expect(oidc_only.oidc_auto_redirect_active?).to be(true)
  end

  it 'uses qbop boolean parsing consistently and treats only case-insensitive true as enabled' do
    values = {
      'true' => true, 'TRUE' => true, 'false' => false, 'FALSE' => false,
      '1' => false, '0' => false, 'yes' => false, 'no' => false,
      'on' => false, 'off' => false, 'garbage' => false, '' => false, ' ' => false
    }

    values.each do |input, expected|
      value = config(WEB_AUTH_ENABLED: 'false', OIDC_ENABLED: input)
      expect(value.oidc_enabled?).to eq(expected), "expected #{input.inspect} to parse as #{expected}"
    end
  end

  it 'ignores incomplete OIDC settings while web authentication is disabled' do
    value = config(WEB_AUTH_ENABLED: 'false', OIDC_ENABLED: 'true')

    expect(value.oidc_enabled?).to be(true)
    expect(value.oidc_active?).to be(false)
  end

  it 'builds fixed callback URLs from a validated public origin' do
    value = config(
      OIDC_ENABLED: 'true', OIDC_ISSUER: 'https://id.example.com/realms/qbop',
      OIDC_CLIENT_ID: 'qbop', OIDC_CLIENT_SECRET: 'secret',
      OIDC_PUBLIC_URL: 'https://qbop.example.com/'
    )

    expect(value.oidc_callback_url).to eq('https://qbop.example.com/auth/openid_connect/callback')
    expect(value.oidc_logout_callback_url).to eq('https://qbop.example.com/logged-out')
    expect(value.force_secure_cookie?).to be(true)
  end

  it 'allows HTTP only for loopback development origins' do
    value = config(
      OIDC_ENABLED: 'true', OIDC_ISSUER: 'https://id.example.com',
      OIDC_CLIENT_ID: 'qbop', OIDC_CLIENT_SECRET: 'secret',
      OIDC_PUBLIC_URL: 'http://localhost:4567'
    )

    expect(value.force_secure_cookie?).to be(false)
  end

  it 'preserves the issuer identity separately from its HTTPS browser origin' do
    options = { OIDC_ENABLED: 'true', OIDC_CLIENT_ID: 'qbop', OIDC_CLIENT_SECRET: 'secret',
                OIDC_PUBLIC_URL: 'https://app.example.com' }
    { 'login.example.com:443' => 'login.example.com', 'id.example.com:8443' => 'id.example.com:8443',
      '192.0.2.8' => '192.0.2.8', '[2001:db8::1]:8443' => '[2001:db8::1]:8443' }.each do |host, origin|
      issuer = "https://#{host}/tenant/one"
      value = config(options.merge(OIDC_ISSUER: issuer))
      expect(value.oidc_issuer).to eq(issuer)
      expect(value.oidc_issuer_origin).to eq("https://#{origin}")
      expect(value.oidc_ip_issuer?).to eq(host.start_with?('192.', '['))
    end
  end

  it 'diagnoses invalid issuer authorities without displaying configuration values' do
    options = { OIDC_ENABLED: 'true', OIDC_CLIENT_ID: 'qbop', OIDC_CLIENT_SECRET: 'private-client-marker',
                OIDC_PUBLIC_URL: 'https://app.example.com' }
    { 'https://[::1]:65536' => /port must be between/, 'https://192.0.2.999' => /valid IPv4/,
      'https://[:::1]' => /valid URL/, 'https://*.example.org' => /without wildcards/,
      'https://private-url-marker@[::1]' => /without credentials/, 'https://[::1]?private-url-marker' => /query/,
      'https://[::1]#private-url-marker' => /fragment/ }.each do |url, diagnostic|
      expect { config(options.merge(OIDC_ISSUER: url)) }.to raise_error(described_class::Error) do |error|
        expect(error.message).to start_with('OIDC_ISSUER').and match(diagnostic)
        expect(error.full_message).not_to include('private-url-marker', 'private-client-marker')
      end
    end
    expect(config(OIDC_ISSUER: 'https://[:::1]').oidc_issuer_origin).to be_nil
  end

  it 'requires HTTPS for the issuer because discovery and back-channel credentials require TLS' do
    expect do
      config(
        OIDC_ENABLED: 'true', OIDC_ISSUER: 'http://127.0.0.1:8080',
        OIDC_CLIENT_ID: 'qbop', OIDC_CLIENT_SECRET: 'secret',
        OIDC_PUBLIC_URL: 'http://localhost:4567'
      )
    end.to raise_error(described_class::Error, /OIDC_ISSUER/)
  end

  it 'does not mistake a hostname beginning with 127 for loopback' do
    expect do
      config(
        OIDC_ENABLED: 'true', OIDC_ISSUER: 'https://id.example.com',
        OIDC_CLIENT_ID: 'qbop', OIDC_CLIENT_SECRET: 'secret',
        OIDC_PUBLIC_URL: 'http://127.attacker.example'
      )
    end.to raise_error(described_class::Error, /OIDC_PUBLIC_URL/)
  end

  it 'requires every active OIDC setting' do
    base = {
      OIDC_ENABLED: 'true', OIDC_ISSUER: 'https://id.example.com',
      OIDC_CLIENT_ID: 'qbop', OIDC_CLIENT_SECRET: 'secret',
      OIDC_PUBLIC_URL: 'https://qbop.example.com'
    }

    %i[OIDC_ISSUER OIDC_CLIENT_ID OIDC_CLIENT_SECRET OIDC_PUBLIC_URL].each do |key|
      expect { config(base.merge(key => nil)) }
        .to raise_error(described_class::Error, /#{key} must be set/)
    end
  end

  %i[OIDC_ISSUER OIDC_PUBLIC_URL].each do |setting|
    it "discards the parser cause for malformed #{setting}" do
      options = { OIDC_ENABLED: 'true', OIDC_ISSUER: 'https://id.example.com',
                  OIDC_PUBLIC_URL: 'https://app.example.com', OIDC_CLIENT_ID: 'qbop',
                  OIDC_CLIENT_SECRET: 'private-client-marker' }
      options[setting] = 'https://private-url-marker:bad password@example.test/'
      expect { config(options) }.to raise_error(described_class::Error) do |error|
        expect(error.message).to include(setting.to_s, 'valid URL')
        expect(error.message).not_to include('private-url-marker', 'private-client-marker')
        expect(error.full_message).not_to include('private-url-marker', 'private-client-marker')
        expect(error.cause).to be_nil
      end
    end
  end

  it 'rejects insecure, credentialed, or request-derived public URLs' do
    base = {
      OIDC_ENABLED: 'true', OIDC_ISSUER: 'https://id.example.com',
      OIDC_CLIENT_ID: 'qbop', OIDC_CLIENT_SECRET: 'secret'
    }

    ['http://qbop.example.com', 'http://localhost.evil.test',
     'https://qbop.example.com@evil.test', 'https://user@qbop.example.com',
     'https://qbop.example.com/path', 'https://qbop.example.com?next=evil',
     'https://evil.test/?https://qbop.example.com', '//evil.test',
     'javascript:alert(1)', 'data:text/html,unsafe'].each do |url|
      expect { config(base.merge(OIDC_PUBLIC_URL: url)) }
        .to raise_error(described_class::Error, /OIDC_PUBLIC_URL/)
    end
  end

  it 'uses the exact explicitly configured origin instead of hostname prefix matching' do
    value = config(
      OIDC_ENABLED: 'true', OIDC_ISSUER: 'https://id.example.com',
      OIDC_CLIENT_ID: 'qbop', OIDC_CLIENT_SECRET: 'secret',
      OIDC_PUBLIC_URL: 'https://qbop.example.com.evil.test'
    )

    expect(value.oidc_callback_url).to eq(
      'https://qbop.example.com.evil.test/auth/openid_connect/callback'
    )
  end

  it 'rejects impossible login-mode combinations' do
    expect { config(LOCAL_LOGIN_ENABLED: 'false') }
      .to raise_error(described_class::Error, /LOCAL_LOGIN_ENABLED=false requires OIDC_ENABLED=true/)
    expect { config(OIDC_AUTO_REDIRECT: 'true') }
      .to raise_error(described_class::Error, /OIDC_AUTO_REDIRECT requires OIDC_ENABLED=true/)
  end
end
