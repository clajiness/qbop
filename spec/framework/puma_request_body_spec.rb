require 'bundler/setup'
require 'puma'
require 'puma/configuration'
require 'puma/server'
require 'socket'
require 'timeout'

RSpec.describe 'Puma request body limit' do # rubocop:disable Metrics/BlockLength
  let(:limit) { 128 * 1024 }

  before do
    config = Puma::Configuration.new(config_files: ['config/puma.rb'])
    app = ->(env) { [200, { 'content-type' => 'text/plain' }, [env.fetch('rack.input').read.bytesize.to_s]] }
    @server = Puma::Server.new(app, nil, config.load)
    @server.add_tcp_listener('127.0.0.1', 0)
    @server.run
  end

  after { @server&.stop(true) }

  def request_body(framing, body = '')
    Timeout.timeout(5) do
      TCPSocket.open('127.0.0.1', @server.connected_ports.first) do |socket|
        socket.write("POST /wireguard-import HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n#{framing}\r\n\r\n")
        socket.write(body)
        socket.read
      end
    end
  end

  it 'accepts a fixed-length request at the ceiling and rejects an oversized declaration before reading its body' do
    expect(request_body("Content-Length: #{limit}", 'x' * limit)).to start_with('HTTP/1.1 200')
    expect(request_body("Content-Length: #{limit + 1}")).to start_with('HTTP/1.1 413')
  end

  it 'applies the same ceiling to the accumulated size of a chunked request' do
    chunk = "8000\r\n#{'x' * (32 * 1024)}\r\n"
    expect(request_body('Transfer-Encoding: chunked', "#{chunk * 4}0\r\n\r\n")).to start_with('HTTP/1.1 200')
    expect(request_body('Transfer-Encoding: chunked', "#{chunk * 4}1\r\nx\r\n0\r\n\r\n"))
      .to start_with('HTTP/1.1 413')
  end
end
