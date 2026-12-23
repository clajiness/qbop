require_relative 'integration_error'

module Service
  # The Proton class provides methods to interact with NAT-PMP (Network Address Translation Port Mapping Protocol)
  # using the `natpmpc` command-line tool.
  class Proton
    LEASE_SECONDS = 60
    MAX_POLL_INTERVAL = 45
    COMMAND_TIMEOUT = 5

    class ConfigurationError < IntegrationError; end
    class MappingError < IntegrationError; end

    def initialize(helpers, gateway: helpers.env_variables[:proton_gateway])
      @gateway = gateway
    end

    def current_port
      forwarded_port(natpmpc(@gateway))
    end

    def name
      'proton'
    end

    def natpmpc(proton_gateway)
      udp = natpmpc_command('udp', proton_gateway)
      tcp = udp[:status].success? ? natpmpc_command('tcp', proton_gateway) : empty_result

      { udp: udp, tcp: tcp }
    end

    def forwarded_port(response)
      udp_port = mapped_port(response.fetch(:udp), 'UDP')
      tcp_port = mapped_port(response.fetch(:tcp), 'TCP')
      return udp_port if udp_port == tcp_port

      raise MappingError.safe("UDP and TCP NAT-PMP ports do not match (#{udp_port} and #{tcp_port})")
    end

    def parse_response(proton_response, protocol = nil)
      protocol_pattern = protocol ? Regexp.escape(protocol) : '[A-Za-z]+'
      port = proton_response.to_s[/Mapped public port\s+(\d+)\s+protocol\s+#{protocol_pattern}\b/i, 1]
      port&.to_i
    end

    private

    def mapped_port(result, protocol)
      validate_command_result(result, protocol)

      port = parse_response(result[:stdout], protocol)
      return port if port&.between?(1024, 65_535)

      raise MappingError.safe("#{protocol} NAT-PMP response did not contain a valid mapped port")
    end

    def validate_command_result(result, protocol)
      raise MappingError.safe("#{protocol} NAT-PMP command failed") unless result[:status]&.success?
      return if result[:stderr].to_s.strip.empty?

      raise MappingError.safe("#{protocol} NAT-PMP command reported an error")
    end

    def natpmpc_command(protocol, proton_gateway)
      stdout, stderr, status = Open3.capture3(
        'timeout', COMMAND_TIMEOUT.to_s, 'natpmpc', '-a', '1', '0', protocol,
        LEASE_SECONDS.to_s, '-g', proton_gateway.to_s
      )

      raise ConfigurationError.safe('natpmpc is unavailable') if [126, 127].include?(status.exitstatus)

      { stdout: stdout, stderr: stderr, status: status }
    rescue Errno::ENOENT, Errno::EACCES
      raise ConfigurationError.safe('NAT-PMP command could not start; check timeout and natpmpc'), cause: nil
    end

    def empty_result
      { stdout: '', stderr: '', status: nil }
    end
  end
end
