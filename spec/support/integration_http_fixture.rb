require 'openssl'
require 'socket'

# Minimal loopback server for testing the actual Faraday/Net::HTTP adapter and TLS handshake.
class IntegrationHttpFixture
  attr_reader :requests

  def initialize(tls: nil, &handler)
    @listener = TCPServer.new('127.0.0.1', 0)
    @port = @listener.local_address.ip_port
    @requests = Queue.new
    @tls = tls
    @thread = Thread.new { loop { serve(@listener.accept, handler) } }
  end

  def url(host = 'localhost')
    "#{@tls ? 'https' : 'http'}://#{host}:#{@port}"
  end

  def close
    @thread.kill.join
    @listener.close
  end

  private

  def serve(socket, handler)
    connection = @tls ? OpenSSL::SSL::SSLSocket.new(socket, @tls) : socket
    connection.accept if @tls
    request = read_request(connection)
    return unless request

    @requests << request
    connection.write(format_response(*handler.call(request)))
  rescue OpenSSL::SSL::SSLError, Errno::EPIPE, Errno::ECONNRESET
    # Rejected certificates close the connection before sending an HTTP request.
  ensure
    connection&.close
    socket.close
  end

  def format_response(status, headers, body)
    headers = headers.merge('Content-Length' => body.bytesize, 'Connection' => 'close')
    header_lines = headers.map { |key, value| "#{key}: #{value}\r\n" }.join
    "HTTP/1.1 #{status} Fixture\r\n#{header_lines}\r\n#{body}"
  end

  def read_request(connection)
    request_line = connection.gets
    return unless request_line

    method, target = request_line.split
    headers = {}
    while (line = connection.gets) && line != "\r\n"
      name, value = line.split(':', 2)
      headers[name.downcase] = value.strip
    end
    body = connection.read(headers.fetch('content-length', 0).to_i)
    { method: method, target: target, headers: headers, body: body }
  end
end
