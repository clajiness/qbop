require 'bundler/setup'
Bundler.require(:default)

require_relative '../support/database_helper'

SpecDatabase.reset!

RSpec.describe Source do # rubocop:disable Metrics/BlockLength
  before do
    SpecDatabase.reset!
  end

  it 'seeds one stat and one counter per source' do
    source = Source.create(name: 'proton')

    source.seed_tables
    source.seed_tables

    expect(DB[:stats].where(source_id: source.id).count).to eq(1)
    expect(DB[:counters].where(source_id: source.id).count).to eq(1)
  end

  it 'stores stat times as time values' do
    source = Source.create(name: 'proton')
    source.seed_tables

    source.set_last_checked
    source.set_updated_at

    expect(source.get_last_checked).to be_a(Time)
    expect(source.get_updated_at).to be_a(Time)
  end

  it 'preserves pending apply work when the target is reloaded and reseeded' do
    source = Source.create(name: 'opnsense').tap(&:seed_tables)
    source.set_pending_apply(23_456, [17, 19])

    reloaded = Source[source.id]
    reloaded.seed_tables

    expect(reloaded.pending_apply_port).to eq(23_456)
    expect(reloaded.pending_apply_transition_ids).to eq([17, 19])
  end

  it 'clears only the target pending apply state' do
    source = Source.create(name: 'opnsense').tap(&:seed_tables)
    other = Source.create(name: 'qbit').tap(&:seed_tables)
    source.set_pending_apply(23_456, [17])
    source.change
    source.increment_attempt
    other_before = other.counter.values.dup

    source.clear_pending_apply

    expect(source.pending_apply_port).to be_nil
    expect(source.pending_apply_transition_ids).to eq([])
    expect(source.counter.pending_apply_transition_ids).to be_nil
    expect(source.change?).to eq(true)
    expect(source.attempt).to eq(1)
    expect(other.counter.refresh.values).to eq(other_before)
  end

  it 'reads earlier replacement records and preserves unresolved saves for other targets' do
    source = Source.create(name: 'opnsense').tap(&:seed_tables)
    source.select_opnsense_target('original')
    source.counter.update(
      opnsense_inactive_pending_applies: JSON.generate(
        'replacement_saves' => { 'original' => [34_567, [19]], 'other' => [34_567, [27]] }
      )
    )
    expect(source.unresolved_opnsense_save_ids(34_567)).to eq([19])

    source.stage_opnsense_save(45_678, 21)
    source.record_opnsense_apply(34_567, 23)
    expect(source.pending_apply_transition_ids).to eq([19, 23])
    source.complete_opnsense_apply(34_567)

    reloaded = described_class[source.id]
    expect(reloaded.pending_apply_port).to be_nil
    expect(reloaded.opnsense_acknowledged_port).to eq(34_567)
    expect(reloaded.unresolved_opnsense_save_ids(34_567)).to eq([])
    expect(reloaded.unresolved_opnsense_save_ids(45_678)).to eq([21])
    reloaded.select_opnsense_target('other')
    expect(reloaded.opnsense_acknowledged_port).to be_nil
    expect(reloaded.unresolved_opnsense_save_ids(34_567)).to eq([27])
    expect(reloaded.unresolved_opnsense_save_ids(45_678)).to be_nil
    reloaded.select_opnsense_target('original')
    expect(reloaded.opnsense_acknowledged_port).to be_nil
  end

  it 'compacts inactive history references atomically without removing their recovery intent' do
    stub_const('PortTransition::RETENTION_LIMIT', 1)
    source = Source.create(name: 'opnsense').tap(&:seed_tables)
    source.select_opnsense_target('original')
    old = PortTransition.record_transition(previous_port: 12_345, new_port: 23_456,
                                           opnsense_skipped: false, qbit_skipped: false, detected_at: Time.at(0))
    source.stage_opnsense_save(23_456, old.id)
    source.select_opnsense_target('replacement')
    record_replacement = lambda do
      PortTransition.record_transition(previous_port: 23_456, new_port: 34_567,
                                       opnsense_skipped: false, qbit_skipped: false, detected_at: Time.at(1))
    end

    expect do
      DB.transaction do
        record_replacement.call
        raise Sequel::Rollback
      end
    end.not_to(change { source.counter.refresh.opnsense_inactive_pending_applies })
    expect(PortTransition[old.id]).not_to be_nil

    record_replacement.call
    source.counter.refresh
    source.select_opnsense_target('original')
    expect(PortTransition[old.id]).to be_nil
    expect(source.pending_apply_port).to eq(23_456)
    expect(source.pending_apply_transition_ids).to eq([])
    expect(source.unresolved_opnsense_save_ids(23_456)).to eq([])
  end

  it 'returns stat snapshots as data objects keyed by source id' do
    source = Source.create(name: 'proton')
    source.seed_tables
    source.set_current_port(1234)

    snapshot = Stat.by_source_id[source.id]

    expect(snapshot).to be_a(Stat::Snapshot)
    expect(snapshot.current_port).to eq(1234)
    expect(snapshot[:current_port]).to eq(1234)
  end

  it 'returns stat snapshots keyed by source name' do
    source = Source.create(name: 'opnsense')
    source.seed_tables
    source.set_current_port(4321)

    snapshot = Stat.by_source_name['opnsense']

    expect(snapshot.source_name).to eq('opnsense')
    expect(snapshot.current_port).to eq(4321)
  end
end
