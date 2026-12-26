require 'ipaddr'
require 'uri'

module Framework
  # Apply one policy outside both Rack stacks, including early authentication responses.
  class SecurityHeaders
    HEADERS = {
      'x-content-type-options' => 'nosniff',
      'x-frame-options' => 'DENY',
      'permissions-policy' => 'camera=(), microphone=(), geolocation=(), payment=(), usb=()'
    }.freeze
    CSP_HEADERS = {
      'enforce' => 'content-security-policy',
      'report-only' => 'content-security-policy-report-only'
    }.freeze
    POLICY = "default-src 'self'; script-src 'self'; script-src-attr 'none'; " \
             "style-src 'self'; style-src-attr 'none'; img-src 'self' data:; " \
             "font-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; " \
             "frame-ancestors 'none'; manifest-src 'self'; frame-src 'none'; worker-src 'none'; " \
             "form-action 'self'".freeze

    def initialize(app, auth_config:, mode: ENV.fetch('CSP_MODE', 'enforce'))
      @app = app
      header = CSP_HEADERS.fetch(mode) { raise ArgumentError, 'CSP_MODE must be enforce or report-only' }
      origin = auth_config.oidc_issuer_origin
      @ip_origin = ip_address_and_port(URI.parse(origin)) if auth_config.oidc_ip_issuer?
      policy = origin && !@ip_origin ? "#{POLICY} #{origin}" : POLICY
      @headers = HEADERS.merge(header => policy)
    end

    def call(env)
      status, headers, body = @app.call(env)
      headers = Rack::Headers[headers].update(@headers)
      headers.delete('x-xss-protection') # Legacy filter enabled by Rack::Protection.
      return browser_redirect(headers, body) if ip_issuer_redirect?(env, status, headers['location'])

      # no-referrer makes browser form POSTs send Origin: null, dropping the
      # session in Rack::Protection::HttpOrigin. Keep the origin check intact.
      headers['referrer-policy'] = referrer_policy(status, headers['content-type'])
      [status, headers, body]
    end

    private

    def referrer_policy(status, content_type)
      html = content_type.to_s.partition(';').first.strip.casecmp?('text/html')
      html && !status.between?(300, 399) ? 'same-origin' : 'no-referrer'
    end

    # IP literals are not portable CSP host sources. Only adapt a browser POST
    # redirect already issued by the OIDC flow to the exact configured origin.
    def ip_issuer_redirect?(env, status, location)
      return false unless @ip_origin && status == 302 && env['REQUEST_METHOD'] == 'POST'
      return false unless [Authentication::OIDC_REQUEST_PATH, '/logout'].include?(env['PATH_INFO'])
      return false unless browser_navigation?(env)

      issuer_destination?(location)
    end

    def browser_navigation?(env)
      mode = env['HTTP_SEC_FETCH_MODE']
      mode ? mode == 'navigate' : env['HTTP_ACCEPT'].to_s.include?('text/html')
    end

    def issuer_destination?(location)
      uri = URI.parse(location.to_s)
      return false unless uri.is_a?(URI::HTTPS) && uri.host && !uri.userinfo && !uri.fragment

      ip_address_and_port(uri) == @ip_origin
    rescue URI::Error, IPAddr::Error
      false
    end

    def ip_address_and_port(uri)
      [IPAddr.new(uri.hostname), uri.port]
    end

    # Complete the same-origin submission, then navigate via HTML's Refresh
    # header. Keep state, nonce and logout hints out of the document body.
    def browser_redirect(headers, body)
      body.close if body.respond_to?(:close)
      headers['refresh'] = "0; url=#{headers.delete('location')}"
      headers['referrer-policy'] = 'no-referrer'
      headers['content-type'] = 'text/html; charset=utf-8'
      headers.delete('content-length')
      [200, headers, ['<!doctype html><title>Redirecting</title>Redirecting to the OpenID Connect provider&hellip;']]
    end
  end
end
