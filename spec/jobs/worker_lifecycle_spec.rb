require 'bundler/setup'
Bundler.require(:default)
require 'timeout'
require 'tmpdir'
require 'webmock/rspec'

require_relative '../support/database_helper'
require_relative '../../service/helpers'
require_relative '../../service/opnsense'
require_relative '../../service/qbit'
require_relative '../../service/seed'
require_relative '../../jobs/qbop'

RSpec.describe 'Synchronization worker lifecycle' do # rubocop:disable Metrics/BlockLength
  let(:lifecycle) { Framework::Lifecycle.new }
  let(:health) { Service::SynchronizationHealth.new }
  let(:logger) { instance_double(Logger, info: nil, error: nil) }
  let(:source) { instance_double(Service::Proton, name: 'proton', current_port: 23_456) }
  let(:opnsense) { instance_double(Service::Opnsense) }
  let(:qbit) { instance_double(Service::Qbit) }
  let(:helpers) { Service::Helpers.new }
  let(:job) { Qbop.new }
  let(:config) do
    helpers.env_variables.merge(port_source: 'proton', loop_freq: 45, required_attempts: 1,
                                opnsense_skip: 'true', qbit_skip: 'true')
  end

  before do
    SpecDatabase.reset!
    Service::Seed.new
    settings = config
    stub_const('Framework::Events::INSTANCE', Framework::Events.new)
    stub_const('Framework::Lifecycle::INSTANCE', lifecycle)
    stub_const('Service::SynchronizationHealth::INSTANCE', health)
    allow(helpers).to receive_messages(env_variables: settings, logger_instance: logger)
    allow(Service::Helpers).to receive(:new).and_return(helpers)
    allow(Service::PortSource).to receive(:build).and_return(source)
    allow(Service::Opnsense).to receive(:new).and_return(opnsense)
    allow(Service::Qbit).to receive(:new).and_return(qbit)
  end

  after do
    lifecycle.shutdown
    @worker&.kill&.join if @worker&.alive?
  end

  def take(queue)
    Timeout.timeout(3) { queue.pop }
  end

  def join_worker
    Timeout.timeout(3) { @worker.value }
  end

  def runtime_config
    Service::SynchronizationConfiguration.from_config(config)
  end

  it 'recovers from a transient bootstrap failure and an exception outside integration polling' do # rubocop:disable Metrics/BlockLength
    now = 100
    deadlines = []
    states = []
    allow(Framework::Lifecycle).to receive(:clock) { now }
    allow(SuckerPunch).to receive(:logger).and_return(logger)
    allow(job).to receive(:initialize_dependencies).and_wrap_original do |original|
      raise Sequel::DatabaseError, 'private connection details' if now == 100

      original.call
    end
    allow(job).to receive(:run_loop_iteration).and_wrap_original do |original, started_at|
      raise 'private poll failure' if started_at == 105

      now += 4
      original.call(started_at)
    end
    allow(lifecycle).to receive(:wait_until) do |deadline|
      deadlines << deadline
      states << health.status(runtime_config)
      now = deadline
      lifecycle.shutdown if deadlines.length == 3
    end

    job.perform

    expect(deadlines).to eq([105, 110, 155])
    expect(states.map(&:first)).to eq(%i[retrying retrying running])
    expect(states.last.last).to include('protonvpn' => 200)
    expect(Source[name: 'proton'].get_current_port).to eq(23_456)
    expect(logger).to have_received(:error).with(/startup failed; retrying.*unexpected integration failure/)
    expect(logger).to have_received(:error).with(/poll failed; retrying.*unexpected integration failure/)
  end

  it 'logs a configuration failure, exits without retrying, and reports unavailable' do
    config[:port_source] = 'invalid'
    allow(Service::PortSource).to receive(:build).and_call_original
    expect(lifecycle).not_to receive(:wait_until)
    expect(job).not_to receive(:run_loop_iteration)

    job.perform

    expect(health.status(runtime_config).first).to eq(:configuration_error)
    expect(logger).to have_received(:error).with(/startup configuration error.*PORT_SOURCE must be proton or gluetun/)
  end

  it 'retries an unexpected Gluetun constructor error without disclosing its details' do
    now = 100
    attempts = 0
    deadlines = []
    config.merge!(port_source: 'gluetun', gluetun_addr: 'http://gluetun.test')
    allow(Service::PortSource).to receive(:build).and_call_original
    stub_request(:get, 'http://gluetun.test/v1/portforward').to_return(body: '{"port":23456}')
    allow(Framework::Lifecycle).to receive(:clock) { now }
    allow(Faraday).to receive(:new).and_wrap_original do |original, *args, **options, &block|
      attempts += 1
      raise IOError, 'private constructor information' if attempts == 1

      original.call(*args, **options, &block)
    end
    allow(lifecycle).to receive(:wait_until) do |deadline|
      deadlines << deadline
      now = deadline
      lifecycle.shutdown if deadlines.size == 2
    end

    job.perform

    expect(deadlines).to eq([105, 150])
    expect(attempts).to eq(2)
    expect(Source[name: 'gluetun'].get_current_port).to eq(23_456)
    expect(logger).to have_received(:error).with(/startup failed; retrying/).once
    expect(logger).not_to have_received(:error).with(/private constructor information/)
  end

  it 'renews Proton repeatedly without constructing disabled downstream clients' do
    allow(Service::Opnsense).to receive(:new).and_raise(IOError)
    allow(Service::Qbit).to receive(:new).and_raise(IOError)
    polls = 0
    allow(lifecycle).to receive(:wait_until) do
      polls += 1
      lifecycle.shutdown if polls == 3
    end

    job.perform

    expect(source).to have_received(:current_port).exactly(3).times
    expect(Service::Opnsense).not_to have_received(:new)
    expect(Service::Qbit).not_to have_received(:new)
  end

  { Service::Opnsense => 'opnsense', Service::Qbit => 'qbit' }.each do |client, target|
    it "retries enabled #{target} independently of Proton and the other target" do # rubocop:disable Metrics/BlockLength
      config.merge!(opnsense_skip: 'false', qbit_skip: 'false', opnsense_interface_addr: 'https://router.test')
      allow(opnsense).to receive_messages(get_alias_uuid: 'alias-id', get_alias_value: 23_456,
                                          apply_changes: double(status: 200, body: '{"status":"ok"}'))
      allow(qbit).to receive(:qbt_app_preferences).and_return(23_456)
      constructor = client == Service::Opnsense ? opnsense : qbit
      now = 100
      attempts = []
      processed = Queue.new
      allow(Framework::Lifecycle).to receive(:clock) { now }
      allow(client).to receive(:new) do
        attempts << now
        raise IOError, 'private constructor information' if attempts.size < 3

        constructor
      end
      allow(job).to receive(:reconcile_proton_port).and_wrap_original do |original, observation|
        original.call(observation)
        processed << true
      end
      job.send(:initialize_dependencies)
      expect(attempts).to be_empty
      job.send(:start_downstream_worker)

      [100, 101, 105, 106, 110].each do |tick|
        now = tick
        job.send(:poll_once, tick)
        take(processed)
        worker, checks = health.status(runtime_config)
        expect(worker).to eq(:running)
        expect(checks).to include('protonvpn' => 200, target => (tick == 110 ? 200 : 503))
        expect(checks.fetch(target == 'opnsense' ? 'qbit' : 'opnsense')).to eq(200)
      end

      expect(attempts).to eq([100, 105, 110])
      expect(source).to have_received(:current_port).exactly(5).times
      expect(logger).not_to have_received(:error).with(/private constructor information/)
    ensure
      job.instance_variable_get(:@proton_observations)&.close
      Timeout.timeout(3) { job.instance_variable_get(:@downstream_worker)&.join }
    end
  end

  [true, false].each do |enabled|
    it "isolates an invalid binding for #{enabled ? 'enabled' : 'disabled'} qBittorrent" do
      config.merge!(qbit_skip: (!enabled).to_s, qbit_addr: 'https://qbit.test')
      binding = Setting.create(name: 'integration_destination_qbit_addr', value: '["private binding data"]')
      settings = Service::Settings.new(environment: { 'QBIT_API_KEY' => 'test-key' })
      allow(helpers).to receive(:settings).and_return(settings)
      allow(helpers).to receive(:bind_integration!).and_call_original
      allow(Service::Qbit).to receive(:new).and_raise(IOError)

      proton_checks_at(100, 105, 110).each do |checks|
        expect(checks).to include('protonvpn' => 200, 'qbit' => (enabled ? 503 : 'skipped'))
      end

      expect(source).to have_received(:current_port).exactly(3).times
      expect(Service::Qbit).not_to have_received(:new)
      expect(binding.refresh.value).to eq('["private binding data"]')
      expect(helpers).to have_received(:bind_integration!).exactly(enabled ? 1 : 0).times
      diagnostic = /\[Proton poll #1\] Integration destination record is unreadable/
      expect(logger).to have_received(:error).with(diagnostic).exactly(enabled ? 1 : 0).times
      expect(logger).not_to have_received(:error).with(/private binding data/)
    end
  end

  it 'retries downstream capture failures at a bounded cadence without interrupting Proton' do
    config[:qbit_skip] = 'false'
    allow(helpers).to receive(:env_variables) do |keys:|
      raise IOError, 'private capture details' if keys.include?(:qbit_addr)

      config.slice(*keys).merge(script_version: 'test', commit_sha: 'test')
    end
    allow(qbit).to receive(:qbt_app_preferences).and_return(23_456)
    settings = Service::Settings.new
    allow(helpers).to receive(:settings).and_return(settings)
    attempts = []
    allow(settings).to receive(:integration_connection).and_wrap_original do |original, *args, **options|
      attempts << Framework::Lifecycle.clock
      raise IOError, 'private retry details' if attempts.size < 3

      original.call(*args, **options)
    end

    checks = proton_checks_at(100, 101, 105, 106, 110)

    expect(attempts).to eq([100, 105, 110])
    expect(source).to have_received(:current_port).exactly(5).times
    expect(checks.map { |check| check.fetch('protonvpn') }).to eq([200] * 5)
    expect(checks.map { |check| check.fetch('qbit') }).to eq([503, 503, 503, 503, 200])
    expect(logger).not_to have_received(:error).with(/private (capture|retry) details/)
  end

  it 'does not adopt updated destination settings while retrying a failed capture' do
    config[:qbit_skip] = 'false'
    allow(helpers).to receive(:bind_integration!).with(:qbit_addr, anything).and_raise(IOError)
    allow(helpers).to receive(:integration_connection).and_wrap_original do |original, *args, **options|
      Setting.create(name: 'qbit_addr', value: 'https://replacement.test')
      original.call(*args, **options)
    end

    checks = proton_checks_at(100, 105, 110)

    expect(checks).to all(include('protonvpn' => 200, 'qbit' => 503))
    expect(helpers).to have_received(:integration_connection).once
    expect(Service::Qbit).not_to have_received(:new)
  end

  it 'associates the current history after a delayed OPNsense capture of the startup revision' do
    delayed_opnsense_settings
    legacy = PortTransition.create(source_name: 'proton', new_port: 23_456, detected_at: Time.at(100))
    Source[name: 'opnsense'].set_pending_apply(23_456, [legacy.id])

    checks = proton_checks_at(100, 101, 105)

    expect(checks).to all(include('protonvpn' => 200))
    expect(checks.last.fetch('opnsense')).to eq(200)
    expect(PortTransition.latest_for_port(12_345, 'proton').sync_status('opnsense')).to eq('skipped')
    current = PortTransition.latest_for_port(23_456, 'proton')
    expect(current.sync_status('opnsense')).to eq('synced')
    target = Source[name: 'opnsense']
    expect(target.opnsense_acknowledged_port).to eq(23_456)
    expect(current.opnsense_target).to eq(target.counter.opnsense_target)
    expect(legacy.refresh.opnsense_target).to be_nil
    expect(legacy.sync_status('opnsense')).to eq('pending')
    expect(JSON.parse(target.counter.opnsense_inactive_pending_applies))
      .to include('unscoped_pending_apply' => [23_456, [legacy.id]])
  end

  it 'leaves history skipped when delayed OPNsense capture cannot establish the startup revision' do
    settings = delayed_opnsense_settings
    allow(settings).to receive(:integration_connection).and_wrap_original do |original, *args, **options|
      raise IOError if Framework::Lifecycle.clock < 105

      Setting.create(name: 'opnsense_alias_name', value: 'different_alias')
      original.call(*args, **options)
    end

    checks = proton_checks_at(100, 101, 105)

    expect(checks).to all(include('protonvpn' => 200, 'opnsense' => 503))
    expect(Service::Opnsense).not_to have_received(:new)
    current = PortTransition.latest_for_port(23_456, 'proton')
    expect(current.sync_status('opnsense')).to eq('skipped')
    verify_history_after_reconfigured_restart(settings, current)
  end

  def delayed_opnsense_settings # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
    config[:opnsense_skip] = 'false'
    allow(source).to receive(:current_port).and_return(12_345, 23_456, 23_456)
    settings = Service::Settings.new(environment: { 'OPN_INTERFACE_ADDR' => 'https://router.test' })
    allow(helpers).to receive(:settings).and_return(settings)
    allow(helpers).to receive(:env_variables) do |keys:|
      raise IOError if keys.include?(:opnsense_interface_addr)

      config.slice(*keys)
    end
    allow(settings).to receive(:integration_connection).and_wrap_original do |original, *args, **options|
      raise IOError if Framework::Lifecycle.clock < 105

      original.call(*args, **options)
    end
    allow(opnsense).to receive_messages(get_alias_uuid: 'alias-id', get_alias_value: 23_456,
                                        apply_changes: double(status: 200, body: '{"status":"ok"}'))
    settings
  end

  def verify_history_after_reconfigured_restart(settings, history) # rubocop:disable Metrics/AbcSize
    expect(history.opnsense_target).to start_with('startup:')
    before_restart = history.values.dup
    allow(helpers).to receive(:env_variables) do |keys:|
      config.merge(settings.integration_values(:opnsense_interface_addr), opnsense_skip: 'false').slice(*keys)
    end

    expect(proton_checks_at(110).last).to include('opnsense' => 200, 'protonvpn' => 200)
    expect(Source[name: 'opnsense'].opnsense_acknowledged_port).to eq(23_456)
    expect(history.refresh.values).to eq(before_restart)
  end

  def proton_checks_at(*ticks) # rubocop:disable Metrics/AbcSize
    now = ticks.first
    allow(Framework::Lifecycle).to receive(:clock) { now }
    job.send(:initialize_dependencies)
    job.instance_variable_set(:@proton_observations, queue = Queue.new)
    ticks.map do |tick|
      now = tick
      job.send(:poll_once, tick)
      job.send(:reconcile_proton_port, queue.pop(true))
      health.status(runtime_config).last
    end
  end

  context 'poll logs' do # rubocop:disable Metrics/BlockLength
    let(:logger) { Service::EventLogger.new(File.join(@log_directory, 'log', 'qbop.log')) }

    around do |example|
      Dir.mktmpdir do |directory|
        @log_directory = directory
        Dir.mkdir(File.join(directory, 'log'))
        example.run
      end
    end

    after { logger.close }

    def presented_logs(reverse)
      Dir.chdir(@log_directory) { helpers.log_lines_to_a(50, reverse).map(&:chomp) }
    end

    def expect_log_entries(*entries) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
      ascending = presented_logs(false)
      descending = presented_logs(true)
      expect(descending).to eq(ascending.reverse)
      format = /\A[IE], \[(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+) #\d+\]\s+(INFO|ERROR) -- : /
      logs = ascending.reject { |line| line.start_with?('# Logfile created') }
      expect(logs).to all(match(format))
      timestamps = logs.map { |line| line[format, 1] }
      expect(timestamps).to eq(timestamps.sort)
      # The startup entries precede the first dashed separator.
      expected = entries.map do |entry|
        severity = entry.match?(/has returned an error:|connection timed out/) ? 'ERROR' : 'INFO'
        "#{severity} -- : #{entry}"
      end
      expect(logs.drop(2).map { |line| line.split('] ', 2).last.strip }).to eq(expected)
    end

    it 'keeps Gluetun downstream errors and the wait message inside their poll' do
      config.merge!(port_source: 'gluetun', gluetun_addr: 'http://gluetun.test', qbit_skip: 'false')
      allow(Service::PortSource).to receive(:build).and_call_original
      stub_request(:get, 'http://gluetun.test/v1/portforward').to_return(body: '{"port":23456}')
      polls = 0
      allow(lifecycle).to receive(:wait_until) { lifecycle.shutdown if (polls += 1) == 2 }
      allow(qbit).to receive(:qbt_app_preferences).and_invoke(
        -> { raise Service::IntegrationError.safe('connection timed out') }, -> { 23_456 }
      )

      job.perform

      expect_log_entries(
        '---------- Gluetun poll #1 ----------',
        'Gluetun returned the new forwarded port 23456', 'OPNsense check skipped',
        'qBit has returned an error:', 'connection timed out', 'Next Gluetun poll in up to 45 seconds',
        '---------- Gluetun poll #2 ----------',
        'Gluetun returned the forwarded port 23456', 'OPNsense check skipped',
        'qBit port 23456 matches Gluetun forwarded port 23456', 'Next Gluetun poll in up to 45 seconds'
      )
    end

    it 'identifies delayed Proton downstream entries after the next renewal' do # rubocop:disable Metrics/BlockLength
      config[:opnsense_skip] = 'false'
      read_started = Queue.new
      finish_read = Queue.new
      reconciled = Queue.new
      now = 100
      allow(Framework::Lifecycle).to receive(:clock) { now }
      delayed_read = lambda do
        read_started << true
        take(finish_read)
        raise Service::IntegrationError.safe('connection timed out')
      end
      allow(opnsense).to receive(:get_alias_uuid).and_invoke(delayed_read, -> { 'alias-id' })
      allow(opnsense).to receive_messages(get_alias_value: 23_456,
                                          apply_changes: double(status: 200, body: '{"status":"ok"}'))
      allow(job).to receive(:reconcile_proton_port).and_wrap_original do |original, observation|
        original.call(observation)
        reconciled << true
      end
      allow(lifecycle).to receive(:wait_until) do |deadline|
        if now == 100
          take(read_started)
          now = deadline
        else
          finish_read << true
          2.times { take(reconciled) }
          lifecycle.shutdown
        end
      end

      job.perform

      expect_log_entries(
        '---------- Proton poll #1 ----------', 'Proton returned the new forwarded port 23456',
        'Next Proton poll in up to 45 seconds',
        '---------- Proton poll #2 ----------', 'Proton returned the forwarded port 23456',
        'Next Proton poll in up to 45 seconds',
        '[Proton poll #1] OPNsense has returned an error:',
        '[Proton poll #1] connection timed out',
        '[Proton poll #1] qBit check skipped',
        '[Proton poll #2] OPNsense acknowledged reconfigure and saved alias readback matched',
        '[Proton poll #2] qBit check skipped'
      )
    end
  end

  it 'keeps the configured monotonic cadence after success and leaves a gap after a slow failed renewal' do
    now = 100
    deadlines = []
    allow(Framework::Lifecycle).to receive(:clock) { now }
    # A long configured period cannot extend the Proton lease renewal interval.
    config[:loop_freq] = 900
    allow(source).to receive(:current_port) do
      if deadlines.empty?
        now += 9
        raise Service::Proton::MappingError.safe('TCP NAT-PMP command failed')
      end

      now += 3
      23_456
    end
    allow(lifecycle).to receive(:wait_until) do |deadline|
      deadlines << deadline
      now = deadline
      lifecycle.shutdown if deadlines.length == 2
    end

    job.perform

    expect(deadlines).to eq([110, 155])
    expect(source).to have_received(:current_port).twice
  end

  it 'renews through slow OPNsense reads and reconciles the latest port once' do # rubocop:disable Metrics/BlockLength
    config.merge!(opnsense_skip: 'false', qbit_skip: 'false')
    read_started = Queue.new
    allow_read = Queue.new
    deadlines = Queue.new
    resume_poll = Queue.new
    qbit_checked = Queue.new
    now = 0
    allow(Framework::Lifecycle).to receive(:clock) { now }
    allow(source).to receive(:current_port).and_return(23_456, 34_567, 45_678)
    allow(opnsense).to receive(:get_alias_uuid).and_return('alias-id')
    allow(opnsense).to receive(:get_alias_value) do
      unless @alias_read_started
        @alias_read_started = true
        read_started << true
        allow_read.pop
      end
      @saved_port || 12_345
    end
    allow(opnsense).to receive(:set_alias_value) { |port, _id| @saved_port = port }
    allow(opnsense).to receive(:apply_changes).and_return(double(status: 200, body: '{"status":"ok"}'))
    allow(qbit).to receive(:qbt_app_preferences) do
      qbit_checked << true
      45_678
    end
    allow(lifecycle).to receive(:wait_until) do |deadline|
      deadlines << deadline
      resume_poll.pop
    end

    @worker = Thread.new { job.perform }
    take(read_started)
    [45, 90].each do |deadline|
      expect(take(deadlines)).to eq(deadline)
      now = deadline
      resume_poll << true
    end
    expect(take(deadlines)).to eq(135)
    expect(Source[name: 'proton'].get_current_port).to eq(45_678)

    allow_read << true
    take(qbit_checked)
    lifecycle.shutdown
    resume_poll << true
    join_worker

    expect(opnsense).to have_received(:set_alias_value).with(45_678, 'alias-id').once
    expect(opnsense).to have_received(:set_alias_value).once
    expect(opnsense).to have_received(:apply_changes).once
    expect(Source[name: 'opnsense'].opnsense_acknowledged_port).to eq(45_678)
  ensure
    allow_read << true
    resume_poll << true
  end

  it 'renews the Proton lease while a slow alias reconfigure holds the OPNsense lock' do # rubocop:disable Metrics/BlockLength
    config.merge!(opnsense_skip: 'false', qbit_skip: 'false')
    apply_started = Queue.new
    finish_apply = Queue.new
    deadlines = Queue.new
    resume_poll = Queue.new
    qbit_checked = Queue.new
    now = 0
    allow(Framework::Lifecycle).to receive(:clock) { now }
    allow(opnsense).to receive(:get_alias_uuid).and_return('alias-id')
    allow(opnsense).to receive(:get_alias_value) do
      now = 10 if now.zero?
      23_456
    end
    allow(opnsense).to receive(:apply_changes) do
      apply_started << true
      finish_apply.pop
      double(status: 200, body: '{"status":"ok"}')
    end
    allow(qbit).to receive(:qbt_app_preferences) do
      qbit_checked << true
      23_456
    end
    allow(lifecycle).to receive(:wait_until) do |deadline|
      deadlines << deadline
      resume_poll.pop
    end

    @worker = Thread.new { job.perform }
    take(apply_started)
    expect(take(deadlines)).to eq(45)
    now = 45
    resume_poll << true
    expect(take(deadlines)).to eq(90)
    expect(source).to have_received(:current_port).twice
    expect(health.status(runtime_config).last).to include('protonvpn' => 200, 'opnsense' => 503)
    expect do
      Service::IntegrationSynchronization.exclusive(:opnsense_interface_addr) { nil }
    end.to raise_error(Service::IntegrationSynchronization::Busy)

    now = 65
    finish_apply << true
    take(qbit_checked)
    expect(health.status(runtime_config).last).to include('opnsense' => 200)
    expect(Source[name: 'opnsense'].opnsense_acknowledged_port).to eq(23_456)

    lifecycle.shutdown
    resume_poll << true
    join_worker
    expect(opnsense).to have_received(:apply_changes).once
  ensure
    finish_apply << true
    resume_poll << true
  end

  it 'discards a slow read from a superseded mapping when that port returns' do # rubocop:disable Metrics/BlockLength
    config[:qbit_skip] = 'false'
    read_started = Queue.new
    allow_read = Queue.new
    allow(qbit).to receive(:qbt_app_preferences) do
      if @first_read
        23_456
      else
        @first_read = true
        read_started << true
        allow_read.pop
        12_345
      end
    end
    allow(qbit).to receive(:qbt_app_set_preferences).and_return(double(status: 200))
    job.send(:initialize_dependencies)
    job.send(:start_downstream_worker)
    started_at = Framework::Lifecycle.clock
    job.send(:offer_proton_port, 23_456, started_at)
    take(read_started)
    job.send(:offer_proton_port, 34_567, started_at + 1)
    job.send(:offer_proton_port, 23_456, started_at + 2)
    job.instance_variable_get(:@proton_observations).close
    allow_read << true
    Timeout.timeout(3) { job.instance_variable_get(:@downstream_worker).join }

    expect(qbit).to have_received(:qbt_app_preferences).twice
    expect(qbit).not_to have_received(:qbt_app_set_preferences)
  ensure
    allow_read << true
    job.instance_variable_get(:@proton_observations)&.close
  end

  it 'clears downstream readiness at exit and restores it only after a fresh reconciliation' do # rubocop:disable Metrics/BlockLength
    config[:qbit_skip] = 'false'
    sleeping = Queue.new
    wake = Queue.new
    ready = Queue.new
    replacement_read = Queue.new
    finish_read = Queue.new
    allow(lifecycle).to receive(:wait_until) do |deadline|
      sleeping << deadline
      wake.pop
    end
    allow(health).to receive(:reconciled).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs)
      ready << true
    end
    allow(qbit).to receive(:qbt_app_preferences) do
      if @checked
        replacement_read << true
        finish_read.pop
      end
      @checked = true
      23_456
    end

    @worker = Thread.new { job.perform }
    take(sleeping)
    take(ready)
    first_worker = job.instance_variable_get(:@downstream_worker)
    expect(health.status(runtime_config).last).to include('qbit' => 200)
    Timeout.timeout(3) { first_worker.kill.join }
    expect(health.status(runtime_config).last).to include('protonvpn' => 200, 'qbit' => 503)

    wake << true
    take(sleeping)
    take(replacement_read)
    expect(job.instance_variable_get(:@downstream_worker)).not_to equal(first_worker)
    expect(health.status(runtime_config).last).to include('qbit' => 503)
    finish_read << true
    take(ready)
    expect(health.status(runtime_config).last).to include('qbit' => 200)
    lifecycle.shutdown
    wake << true
    join_worker
  ensure
    finish_read << true
    wake << true
  end

  it 'commits acknowledgment while a concurrent source observation waits outside SQLite' do # rubocop:disable Metrics/BlockLength
    Dir.mktmpdir do |dir|
      SpecDatabase.with_file_database(File.join(dir, 'synchronization.sqlite3')) do |db|
        Service::Seed.new
        job.send(:initialize_dependencies)
        verify_concurrent_commit(db)
      end
    end
  end

  def verify_concurrent_commit(db) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
    completion_read = Queue.new
    finish_commit = Queue.new
    source_write = Queue.new
    finish_poll = Queue.new
    job.instance_variable_set(:@opnsense, opnsense)
    target = job.instance_variable_get(:@opnsense_data)
    target.set_pending_apply(23_456, [])
    allow(opnsense).to receive(:apply_changes) do
      expect(db.in_transaction?).to be(false)
      double(status: 200, body: '{"status":"ok"}')
    end
    allow(opnsense).to receive(:get_alias_value) do
      expect(db.in_transaction?).to be(false)
      @readback_completed = true
      23_456
    end
    allow(target.counter).to receive(:refresh).and_wrap_original do |original|
      original.call.tap do
        if @readback_completed
          completion_read << true
          finish_commit.pop
        end
      end
    end
    allow(job.instance_variable_get(:@port_data)).to receive(:set_last_checked).and_wrap_original do |original|
      original.call
      source_write << true
      finish_poll.pop
    end

    apply = Thread.new { job.send(:apply_opnsense_changes, 23_456, 'alias-id') }
    take(completion_read)
    poll = Thread.new { job.send(:persist_port_observation, 34_567) }
    Timeout.timeout(3) { Thread.pass until poll.stop? }
    expect(source_write).to be_empty
    finish_commit << true
    Timeout.timeout(3) { apply.value }
    take(source_write)
    finish_poll << true
    Timeout.timeout(3) { poll.value }

    expect(Source[name: 'opnsense'].opnsense_acknowledged_port).to eq(23_456)
    expect(Source[name: 'proton'].get_current_port).to eq(34_567)
    expect(opnsense).to have_received(:apply_changes).once
  ensure
    finish_commit << true
    finish_poll << true
    [apply, poll].compact.each { |thread| thread.kill.join if thread.alive? }
  end

  it 'wakes an idle owner at shutdown and prevents a second worker from acquiring the lease' do
    sleeping = Queue.new
    allow(lifecycle).to receive(:wait_until).and_wrap_original do |original, deadline|
      sleeping << true
      original.call(deadline)
    end
    @worker = Thread.new { job.perform }
    take(sleeping)
    Qbop.new.perform
    expect(source).to have_received(:current_port).once

    lifecycle.shutdown
    join_worker

    expect(health.status(runtime_config).first).to eq(:stopping)
    expect(source).to have_received(:current_port).once
  end

  %i[save apply].each do |phase| # rubocop:disable Metrics/BlockLength
    it "drains an in-flight alias #{phase} and leaves durable intent after an uncertain apply" do # rubocop:disable Metrics/BlockLength
      config.merge!(opnsense_skip: 'false', qbit_skip: 'false', opnsense_interface_addr: 'https://router.test',
                    opnsense_alias_name: 'forwarded_port')
      operation_started = Queue.new
      finish_operation = Queue.new
      pause_operation = lambda do
        operation_started << true
        finish_operation.pop
      end
      now = 0
      allow(Framework::Lifecycle).to receive(:clock) { now }
      allow(opnsense).to receive_messages(get_alias_uuid: 'alias-id', get_alias_value: 12_345)
      allow(opnsense).to receive(:set_alias_value) { pause_operation.call if phase == :save }
      allow(opnsense).to receive(:apply_changes) do
        pause_operation.call if phase == :apply
        raise Faraday::TimeoutError
      end
      expect(qbit).not_to receive(:qbt_app_preferences)

      @worker = Thread.new { job.perform }
      take(operation_started)
      expect(Source[name: 'opnsense'].pending_apply_port).to eq(23_456)

      lifecycle.shutdown
      now = 100
      drain = Thread.new { lifecycle.wait_for_background }
      Timeout.timeout(3) { Thread.pass until drain.stop? }
      expect(drain).to be_alive
      finish_operation << true
      Timeout.timeout(3) { drain.value }
      join_worker

      counter = Source[name: 'opnsense']
      expect(counter.pending_apply_port).to eq(23_456)
      expect(counter.opnsense_acknowledged_port).to be_nil
      expect(PortTransition.first.sync_status('opnsense')).to eq('error')
      expect(opnsense).to have_received(:apply_changes).once
    ensure
      finish_operation << true
      drain&.kill&.join if drain&.alive?
    end
  end

  it 'wakes promptly at shutdown during the retry cooldown' do # rubocop:disable Metrics/BlockLength
    config.merge!(opnsense_skip: 'false', qbit_skip: 'false')
    qbit_checked = Queue.new
    first_wait = Queue.new
    second_wait = Queue.new
    resume_poll = Queue.new
    now = 0
    allow(Framework::Lifecycle).to receive(:clock) { now }
    allow(opnsense).to receive_messages(get_alias_uuid: 'alias-id', get_alias_value: 23_456)
    allow(opnsense).to receive(:apply_changes).and_raise(Faraday::TimeoutError)
    allow(qbit).to receive(:qbt_app_preferences) do
      qbit_checked << true
      23_456
    end
    allow(lifecycle).to receive(:wait_until).and_wrap_original do |original, deadline|
      if deadline == 45
        first_wait << true
        resume_poll.pop
      else
        second_wait << deadline
        original.call(deadline)
      end
    end

    @worker = Thread.new { job.perform }
    take(first_wait)
    take(qbit_checked)
    now = 45
    resume_poll << true
    expect(take(second_wait)).to eq(90)
    take(qbit_checked)
    expect(opnsense).to have_received(:get_alias_value).twice
    expect(health.status(runtime_config).last).to include('opnsense' => 503, 'qbit' => 200)

    lifecycle.shutdown
    Timeout.timeout(3) { lifecycle.wait_for_background }
    join_worker

    expect(opnsense).to have_received(:apply_changes).once
    expect(source).to have_received(:current_port).twice
    expect(Source[name: 'opnsense'].pending_apply_port).to eq(23_456)
  ensure
    resume_poll << true
  end
end
