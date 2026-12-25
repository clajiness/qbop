require 'bundler/setup'
require 'puma'
require 'puma/configuration'
require 'puma/server'
require 'socket'
require 'timeout'
require_relative '../../framework/event_stream'
require_relative '../../framework/lifecycle'

RSpec.describe 'Puma live-update runtime' do # rubocop:disable Metrics/BlockLength
  let(:configuration) { Puma::Configuration.new.tap(&:load).tap(&:clamp) }

  it 'keeps single-process capacity and budgets that fit inside the Compose stop grace' do
    expect(configuration.options[:workers]).to eq(0)
    expect(configuration.options[:max_threads]).to be > Framework::Events::MAX_SUBSCRIBERS
    expect(configuration.options[:force_shutdown_after]).to eq(Framework::Lifecycle::HTTP_GRACE)
    expect(Framework::Lifecycle::BACKGROUND_GRACE).to be < Framework::Lifecycle::HTTP_GRACE
    expect(File.read('docker-compose/docker-compose.yml')).to include('stop_grace_period: 16m')
  end

  %i[stop begin_restart].each do |shutdown| # rubocop:disable Metrics/BlockLength
    it "closes an active event stream before Puma drains requests on #{shutdown}" do
      stub_const('Framework::Events::INSTANCE', Framework::Events.new)
      stub_const('Framework::Lifecycle::INSTANCE', Framework::Lifecycle.new)
      app = lambda do |_env|
        stream = Framework::EventStream.new(Framework::Events.subscribe, heartbeat: 3600)
        [200, { 'content-type' => 'text/event-stream' }, stream]
      end
      server = Puma::Server.new(app, configuration.events, configuration.options)
      server.add_tcp_listener('127.0.0.1', 0)
      thread = server.run

      Timeout.timeout(3) do
        TCPSocket.open('127.0.0.1', server.connected_ports.first) do |socket|
          socket.write("GET /events HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
          response = +''
          response << socket.readpartial(1024) until response.include?('event: refresh')
          server.public_send(shutdown)
          socket.read
          thread.join
        end
      end

      expect(Framework::Lifecycle::INSTANCE).to be_stopping
      expect(Framework::Events.subscribe).to be_nil
    ensure
      Framework::Events.shutdown
      server&.stop(true)
      server&.binder&.close_listeners
    end
  end
end
