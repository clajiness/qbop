require 'faraday'
require 'json'
require 'timeout'
require 'socket'
require 'uri'

module Service
  # Only diagnostics explicitly constructed by qbop may cross the UI/API/log boundary.
  # Transport exceptions can contain URLs, headers, response bodies and nested causes.
  class IntegrationError < StandardError
    # Client-specific errors keep their hierarchy while identifying configuration problems.
    module InvalidConfiguration; end

    class ConfigurationError < IntegrationError
      include InvalidConfiguration
    end

    attr_reader :diagnostic

    def initialize(message = nil, diagnostic: nil)
      @diagnostic = diagnostic
      super(diagnostic || message)
    end

    def self.safe(diagnostic)
      new(diagnostic: diagnostic)
    end

    def self.describe(error)
      case error
      when IntegrationError then error.diagnostic || 'integration request failed'
      when Faraday::Error, Timeout::Error, SocketError then transport_failure(error)
      when JSON::ParserError then 'invalid JSON response'
      when URI::Error then 'invalid integration address'
      else 'unexpected integration failure'
      end
    end

    def self.transport_failure(error)
      case error
      when Faraday::TimeoutError, Timeout::Error then 'connection timed out'
      when Faraday::SSLError then 'TLS connection failed'
      when Faraday::ConnectionFailed
        error.wrapped_exception.is_a?(Timeout::Error) ? 'connection timed out' : 'connection failed'
      when SocketError then 'connection failed'
      else http_failure(error.response_status)
      end
    rescue TypeError, NoMethodError
      'HTTP request failed'
    end
    private_class_method :transport_failure

    def self.check_status!(response, operation)
      return if (200..299).cover?(response.status)

      raise safe("#{operation} failed: #{http_failure(response.status)}")
    end

    def self.json_object(response, operation)
      check_status!(response, operation)
      result = JSON.parse(response.body.to_s)
      return result if result.is_a?(Hash)

      raise safe("#{operation} failed: unexpected response")
    rescue JSON::ParserError
      raise safe("#{operation} failed: invalid JSON response"), cause: nil
    end

    def self.http_failure(status)
      return 'HTTP request failed' unless status.is_a?(Integer) && (100..599).cover?(status)

      hint = case status
             when 300..399 then ' (unexpected redirect)'
             when 401, 403 then ' (check credentials and permissions)'
             when 429 then ' (rate limited)'
             end
      "HTTP #{status}#{hint}"
    end
  end
end
