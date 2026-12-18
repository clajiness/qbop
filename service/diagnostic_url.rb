require 'ipaddr'
require_relative 'gluetun_url'

module Service
  # Only for display. Integration clients retain the original configured address.
  module DiagnosticUrl
    INVALID = '[invalid URL]'.freeze
    # Paths may contain opaque access tokens. Only show conventional public proxy segments.
    PUBLIC_PATH = %r{\A(?:/(?:proxy|api|control|gluetun|opnsense|qbit|qbittorrent))*/?\z}i
    HOST_LABEL = /\A[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?\z/i

    def self.redact(address)
      return address if address.nil? || (address.is_a?(String) && address.strip.empty?)

      uri = GluetunUrl.parse(address)
      authority = address[%r{\Ahttps?://([^/?#]+)}i, 1]
      return INVALID unless valid_authority?(authority, uri)

      format_url(uri, authority)
    rescue URI::Error, GluetunUrl::InvalidBaseUrl, ArgumentError, EncodingError, TypeError
      INVALID
    end

    def self.format_url(uri, authority)
      user = '***@' if uri.userinfo
      port = ":#{uri.port}" if authority.match?(/:\d+\z/)
      path = PUBLIC_PATH.match?(uri.path) ? uri.path : '/[redacted]'
      "#{uri.scheme}://#{user}#{uri.host}#{port}#{path}"
    end
    private_class_method :format_url

    def self.valid_authority?(authority, uri)
      # URI accepts encoded separators and sub-delimiters in a reg-name and drops empty delimiters.
      return false if !authority || authority.start_with?('@') || authority.end_with?(':')

      return valid_host?(uri.host) unless uri.host.start_with?('[')

      uri.hostname.match?(/\A[\da-f:.]+\z/i) && IPAddr.new(uri.hostname).ipv6?
    end
    private_class_method :valid_authority?

    def self.valid_host?(host)
      return IPAddr.new(host).ipv4? if host.match?(/\A[\d.]+\z/)

      name = host.delete_suffix('.')
      name.bytesize.between?(1, 253) && name.split('.', -1).all? { |label| HOST_LABEL.match?(label) }
    end
    private_class_method :valid_host?
  end
end
