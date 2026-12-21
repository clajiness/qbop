require_relative 'integration_url'

module Service
  # Only for display. Integration clients retain the original configured address.
  module DiagnosticUrl
    INVALID = '[invalid URL]'.freeze
    # Paths may contain opaque access tokens. Only show conventional public proxy segments.
    PUBLIC_PATH = %r{\A(?:/(?:proxy|api|control|gluetun|opnsense|qbit|qbittorrent))*/?\z}i
    def self.redact(address)
      return address if address.nil? || (address.is_a?(String) && address.strip.empty?)

      uri = IntegrationUrl.parse(address, allow_userinfo: true)
      format_url(uri, address[IntegrationUrl::AUTHORITY, 1])
    rescue IntegrationUrl::InvalidBaseUrl, ArgumentError, EncodingError, TypeError
      INVALID
    end

    def self.format_url(uri, authority)
      user = '***@' if uri.userinfo
      port = ":#{uri.port}" if authority.match?(/:\d+\z/)
      path = PUBLIC_PATH.match?(uri.path) ? uri.path : '/[redacted]'
      "#{uri.scheme}://#{user}#{uri.host}#{port}#{path}"
    end
    private_class_method :format_url
  end
end
