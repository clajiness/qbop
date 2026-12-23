require 'time'
require 'ipaddr'
require_relative 'event_logger'
require_relative 'diagnostic_url'
require_relative 'settings'

module Service
  # The Helpers class provides utility methods for accessing environment variables
  # and parsing specific configuration values used in the application.
  class Helpers # rubocop:disable Metrics/ClassLength
    HISTORY_PAGE_SIZES = [25, 50, 100].freeze
    WIREGUARD_PUBLIC_KEY_FORMAT = %r{\A[A-Za-z0-9+/]{43}=\z}
    PUBLIC_IP_LOOKUP_ERROR = 'error retrieving public ip'.freeze
    PUBLIC_IP_PROVIDERS = {
      'akamai' => %w[whoami.akamai.net. @ns1-1.akamaitech.net.],
      'cloudflare' => %w[whoami.cloudflare ch txt @1.1.1.1],
      'google' => %w[o-o.myaddr.l.google.com txt @ns1.google.com],
      'opendns' => %w[myip.opendns.com @dns.opendns.com]
    }.transform_values(&:freeze).freeze

    def env_variables(keys: Settings.keys)
      keys.to_h { |key| [key, settings.value(key)] }.merge(
        script_version: app_version,
        commit_sha: commit_sha,
        web_auth_enabled: ENV['WEB_AUTH_ENABLED'] || 'true'
      )
    end

    # WireGuard tools use only the OPNsense connection, independent of synchronization settings.
    def wireguard_config(expected_revision: nil, require_enabled: false)
      wireguard_connection(expected_revision:, require_enabled:).first
    end

    def with_wireguard_config(expected_revision:)
      IntegrationSynchronization.exclusive(IntegrationSynchronization::OPNSENSE) do
        yield wireguard_config(expected_revision:, require_enabled: true)
      end
    end

    def wireguard_connection(expected_revision: nil, require_enabled: false)
      disabled_by = :opnsense_skip if require_enabled
      config, revision = settings.integration_connection(:opnsense_interface_addr, expected_revision:, disabled_by:)
      [config.slice(:opnsense_interface_addr, :opnsense_ssl_verify, :opnsense_api_key, :opnsense_api_secret), revision]
    end

    def bind_integration!(address, config)
      settings.bind_integration!(address, config)
    end

    def integration_revision(address)
      settings.integration_revision(address)
    end

    def integration_connection(address, expected_revision:)
      settings.integration_connection(address, expected_revision:).first
    end

    def format_ui_mode(ui_mode)
      ui_mode&.to_s&.downcase
    end

    def app_version
      ENV.fetch('VERSION', 'development')
    end

    def commit_sha
      ENV.fetch('COMMIT_SHA', 'unknown')
    end

    def build_date
      ENV.fetch('BUILD_DATE', 'unknown')
    end

    def short_commit_sha
      return commit_sha if commit_sha == 'unknown'

      commit_sha[0, 12]
    end

    def release_build?
      app_version.match?(/\Av\d+\.\d+\.\d+\z/)
    end

    def main_build?
      app_version == 'main'
    end

    def validate_loop_frequency(loop_freq)
      Settings.validate_loop_frequency(loop_freq)
    end

    def loop_frequency
      settings.value(:loop_freq)
    end

    def validate_required_attempts(required_attempts)
      Settings.validate_required_attempts(required_attempts)
    end

    def validate_log_lines(log_lines, default = settings.value(:log_lines))
      lines = log_lines.to_i
      return lines.clamp(1, 5000) if lines.positive?

      default_lines = default.to_i
      default_lines.positive? ? default_lines.clamp(1, 5000) : 50
    end

    def validate_page(page)
      page = page.to_i
      page.positive? ? page : 1
    end

    def validate_history_page_size(per_page)
      per_page = per_page.to_i
      HISTORY_PAGE_SIZES.include?(per_page) ? per_page : HISTORY_PAGE_SIZES.first
    end

    def format_log_direction(direction, default_reverse: false)
      return default_reverse ? 'desc' : 'asc' if direction.nil? || direction.to_s.strip.empty?

      case direction.to_s.downcase
      when 'asc', 'desc'
        direction.to_s.downcase
      else
        default_reverse ? 'desc' : 'asc'
      end
    end

    def true?(obj)
      obj&.to_s&.downcase == 'true'
    end

    def redact_url_credentials(url)
      DiagnosticUrl.redact(url)
    end

    def get_db_version
      info = DB[:schema_info]
      info.first[:version] if info.any?
    rescue StandardError
      'unknown'
    end

    def time_delta(last_checked, last_updated)
      last_checked_time = time_value(last_checked)
      last_updated_time = time_value(last_updated)
      return 'unknown' unless last_checked_time && last_updated_time

      seconds = last_checked_time - last_updated_time

      seconds.to_i
    rescue StandardError
      'unknown'
    end

    def time_delta_to_s(last_checked, last_updated)
      last_checked_time = time_value(last_checked)
      last_updated_time = time_value(last_updated)
      return 'unknown' unless last_checked_time && last_updated_time

      seconds = last_checked_time - last_updated_time

      mm, ss = seconds.to_i.divmod(60)
      hh, mm = mm.divmod(60)
      dd, hh = hh.divmod(24)

      "#{dd}d, #{hh}h, #{mm}m, #{ss}s"
    rescue StandardError
      'unknown'
    end

    def seconds_to_s(seconds)
      mm, ss = seconds.to_i.divmod(60)
      hh, mm = mm.divmod(60)
      dd, hh = hh.divmod(24)

      "#{dd}d, #{hh}h, #{mm}m, #{ss}s"
    rescue StandardError
      'unknown'
    end

    def connected_to_service?(last_checked, loop_frequency: self.loop_frequency)
      last_checked_time = time_value(last_checked)

      !!(last_checked_time && last_checked_time >= (Time.now - (loop_frequency * 3)))
    rescue StandardError
      false
    end

    def update_available?(tag = nil)
      tag ||= Service::Github.new.get_most_recent_tag
      newest_tag = tag&.delete_prefix('v')
      app_tag = app_version.delete_prefix('v')
      return false unless newest_tag && release_build?

      Gem::Version.new(newest_tag) > Gem::Version.new(app_tag)
    rescue StandardError
      false
    end

    def log_lines_to_a(log_lines, reverse = nil)
      return [] if log_lines.nil?

      output = tail_lines('log/qbop.log', validate_log_lines(log_lines))
      reverse = true?(settings.value(:log_reverse)) if reverse.nil?
      output.reverse! if reverse

      output[-1] = output.last.strip if output.any?
      output
    rescue StandardError
      []
    end

    def gemfile_to_a
      gemfile = []

      File.readlines('Gemfile').each do |line|
        gemfile << line
      end

      last_line = gemfile.pop
      gemfile << last_line.strip
    rescue StandardError
      []
    end

    def generate_wg_public_key(private_key)
      stdout, _, status = Open3.capture3(
        'wg', 'pubkey', stdin_data: "#{private_key}\n"
      )

      key = stdout.chomp
      return key if status&.success? && key != private_key && WIREGUARD_PUBLIC_KEY_FORMAT.match?(key)

      'error generating public key'
    rescue StandardError
      'error generating public key'
    end

    def get_public_ip(provider)
      args = PUBLIC_IP_PROVIDERS[public_ip_provider(provider)]
      return 'unknown provider' unless args

      stdout, _, status = Open3.capture3('timeout', '5', 'dig', *args, '+short')
      return PUBLIC_IP_LOOKUP_ERROR unless status.success?

      address = stdout.tr('"', '')
      IPAddr.new(address.strip)
      address
    rescue StandardError
      PUBLIC_IP_LOOKUP_ERROR
    end

    def public_ip_provider(provider)
      provider = provider.to_s.strip.downcase
      provider if PUBLIC_IP_PROVIDERS.include?(provider)
    end

    def logger_instance
      default = EventLogger.new('log/qbop.log', 10, 5_120_000)

      if true?(settings.value(:log_to_stdout))
        Logger.new($stdout)
      else
        default
      end
    rescue StandardError
      default
    end

    private

    def settings
      @settings ||= Settings.new
    end

    def tail_lines(path, line_limit)
      File.foreach(path).each_with_object([]) do |line, output|
        output.shift if output.length == line_limit
        output << line
      end
    end

    def time_value(value)
      return value if value.is_a?(Time)
      return value.to_time if value.respond_to?(:to_time)

      Time.parse(value.to_s)
    rescue StandardError
      nil
    end
  end
end
