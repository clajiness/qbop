require 'json'
require_relative '../service/synchronization_configuration'

class Source < Sequel::Model # rubocop:disable Style/Documentation,Metrics/ClassLength
  REPLACEMENT_SAVES = 'replacement_saves'.freeze
  SAVED_PORT = 'saved_port'.freeze
  ACKNOWLEDGED_PORT = 'acknowledged_port'.freeze
  STATS_TARGET = 'stats_target'.freeze
  APPLY_ATTEMPTS = 'apply_attempts'.freeze
  UNSCOPED_APPLY = 'unscoped_pending_apply'.freeze
  WRITE_LOCK = Mutex.new
  private_constant :WRITE_LOCK
  private_constant :REPLACEMENT_SAVES, :SAVED_PORT, :ACKNOWLEDGED_PORT, :STATS_TARGET, :APPLY_ATTEMPTS, :UNSCOPED_APPLY

  one_to_one :counter
  one_to_one :stat

  def transaction
    # Reserve SQLite's writer before reading, and let sibling synchronization
    # threads wait on Ruby's mutex without holding a SQLite transaction.
    WRITE_LOCK.synchronize do
      db.transaction(mode: :immediate, savepoint: true) do
        db.after_rollback(savepoint: true) do
          # Sequel's cached associations still hold any rolled-back updates.
          associations.clear
        end
        yield
      end
    end
  end

  # stats methods
  def set_last_checked
    stat.update(last_checked: Time.now)
  end

  def get_last_checked
    stat.last_checked
  end

  def set_current_port(port)
    stat.update(current_port: port)
  end

  def get_current_port
    stat.current_port
  end

  def set_updated_at
    stat.update(updated_at: Time.now)
  end

  def get_updated_at
    stat.updated_at
  end

  def updated?
    !get_updated_at.nil?
  end

  def set_same_port
    return unless get_last_checked && get_updated_at

    seconds = get_last_checked - get_updated_at
    return unless seconds > get_same_port

    stat.update(same_port: seconds.to_i)
  end

  def get_same_port
    stat.same_port
  end

  # counters methods

  def change
    counter.update(change: true)
  end

  def reset_change
    counter.update(change: false)
  end

  def change?
    counter.change
  end

  def increment_attempt
    counter.update(attempt: counter.attempt + 1)
  end

  def reset_attempt
    counter.update(attempt: 0)
  end

  def attempt
    counter.attempt
  end

  # Target apply state, currently used only by OPNsense.
  def select_opnsense_target(target)
    current = counter.opnsense_target
    return if current == target

    pending = opnsense_pending_applies.except(SAVED_PORT, ACKNOWLEDGED_PORT, STATS_TARGET, APPLY_ATTEMPTS)
    pending[current || UNSCOPED_APPLY] = [pending_apply_port, pending_apply_transition_ids] if pending_apply_port
    port, ids = pending.delete(target)
    values = pending_apply_values(port, ids)
    persist_opnsense_state(pending, opnsense_target: target, attempt: 0, change: false, **values)
  end

  def pending_apply_port
    counter.pending_apply_port
  end

  def pending_apply_transition_ids
    JSON.parse(counter.pending_apply_transition_ids || '[]')
  end

  def set_pending_apply(port, transition_ids)
    counter.update(pending_apply_values(port, transition_ids))
  end

  def unresolved_opnsense_save_ids(port)
    unresolved_opnsense_saves[port.to_s]
  end

  def opnsense_saved_port
    opnsense_pending_applies[SAVED_PORT]
  end

  def opnsense_acknowledged_port
    opnsense_pending_applies[ACKNOWLEDGED_PORT]
  end

  def opnsense_status_stat
    state = opnsense_pending_applies
    snapshot = stat.to_snapshot(name)
    return snapshot if state[STATS_TARGET] == counter.opnsense_target

    # The singleton stats row can still contain another target's last completed update.
    snapshot.with(current_port: state.fetch(SAVED_PORT, 0), updated_at: nil, same_port: 0)
  end

  def opnsense_apply_required?(port)
    !pending_apply_port.nil? || opnsense_acknowledged_port != port
  end

  def observe_opnsense_saved_port(port)
    pending = opnsense_pending_applies
    pending[STATS_TARGET] ||= counter.opnsense_target if pending[ACKNOWLEDGED_PORT]
    pending.delete(ACKNOWLEDGED_PORT) if pending[ACKNOWLEDGED_PORT] != port
    pending[SAVED_PORT] = port
    persist_opnsense_state(pending)
    set_last_checked
  end

  def invalidate_opnsense_acknowledgment
    transaction do
      associations.delete(:counter)
      clear_opnsense_acknowledgment
    end
    Service::SynchronizationConfiguration.invalidate_opnsense_acknowledgment
  end

  def clear_opnsense_acknowledgment
    pending = opnsense_pending_applies
    persist_opnsense_state(pending) if pending.delete(ACKNOWLEDGED_PORT)
  end

  # After a failed initial apply and retry, leave one poll for readback before trying again.
  def defer_opnsense_apply_retry?(port)
    pending = opnsense_pending_applies
    return false unless pending.fetch(APPLY_ATTEMPTS, {}) == { 'port' => port, 'count' => 2 }

    pending[APPLY_ATTEMPTS]['count'] = 1
    persist_opnsense_state(pending)
    true
  end

  def begin_opnsense_apply(port)
    raise Sequel::Error, 'OPNsense apply port does not match the pending intent' unless pending_apply_port == port

    pending = opnsense_pending_applies
    attempts = pending.fetch(APPLY_ATTEMPTS, {})
    count = attempts['port'] == port ? attempts.fetch('count') + 1 : 1
    pending[APPLY_ATTEMPTS] = { 'port' => port, 'count' => [count, 2].min }
    pending.delete(ACKNOWLEDGED_PORT)
    persist_opnsense_state(pending)
  end

  # Save the intent before sending the request. More than one port can have
  # an unacknowledged save, and another save's response cannot resolve it.
  def stage_opnsense_save(port, transition_id)
    saves = unresolved_opnsense_saves
    previously_unresolved = saves.key?(port.to_s)
    ids = opnsense_apply_ids(port, transition_id, saves)
    saves[port.to_s] = ids
    active = pending_apply_port
    values = active && active != port ? {} : pending_apply_values(port, ids)
    update_opnsense_saves(saves, **values)
    previously_unresolved
  end

  def confirm_opnsense_save(port, previously_unresolved:)
    saves = unresolved_opnsense_saves
    ids = saves.fetch(port.to_s)
    saves.delete(port.to_s) unless previously_unresolved
    update_opnsense_saves(saves, **pending_apply_values(port, ids))
  end

  def record_opnsense_apply(port, transition_id)
    saves = unresolved_opnsense_saves
    ids = opnsense_apply_ids(port, transition_id, saves)
    saves[port.to_s] = ids if saves.key?(port.to_s)
    update_opnsense_saves(saves, **pending_apply_values(port, ids))
  end

  def complete_opnsense_apply(port)
    raise Sequel::Error, 'OPNsense apply port does not match the pending intent' unless pending_apply_port == port

    pending = opnsense_pending_applies
    saves = unresolved_opnsense_saves(pending)
    # The acknowledgment resolves local work for this port. It cannot identify which
    # timed-out saves reached the firewall or whether another copy is in flight.
    saves[port.to_s] = [] if saves.key?(port.to_s)
    pending.delete(APPLY_ATTEMPTS)
    pending.merge!(SAVED_PORT => port, ACKNOWLEDGED_PORT => port, STATS_TARGET => counter.opnsense_target)
    update_opnsense_saves(saves, pending:, **pending_apply_values(nil, nil))
  end

  def prune_opnsense_transition_ids
    return unless counter

    pending = opnsense_pending_applies
    ids = pending_apply_transition_ids
    return if pending.empty? && ids.empty?

    live_ids = PortTransition.select_map(:id).to_set
    prune_saved_opnsense_transition_ids(pending, live_ids)
    active_ids = ids.select { |id| live_ids.include?(id) }
    persist_opnsense_state(pending, **pending_apply_values(pending_apply_port, active_ids))
  end

  def clear_pending_apply
    set_pending_apply(nil, nil)
  end

  # initialize methods

  def seed_tables
    Stat.find_or_create(source_id: id) do |record|
      record.current_port = 0
      record.same_port = 0
    end

    Counter.find_or_create(source_id: id) do |record|
      record.attempt = 0
      record.change = false
    end

    associations.delete(:stat)
    associations.delete(:counter)
  end

  private

  def opnsense_pending_applies
    # Earlier builds cached a verified port per alias. A new cycle establishes
    # the acknowledgment for the currently selected alias.
    JSON.parse(counter&.opnsense_inactive_pending_applies || '{}').except('verified_applies')
  end

  def pending_apply_values(port, transition_ids)
    { pending_apply_port: port, pending_apply_transition_ids: port && JSON.generate(transition_ids) }
  end

  def unresolved_opnsense_saves(pending = opnsense_pending_applies)
    normalize_opnsense_saves(pending.dig(REPLACEMENT_SAVES, counter.opnsense_target.to_s))
  end

  def normalize_opnsense_saves(saves)
    # Earlier 7A builds stored just one replacement as [port, transition IDs].
    return { saves.first.to_s => saves.last } if saves.is_a?(Array)

    saves || {}
  end

  def opnsense_apply_ids(port, transition_id, saves)
    active_ids = pending_apply_port == port ? pending_apply_transition_ids : []
    (active_ids + saves.fetch(port.to_s, []) + [transition_id]).compact.uniq
  end

  def prune_saved_opnsense_transition_ids(pending, live_ids)
    pending.each_value { |intent| intent.last.select! { |id| live_ids.include?(id) } if intent.is_a?(Array) }
    pending.fetch(REPLACEMENT_SAVES, {}).transform_values! do |saves|
      normalize_opnsense_saves(saves).transform_values { |ids| ids.select { |id| live_ids.include?(id) } }
    end
  end

  def update_opnsense_saves(saves, pending: opnsense_pending_applies, **values)
    by_target = pending[REPLACEMENT_SAVES] ||= {}
    target = counter.opnsense_target.to_s
    if saves.empty?
      by_target.delete(target)
      pending.delete(REPLACEMENT_SAVES) if by_target.empty?
    else
      by_target[target] = saves
    end
    persist_opnsense_state(pending, **values)
  end

  def persist_opnsense_state(pending, **values)
    counter.update(**values, opnsense_inactive_pending_applies: pending.empty? ? nil : JSON.generate(pending))
  end
end
