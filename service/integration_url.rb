require 'ipaddr'
require_relative 'integration_error'

module Service
  # One HTTP(S) base URL contract for configuration, diagnostics and integration requests.
  module IntegrationUrl
    class InvalidBaseUrl < IntegrationError::ConfigurationError; end

    HOST_LABEL = /\A[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?\z/i
    AUTHORITY = %r{\Ahttps?://([^/?#]+)}i
    UNRESERVED = /\A[a-z0-9._~-]\z/i
    AMBIGUOUS_PATH_BYTE = %r{[\x00-\x1f\x7f\\/#?%;]}n

    def self.parse(address, setting: 'Integration address', allow_userinfo: false)
      uri, authority = parse_authority(address, setting)
      invalid!(setting, 'must not contain a query string or fragment') if uri.query || uri.fragment
      validate_userinfo!(setting, authority, uri, allow_userinfo)
      invalid!(setting, 'must have an unambiguous path prefix') unless valid_path?(uri.path)
      uri
    end

    def self.parse_authority(address, setting)
      authority = address[AUTHORITY, 1] if address.is_a?(String) && address.ascii_only?
      invalid!(setting, 'must be an HTTP(S) base URL') unless authority

      uri = URI.parse(address)
      invalid!(setting, 'must be an HTTP(S) base URL') if uri.host.to_s.empty?
      invalid!(setting, 'must have a valid hostname or IP address') unless valid_host?(uri.host)
      validate_port!(setting, authority, uri.port)
      [uri, authority]
    rescue URI::Error, IPAddr::InvalidAddressError
      invalid!(setting, 'must be a valid HTTP(S) base URL')
    end
    private_class_method :parse_authority

    def self.validate_port!(setting, authority, port)
      return if !authority.end_with?(':') && (1..65_535).cover?(port)

      invalid!(setting, 'port must be in 1-65535')
    end
    private_class_method :validate_port!

    def self.destination(uri)
      "#{origin(uri)}#{canonical_path(uri.path).delete_suffix('/')}"
    end

    def self.origin(uri)
      host = uri.hostname.downcase
      host = "[#{IPAddr.new(host)}]" if uri.host.start_with?('[')
      "#{uri.scheme}://#{host}:#{uri.port}"
    end

    def self.canonical_path(path)
      path.gsub(/%[0-9a-f]{2}/i) do |escape|
        decoded = escape[1..].to_i(16).chr
        UNRESERVED.match?(decoded) ? decoded : escape.upcase
      end
    end

    def self.validate_userinfo!(setting, authority, uri, allowed)
      return unless authority.include?('@')
      return if allowed && !authority.start_with?('@') && uri.userinfo

      invalid!(setting, 'must not contain userinfo')
    end
    private_class_method :validate_userinfo!

    def self.valid_host?(host)
      return IPAddr.new(host[1...-1]).ipv6? if host.start_with?('[')
      return IPAddr.new(host).ipv4? if host.match?(/\A[\d.]+\z/)

      name = host.delete_suffix('.')
      name.bytesize.between?(1, 253) && name.split('.', -1).all? { |label| HOST_LABEL.match?(label) }
    end
    private_class_method :valid_host?

    def self.valid_path?(path)
      return false if path.include?('//')

      path.split('/').none? do |segment|
        decoded = URI::DEFAULT_PARSER.unescape(segment).b
        %w[. ..].include?(decoded) || decoded.match?(AMBIGUOUS_PATH_BYTE) || decoded == '[redacted]'
      end
    end

    def self.invalid!(setting, requirement)
      raise InvalidBaseUrl.safe("#{setting} #{requirement}"), cause: nil
    end
    private_class_method :invalid!
  end
end
