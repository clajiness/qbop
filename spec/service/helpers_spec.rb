require 'bundler/setup'
Bundler.require(:default)

require 'tmpdir'
require_relative '../support/database_helper'
require_relative '../../service/helpers'

HELPERS_SPEC_ENV_KEYS = %w[
  UI_MODE
  VERSION
  COMMIT_SHA
  BUILD_DATE
  LOOP_FREQ
  REQUIRED_ATTEMPTS
  PORT_SOURCE
  GLUETUN_ADDR
  GLUETUN_API_KEY
  GLUETUN_USER
  GLUETUN_PASS
  GLUETUN_SSL_VERIFY
  WEB_SESSION_IDLE_SECONDS
  WEB_SESSION_MAX_AGE_SECONDS
  PROTON_GATEWAY
  OPN_SKIP
  OPN_INTERFACE_ADDR
  OPN_API_KEY
  OPN_API_SECRET
  OPN_ALIAS_NAME
  OPN_PROTON_ALIAS_NAME
  OPN_SSL_VERIFY
  QBIT_SKIP
  QBIT_ADDR
  QBIT_API_KEY
  QBIT_USER
  QBIT_PASS
  QBIT_SSL_VERIFY
  LOG_LINES
  LOG_REVERSE
  LOG_TO_STDOUT
  WEB_AUTH_ENABLED
].freeze

RSpec.describe Service::Helpers do # rubocop:disable Metrics/BlockLength
  before { SpecDatabase.reset! }

  around do |example|
    original_env = HELPERS_SPEC_ENV_KEYS.to_h { |key| [key, ENV[key]] }
    HELPERS_SPEC_ENV_KEYS.each { |key| ENV.delete(key) }

    example.run
  ensure
    HELPERS_SPEC_ENV_KEYS.each { |key| original_env[key].nil? ? ENV.delete(key) : ENV[key] = original_env[key] }
  end

  describe '#env_variables' do # rubocop:disable Metrics/BlockLength
    it 'preserves all legacy blank values and types with an empty settings table' do
      %w[UI_MODE LOG_LINES LOG_REVERSE LOG_TO_STDOUT GLUETUN_ADDR GLUETUN_SSL_VERIFY OPN_SKIP
         OPN_INTERFACE_ADDR OPN_ALIAS_NAME OPN_PROTON_ALIAS_NAME OPN_SSL_VERIFY QBIT_SKIP QBIT_ADDR
         QBIT_SSL_VERIFY].each { |key| ENV[key] = '' }

      expect(described_class.new.env_variables).to include(
        ui_mode: '', log_lines: '', log_reverse: '', log_to_stdout: '', gluetun_addr: 'http://gluetun:8000',
        gluetun_ssl_verify: true, opnsense_skip: '', opnsense_interface_addr: '', opnsense_alias_name: nil,
        opnsense_ssl_verify: true, qbit_skip: '', qbit_addr: '', qbit_ssl_verify: true
      )
      expect(Setting.count).to eq(0)
    end

    it 'preserves the complete default configuration with an empty settings table' do
      expect(described_class.new.env_variables).to eq(
        ui_mode: 'dark', script_version: 'development', commit_sha: 'unknown', loop_freq: 45,
        required_attempts: 3, port_source: 'proton', proton_gateway: '10.2.0.1',
        gluetun_addr: 'http://gluetun:8000', gluetun_api_key: nil, gluetun_user: nil, gluetun_pass: nil,
        gluetun_ssl_verify: true, opnsense_skip: 'false', opnsense_interface_addr: nil,
        opnsense_api_key: nil, opnsense_api_secret: nil, opnsense_alias_name: nil,
        opnsense_ssl_verify: true, qbit_skip: 'false', qbit_addr: nil, qbit_api_key: nil,
        qbit_user: nil, qbit_pass: nil, qbit_ssl_verify: true, log_lines: 50, log_reverse: 'false',
        log_to_stdout: 'false', web_auth_enabled: 'true',
        web_session_idle_seconds: 1800, web_session_max_age_seconds: 43_200
      )
      expect(Setting.count).to eq(0)
    end

    it 'uses the four stored settings without changing other configuration' do
      { loop_freq: '60', required_attempts: '7', port_source: 'gluetun', proton_gateway: '10.7.0.1' }
        .each { |name, value| Setting.create(name: name.to_s, value: value) }

      expect(described_class.new.env_variables).to include(
        loop_freq: 60, required_attempts: 7, port_source: 'gluetun', proton_gateway: '10.7.0.1',
        gluetun_api_key: nil, opnsense_api_key: nil, qbit_pass: nil, script_version: 'development'
      )
      expect(Setting.count).to eq(4)
    end

    it 'retains resolved settings for one helper and reads new values in a new helper' do
      Setting.create(name: 'loop_freq', value: '60')
      helpers = described_class.new
      expect(helpers.env_variables[:loop_freq]).to eq(60)
      Setting[name: 'loop_freq'].update(value: '120')

      expect(helpers.loop_frequency).to eq(60)
      expect(helpers.env_variables[:loop_freq]).to eq(60)
      expect(described_class.new.env_variables[:loop_freq]).to eq(120)
    end

    it 'keeps credentials environment-managed without importing environment settings' do
      ENV.update('LOOP_FREQ' => '30', 'REQUIRED_ATTEMPTS' => '5', 'PROTON_GATEWAY' => '10.8.0.1',
                 'QBIT_PASS' => 'example-password')

      expect(described_class.new.env_variables).to include(
        loop_freq: 30, required_attempts: 5, qbit_pass: 'example-password'
      )
      expect(Setting.count).to eq(0)
    end

    it 'defaults to Proton and loads Gluetun defaults without requiring new settings' do
      expect(described_class.new.env_variables).to include(
        port_source: 'proton', gluetun_addr: 'http://gluetun:8000', gluetun_api_key: nil,
        gluetun_user: nil, gluetun_pass: nil, gluetun_ssl_verify: true
      )
    end

    it 'loads the explicit Gluetun settings and existing boolean conventions' do
      ENV.update('PORT_SOURCE' => 'gluetun', 'GLUETUN_ADDR' => 'https://vpn.example:8000',
                 'GLUETUN_API_KEY' => 'key', 'GLUETUN_USER' => 'user', 'GLUETUN_PASS' => 'pass',
                 'GLUETUN_SSL_VERIFY' => 'TRUE')

      expect(described_class.new.env_variables).to include(
        port_source: 'gluetun', gluetun_addr: 'https://vpn.example:8000', gluetun_api_key: 'key',
        gluetun_user: 'user', gluetun_pass: 'pass', gluetun_ssl_verify: true
      )
    end

    it 'treats blank Gluetun credentials as absent while retaining invalid source selections' do
      ENV.update('PORT_SOURCE' => '', 'GLUETUN_API_KEY' => ' ', 'GLUETUN_USER' => '', 'GLUETUN_PASS' => ' ')

      expect(described_class.new.env_variables).to include(
        port_source: '', gluetun_api_key: nil, gluetun_user: nil, gluetun_pass: nil
      )
    end

    context 'when ui_mode is not set' do
      it 'returns dark' do
        expect(Service::Helpers.new.env_variables[:ui_mode]).to eq('dark')
      end
      it 'does not return nil' do
        expect(Service::Helpers.new.env_variables[:ui_mode]).not_to eq(nil)
      end
    end
    context 'when script_version is not set' do
      it 'returns development' do
        expect(Service::Helpers.new.env_variables[:script_version]).to eq('development')
      end
    end
    context 'when loop_freq is not set' do
      it 'returns the loop frequency' do
        expect(Service::Helpers.new.env_variables[:loop_freq]).to eq(45)
      end
      it 'does not return nil' do
        expect(Service::Helpers.new.env_variables[:loop_freq]).not_to eq(nil)
      end
    end
    it 'uses one default for blank or invalid loop frequencies' do
      helpers = Service::Helpers.new

      ['', 'not-a-number', '-5'].each do |value|
        ENV['LOOP_FREQ'] = value
        expect(helpers.env_variables[:loop_freq]).to eq(45)
        expect(helpers.connected_to_service?(Time.now - 1)).to be(true)
      end
    end

    it 'preserves a valid explicit loop frequency' do
      ENV['LOOP_FREQ'] = '120'

      expect(Service::Helpers.new.env_variables[:loop_freq]).to eq(120)
    end
    context 'when required_attempts is not set' do
      it 'returns the required attempts' do
        expect(Service::Helpers.new.env_variables[:required_attempts]).to eq(3)
      end
      it 'does not return nil' do
        expect(Service::Helpers.new.env_variables[:required_attempts]).not_to eq(nil)
      end
    end
    context 'when proton_gateway is not set' do
      it 'returns the proton gateway' do
        expect(Service::Helpers.new.env_variables[:proton_gateway]).to eq('10.2.0.1')
      end
      it 'does not return nil' do
        expect(Service::Helpers.new.env_variables[:proton_gateway]).not_to eq(nil)
      end
    end
    it 'defaults a blank proton gateway and preserves an explicit gateway' do
      ENV['PROTON_GATEWAY'] = ''
      expect(Service::Helpers.new.env_variables[:proton_gateway]).to eq('10.2.0.1')

      ENV['PROTON_GATEWAY'] = '10.20.0.1'
      expect(Service::Helpers.new.env_variables[:proton_gateway]).to eq('10.20.0.1')
    end
    context 'when opnsense_skip is not set' do
      it 'returns nil' do
        expect(Service::Helpers.new.env_variables[:opnsense_skip]).to eq('false')
      end
    end
    context 'when opnsense_interface_addr is not set' do
      it 'returns nil' do
        expect(Service::Helpers.new.env_variables[:opnsense_interface_addr]).to eq(nil)
      end
    end
    context 'when opnsense_api_key is not set' do
      it 'returns nil' do
        expect(Service::Helpers.new.env_variables[:opnsense_api_key]).to eq(nil)
      end
    end
    context 'when opnsense_api_secret is not set' do
      it 'returns nil' do
        expect(Service::Helpers.new.env_variables[:opnsense_api_secret]).to eq(nil)
      end
    end
    context 'when opnsense_alias_name is not set' do
      it 'returns nil' do
        expect(Service::Helpers.new.env_variables[:opnsense_alias_name]).to eq(nil)
      end
    end
    [
      [nil, 'legacy_alias', 'legacy_alias'],
      ['preferred_alias', nil, 'preferred_alias'],
      ['preferred_alias', 'legacy_alias', 'preferred_alias'],
      ['', 'legacy_alias', 'legacy_alias'],
      ['  ', 'legacy_alias', 'legacy_alias'],
      ['preferred_alias', '', 'preferred_alias'],
      [nil, '  ', nil],
      ['', '', nil]
    ].each do |preferred, legacy, expected|
      it "resolves the alias from preferred #{preferred.inspect} and legacy #{legacy.inspect}" do
        ENV['OPN_ALIAS_NAME'] = preferred
        ENV['OPN_PROTON_ALIAS_NAME'] = legacy

        expect(described_class.new.env_variables[:opnsense_alias_name]).to eq(expected)
      end
    end
    context 'when opnsense_ssl_verify is not set' do
      it 'returns true' do
        expect(Service::Helpers.new.env_variables[:opnsense_ssl_verify]).to eq(true)
      end
    end
    context 'when qbit_skip is not set' do
      it 'returns nil' do
        expect(Service::Helpers.new.env_variables[:qbit_skip]).to eq('false')
      end
    end
    context 'when qbit_addr is not set' do
      it 'returns nil' do
        expect(Service::Helpers.new.env_variables[:qbit_addr]).to eq(nil)
      end
    end
    context 'when qbit_api_key is not set' do
      it 'returns nil' do
        expect(Service::Helpers.new.env_variables[:qbit_api_key]).to eq(nil)
      end
    end
    it 'treats a blank qBit API key as unset' do
      ENV['QBIT_API_KEY'] = '  '

      expect(Service::Helpers.new.env_variables[:qbit_api_key]).to be_nil
    end
    context 'when qbit_user is not set' do
      it 'returns nil' do
        expect(Service::Helpers.new.env_variables[:qbit_user]).to eq(nil)
      end
    end
    context 'when qbit_pass is not set' do
      it 'returns nil' do
        expect(Service::Helpers.new.env_variables[:qbit_pass]).to eq(nil)
      end
    end
    context 'when qbit_ssl_verify is not set' do
      it 'returns true' do
        expect(Service::Helpers.new.env_variables[:qbit_ssl_verify]).to eq(true)
      end
    end
    context 'when log_lines is not set' do
      it 'returns the log lines' do
        expect(Service::Helpers.new.env_variables[:log_lines]).to eq(50)
      end
      it 'does not return nil' do
        expect(Service::Helpers.new.env_variables[:log_lines]).not_to eq(nil)
      end
    end
    context 'when log_reverse is not set' do
      it 'returns the log reverse' do
        expect(Service::Helpers.new.env_variables[:log_reverse]).to eq('false')
      end
      it 'does not return nil' do
        expect(Service::Helpers.new.env_variables[:log_reverse]).not_to eq(nil)
      end
    end
    context 'when log_to_stdout is not set' do
      it 'returns the log to stdout' do
        expect(Service::Helpers.new.env_variables[:log_to_stdout]).to eq('false')
      end
      it 'does not return nil' do
        expect(Service::Helpers.new.env_variables[:log_to_stdout]).not_to eq(nil)
      end
    end
    context 'when web_auth_enabled is not set' do
      it 'returns web_auth_enabled as true' do
        expect(Service::Helpers.new.env_variables[:web_auth_enabled]).to eq('true')
      end
    end
  end

  describe '#redact_url_credentials' do # rubocop:disable Metrics/BlockLength
    %w[http://gluetun:8000 http://gluetun https://gluetun https://gluetun:8000/control/
       http://gluetun:1/control/ https://gluetun:65535/control/].each do |url|
      it "preserves valid addresses: #{url}" do
        expect(described_class.new.redact_url_credentials(url)).to eq(url)
      end
    end

    it 'preserves blank addresses and never echoes opaque paths or malformed inputs' do
      helpers = described_class.new
      [nil, '', '  '].each { |blank| expect(helpers.redact_url_credentials(blank)).to eq(blank) }
      expect(helpers.redact_url_credentials('http://192.0.2.1:8080/proxy/control/'))
        .to eq('http://192.0.2.1:8080/proxy/control/')
      expect(helpers.redact_url_credentials('http://host/api/token%3Dprivate-secret'))
        .to eq('http://host/[redacted]')
      expect(helpers.redact_url_credentials("https://private-\xFF")).to eq('[invalid URL]')
    end

    it 'accepts internal DNS names and IP literals but rejects ambiguous host and port syntax' do
      helpers = described_class.new
      %w[http://vpn_service:8080/ https://gateway-1.lan.:8443 http://127.0.0.1:81
         https://[2001:db8::2]:8443/proxy/].each do |address|
        expect(helpers.redact_url_credentials(address)).to eq(address)
      end
      %w[http://host;token=synthetic/ https://user%3Aprivate%40gateway.test/ http://host%2Fsecret https://host:
         http://@host http://[v1.tests]/ http://a..b http://999.1.1.1 http://host%23secret].each do |address|
        expect(helpers.redact_url_credentials(address)).to eq('[invalid URL]')
      end
    end

    it 'masks percent-encoded URL credentials while preserving the endpoint' do
      expect(described_class.new.redact_url_credentials('https://user:secret%20pass@gluetun:8000/control'))
        .to eq('https://***@gluetun:8000/control')
    end

    [
      'http://user:secret password@gluetun:8000',
      'http:/user:secret@gluetun:8000/control',
      'http:///user:secret@/control',
      'ftp://user:secret@gluetun:8000/control',
      'user:secret@gluetun:8000/control',
      'http://user:secret@gluetun:0/control',
      'http://user:secret@gluetun:65536/control',
      'http://user:secret@gluetun:999999/control',
      'http://user:secret@gluetun:8000/control?api_key=query-secret',
      'http://user:secret@gluetun:8000/control#fragment-secret',
      'http://gluetun:8000/control?',
      'http://gluetun:8000/control#'
    ].each do |url|
      it "does not echo addresses rejected by Gluetun: #{url}" do
        expect(described_class.new.redact_url_credentials(url)).to eq('[invalid URL]')
      end
    end
  end

  describe '#format_ui_mode' do
    it 'returns the ui_mode when properly formatted' do
      expect(Service::Helpers.new.format_ui_mode('light')).to eq('light')
    end
    it 'returns the capitalized ui_mode in lowercase string' do
      expect(Service::Helpers.new.format_ui_mode('DaRk')).to eq('dark')
    end
    it 'returns nil when ui_mode is nil' do
      expect(Service::Helpers.new.format_ui_mode(nil)).to eq(nil)
    end
  end

  describe 'build identity' do
    it 'returns development defaults' do
      helpers = Service::Helpers.new

      expect(helpers.app_version).to eq('development')
      expect(helpers.commit_sha).to eq('unknown')
      expect(helpers.build_date).to eq('unknown')
      expect(helpers.short_commit_sha).to eq('unknown')
      expect(helpers.release_build?).to eq(false)
      expect(helpers.main_build?).to eq(false)
    end

    it 'identifies main builds and shortens their commit' do
      ENV['VERSION'] = 'main'
      ENV['COMMIT_SHA'] = '0123456789abcdef'
      ENV['BUILD_DATE'] = '2026-08-11T12:34:56Z'
      helpers = Service::Helpers.new

      expect(helpers.main_build?).to eq(true)
      expect(helpers.release_build?).to eq(false)
      expect(helpers.short_commit_sha).to eq('0123456789ab')
      expect(helpers.build_date).to eq('2026-08-11T12:34:56Z')
    end

    it 'identifies stable release builds' do
      ENV['VERSION'] = 'v2.9.0'

      expect(Service::Helpers.new.release_build?).to eq(true)
    end
  end

  describe '#validate_loop_frequency' do
    it 'returns the argument if it is a positive integer' do
      expect(Service::Helpers.new.validate_loop_frequency(45)).to eq(45)
    end
    it 'returns the positive argument if it is a negative integer' do
      expect(Service::Helpers.new.validate_loop_frequency(-45)).to eq(45)
    end
    it 'returns 45 if the argument is 0' do
      expect(Service::Helpers.new.validate_loop_frequency(0)).to eq(45)
    end
    it 'returns 45 if the argument is nil' do
      expect(Service::Helpers.new.validate_loop_frequency(nil)).to eq(45)
    end
  end

  describe '#validate_required_attempts' do
    it 'returns the argument if it is between 1 and 10' do
      expect(Service::Helpers.new.validate_required_attempts(5)).to eq(5)
    end
    it 'returns 3 if the argument is less than 1' do
      expect(Service::Helpers.new.validate_required_attempts(0)).to eq(3)
    end
    it 'returns 3 if the argument is greater than 10' do
      expect(Service::Helpers.new.validate_required_attempts(11)).to eq(3)
    end
    it 'returns 3 if the argument is nil' do
      expect(Service::Helpers.new.validate_required_attempts(nil)).to eq(3)
    end
  end

  describe '#validate_log_lines' do
    it 'uses a stored default and preserves defensive normalization of manual values' do
      { '75' => 75, '5abc' => 5, 'invalid' => 50, '-5' => 50, '7000' => 5000 }.each do |input, expected|
        Setting.dataset.insert_conflict(target: :name, update: { value: input }).insert(name: 'log_lines', value: input)

        expect(described_class.new.validate_log_lines(nil)).to eq(expected)
      end
    end

    it 'returns a positive line count' do
      expect(Service::Helpers.new.validate_log_lines('500')).to eq(500)
    end

    it 'returns the default for invalid line counts' do
      expect(Service::Helpers.new.validate_log_lines('invalid')).to eq(50)
    end

    it 'uses the configured default for invalid line counts' do
      ENV['LOG_LINES'] = '250'

      expect(Service::Helpers.new.validate_log_lines('invalid')).to eq(250)
    end

    it 'clamps very large line counts' do
      expect(Service::Helpers.new.validate_log_lines('9999')).to eq(5000)
    end
  end

  describe '#format_log_direction' do
    it 'returns desc for descending direction' do
      expect(Service::Helpers.new.format_log_direction('desc')).to eq('desc')
    end

    it 'returns asc by default' do
      expect(Service::Helpers.new.format_log_direction(nil)).to eq('asc')
    end

    it 'uses the reverse default when no direction is passed' do
      expect(Service::Helpers.new.format_log_direction(nil, default_reverse: true)).to eq('desc')
    end

    it 'uses the reverse default when an invalid direction is passed' do
      expect(Service::Helpers.new.format_log_direction('test', default_reverse: true)).to eq('desc')
    end
  end

  describe 'history pagination validation' do
    it 'accepts positive page numbers' do
      expect(Service::Helpers.new.validate_page('3')).to eq(3)
    end

    it 'defaults invalid page numbers to one' do
      expect(Service::Helpers.new.validate_page('-1')).to eq(1)
      expect(Service::Helpers.new.validate_page('invalid')).to eq(1)
    end

    it 'accepts supported page sizes' do
      expect(Service::Helpers.new.validate_history_page_size('50')).to eq(50)
    end

    it 'defaults unsupported page sizes to 25' do
      expect(Service::Helpers.new.validate_history_page_size('500')).to eq(25)
      expect(Service::Helpers.new.validate_history_page_size('invalid')).to eq(25)
    end
  end

  describe '#true?' do
    it 'returns true for "true" string' do
      expect(Service::Helpers.new.true?('true')).to eq(true)
    end
    it 'returns true for capitalized "TRUE" string' do
      expect(Service::Helpers.new.true?('TRUE')).to eq(true)
    end
    it 'returns false for "false" string' do
      expect(Service::Helpers.new.true?('false')).to eq(false)
    end
    it 'returns false for nil' do
      expect(Service::Helpers.new.true?(nil)).to eq(false)
    end
  end

  describe '#get_db_version' do
    it 'returns unknown when database is not set up' do
      expect(Service::Helpers.new.get_db_version).to eq('unknown')
    end
  end

  describe '#time_delta' do
    it 'returns the time delta in seconds' do
      expect(Service::Helpers.new.time_delta('2024-01-02 12:00:00', '2024-01-02 11:59:00')).to eq(60)
    end
    it 'returns unknown for invalid time' do
      expect(Service::Helpers.new.time_delta('invalid', '2024-01-02 11:59:00')).to eq('unknown')
    end
  end

  describe '#time_delta_to_s' do
    it 'returns the time delta as a formatted string' do
      expect(Service::Helpers.new.time_delta_to_s('2024-01-03 13:01:05', '2024-01-01 12:00:00')).to eq('2d, 1h, 1m, 5s')
    end
    it 'returns unknown for invalid time' do
      expect(Service::Helpers.new.time_delta_to_s('invalid', '2024-01-02 11:59:00')).to eq('unknown')
    end
  end

  describe '#seconds_to_s' do
    it 'returns the seconds as a formatted string' do
      expect(Service::Helpers.new.seconds_to_s(90_061)).to eq('1d, 1h, 1m, 1s')
    end
    it 'returns 0 for invalid seconds string' do
      expect(Service::Helpers.new.seconds_to_s('invalid')).to eq('0d, 0h, 0m, 0s')
    end
    it 'returns "unknown" for boolean false' do
      expect(Service::Helpers.new.seconds_to_s(false)).to eq('unknown')
    end
  end

  describe '#connected_to_service?' do
    it 'returns true for recent last_checked time' do
      expect(Service::Helpers.new.connected_to_service?((Time.now - 60).to_s)).to eq(true)
    end
    it 'returns false for old last_checked time' do
      expect(Service::Helpers.new.connected_to_service?((Time.now - 10_000).to_s)).to eq(false)
    end
    it 'returns false for invalid time' do
      expect(Service::Helpers.new.connected_to_service?('invalid')).to eq(false)
    end
  end

  describe '#update_available?' do
    it 'returns true when the newest tag is newer than the app version' do
      ENV['VERSION'] = 'v2.6.0'

      expect(Service::Helpers.new.update_available?('v2.7.0')).to eq(true)
    end

    it 'returns false when the newest tag matches the app version' do
      ENV['VERSION'] = 'v2.7.0'

      expect(Service::Helpers.new.update_available?('v2.7.0')).to eq(false)
    end

    it 'returns false when the app version is missing' do
      expect(Service::Helpers.new.update_available?('v2.7.0')).to eq(false)
    end

    it 'returns false for main builds' do
      ENV['VERSION'] = 'main'

      expect(Service::Helpers.new.update_available?('v2.7.0')).to eq(false)
    end
  end

  describe '#log_lines_to_a' do # rubocop:disable Metrics/BlockLength
    def with_log(contents, &block)
      Dir.mktmpdir do |directory|
        log_directory = File.join(directory, 'log')
        Dir.mkdir(log_directory)
        File.write(File.join(log_directory, 'qbop.log'), contents)
        Dir.chdir(directory, &block)
      end
    end

    it 'returns an empty array for nil input' do
      expect(Service::Helpers.new.log_lines_to_a(nil)).to eq([])
    end

    it 'returns the requested tail in chronological or reverse order' do
      with_log((1..5).map { |line| "line #{line}\n" }.join) do
        helpers = Service::Helpers.new

        expect(helpers.log_lines_to_a(3, false)).to eq(["line 3\n", "line 4\n", 'line 5'])
        expect(helpers.log_lines_to_a(3, true)).to eq(["line 5\n", "line 4\n", 'line 3'])
      end
    end

    it 'uses the configured default direction' do
      ENV['LOG_REVERSE'] = 'true'

      with_log("older\nnewer\n") do
        expect(Service::Helpers.new.log_lines_to_a(2)).to eq(%W[newer\n older])
      end
    end

    it 'returns an empty array for empty or missing logs' do
      with_log('') do
        expect(Service::Helpers.new.log_lines_to_a(10)).to eq([])
      end

      Dir.mktmpdir do |directory|
        Dir.chdir(directory) { expect(Service::Helpers.new.log_lines_to_a(10)).to eq([]) }
      end
    end

    it 'caps large requests without loading the whole log into a line array' do
      with_log((1..10_000).map { |line| "line #{line}\n" }.join) do
        expect(File).not_to receive(:readlines)

        output = Service::Helpers.new.log_lines_to_a(10_000, false)

        expect(output.length).to eq(5000)
        expect(output.first).to eq("line 5001\n")
        expect(output.last).to eq('line 10000')
      end
    end
  end

  describe '#gemfile_to_a' do
    it 'returns an array of gem names' do
      gem_names = Service::Helpers.new.gemfile_to_a
      expect(gem_names.first.include?('source')).to eq(true)
    end
  end

  describe '#generate_wg_public_key' do
    it 'rejects echoed keys and unsuccessful command output' do
      key = Base64.strict_encode64('s' * 32)
      allow(Open3).to receive(:capture3).and_return(
        [key, '', instance_double(Process::Status, success?: true)],
        [Base64.strict_encode64('p' * 32), 'private-stderr', instance_double(Process::Status, success?: false)]
      )
      2.times { expect(described_class.new.generate_wg_public_key(key)).to eq('error generating public key') }
    end

    it 'returns error for invalid private key' do
      allow(Open3).to receive(:capture3)
        .with('wg', 'pubkey', stdin_data: "invalid_key\n")
        .and_return(['', "wg: Key is not the correct length or format\n"])

      expect(Service::Helpers.new.generate_wg_public_key('invalid_key')).to eq('error generating public key')
    end
  end

  describe '#get_public_ip' do
    it 'returns unknown provider when given an invalid argument' do
      expect(Service::Helpers.new.get_public_ip('invalid_argument')).to eq('unknown provider')
    end

    it 'uses array command arguments for known providers' do
      allow(Open3).to receive(:capture3)
        .with('timeout', '5', 'dig', 'myip.opendns.com', '@dns.opendns.com', '+short')
        .and_return(["192.0.2.1\n", '', instance_double(Process::Status, success?: true)])

      expect(Service::Helpers.new.get_public_ip('opendns')).to eq("192.0.2.1\n")
    end

    it 'returns a lowercase error when lookup fails' do
      allow(Open3).to receive(:capture3).and_raise(StandardError)

      expect(Service::Helpers.new.get_public_ip('akamai')).to eq('error retrieving public ip')
    end
  end

  describe '#logger_instance' do
    require 'logger'
    [false, true].each do |stdout|
      it "selects stdout=#{stdout} without resolving unrelated encrypted credentials" do
        Service::Settings.new.set(:log_to_stdout, stdout)
        Setting.create(name: 'qbit_pass', value: 'enc:v1:unreadable-credential')
        file_logger = instance_double(Service::EventLogger)
        stdout_logger = instance_double(Logger)
        if stdout
          expect(Service::EventLogger).not_to receive(:new)
        else
          expect(Service::EventLogger).to receive(:new).with('log/qbop.log', 10, 5_120_000).and_return(file_logger)
        end
        allow(Logger).to receive(:new).with($stdout).and_return(stdout_logger)
        expect(Service::SettingsEncryption).not_to receive(:new)

        expect(described_class.new.logger_instance).to equal(stdout ? stdout_logger : file_logger)
        expect(Setting.count).to eq(2)
      end
    end

    it 'returns a logger instance' do
      logger = Service::Helpers.new.logger_instance
      expect(logger).to be_a(Logger)
      logger.close
    end
  end
end
