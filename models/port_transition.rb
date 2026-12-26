require_relative '../framework/events'

class PortTransition < Sequel::Model # rubocop:disable Style/Documentation,Metrics/ClassLength
  RETENTION_LIMIT = 500
  Page = Data.define(:records, :total_records, :current_page, :per_page, :total_pages, :from, :to)
  SYNC_COLUMNS = {
    'opnsense' => {
      synced_at: :opnsense_synced_at,
      error_at: :opnsense_error_at,
      skipped: :opnsense_skipped
    }.freeze,
    'qbit' => {
      synced_at: :qbit_synced_at,
      error_at: :qbit_error_at,
      skipped: :qbit_skipped
    }.freeze
  }.freeze

  def after_save
    super
    db.after_commit(savepoint: true) do
      Framework::Events.publish(:history_changed)
      Framework::Events.publish(:status_changed)
    end
  end

  def self.record_transition(previous_port:, new_port:, opnsense_skipped:, qbit_skipped:, detected_at: Time.now,
                             source_name: 'proton', opnsense_target: nil) # rubocop:disable Metrics/ParameterLists,Metrics/MethodLength
    db.transaction do
      create(
        source_name: source_name,
        previous_port: normalize_previous_port(previous_port),
        new_port: new_port.to_i,
        detected_at: detected_at,
        opnsense_skipped: opnsense_skipped,
        opnsense_target: opnsense_target,
        qbit_skipped: qbit_skipped
      ).tap { prune! }
    end
  end

  def self.mark_synced(source, port, at: Time.now, source_name: 'proton', target: nil)
    columns = SYNC_COLUMNS.fetch(source.to_s)
    transition = latest_for_port(port, source_name, target:)
    return unless transition
    return transition if transition.public_send(columns[:synced_at]) && !transition.public_send(columns[:error_at])

    transition.update(columns[:synced_at] => at, columns[:error_at] => nil)
    transition
  end

  def self.mark_error(source, port, at: Time.now, source_name: 'proton', target: nil)
    columns = SYNC_COLUMNS.fetch(source.to_s)
    transition = latest_for_port(port, source_name, target:)
    return unless transition

    transition.update(columns[:synced_at] => nil, columns[:error_at] => at)
    transition
  end

  def self.sync_error?(source, port, source_name: 'proton')
    latest_for_port(port, source_name)&.sync_status(source) == 'error'
  end

  # Record configuration reconciliation for participating histories using the existing API fields.
  def self.mark_opnsense_apply_acknowledged(port, transition_ids:, at: Time.now, target: nil)
    transitions = where(id: transition_ids, new_port: port.to_i, opnsense_skipped: false)
    transitions = transitions.where(opnsense_target: target) if target
    transitions.each do |transition|
      next if transition.sync_status('opnsense') == 'synced'

      transition.update(opnsense_synced_at: at, opnsense_error_at: nil)
    end
  end

  def self.paginate(page:, per_page:) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
    total_records = count
    total_pages = [((total_records + per_page - 1) / per_page), 1].max
    current_page = page.clamp(1, total_pages)
    offset = (current_page - 1) * per_page
    records = order(Sequel.desc(:detected_at), Sequel.desc(:id)).limit(per_page, offset).all

    Page.new(
      records: records,
      total_records: total_records,
      current_page: current_page,
      per_page: per_page,
      total_pages: total_pages,
      from: total_records.zero? ? 0 : offset + 1,
      to: offset + records.length
    )
  end

  def sync_status(source)
    columns = SYNC_COLUMNS.fetch(source.to_s)
    return 'skipped' if public_send(columns[:skipped])
    return 'synced' if public_send(columns[:synced_at])
    return 'error' if public_send(columns[:error_at])

    'pending'
  end

  def self.latest_for_port(port, source_name, target: nil)
    transitions = where(new_port: port.to_i, source_name: source_name)
    transitions = transitions.where(opnsense_target: target) if target
    transitions.order(Sequel.desc(:id)).first
  end

  def self.identify_opnsense_target(port, source_name, pending_target, target, startup_scope: nil)
    # A delayed capture can only claim history marked with its proven startup revision.
    transition = latest_for_port(port, source_name, target: [pending_target, startup_scope].compact)
    return unless transition

    values = { opnsense_target: target }
    values[:opnsense_skipped] = false if transition.opnsense_target == startup_scope
    transition.update(values)
  end

  def self.normalize_previous_port(port)
    port = port.to_i
    port.positive? ? port : nil
  end
  private_class_method :normalize_previous_port

  def self.prune!
    expired_ids = order(Sequel.desc(:detected_at), Sequel.desc(:id))
                  .offset(RETENTION_LIMIT)
                  .select_map(:id)
    return if expired_ids.empty?

    where(id: expired_ids).delete
    Source[name: 'opnsense']&.prune_opnsense_transition_ids
  end
  private_class_method :prune!
end
