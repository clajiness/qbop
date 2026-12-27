require 'bundler/setup'
Bundler.require(:default)
require 'tmpdir'

require_relative '../support/database_helper'
require_relative '../../service/helpers'
require_relative '../../service/opnsense'
require_relative '../../service/qbit'
require_relative '../../jobs/qbop'

# rubocop:disable Metrics/BlockLength
RSpec.describe 'OPNsense pending apply persistence' do
  let(:logger) { instance_double(Logger, info: nil, error: nil) }
  let(:opnsense) { instance_double(Service::Opnsense, get_alias_uuid: 'alias-uuid') }

  before do
    SpecDatabase.reset!
    %w[proton gluetun opnsense qbit].each do |name|
      Source.create(name: name).tap(&:seed_tables).set_current_port(12_345)
    end
    @clock = 0
    allow(Framework::Lifecycle).to receive(:clock) { @clock }
    @alias_port = 12_345
    @running_port = @alias_port
    @apply_statuses = [500, 500, 200]
    @applied_ports = []
    allow(opnsense).to receive(:get_alias_value) { @alias_port }
    allow(opnsense).to receive(:set_alias_value) { |port, _uuid| @alias_port = port }
    allow(opnsense).to receive(:apply_changes) do
      @applied_ports << @alias_port
      status = @apply_statuses.shift || 200
      @running_port = @alias_port if status == 200
      double(status:, body: '{"status":"ok"}')
    end
    allow(Service::Opnsense).to receive(:new).and_return(opnsense)
    allow(Service::Qbit).to receive(:new).and_return(instance_double(Service::Qbit))
  end

  # rubocop:disable Metrics/AbcSize
  def new_job(source_name, port = 23_456, required_attempts: 1, address: 'https://firewall.test',
              alias_name: 'vpn_port')
    helpers = Service::Helpers.new
    config = helpers.env_variables.merge(port_source: source_name, opnsense_skip: 'false', qbit_skip: 'true',
                                         required_attempts: required_attempts, opnsense_interface_addr: address,
                                         opnsense_alias_name: alias_name)
    allow(helpers).to receive_messages(env_variables: config, logger_instance: logger)
    allow(Service::Helpers).to receive(:new).and_return(helpers)
    source_class = source_name == 'proton' ? Service::Proton : Service::Gluetun
    source = instance_double(source_class, name: source_name, current_port: port)
    allow(Service::PortSource).to receive(:build).with(helpers, config).and_return(source)

    Qbop.allocate.tap { |job| job.send(:initialize_dependencies) }
  end
  # rubocop:enable Metrics/AbcSize

  def check(job, elapsed: 45)
    @clock += elapsed
    job.send(:synchronize_port, job.send(:handle_port_forwarding))
  end

  def target
    Source[name: 'opnsense']
  end

  def stage_uncertain_replacement
    check(new_job('proton'))
    check(new_job('gluetun'))
    allow(opnsense).to receive(:set_alias_value).with(34_567, 'alias-uuid').and_raise(Faraday::TimeoutError)
    check(new_job('gluetun', 34_567))

    [PortTransition.where(new_port: 23_456).order(:id).all, PortTransition.latest_for_port(34_567, 'gluetun')]
  end

  [%w[proton proton], %w[gluetun gluetun], %w[proton gluetun], %w[gluetun proton]].each do |original, selected|
    it "retries #{original} -> #{selected} after restart, with no false success or continued retries" do
      check(new_job(original))
      original_history = PortTransition.latest_for_port(23_456, original)
      expect(original_history.sync_status('opnsense')).to eq('error')
      expect(target.pending_apply_port).to eq(23_456)
      expect(target.pending_apply_transition_ids).to eq([original_history.id])
      expect(target.get_current_port).to eq(12_345)
      expect(target.get_updated_at).to be_nil

      restarted = new_job(selected)
      port = restarted.send(:handle_port_forwarding)
      selected_history = PortTransition.latest_for_port(port, selected)
      expect(selected_history.sync_status('opnsense')).to eq(original == selected ? 'error' : 'pending')

      restarted.send(:handle_opnsense, port)
      expect(selected_history.refresh.sync_status('opnsense')).to eq('error')
      expect(target.get_current_port).to eq(12_345)
      expect(target.get_updated_at).to be_nil
      expect(target.pending_apply_transition_ids).to eq([original_history.id, selected_history.id].uniq)

      check(new_job(selected))
      expect(opnsense).to have_received(:apply_changes).twice
      expect(target.opnsense_acknowledged_port).to be_nil
      check(restarted)
      [original_history, selected_history].each do |history|
        expect(history.refresh.sync_status('opnsense')).to eq('synced')
        expect(history.opnsense_error_at).to be_nil
        expect(history.sync_status('qbit')).to eq('skipped')
      end
      expect(original_history.source_name).to eq(original)
      expect(selected_history.source_name).to eq(selected)
      expect(target.get_current_port).to eq(23_456)
      expect(target.get_updated_at).to be_a(Time)
      expect(target.pending_apply_port).to be_nil
      expect(target.pending_apply_transition_ids).to eq([])
      expect(target.change?).to eq(false)
      expect(target.attempt).to eq(0)

      completed_at = selected_history.opnsense_synced_at
      check(restarted)
      expect(selected_history.refresh.opnsense_synced_at).to eq(completed_at)
      expect(opnsense).to have_received(:set_alias_value).with(23_456, 'alias-uuid').once
      expect(opnsense).to have_received(:apply_changes).exactly(3).times
    end
  end

  [%w[proton gluetun], %w[gluetun proton]].each do |original, other|
    it "leaves abandoned #{other} errors intact when #{original} repeatedly reuses its old port history" do
      @apply_statuses = [200]
      check(new_job(original))
      original_history = PortTransition.latest_for_port(23_456, original)
      check(new_job(other))
      abandoned = []

      3.times do
        @apply_statuses = [500]
        check(new_job(other, 34_567))
        @apply_statuses = [500]
        check(new_job(other))
        history = PortTransition.latest_for_port(23_456, other)
        expect(history.sync_status('opnsense')).to eq('error')
        abandoned << history.values.dup
        @apply_statuses = [200]
        check(new_job(other, 34_567))

        @apply_statuses = [500, 200]
        check(new_job(original))
        expect(target.pending_apply_transition_ids).to eq([original_history.id])
        check(new_job(original))

        expect(target.pending_apply_port).to be_nil
        expect(target.get_current_port).to eq(23_456)
        expect(abandoned.map { |row| PortTransition[row[:id]].values }).to eq(abandoned)
      end
      expect(PortTransition.where(source_name: original).count).to eq(1)
      expect(original_history.refresh.sync_status('opnsense')).to eq('synced')
    end

    it "registers older #{other} history explicitly when it participates in a #{original} retry" do
      @apply_statuses = [200]
      check(new_job(original))
      check(new_job(other))
      older_history = PortTransition.latest_for_port(23_456, other)
      check(new_job(original, 34_567))
      @apply_statuses = [500, 500, 200]

      check(new_job(original))
      origin = PortTransition.latest_for_port(23_456, original)
      check(new_job(other))
      expect(target.pending_apply_transition_ids).to eq([origin.id, older_history.id])
      expect(older_history.refresh.sync_status('opnsense')).to eq('error')
      2.times { check(new_job(original)) }

      expect([origin, older_history].map { |row| row.refresh.sync_status('opnsense') }).to eq(%w[synced synced])
      expect(target.pending_apply_port).to be_nil
      expect(older_history.source_name).to eq(other)
      expect(older_history.sync_status('qbit')).to eq('skipped')
    end

    it "preserves pending work during a #{other} acquisition outage and clears it after recovery" do
      check(new_job(original))
      pending_before = target.counter.values.dup
      stats_before = target.stat.values.dup
      check(new_job(other, nil))

      expect(target.counter.values).to eq(pending_before)
      expect(target.stat.values).to eq(stats_before)
      expect(opnsense).to have_received(:apply_changes).once
      @apply_statuses = [200]
      check(new_job(other))
      expect(target.pending_apply_port).to be_nil
      expect(PortTransition.all.map { |row| row.sync_status('opnsense') }).to eq(%w[synced synced])
    end
  end

  it 'resolves every participating history when switching sources more than once before success' do
    check(new_job('proton'))
    check(new_job('gluetun'))
    proton = new_job('proton')
    2.times { check(proton) }

    expect(PortTransition.order(:id).map(&:source_name)).to eq(%w[proton gluetun])
    expect(PortTransition.all.map { |history| history.sync_status('opnsense') }).to eq(%w[synced synced])
    expect(target.pending_apply_port).to be_nil
    check(proton)
    expect(opnsense).to have_received(:apply_changes).exactly(3).times
  end

  it 'updates a different desired port through the normal mismatch flow instead of applying the obsolete port' do
    check(new_job('proton'))
    original_history = PortTransition.first
    @apply_statuses = [200]
    gluetun = new_job('gluetun', 34_567)
    check(gluetun)

    expect(@applied_ports).to eq([23_456, 34_567])
    expect(opnsense).to have_received(:set_alias_value).with(34_567, 'alias-uuid').once
    expect(original_history.refresh.sync_status('opnsense')).to eq('error')
    expect(PortTransition.latest_for_port(34_567, 'gluetun').sync_status('opnsense')).to eq('synced')
    expect(target.get_current_port).to eq(34_567)
    expect(target.pending_apply_port).to be_nil
    check(gluetun)
    expect(opnsense).to have_received(:apply_changes).twice
  end

  it 'retains existing confirmation thresholds before writing an alias or creating pending apply state' do
    job = new_job('proton', required_attempts: 2)

    check(job)

    expect(target.attempt).to eq(1)
    expect(target.change?).to eq(false)
    expect(target.pending_apply_port).to be_nil
    expect(opnsense).not_to have_received(:set_alias_value)
    expect(opnsense).not_to have_received(:apply_changes)
    check(job)
    expect(target.pending_apply_port).to eq(23_456)
    expect(opnsense).to have_received(:set_alias_value).once
  end

  it 'applies the current desired port when the saved alias matches but an earlier apply is still outstanding' do
    check(new_job('proton'))
    @alias_port = 34_567
    @apply_statuses = [200]

    check(new_job('gluetun', 34_567))

    expect(target.pending_apply_port).to be_nil
    expect(target.pending_apply_transition_ids).to eq([])
    expect(PortTransition.latest_for_port(23_456, 'proton').sync_status('opnsense')).to eq('error')
    expect(PortTransition.latest_for_port(34_567, 'gluetun').sync_status('opnsense')).to eq('synced')
    expect(@applied_ports).to eq([23_456, 34_567])

    @alias_port = 23_456
    check(new_job('proton'))
    expect(@applied_ports).to eq([23_456, 34_567, 23_456])
  end

  it 'retains pending apply state after a transport exception and recovers through the other source' do
    allow(opnsense).to receive(:apply_changes).and_raise(Faraday::TimeoutError)

    check(new_job('gluetun'))

    expect(target.pending_apply_port).to eq(23_456)
    expect(PortTransition.first.sync_status('opnsense')).to eq('error')
    allow(opnsense).to receive(:apply_changes).and_return(double(status: 200, body: '{"status":"ok"}'))
    check(new_job('proton'))
    expect(target.pending_apply_port).to be_nil
    expect(PortTransition.all.map { |history| history.sync_status('opnsense') }).to eq(%w[synced synced])
  end

  it 'starts cooldown when a timed-out apply returns and keeps reading the saved alias while waiting' do
    attempts = []
    allow(opnsense).to receive(:apply_changes) do
      attempts << @clock
      if attempts.one?
        @clock += 60
        raise Faraday::TimeoutError
      end

      double(status: 200, body: '{"status":"ok"}')
    end
    job = new_job('proton')
    check(job, elapsed: 0)
    check(job, elapsed: 5)
    check(job, elapsed: 54)

    expect(attempts).to eq([0])
    expect(opnsense).to have_received(:get_alias_value).with('alias-uuid', exact_port: true).exactly(3).times
    expect(opnsense).to have_received(:set_alias_value).once
    expect(target.opnsense_saved_port).to eq(23_456)
    expect(target.pending_apply_port).to eq(23_456)
    expect(target.opnsense_acknowledged_port).to be_nil
    expect(PortTransition.first.sync_status('opnsense')).to eq('error')

    check(job, elapsed: 1)
    check(job, elapsed: 1)
    expect(attempts).to eq([0, 120])
    expect(target.pending_apply_port).to be_nil
    expect(target.opnsense_acknowledged_port).to eq(23_456)
    expect(PortTransition.first.sync_status('opnsense')).to eq('synced')

    @alias_port = 12_345
    check(job, elapsed: 1)
    expect(attempts).to eq([0, 120, 122])
  end

  %i[port alias].each do |identity|
    it "reconciles a changed #{identity} and preserves the original cooldown when it returns" do
      job = new_job('proton')
      source = job.instance_variable_get(:@port_source)
      check(job, elapsed: 0)
      original_target = target.counter.opnsense_target

      if identity == :port
        allow(source).to receive(:current_port).and_return(34_567)
      else
        allow(opnsense).to receive(:get_alias_uuid).and_return('replacement-uuid')
      end
      check(job, elapsed: 10)
      expect(@applied_ports).to eq([23_456, identity == :port ? 34_567 : 23_456])
      expect(target.counter.opnsense_target == original_target).to eq(identity == :port)

      allow(source).to receive(:current_port).and_return(23_456)
      allow(opnsense).to receive(:get_alias_uuid).and_return('alias-uuid')
      check(job, elapsed: 10)
      check(job, elapsed: 39)
      expect(opnsense).to have_received(:apply_changes).twice
      expect(target.opnsense_acknowledged_port).to be_nil

      check(job, elapsed: 1)
      expect(@applied_ports.last).to eq(23_456)
      expect(opnsense).to have_received(:apply_changes).exactly(3).times
      expect(target.opnsense_acknowledged_port).to eq(23_456)
      expect(target.pending_apply_port).to be_nil
    end
  end

  it 'does not retry a superseded Proton generation when its cooldown expires during an alias read' do
    job = new_job('proton')
    queue = Queue.new
    job.instance_variable_set(:@proton_observations, queue)
    @apply_statuses = [500, 200]
    reconcile_proton_observation(job, queue, elapsed: 0)
    reconcile_proton_observation(job, queue, elapsed: 45)
    expect(@applied_ports).to eq([23_456])

    allow(opnsense).to receive(:get_alias_value) do
      @clock = 60
      job.send(:offer_proton_port, 34_567, @clock)
      job.send(:offer_proton_port, 23_456, @clock)
      @alias_port
    end
    reconcile_proton_observation(job, queue, elapsed: 14)
    expect(@applied_ports).to eq([23_456])
    expect(target.pending_apply_port).to eq(23_456)

    allow(opnsense).to receive(:get_alias_value) { @alias_port }
    job.send(:reconcile_proton_port, queue.pop(true))
    expect(@applied_ports).to eq([23_456, 23_456])
    expect(target.opnsense_acknowledged_port).to eq(23_456)
  end

  ['{"status":"failed"}', '{', '{}', '', '{"status":true}', '[]', '{"result":"ok"}'].each do |body|
    it "keeps apply intent when HTTP 200 has response body #{body.inspect}" do
      allow(opnsense).to receive(:apply_changes).and_return(double(status: 200, body:))

      check(new_job('proton'))

      history = PortTransition.first
      expect(history.sync_status('opnsense')).to eq('error')
      expect(target.get_current_port).to eq(12_345)
      expect(target.pending_apply_port).to eq(23_456)
      expect(target.pending_apply_transition_ids).to eq([history.id])
    end
  end

  it 'keeps all participating history when a replacement save did not reach the firewall' do
    original, replacement = stage_uncertain_replacement

    expect(target.pending_apply_port).to eq(23_456)
    expect(target.pending_apply_transition_ids).to eq(original.map(&:id))

    2.times { check(new_job('proton')) }

    expect(original.map { |row| row.refresh.sync_status('opnsense') }).to eq(%w[synced synced])
    expect(replacement.refresh.sync_status('opnsense')).to eq('error')
    expect(target.pending_apply_port).to be_nil
  end

  it 'requires an apply when a replacement appears after the original port was verified across restarts' do
    original, replacement = stage_uncertain_replacement
    3.times { check(new_job('proton')) }

    expect(target.pending_apply_port).to be_nil
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([replacement.id])
    expect(original.map { |row| row.refresh.sync_status('opnsense') }).to eq(%w[synced synced])
    expect(@applied_ports).to eq([23_456, 23_456, 23_456])

    @alias_port = 34_567
    check(new_job('gluetun', 34_567))

    expect(@applied_ports.last).to eq(34_567)
    expect(opnsense).to have_received(:set_alias_value).with(34_567, 'alias-uuid').once
    expect(replacement.refresh.sync_status('opnsense')).to eq('synced')
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([])
    expect(target.pending_apply_port).to be_nil
  end

  it 'applies the second late save of a port even after the first was applied and another port intervened' do
    @apply_statuses = []
    check(new_job('proton'))
    delayed_saves = []
    allow(opnsense).to receive(:set_alias_value).with(34_567, 'alias-uuid') do |port, _uuid|
      delayed_saves << -> { @alias_port = port }
      raise Faraday::TimeoutError
    end
    check(new_job('proton', 34_567))
    check(new_job('gluetun', 34_567))
    histories = PortTransition.where(new_port: 34_567).order(:id).all
    expect(histories.map { |row| row.sync_status('opnsense') }).to eq(%w[error error])
    expect(delayed_saves.length).to eq(2)

    delayed_saves.shift.call
    2.times { check(new_job('gluetun', 34_567)) }
    expect(histories.map { |row| row.refresh.sync_status('opnsense') }).to eq(%w[synced synced])
    2.times { check(new_job('proton')) }
    count_before_recovery = PortTransition.count
    expect(@applied_ports).to eq([23_456, 34_567, 23_456])

    delayed_saves.shift.call
    expect(@running_port).to eq(23_456)
    2.times { check(new_job('gluetun', 34_567)) }

    expect(@applied_ports).to eq([23_456, 34_567, 23_456, 34_567])
    expect(@running_port).to eq(34_567)
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([])
    expect(PortTransition.count).to eq(count_before_recovery)
    expect(opnsense).to have_received(:set_alias_value).with(34_567, 'alias-uuid').twice
  end

  it 'acknowledges a matching alias once with no extra reloads on steady polling across restarts' do
    @apply_statuses = [200]
    3.times { check(new_job('proton', 12_345)) }

    expect(@applied_ports).to eq([12_345])
    expect(opnsense).not_to have_received(:set_alias_value)
    expect(PortTransition.count).to eq(0)
  end

  it 'invalidates the acknowledgment after saved drift even if the alias returns before a write' do
    @apply_statuses = [200]
    check(new_job('proton'))
    expect(target.opnsense_acknowledged_port).to eq(23_456)

    @alias_port = 34_567
    check(new_job('proton', required_attempts: 2))
    expect(target.opnsense_saved_port).to eq(34_567)
    expect(target.opnsense_acknowledged_port).to be_nil
    expect(@applied_ports).to eq([23_456])

    @alias_port = 23_456
    2.times { check(new_job('proton', required_attempts: 2)) }
    expect(@applied_ports).to eq([23_456, 23_456])
    expect(target.opnsense_acknowledged_port).to eq(23_456)
    expect(opnsense).to have_received(:set_alias_value).once
  end

  it 'records an acknowledgment for matching readback when two late saves straddle the actual reload' do
    @apply_statuses = []
    check(new_job('proton', 45_678))
    delayed = []
    allow(opnsense).to receive(:set_alias_value) do |port, _uuid|
      delayed << -> { @alias_port = port }
      raise Faraday::TimeoutError
    end
    check(new_job('proton', 34_567))
    check(new_job('gluetun'))
    allow(opnsense).to receive(:set_alias_value) { |port, _uuid| @alias_port = port }
    allow(opnsense).to receive(:apply_changes) do
      expect(DB.in_transaction?).to be(false)
      expect(target.opnsense_acknowledged_port).to be_nil
      expect(target.pending_apply_port).to eq(23_456)
      delayed.shift.call
      @running_port = @alias_port
      delayed.shift.call
      double(status: 200, body: '{"status":"ok"}')
    end

    3.times { check(new_job('gluetun')) }

    expect(@running_port).to eq(34_567)
    expect(target.opnsense_saved_port).to eq(23_456)
    expect(target.opnsense_acknowledged_port).to eq(23_456)
    expect(target.pending_apply_port).to be_nil
    expect(target.unresolved_opnsense_save_ids(23_456)).to eq([])
    earlier = PortTransition.latest_for_port(34_567, 'proton')
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([earlier.id])
    expect(opnsense).to have_received(:apply_changes).twice
  end

  it 'reloads after returning to an alias when a different alias reconfigured the same firewall' do
    saved = { 'alias-uuid' => 23_456, 'other-uuid' => 34_567 }
    running = saved.dup
    reloads = []
    apply = lambda do
      running.replace(saved)
      reloads << running.dup
      double(status: 200, body: '{"status":"ok"}')
    end
    allow(opnsense).to receive(:get_alias_value) { |uuid, **| saved.fetch(uuid) }
    allow(opnsense).to receive(:apply_changes, &apply)
    check(new_job('proton'))
    allow(opnsense).to receive(:set_alias_value).and_raise(Faraday::TimeoutError)
    check(new_job('proton', 45_678))
    interrupted = PortTransition.latest_for_port(45_678, 'proton')

    other = instance_double(Service::Opnsense, get_alias_uuid: 'other-uuid')
    allow(other).to receive(:get_alias_value) { |uuid, **| saved.fetch(uuid) }
    allow(other).to receive(:apply_changes, &apply)
    allow(Service::Opnsense).to receive(:new).with(hash_including(opnsense_alias_name: 'other')).and_return(other)
    saved['alias-uuid'] = 45_678
    check(new_job('gluetun', 34_567, alias_name: 'other'))
    saved['alias-uuid'] = 23_456
    expect(running['alias-uuid']).to eq(45_678)
    expect(target.opnsense_acknowledged_port).to eq(34_567)

    2.times { check(new_job('proton')) }
    expect(reloads.map { |snapshot| snapshot['alias-uuid'] }).to eq([23_456, 45_678, 23_456])
    expect(target.opnsense_acknowledged_port).to eq(23_456)
    expect(target.unresolved_opnsense_save_ids(45_678)).to eq([interrupted.id])
    expect(interrupted.refresh.sync_status('opnsense')).to eq('error')
  end

  it 'sends no reconfigure when the durable attempt cannot be recorded' do
    @alias_port = 23_456
    job = new_job('proton')
    data = job.instance_variable_get(:@opnsense_data)
    allow(data).to receive(:begin_opnsense_apply).and_raise(Sequel::DatabaseError)

    check(job)

    expect(opnsense).not_to have_received(:apply_changes)
    expect(target.pending_apply_port).to eq(23_456)
    expect(target.opnsense_acknowledged_port).to be_nil
    expect(PortTransition.first.sync_status('opnsense')).to eq('pending')
  end

  def with_upgraded_database
    Dir.mktmpdir do |directory|
      db = Sequel.sqlite(File.join(directory, 'legacy.sqlite3'))
      Sequel.extension :migration
      Sequel::Migrator.run(db, 'db/migrate', target: 11)
      yield db
    ensure
      db&.disconnect
    end
  end

  def with_recovery_models(db)
    original = [Source, Stat, Counter, PortTransition].to_h { |model| [model, model.dataset] }
    # Sequel caches the association datasets even when the model datasets change.
    caches = %i[counter stat].map { |name| Source.association_reflection(name).fetch(:cache) }
    original.each_key { |model| model.set_dataset(db[model.table_name]) }
    caches.each(&:clear)
    yield
  ensure
    original.each { |model, dataset| model.set_dataset(dataset) }
    caches.each(&:clear)
  end

  it 'archives migration-011 pending work even if the configured alias already has the same port' do
    with_upgraded_database do |db|
      source_id = db[:sources].insert(name: 'opnsense')
      history = { new_port: 23_456, detected_at: Time.at(100), source_name: 'gluetun', opnsense_error_at: Time.at(120) }
      origin_id = db[:port_transitions].insert(history)
      db[:counters].insert(source_id: source_id, pending_apply_port: 23_456,
                           pending_apply_transition_ids: JSON.generate([origin_id]))
      Sequel::Migrator.run(db, 'db/migrate')

      with_recovery_models(db) do
        source = Source.create(name: 'proton').tap(&:seed_tables)
        source.set_current_port(12_345)
        target.seed_tables
        @alias_port = 23_456
        @apply_statuses = [200]
        check(new_job('proton'))
        db.disconnect
        check(new_job('proton'))

        archived = JSON.parse(target.counter.opnsense_inactive_pending_applies)
        expect(archived.fetch('unscoped_pending_apply')).to eq([23_456, [origin_id]])
        expect(target.pending_apply_port).to be_nil
        expect(target.opnsense_acknowledged_port).to eq(23_456)
        expect(PortTransition[origin_id].values)
          .to include(history.merge(opnsense_target: nil, opnsense_synced_at: nil))
        expect(PortTransition.latest_for_port(23_456, 'proton').sync_status('opnsense')).to eq('synced')
        expect(opnsense).to have_received(:apply_changes).once
        expect(opnsense).not_to have_received(:set_alias_value)
      end
    end
  end

  it 'requires a new verification for the previous port when an intervening apply response was lost' do
    @apply_statuses = [200]
    check(new_job('proton'))
    allow(opnsense).to receive(:apply_changes).once do
      @applied_ports << @alias_port
      raise Faraday::TimeoutError
    end
    check(new_job('gluetun', 34_567))
    @alias_port = 23_456
    allow(opnsense).to receive(:apply_changes) do
      @applied_ports << @alias_port
      double(status: 200, body: '{"status":"ok"}')
    end

    2.times { check(new_job('proton')) }

    expect(@applied_ports).to eq([23_456, 34_567, 23_456])
    expect(PortTransition.latest_for_port(34_567, 'gluetun').refresh.sync_status('opnsense')).to eq('error')
  end

  it 'bounds recovery history during sustained churn and still applies a late save with pruned history' do
    @apply_statuses = []
    check(new_job('proton'))
    [34_567, 45_678, 56_789].each do |port|
      allow(opnsense).to receive(:set_alias_value).with(port, 'alias-uuid').and_raise(Faraday::TimeoutError)
    end
    check(new_job('proton', 34_567))
    expired_id = target.unresolved_opnsense_save_ids(34_567).first

    job = new_job('proton')
    port = nil
    allow(job.instance_variable_get(:@port_source)).to receive(:current_port) { port }
    520.times do |index|
      port = index.even? ? 45_678 : 56_789
      check(job)
    end

    expect(PortTransition.count).to eq(500)
    expect(PortTransition[expired_id]).to be_nil
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([])
    expect(target.pending_apply_transition_ids).to eq([])
    [45_678, 56_789].each do |candidate|
      live_ids = PortTransition.where(new_port: candidate).select_map(:id)
      expect(target.unresolved_opnsense_save_ids(candidate)).to match_array(live_ids)
    end

    @alias_port = 34_567
    check(new_job('gluetun', 34_567))
    expect(@applied_ports).to eq([23_456, 34_567])
    expect(PortTransition.latest_for_port(34_567, 'gluetun').sync_status('opnsense')).to eq('synced')
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([])
    expect(opnsense).to have_received(:set_alias_value).with(34_567, 'alias-uuid').once
  end

  it 'does not promote a replacement from an ambiguous recovery read after repeated restarts' do
    original, replacement = stage_uncertain_replacement
    allow(opnsense).to receive(:get_alias_value) do |_uuid, exact_port: false|
      raise Service::IntegrationError.safe('OPNsense alias read did not return exactly one valid port') if exact_port

      34_567 # The permissive client would return the first of several ports.
    end

    2.times { check(new_job('proton', 23_456, required_attempts: 10)) }
    allow(opnsense).to receive(:get_alias_value).and_raise(Faraday::TimeoutError)
    check(new_job('proton'))

    expect(target.pending_apply_port).to eq(23_456)
    expect(target.pending_apply_transition_ids).to eq(original.map(&:id))
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([replacement.id])
    expect(@applied_ports).to eq([23_456, 23_456])
    expect(opnsense).to have_received(:set_alias_value).with(23_456, 'alias-uuid').once

    allow(opnsense).to receive(:get_alias_value) { @alias_port }
    2.times { check(new_job('proton')) }

    expect(original.map { |row| row.refresh.sync_status('opnsense') }).to eq(%w[synced synced])
    expect(replacement.refresh.sync_status('opnsense')).to eq('error')
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([replacement.id])
  end

  it 'retains unresolved saves and completes each set of history only when its port is applied and verified' do
    _, first_replacement = stage_uncertain_replacement
    check(new_job('proton'))
    allow(opnsense).to receive(:set_alias_value).with(45_678, 'alias-uuid').and_raise(Faraday::TimeoutError)
    check(new_job('gluetun', 45_678))
    second_replacement = PortTransition.latest_for_port(45_678, 'gluetun')
    check(new_job('proton'))

    expect(target.pending_apply_port).to be_nil
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([first_replacement.id])
    expect(target.unresolved_opnsense_save_ids(45_678)).to eq([second_replacement.id])

    @alias_port = 34_567
    check(new_job('proton', 34_567))

    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([])
    expect(target.unresolved_opnsense_save_ids(45_678)).to eq([second_replacement.id])
    expect(first_replacement.refresh.sync_status('opnsense')).to eq('synced')
    expect(second_replacement.refresh.sync_status('opnsense')).to eq('error')

    @alias_port = 45_678
    check(new_job('gluetun', 45_678))

    expect(target.unresolved_opnsense_save_ids(45_678)).to eq([])
    expect(second_replacement.refresh.sync_status('opnsense')).to eq('synced')
    expect(@applied_ports.last(2)).to eq([34_567, 45_678])
    expect(opnsense).to have_received(:set_alias_value).with(34_567, 'alias-uuid').once
    expect(opnsense).to have_received(:set_alias_value).with(45_678, 'alias-uuid').once
  end

  it 'keeps both intents when the replacement saves between the initial read and reconfigure' do
    original, replacement = stage_uncertain_replacement
    allow(opnsense).to receive(:apply_changes) do
      @alias_port = 34_567
      @applied_ports << @alias_port
      double(status: 200, body: '{"status":"ok"}')
    end

    2.times { check(new_job('proton')) }

    expect(@applied_ports).to eq([23_456, 23_456, 34_567])
    expect(target.get_current_port).to eq(12_345)
    expect(target.pending_apply_port).to eq(23_456)
    expect(target.pending_apply_transition_ids).to eq(original.map(&:id))
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([replacement.id])
    expect(original.map { |row| row.refresh.sync_status('opnsense') }).to eq(%w[error error])
    expect(replacement.refresh.sync_status('opnsense')).to eq('error')

    check(new_job('proton', 34_567))

    expect(opnsense).to have_received(:set_alias_value).with(34_567, 'alias-uuid').once
    expect(target.get_current_port).to eq(34_567)
    expect(target.pending_apply_port).to be_nil
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([])
    expect(original.map { |row| row.refresh.sync_status('opnsense') }).to eq(%w[error error])
    expect(replacement.refresh.sync_status('opnsense')).to eq('synced')
    expect(PortTransition.latest_for_port(34_567, 'proton').sync_status('opnsense')).to eq('synced')
  end

  it 'keeps both intents when post-apply readback fails and reconciles on the next retry' do
    original, replacement = stage_uncertain_replacement
    allow(opnsense).to receive(:get_alias_value) do
      if @applied_ports.length == 3
        expect(DB.in_transaction?).to be(false)
        raise Faraday::TimeoutError, 'private-response-data'
      end
      @alias_port
    end

    2.times { check(new_job('proton')) }

    expect(@applied_ports).to eq([23_456, 23_456, 23_456])
    expect(target.get_current_port).to eq(12_345)
    expect(target.pending_apply_port).to eq(23_456)
    expect(target.pending_apply_transition_ids).to eq(original.map(&:id))
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([replacement.id])
    expect(original.map { |row| row.refresh.sync_status('opnsense') }).to eq(%w[error error])
    expect(logger).to have_received(:error).with('connection timed out').twice
    expect(logger).not_to have_received(:error).with(/private-response-data/)

    allow(opnsense).to receive(:get_alias_value) { @alias_port }
    2.times { check(new_job('proton')) }

    expect(opnsense).to have_received(:set_alias_value).with(23_456, 'alias-uuid').once
    expect(target.get_current_port).to eq(23_456)
    expect(target.pending_apply_port).to be_nil
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([replacement.id])
    expect(original.map { |row| row.refresh.sync_status('opnsense') }).to eq(%w[synced synced])
    expect(replacement.refresh.sync_status('opnsense')).to eq('error')
  end

  it 'recovers a saved replacement after a lost response and a switch away from its destination' do
    check(new_job('proton'))
    check(new_job('gluetun'))
    original = PortTransition.where(new_port: 23_456).order(:id).all
    allow(opnsense).to receive(:set_alias_value).with(34_567, 'alias-uuid') do |port, _uuid|
      expect(DB.in_transaction?).to be(false)
      expect(target.pending_apply_transition_ids).to eq(original.map(&:id))
      expect(target.unresolved_opnsense_save_ids(port)).to eq([PortTransition.latest_for_port(port, 'gluetun').id])
      @alias_port = port
      raise Faraday::TimeoutError
    end
    check(new_job('gluetun', 34_567))
    replacement = PortTransition.latest_for_port(34_567, 'gluetun')
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([replacement.id])
    unrelated = PortTransition.record_transition(
      previous_port: 23_456, new_port: 34_567, source_name: 'gluetun', opnsense_skipped: false, qbit_skipped: false,
      opnsense_target: replacement.opnsense_target
    )

    response = double(status: 200, body: '{"status":"ok"}')
    other = instance_double(Service::Opnsense, get_alias_uuid: 'alias-uuid',
                                               get_alias_value: 34_567, apply_changes: response)
    allow(Service::Opnsense).to receive(:new).and_return(other)
    check(new_job('gluetun', 34_567, address: 'https://other-firewall.test'))
    expect(target.pending_apply_port).to be_nil
    expect(target.opnsense_acknowledged_port).to eq(34_567)
    expect(target.unresolved_opnsense_save_ids(34_567)).to be_nil
    expect(@applied_ports).to eq([23_456, 23_456])
    expect(other).to have_received(:apply_changes).once

    allow(Service::Opnsense).to receive(:new).and_return(opnsense)
    check(new_job('proton', 34_567))

    expect(@applied_ports).to eq([23_456, 23_456, 34_567])
    expect(opnsense).to have_received(:set_alias_value).with(34_567, 'alias-uuid').once
    expect(original.map { |row| row.refresh.sync_status('opnsense') }).to eq(%w[error error])
    expect(replacement.refresh.sync_status('opnsense')).to eq('synced')
    expect(unrelated.refresh.sync_status('opnsense')).to eq('pending')
    expect(PortTransition.latest_for_port(34_567, 'proton').sync_status('opnsense')).to eq('synced')
    expect(target.pending_apply_port).to be_nil
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([])
  end

  it 'retains an unresolved replacement when saving the original pending port is confirmed' do
    allow(opnsense).to receive(:set_alias_value).with(23_456, 'alias-uuid').and_raise(Faraday::TimeoutError)
    allow(opnsense).to receive(:set_alias_value).with(34_567, 'alias-uuid').and_raise(Faraday::TimeoutError)
    check(new_job('proton'))
    check(new_job('gluetun', 34_567))
    original = PortTransition.latest_for_port(23_456, 'proton')
    replacement = PortTransition.latest_for_port(34_567, 'gluetun')
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([replacement.id])

    allow(opnsense).to receive(:set_alias_value).with(23_456, 'alias-uuid') { @alias_port = 23_456 }
    check(new_job('proton'))

    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([replacement.id])
    expect(target.pending_apply_port).to eq(23_456)
    expect(target.pending_apply_transition_ids).to eq([original.id])
    expect(original.refresh.sync_status('opnsense')).to eq('error')
    expect(replacement.refresh.sync_status('opnsense')).to eq('error')
  end

  it 'retries even if the originating history has been pruned' do
    check(new_job('proton'))
    origin_id = target.pending_apply_transition_ids.first
    PortTransition[origin_id].update(detected_at: Time.at(-1))
    500.times do |index|
      PortTransition.record_transition(
        previous_port: 12_345, new_port: 30_000 + index,
        opnsense_skipped: false, qbit_skipped: false, detected_at: Time.at(index)
      )
    end
    expect(PortTransition[origin_id]).to be_nil
    expect(target.pending_apply_transition_ids).to eq([])
    @apply_statuses = [200]

    check(new_job('gluetun'))

    expect(PortTransition.latest_for_port(23_456, 'gluetun').sync_status('opnsense')).to eq('synced')
    expect(PortTransition.where(new_port: 30_000..40_000).all.map { |row| row.sync_status('opnsense') })
      .to all(eq('pending'))
    expect(PortTransition.count).to eq(500)
    expect(target.pending_apply_port).to be_nil
    expect(opnsense).to have_received(:set_alias_value).once
    expect(opnsense).to have_received(:apply_changes).twice
  end

  it 'persists pending apply work when there was no source transition and binds later history on retry' do
    Source[name: 'proton'].set_current_port(23_456)
    check(new_job('proton'))
    expect(PortTransition.count).to eq(0)
    expect(target.pending_apply_port).to eq(23_456)
    expect(target.pending_apply_transition_ids).to eq([])
    @apply_statuses = [200]

    check(new_job('gluetun'))

    expect(PortTransition.first.sync_status('opnsense')).to eq('synced')
    expect(target.pending_apply_port).to be_nil
  end

  it 'keeps legacy errors in history when verifying an unknown applied port' do
    check(new_job('proton'))
    target.clear_pending_apply # State available before migration 009.
    expect(target.change?).to eq(true)
    @apply_statuses = [200]

    check(new_job('gluetun'))

    expect(PortTransition.all.map { |history| history.sync_status('opnsense') }).to eq(%w[error synced])
    expect(target.pending_apply_port).to be_nil
    expect(opnsense).to have_received(:set_alias_value).once
    expect(opnsense).to have_received(:apply_changes).twice
  end

  it 'does not change unrelated history or reload again for an already verified port' do
    check(new_job('proton'))
    target.clear_pending_apply
    @alias_port = 34_567
    @apply_statuses = [200]

    check(new_job('gluetun', 34_567))

    expect(PortTransition.latest_for_port(23_456, 'proton').sync_status('opnsense')).to eq('error')
    expect(PortTransition.latest_for_port(34_567, 'gluetun').sync_status('opnsense')).to eq('synced')
    expect(@applied_ports).to eq([23_456, 34_567])
    check(new_job('gluetun', 34_567))
    expect(@applied_ports).to eq([23_456, 34_567])
  end

  [{ address: 'https://replacement.test' }, { alias_name: 'replacement_port' }].each do |replacement|
    it "keeps failed transition history when #{replacement.keys.first} changes" do
      check(new_job('proton'))
      original = PortTransition.latest_for_port(23_456, 'proton')
      expect(target.pending_apply_port).to eq(23_456)
      expect(original.sync_status('opnsense')).to eq('error')
      @apply_statuses = [200]

      check(new_job('proton', **replacement))

      expect(opnsense).to have_received(:apply_changes).twice
      expect(target.pending_apply_port).to be_nil
      expect(original.refresh.sync_status('opnsense')).to eq('error')
    end
  end

  it 'retries the original firewall apply after switching to another firewall and back' do
    check(new_job('proton'))
    original = PortTransition.latest_for_port(23_456, 'proton')
    expect(original.sync_status('opnsense')).to eq('error')
    expect(target.pending_apply_transition_ids).to eq([original.id])

    response = double(status: 200, body: '{"status":"ok"}')
    replacement = instance_double(Service::Opnsense, get_alias_uuid: 'alias-uuid',
                                                     get_alias_value: 23_456, apply_changes: response)
    allow(Service::Opnsense).to receive(:new).and_return(replacement)
    check(new_job('proton', address: 'https://replacement.test'))
    expect(target.pending_apply_port).to be_nil
    expect(original.refresh.sync_status('opnsense')).to eq('error')

    allow(Service::Opnsense).to receive(:new).and_return(opnsense)
    restored = new_job('proton')
    check(restored)
    expect(original.refresh.sync_status('opnsense')).to eq('error')
    expect(target.pending_apply_transition_ids).to eq([original.id])

    check(restored)
    expect(opnsense).to have_received(:apply_changes).twice
    check(restored)
    expect(original.refresh.sync_status('opnsense')).to eq('synced')
    expect(target.pending_apply_port).to be_nil
    expect(opnsense).to have_received(:set_alias_value).once
    expect(opnsense).to have_received(:apply_changes).exactly(3).times
  end

  it 'retains intent and skips apply after a rejected alias write until a later cycle reconciles it' do
    allow(opnsense).to receive(:set_alias_value).and_raise(Service::Opnsense::AliasUpdateError)

    check(new_job('proton'))

    expect(target.pending_apply_port).to eq(23_456)
    expect(PortTransition.first.sync_status('opnsense')).to eq('error')
    expect(opnsense).not_to have_received(:apply_changes)
  end

  it 'applies a saved alias after the write response is lost and the job restarts' do
    allow(opnsense).to receive(:set_alias_value) do |port, _uuid|
      expect(DB.in_transaction?).to be(false)
      expect(target.pending_apply_port).to eq(port)
      @alias_port = port
      raise Faraday::TimeoutError
    end

    check(new_job('proton'))

    expect(target.pending_apply_transition_ids).to eq([PortTransition.first.id])
    expect(PortTransition.first.sync_status('opnsense')).to eq('error')
    expect(target.get_current_port).to eq(12_345)
    @apply_statuses = [200]

    check(new_job('proton'))

    expect(opnsense).to have_received(:set_alias_value).once
    expect(@applied_ports).to eq([23_456])
    expect(target.pending_apply_port).to be_nil
    expect(PortTransition.first.sync_status('opnsense')).to eq('synced')
  end

  it 'sends no mutation if recording apply intent fails' do
    job = new_job('proton')
    allow(job.instance_variable_get(:@opnsense_data)).to receive(:stage_opnsense_save).and_raise(Sequel::DatabaseError)

    check(job)

    expect(opnsense).not_to have_received(:set_alias_value)
    expect(opnsense).not_to have_received(:apply_changes)
    expect(target.pending_apply_port).to be_nil
    expect(PortTransition.first.sync_status('opnsense')).to eq('pending')
  end

  it 'recovers a replacement after its local confirmation transaction rolls back' do
    check(new_job('proton'))
    original = PortTransition.latest_for_port(23_456, 'proton')
    job = new_job('proton', 34_567)
    data = job.instance_variable_get(:@opnsense_data)
    allow(data).to receive(:confirm_opnsense_save).and_wrap_original do |confirm, port, **options|
      confirm.call(port, **options)
      raise Sequel::DatabaseError
    end

    check(job)

    replacement = PortTransition.latest_for_port(34_567, 'proton')
    expect(target.pending_apply_transition_ids).to eq([original.id])
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([replacement.id])
    expect(@alias_port).to eq(34_567)
    expect(@applied_ports).to eq([23_456])
    expect(target.opnsense_acknowledged_port).to be_nil

    @apply_statuses = [200]
    check(new_job('proton', 34_567))
    expect(opnsense).to have_received(:set_alias_value).with(34_567, 'alias-uuid').once
    expect(target.opnsense_acknowledged_port).to eq(34_567)
    expect(target.unresolved_opnsense_save_ids(34_567)).to eq([])
    expect(replacement.refresh.sync_status('opnsense')).to eq('synced')
    expect(original.refresh.sync_status('opnsense')).to eq('error')
  end

  [false, true].each do |saved|
    it "recovers an interrupted write when the alias was #{saved ? 'saved' : 'unchanged'}" do
      allow(opnsense).to receive(:set_alias_value) do |port, _uuid|
        @alias_port = port if saved
        throw :interrupted
      end

      catch(:interrupted) { check(new_job('proton')) }

      expect(target.pending_apply_port).to eq(23_456)
      expect(PortTransition.first.sync_status('opnsense')).to eq('pending')
      expect(@applied_ports).to be_empty
      @apply_statuses = [200]
      allow(opnsense).to receive(:set_alias_value) { |port, _uuid| @alias_port = port }

      check(new_job('proton'))

      expect(opnsense).to have_received(:set_alias_value).exactly(saved ? 1 : 2).times
      expect(@applied_ports).to eq([23_456])
      expect(target.pending_apply_port).to be_nil
      expect(PortTransition.first.sync_status('opnsense')).to eq('synced')
    end
  end

  it 'retries local completion after acknowledgment without replaying the firewall apply' do
    @apply_statuses = [200, 200]
    job = new_job('proton')
    data = job.instance_variable_get(:@opnsense_data)
    allow(data).to receive(:complete_opnsense_apply).and_wrap_original do |original, port|
      original.call(port)
      raise Sequel::DatabaseError, 'synthetic completion failure'
    end

    check(job)

    expect(target.get_current_port).to eq(12_345)
    expect(target.pending_apply_port).to eq(23_456)
    expect(target.opnsense_acknowledged_port).to be_nil
    expect(PortTransition.first.sync_status('opnsense')).to eq('pending')

    allow(data).to receive(:complete_opnsense_apply).and_call_original
    check(job, elapsed: 1)

    expect(opnsense).to have_received(:set_alias_value).once
    expect(@applied_ports).to eq([23_456])
    expect(target.get_current_port).to eq(23_456)
    expect(target.pending_apply_port).to be_nil
    expect(target.opnsense_acknowledged_port).to eq(23_456)
  end

  [true, false].each do |local_failure|
    it "records superseded drift with a #{local_failure ? 'pending local' : 'persisted'} acknowledgment" do
      @alias_port = 23_456
      @apply_statuses = [200, 200]
      job = new_job('proton')
      queue = Queue.new
      job.instance_variable_set(:@proton_observations, queue)
      data = job.instance_variable_get(:@opnsense_data)
      allow(data).to receive(:complete_opnsense_apply).and_raise(Sequel::DatabaseError) if local_failure

      reconcile_proton_observation(job, queue)
      expected_pending = local_failure ? 23_456 : nil
      expect(target.pending_apply_port).to eq(expected_pending)
      expect(target.opnsense_acknowledged_port).to eq(local_failure ? nil : 23_456)
      expect(@applied_ports).to eq([23_456])

      allow(opnsense).to receive(:get_alias_value) do
        job.send(:offer_proton_port, 45_678, @clock)
        34_567
      end
      reconcile_proton_observation(job, queue)
      expect(@applied_ports).to eq([23_456])
      expect(opnsense).not_to have_received(:set_alias_value)
      expect(target.pending_apply_port).to eq(expected_pending)
      expect(target.opnsense_saved_port).to eq(34_567)
      expect(target.opnsense_acknowledged_port).to be_nil

      allow(data).to receive(:complete_opnsense_apply).and_call_original
      allow(opnsense).to receive(:get_alias_value).and_return(23_456)
      reconcile_proton_observation(job, queue)
      expect(@applied_ports).to eq([23_456, 23_456])
      expect(opnsense).not_to have_received(:set_alias_value)
      expect(target.pending_apply_port).to be_nil
      expect(target.opnsense_acknowledged_port).to eq(23_456)
    end

    it "invalidates a #{local_failure ? 'pending local' : 'persisted'} acknowledgment on superseded UUID change" do
      @alias_port = 23_456
      @apply_statuses = [200, 200]
      job = new_job('proton')
      queue = Queue.new
      job.instance_variable_set(:@proton_observations, queue)
      data = job.instance_variable_get(:@opnsense_data)
      allow(data).to receive(:complete_opnsense_apply).and_raise(Sequel::DatabaseError) if local_failure
      reconcile_proton_observation(job, queue)
      original_target = target.counter.opnsense_target
      pending = [target.pending_apply_port, target.pending_apply_transition_ids]
      expect(target.opnsense_acknowledged_port).to eq(local_failure ? nil : 23_456)

      allow(opnsense).to receive(:get_alias_uuid) do
        job.send(:offer_proton_port, 45_678, @clock)
        'replacement-uuid'
      end
      error = Service::IntegrationError.safe('Fixture read failed')
      allow(opnsense).to receive(:get_alias_value).with('replacement-uuid', exact_port: true).and_raise(error)
      reconcile_proton_observation(job, queue)

      expect(target.counter.opnsense_target).to eq(original_target)
      expect([target.pending_apply_port, target.pending_apply_transition_ids]).to eq(pending)
      expect(target.opnsense_acknowledged_port).to be_nil
      expect(@applied_ports).to eq([23_456])

      allow(data).to receive(:complete_opnsense_apply).and_call_original
      allow(opnsense).to receive(:get_alias_uuid).and_return('alias-uuid')
      reconcile_proton_observation(job, queue)
      expect(@applied_ports).to eq([23_456, 23_456])
      expect(opnsense).not_to have_received(:set_alias_value)
      expect(target.opnsense_acknowledged_port).to eq(23_456)
    end
  end

  it 'invalidates readiness before SQLite can persist drift and flushes it before another read' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'drift.sqlite3')
      SpecDatabase.with_file_database(path) do |database|
        %w[proton opnsense qbit].each { |name| Source.create(name:).seed_tables }
        database.synchronize { |connection| connection.busy_timeout(0) }
        writer = Sequel.sqlite(path)
        verify_drift_during_contention(writer)
      ensure
        writer&.disconnect
      end
    end
  end

  def verify_drift_during_contention(writer) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
    health = Service::SynchronizationHealth.new
    stub_const('Service::SynchronizationHealth::INSTANCE', health)
    health.worker = :running
    @alias_port = 23_456
    @apply_statuses = [200, 200]
    job = new_job('proton')
    config = Service::SynchronizationConfiguration.from_config(job.instance_variable_get(:@config))
    queue = Queue.new
    job.instance_variable_set(:@proton_observations, queue)
    reconcile_proton_observation(job, queue)
    expect(health.status(config).last['opnsense']).to eq(200)

    allow(opnsense).to receive(:get_alias_value).and_return(34_567)
    writer.transaction(mode: :immediate) do
      job.send(:offer_proton_port, 23_456, @clock)
      job.send(:reconcile_proton_port, queue.pop(true))
      expect(health.status(config).last['opnsense']).to eq(503)
      expect(target.opnsense_acknowledged_port).to eq(23_456)

      job.send(:offer_proton_port, 23_456, @clock)
      job.send(:reconcile_proton_port, queue.pop(true))
      expect(opnsense).to have_received(:get_alias_value).exactly(3).times
      expect(@applied_ports).to eq([23_456])
    end

    allow(opnsense).to receive(:get_alias_value) do
      expect(target.opnsense_acknowledged_port).to be_nil
      23_456
    end
    reconcile_proton_observation(job, queue)
    expect(@applied_ports).to eq([23_456, 23_456])
    expect(opnsense).not_to have_received(:set_alias_value)
    expect(health.status(config).last['opnsense']).to eq(200)
  end

  def reconcile_proton_observation(job, queue, elapsed: 45)
    @clock += elapsed
    port = job.send(:handle_port_forwarding)
    job.send(:offer_proton_port, port, @clock)
    job.send(:reconcile_proton_port, queue.pop(true))
  end

  it 'clears its local retry after an error reported after the acknowledgment committed' do
    @apply_statuses = [200]
    job = new_job('proton')
    allow(job).to receive(:complete_opnsense_apply).and_wrap_original do |original, port|
      original.call(port)
      raise Sequel::DatabaseError, 'synthetic after-commit failure'
    end

    check(job)
    expect(target.opnsense_acknowledged_port).to eq(23_456)

    allow(job).to receive(:complete_opnsense_apply).and_call_original
    check(job)

    expect(@applied_ports).to eq([23_456])
    expect(job.instance_variable_get(:@opnsense_completion)).to be_nil
  end

  it 'requires a new apply if WireGuard invalidates an uncommitted acknowledgment' do
    @apply_statuses = [200]
    job = new_job('proton')
    data = job.instance_variable_get(:@opnsense_data)
    allow(data).to receive(:complete_opnsense_apply).and_raise(Sequel::DatabaseError)
    check(job)
    expect(target.pending_apply_port).to eq(23_456)
    expect(@applied_ports).to eq([23_456])

    target.invalidate_opnsense_acknowledgment
    allow(data).to receive(:complete_opnsense_apply).and_call_original
    check(job, elapsed: 1)

    expect(@applied_ports).to eq([23_456, 23_456])
    expect(target.opnsense_acknowledged_port).to eq(23_456)
  end
end
# rubocop:enable Metrics/BlockLength
