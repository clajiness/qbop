module Framework
  # Provider failure strings can include credentials, even in the apparent exception class.
  class OidcLogger
    FAILURE_PREFIX = 'Authentication failure!'.freeze

    def initialize(delegate)
      @delegate = delegate
    end

    %i[debug info warn error fatal unknown].each do |level|
      define_method(level) do |message = nil, &block|
        sanitized_block = -> { sanitize(block.call) } if block
        @delegate.public_send(level, sanitize(message), &sanitized_block)
      end
    end

    def method_missing(name, ...)
      @delegate.public_send(name, ...)
    end

    def respond_to_missing?(name, include_private = false)
      @delegate.respond_to?(name, include_private) || super
    end

    private

    def sanitize(message)
      return message unless message.is_a?(String) && message.include?(FAILURE_PREFIX)

      "(openid_connect) #{FAILURE_PREFIX}"
    end
  end
end
