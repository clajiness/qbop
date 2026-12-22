require 'bundler/setup'
Bundler.require(:default)

require_relative '../support/database_helper'
require_relative '../../service/helpers'
require_relative '../../service/opnsense'
require_relative '../../service/qbit'
require_relative '../../jobs/qbop'

QbopSourceData = Struct.new(:current_port, :attempt_count, :changed, keyword_init: true) do
  def increment_attempt = self.attempt_count += 1
  def attempt = attempt_count
  def change = self.changed = true
  def change? = changed
  def reset_change = self.changed = false
  def reset_attempt = self.attempt_count = 0
  def set_current_port(port) = self.current_port = port
  def get_current_port = current_port
  def set_updated_at = true
  def updated? = true
  def set_same_port = true
end

RSpec.describe Qbop do # rubocop:disable Metrics/BlockLength
  let(:logger) { instance_double(Logger, info: nil, error: nil) }
  let(:job) do
    described_class.allocate.tap do |instance|
      instance.instance_variable_set(:@logger, logger)
      instance.instance_variable_set(:@port_source, instance_double(Service::Proton, name: 'proton'))
      instance.instance_variable_set(:@config, { required_attempts: 2 })
    end
  end

  before do
    SpecDatabase.reset!
  end

  def record_transition(port = 23_456)
    PortTransition.record_transition(
      previous_port: 12_345,
      new_port: port,
      opnsense_skipped: false,
      qbit_skipped: false
    )
  end

  def expect_opnsense_state(transition, source, status:, current_port:)
    actual = [transition.refresh.sync_status('opnsense'), source.get_current_port]
    expect(actual).to eq([status, current_port])
  end

  it 'lets only one worker run and releases ownership on exit' do
    started = Queue.new
    finish = Queue.new
    competitor = described_class.allocate
    allow(job).to receive(:initialize_dependencies)
    allow(job).to receive(:run_loop_iteration) do
      started << true
      finish.pop
      raise Sequel::DatabaseError, 'synthetic worker failure'
    end
    worker = Thread.new do
      job.perform
    rescue Sequel::DatabaseError
      :failed
    end
    Timeout.timeout(3) { started.pop }

    allow(competitor).to receive(:initialize_dependencies)
    allow(competitor).to receive(:log_startup)
    allow(competitor).to receive(:run_loop_iteration).and_throw(:stop, :started)
    expect(catch(:stop) { competitor.perform }).to be_nil
    expect(competitor).not_to have_received(:initialize_dependencies)

    finish << true
    expect(Timeout.timeout(3) { worker.value }).to eq(:failed)
    expect(catch(:stop) { competitor.perform }).to eq(:started)
  ensure
    worker&.kill&.join
  end

  it 'acquires Proton mappings through the default port source during a complete job iteration' do
    %w[proton opnsense qbit].each { |name| Source.create(name: name).seed_tables }
    helpers = Service::Helpers.new
    config = helpers.env_variables.merge(opnsense_skip: 'true', qbit_skip: 'true')
    allow(helpers).to receive_messages(env_variables: config, logger_instance: logger)
    allow(Service::Helpers).to receive(:new).and_return(helpers)
    status = instance_double(Process::Status, success?: true)
    %w[udp tcp].each do |protocol|
      allow(Open3).to receive(:capture3)
        .with('timeout', [config[:loop_freq] - 5, 5].max.to_s,
              'natpmpc', '-a', '1', '0', protocol, '60', '-g', config[:proton_gateway])
        .and_return(["Mapped public port 23456 protocol #{protocol.upcase}", '', status])
    end
    allow(job).to receive(:sleep)

    job.send(:initialize_dependencies)
    job.send(:run_loop_iteration)

    expect(Source[name: 'proton'].get_current_port).to eq(23_456)
    expect(Source[name: 'proton'].get_last_checked).not_to be_nil
    expect(PortTransition.first.new_port).to eq(23_456)
    expect(PortTransition.first.opnsense_skipped).to eq(true)
    expect(PortTransition.first.qbit_skipped).to eq(true)
    expect(logger).to have_received(:info).with('Proton returned the new forwarded port 23456')
    expect(logger).to have_received(:info).with('OPNsense check skipped')
    expect(logger).to have_received(:info).with('qBit check skipped')
    expect(job).to have_received(:sleep).with(config[:loop_freq])
  end

  it 'rejects invalid forwarded ports' do
    source_data = QbopSourceData.new(current_port: 1111, attempt_count: 0, changed: false)

    expect(job.send(:sync_target_port, source_data, 1111, nil, 'qBit')).to eq(false)
    expect(source_data.attempt).to eq(0)
  end

  it 'waits for the configured number of mismatched attempts before changing' do
    source_data = QbopSourceData.new(current_port: 1111, attempt_count: 0, changed: false)

    expect(job.send(:sync_target_port, source_data, 1111, 2222, 'qBit')).to eq(false)
    expect(source_data.attempt).to eq(1)

    expect(job.send(:sync_target_port, source_data, 1111, 2222, 'qBit')).to eq(true)
    expect(source_data.change?).to eq(true)
  end

  it 'resets attempts and change state when ports match' do
    source_data = QbopSourceData.new(current_port: 2222, attempt_count: 2, changed: true)

    expect(job.send(:sync_target_port, source_data, 2222, 2222, 'qBit')).to eq(false)
    expect(source_data.attempt).to eq(0)
    expect(source_data.change?).to eq(false)
  end

  it 'records a port transition with integration skip state' do
    helpers = instance_double(Service::Helpers)
    allow(helpers).to receive(:true?) { |value| value == 'true' }
    job.instance_variable_set(:@helpers, helpers)
    job.instance_variable_set(:@config, { opnsense_skip: 'false', qbit_skip: 'true' })

    job.send(:record_port_transition, 12_345, 23_456)

    transition = PortTransition.first
    expect(transition.previous_port).to eq(12_345)
    expect(transition.new_port).to eq(23_456)
    expect(transition.opnsense_skipped).to eq(false)
    expect(transition.qbit_skipped).to eq(true)
  end

  it 'records only new Proton port assignments' do
    source = Source.create(name: 'proton')
    source.seed_tables
    helpers = Service::Helpers.new
    port_source = instance_double(Service::Proton, name: 'proton', current_port: 23_456)
    job.instance_variable_set(:@helpers, helpers)
    job.instance_variable_set(:@config, { proton_gateway: '10.2.0.1', opnsense_skip: 'false', qbit_skip: 'false' })
    job.instance_variable_set(:@port_source, port_source)
    job.instance_variable_set(:@port_data, source)

    2.times { job.send(:handle_port_forwarding) }

    expect(PortTransition.count).to eq(1)
    expect(PortTransition.first.previous_port).to be_nil
    expect(PortTransition.first.new_port).to eq(23_456)
  end

  it 'does not update Proton state when either NAT-PMP mapping is invalid' do
    source = Source.create(name: 'proton').tap(&:seed_tables)
    source.set_current_port(12_345)
    port_source = instance_double(Service::Proton, name: 'proton')
    allow(port_source).to receive(:current_port)
      .and_raise(Service::Proton::MappingError.safe('TCP NAT-PMP command failed'))
    job.instance_variable_set(:@config, { proton_gateway: '10.2.0.1' })
    job.instance_variable_set(:@port_source, port_source)
    job.instance_variable_set(:@port_data, source)

    expect(job.send(:handle_port_forwarding)).to be_nil
    expect(source.get_current_port).to eq(12_345)
    expect(source.get_last_checked).to be_nil
    expect(PortTransition.count).to eq(0)
    expect(logger).to have_received(:error).with('Proton has returned an error:')
    expect(logger).to have_received(:error).with('TCP NAT-PMP command failed')
  end

  it 'preserves missing-port logging and state when the source returns nil' do
    source = Source.create(name: 'proton').tap(&:seed_tables)
    source.set_current_port(12_345)
    job.instance_variable_set(:@port_source, instance_double(Service::Proton, name: 'proton', current_port: nil))
    job.instance_variable_set(:@port_data, source)

    expect(job.send(:handle_port_forwarding)).to be_nil
    expect(source.get_current_port).to eq(12_345)
    expect(source.get_last_checked).to be_nil
    expect(PortTransition.count).to eq(0)
    expect(logger).to have_received(:error).with("Proton didn't return a forwarded port.")
  end

  it 'publishes each committed stage of a Proton to downstream synchronization' do
    %w[proton opnsense qbit].each do |name|
      source = Source.create(name: name)
      source.seed_tables
      job.instance_variable_set(name == 'proton' ? :@port_data : :"@#{name}_data", source)
    end
    job.instance_variable_set(:@helpers, Service::Helpers.new)
    job.instance_variable_set(:@port_source, instance_double(Service::Proton, name: 'proton', current_port: 23_456))
    apply_response = double(status: 200, body: '{"status":"ok"}')
    opnsense = double(set_alias_value: nil, apply_changes: apply_response, get_alias_value: 23_456)
    job.instance_variable_set(:@opnsense, opnsense)
    job.instance_variable_set(:@qbit, double(qbt_app_set_preferences: double(status: 200)))
    subscriber = Framework::Events.subscribe

    job.send(:handle_port_forwarding)
    expect(subscriber.take(timeout: 0)).to contain_exactly(:status_changed, :history_changed)
    expect(PortTransition.first.sync_status('opnsense')).to eq('pending')
    expect(PortTransition.first.sync_status('qbit')).to eq('pending')

    job.send(:update_opnsense_alias, 23_456, 'alias-uuid')
    expect(subscriber.take(timeout: 0)).to contain_exactly(:status_changed, :history_changed)
    expect(PortTransition.first.sync_status('opnsense')).to eq('synced')
    expect(PortTransition.first.sync_status('qbit')).to eq('pending')

    job.send(:update_qbit_port, 23_456)
    expect(subscriber.take(timeout: 0)).to contain_exactly(:status_changed, :history_changed)
    expect(PortTransition.first.sync_status('qbit')).to eq('synced')
  ensure
    Framework::Events.unsubscribe(subscriber) if subscriber
  end

  it 'rolls back source history and stats together and retries with fresh cached state' do
    source = Source.create(name: 'proton').tap(&:seed_tables)
    source.set_current_port(12_345)
    job.instance_variable_set(:@port_data, source)
    job.instance_variable_set(:@helpers, Service::Helpers.new)
    allow(job.instance_variable_get(:@port_source)).to receive(:current_port) do
      expect(DB.in_transaction?).to be(false)
      23_456
    end
    subscriber = Framework::Events.subscribe
    allow(source).to receive(:set_updated_at).and_raise(Sequel::DatabaseError)

    expect(job.send(:handle_port_forwarding)).to be_nil
    expect(PortTransition.count).to eq(0)
    expect(source.get_last_checked).to be_nil
    expect(source.get_current_port).to eq(12_345)
    expect(subscriber.take(timeout: 0)).to be_empty

    allow(source).to receive(:set_updated_at).and_call_original
    expect(job.send(:handle_port_forwarding)).to eq(23_456)
    expect(PortTransition.first.values).to include(previous_port: 12_345, new_port: 23_456)
    expect(source.get_current_port).to eq(23_456)
    expect(subscriber.take(timeout: 0)).to contain_exactly(:status_changed, :history_changed)
  ensure
    Framework::Events.unsubscribe(subscriber) if subscriber
  end

  it 'rolls back qBittorrent completion and publishes only the reconciled commit' do # rubocop:disable Metrics/BlockLength
    transition = record_transition
    source = Source.create(name: 'qbit').tap(&:seed_tables)
    source.set_current_port(12_345)
    source.increment_attempt
    source.change
    qbit = instance_double(Service::Qbit, qbt_app_preferences: 23_456)
    allow(qbit).to receive(:qbt_app_set_preferences) do
      expect(DB.in_transaction?).to be(false)
      double(status: 200)
    end
    job.instance_variable_set(:@qbit, qbit)
    job.instance_variable_set(:@qbit_data, source)
    job.instance_variable_set(:@helpers, Service::Helpers.new)
    subscriber = Framework::Events.subscribe
    allow(PortTransition).to receive(:mark_synced).and_raise(Sequel::DatabaseError)

    expect { job.send(:update_qbit_port, 23_456) }.to raise_error(Sequel::DatabaseError)
    expect(transition.refresh.sync_status('qbit')).to eq('pending')
    expect(source.get_current_port).to eq(12_345)
    expect(source.attempt).to eq(1)
    expect(source).to be_change
    expect(subscriber.take(timeout: 0)).to be_empty

    allow(PortTransition).to receive(:mark_synced).and_call_original
    job.send(:handle_qbit, 23_456)
    expect(transition.refresh.sync_status('qbit')).to eq('synced')
    expect(source.get_current_port).to eq(23_456)
    expect(qbit).to have_received(:qbt_app_set_preferences).once
    expect(subscriber.take(timeout: 0)).to contain_exactly(:status_changed, :history_changed)
  ensure
    Framework::Events.unsubscribe(subscriber) if subscriber
  end

  it 'publishes synchronization write failures and recovery' do
    source = Source.create(name: 'qbit')
    source.seed_tables
    record_transition
    job.instance_variable_set(:@qbit_data, source)
    qbit = double
    allow(qbit).to receive(:qbt_app_set_preferences).and_return(double(status: 500), double(status: 200))
    job.instance_variable_set(:@qbit, qbit)
    subscriber = Framework::Events.subscribe

    job.send(:update_qbit_port, 23_456)
    expect(subscriber.take(timeout: 0)).to contain_exactly(:status_changed, :history_changed)
    expect(PortTransition.first.sync_status('qbit')).to eq('error')

    job.send(:update_qbit_port, 23_456)
    expect(subscriber.take(timeout: 0)).to contain_exactly(:status_changed, :history_changed)
    expect(PortTransition.first.sync_status('qbit')).to eq('synced')
  ensure
    Framework::Events.unsubscribe(subscriber) if subscriber
  end

  it 'uses an existing Proton port as the first transition baseline after an upgrade' do
    source = Source.create(name: 'proton')
    source.seed_tables
    source.set_current_port(12_345)
    helpers = Service::Helpers.new
    port_source = instance_double(Service::Proton, name: 'proton')
    allow(port_source).to receive(:current_port).and_return(12_345, 23_456, 23_456)
    job.instance_variable_set(:@helpers, helpers)
    job.instance_variable_set(:@config, { proton_gateway: '10.2.0.1', opnsense_skip: 'false', qbit_skip: 'false' })
    job.instance_variable_set(:@port_source, port_source)
    job.instance_variable_set(:@port_data, source)

    job.send(:handle_port_forwarding)

    expect(PortTransition.count).to eq(0)
    expect(source.get_current_port).to eq(12_345)

    job.send(:handle_port_forwarding)

    expect(PortTransition.count).to eq(1)
    expect(PortTransition.first.previous_port).to eq(12_345)
    expect(PortTransition.first.new_port).to eq(23_456)
    expect(source.get_current_port).to eq(23_456)

    job.send(:handle_port_forwarding)

    expect(PortTransition.count).to eq(1)
    expect(source.get_current_port).to eq(23_456)
  end

  it 'marks matching targets as synchronized' do
    source = Source.create(name: 'qbit')
    source.seed_tables
    source.set_current_port(23_456)
    transition = PortTransition.record_transition(
      previous_port: 12_345,
      new_port: 23_456,
      opnsense_skipped: false,
      qbit_skipped: false
    )

    result = job.send(:sync_target_port, source, 23_456, 23_456, 'qBit', 'qbit')

    expect(result).to eq(false)
    expect(transition.refresh.qbit_synced_at).to be_a(Time)
  end

  it 'marks qBit transitions as synchronized after a successful update' do
    source = Source.create(name: 'qbit')
    source.seed_tables
    transition = PortTransition.record_transition(
      previous_port: 12_345,
      new_port: 23_456,
      opnsense_skipped: false,
      qbit_skipped: false
    )
    qbit = double(qbt_app_set_preferences: double(status: 200))
    job.instance_variable_set(:@qbit, qbit)
    job.instance_variable_set(:@qbit_data, source)

    job.send(:update_qbit_port, 23_456)

    expect(source.get_current_port).to eq(23_456)
    expect(transition.refresh.qbit_synced_at).to be_a(Time)
    expect(transition.sync_status('qbit')).to eq('synced')
  end

  it 'marks OPNsense transitions as synchronized after changes are applied' do
    source = Source.create(name: 'opnsense')
    source.seed_tables
    transition = PortTransition.record_transition(
      previous_port: 12_345,
      new_port: 23_456,
      opnsense_skipped: false,
      qbit_skipped: false
    )
    opnsense = double(
      set_alias_value: nil,
      apply_changes: double(status: 200, body: '{"status":"ok"}'),
      get_alias_value: 23_456
    )
    job.instance_variable_set(:@opnsense, opnsense)
    job.instance_variable_set(:@opnsense_data, source)

    job.send(:update_opnsense_alias, 23_456, 'alias-uuid')

    expect(source.get_current_port).to eq(23_456)
    expect(transition.refresh.opnsense_synced_at).to be_a(Time)
    expect(transition.sync_status('opnsense')).to eq('synced')
  end

  it 'records a qBit write failure without affecting a successful OPNsense result' do
    transition = record_transition
    qbit_source = Source.create(name: 'qbit')
    qbit_source.seed_tables
    opnsense_source = Source.create(name: 'opnsense')
    opnsense_source.seed_tables
    job.instance_variable_set(:@qbit, double(qbt_app_set_preferences: double(status: 500)))
    job.instance_variable_set(:@qbit_data, qbit_source)
    apply_response = double(status: 200, body: '{"status":"ok"}')
    opnsense = double(set_alias_value: nil, apply_changes: apply_response, get_alias_value: 23_456)
    job.instance_variable_set(:@opnsense, opnsense)
    job.instance_variable_set(:@opnsense_data, opnsense_source)

    job.send(:update_qbit_port, 23_456)
    job.send(:update_opnsense_alias, 23_456, 'alias-uuid')

    expect(transition.refresh.sync_status('qbit')).to eq('error')
    expect(transition.sync_status('opnsense')).to eq('synced')
    expect(transition.qbit_synced_at).to be_nil
    expect(transition.opnsense_error_at).to be_nil
  end

  it 'records an OPNsense error and skips apply when the alias update is rejected' do
    transition = record_transition
    opnsense = double
    allow(opnsense).to receive(:set_alias_value)
      .and_raise(Service::Opnsense::AliasUpdateError, 'opnsense rejected the alias update: failed')
    expect(opnsense).not_to receive(:apply_changes)
    job.instance_variable_set(:@opnsense, opnsense)
    job.instance_variable_set(:@opnsense_data, Source.create(name: 'opnsense').tap(&:seed_tables))

    expect { job.send(:update_opnsense_alias, 23_456, 'alias-uuid') }
      .to raise_error(Service::Opnsense::AliasUpdateError)

    expect(transition.refresh.sync_status('opnsense')).to eq('error')
    expect(transition.opnsense_synced_at).to be_nil
  end

  it 'records an OPNsense error when the apply response is unsuccessful' do
    transition = record_transition
    opnsense_source = Source.create(name: 'opnsense')
    opnsense_source.seed_tables
    opnsense = double(set_alias_value: nil, apply_changes: double(status: 500))
    expect(opnsense).not_to receive(:get_alias_value)
    job.instance_variable_set(:@opnsense, opnsense)
    job.instance_variable_set(:@opnsense_data, opnsense_source)

    expect { job.send(:update_opnsense_alias, 23_456, 'alias-uuid') }
      .to raise_error(Service::IntegrationError, 'OPNsense alias apply failed: HTTP 500')

    expect(transition.refresh.sync_status('opnsense')).to eq('error')
    expect(transition.opnsense_synced_at).to be_nil
    expect(transition.qbit_error_at).to be_nil
  end

  it 'retries OPNsense apply after a saved alias is followed by an apply failure' do # rubocop:disable Metrics/BlockLength
    transition = record_transition
    opnsense_source = Source.create(name: 'opnsense').tap(&:seed_tables)
    opnsense_source.set_current_port(12_345)
    opnsense = double
    allow(opnsense).to receive(:get_alias_uuid).and_return('alias-uuid')
    allow(opnsense).to receive(:get_alias_value).and_return(12_345, 23_456, 23_456)
    allow(opnsense).to receive(:set_alias_value)
    allow(opnsense).to receive(:apply_changes).and_return(
      double(status: 500),
      double(status: 500),
      double(status: 200, body: '{"status":"ok"}')
    )
    job.instance_variable_set(:@helpers, instance_double(Service::Helpers, true?: false))
    job.instance_variable_set(:@config, { opnsense_skip: false, required_attempts: 1 })
    job.instance_variable_set(:@opnsense, opnsense)
    job.instance_variable_set(:@opnsense_data, opnsense_source)

    job.send(:handle_opnsense, 23_456)
    expect_opnsense_state(transition, opnsense_source, status: 'error', current_port: 12_345)

    job.send(:handle_opnsense, 23_456)
    expect_opnsense_state(transition, opnsense_source, status: 'error', current_port: 12_345)

    job.send(:handle_opnsense, 23_456)
    expect(opnsense).to have_received(:apply_changes).twice

    job.send(:handle_opnsense, 23_456)
    expect_opnsense_state(transition, opnsense_source, status: 'synced', current_port: 23_456)
    expect(transition.opnsense_error_at).to be_nil
    expect(opnsense).to have_received(:set_alias_value).once
    expect(opnsense).to have_received(:apply_changes).exactly(3).times
  end

  it 'updates OPNsense current port after applying a matching alias with unknown applied state' do
    transition = record_transition
    opnsense_source = Source.create(name: 'opnsense').tap(&:seed_tables)
    opnsense_source.set_current_port(12_345)
    response = double(status: 200, body: '{"status":"ok"}')
    opnsense = double(get_alias_uuid: 'alias-uuid', get_alias_value: 23_456, apply_changes: response)
    job.instance_variable_set(:@helpers, instance_double(Service::Helpers, true?: false))
    job.instance_variable_set(:@config, { opnsense_skip: false, required_attempts: 1 })
    job.instance_variable_set(:@opnsense, opnsense)
    job.instance_variable_set(:@opnsense_data, opnsense_source)

    job.send(:handle_opnsense, 23_456)

    expect(opnsense).to have_received(:apply_changes).once
    expect_opnsense_state(transition, opnsense_source, status: 'synced', current_port: 23_456)
  end

  it 'allows a matching qBit read to recover after a failed single-step write' do
    transition = record_transition
    helpers = instance_double(Service::Helpers, true?: false)
    qbit_source = Source.create(name: 'qbit').tap(&:seed_tables)
    qbit = double
    allow(qbit).to receive(:qbt_app_preferences).and_return(12_345, 23_456)
    allow(qbit).to receive(:qbt_app_set_preferences).and_return(double(status: 500))
    job.instance_variable_set(:@helpers, helpers)
    job.instance_variable_set(:@config, { qbit_skip: false, required_attempts: 1 })
    job.instance_variable_set(:@qbit, qbit)
    job.instance_variable_set(:@qbit_data, qbit_source)

    job.send(:handle_qbit, 23_456)
    expect(transition.refresh.sync_status('qbit')).to eq('error')

    job.send(:handle_qbit, 23_456)
    expect(transition.refresh.sync_status('qbit')).to eq('synced')
    expect(transition.qbit_error_at).to be_nil
    expect(qbit).to have_received(:qbt_app_set_preferences).once
  end

  it 'records exceptions raised by synchronization writes and reraises them for existing logging' do
    transition = record_transition
    qbit = double
    allow(qbit).to receive(:qbt_app_set_preferences).and_raise(Faraday::Error)
    job.instance_variable_set(:@qbit, qbit)

    expect { job.send(:update_qbit_port, 23_456) }.to raise_error(Faraday::Error)

    opnsense = double
    allow(opnsense).to receive(:set_alias_value).and_raise(Faraday::Error)
    job.instance_variable_set(:@opnsense, opnsense)
    job.instance_variable_set(:@opnsense_data, Source.create(name: 'opnsense').tap(&:seed_tables))

    expect { job.send(:update_opnsense_alias, 23_456, 'alias-uuid') }.to raise_error(Faraday::Error)
    expect(transition.refresh.sync_status('qbit')).to eq('error')
    expect(transition.sync_status('opnsense')).to eq('error')
  end

  it 'does not record qBit read failures as synchronization errors' do
    transition = record_transition
    helpers = instance_double(Service::Helpers, true?: false)
    qbit_source = Source.create(name: 'qbit')
    qbit_source.seed_tables
    qbit = double
    allow(qbit).to receive(:qbt_app_preferences).and_raise(Faraday::Error)
    job.instance_variable_set(:@helpers, helpers)
    job.instance_variable_set(:@config, { qbit_skip: false, required_attempts: 2 })
    job.instance_variable_set(:@qbit, qbit)
    job.instance_variable_set(:@qbit_data, qbit_source)

    job.send(:handle_qbit, 23_456)

    expect(transition.refresh.sync_status('qbit')).to eq('pending')
  end

  it 'does not record OPNsense read failures as synchronization errors' do
    transition = record_transition
    helpers = instance_double(Service::Helpers, true?: false)
    opnsense_source = Source.create(name: 'opnsense')
    opnsense_source.seed_tables
    opnsense = double
    allow(opnsense).to receive(:get_alias_uuid).and_raise(Faraday::Error)
    job.instance_variable_set(:@helpers, helpers)
    job.instance_variable_set(:@config, { opnsense_skip: false, required_attempts: 2 })
    job.instance_variable_set(:@opnsense, opnsense)
    job.instance_variable_set(:@opnsense_data, opnsense_source)

    job.send(:handle_opnsense, 23_456)

    expect(transition.refresh.sync_status('opnsense')).to eq('pending')
  end
end
