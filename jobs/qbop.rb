require_relative '../service/integration_error'
require_relative '../service/integration_synchronization'
require_relative '../service/port_source'
require_relative '../service/synchronization_health'
require_relative '../service/synchronization_configuration'

# Qbop is a class responsible for managing the synchronization of port forwarding settings
# between the selected port source, OPNsense firewall, and qBittorrent.
class Qbop # rubocop:disable Metrics/ClassLength
  include SuckerPunch::Job
  WORKER_LOCK = Mutex.new
  RETRY_DELAY = 5
  OPNSENSE_APPLY_RETRY_DELAY = 60
  DOWNSTREAM = { opnsense_interface_addr: :opnsense_skip, qbit_addr: :qbit_skip }.freeze
  SOURCE_SETTINGS = (Service::Settings.keys -
    DOWNSTREAM.flat_map { |address, skip| Service::IntegrationDestinations.keys(address) - [skip] }).freeze
  Observation = Data.define(:port, :generation, :expires_at, :poll_number)
  Downstream = Struct.new(:config, :capture_error, :startup_revision, :retry_at)
  private_constant :WORKER_LOCK, :RETRY_DELAY, :OPNSENSE_APPLY_RETRY_DELAY, :DOWNSTREAM, :SOURCE_SETTINGS,
                   :Observation, :Downstream

  def perform
    lifecycle.run_background { run_worker }
  end

  private

  def run_worker
    return unless WORKER_LOCK.try_lock

    begin
      result = prepare_worker
      result = supervise_polls if result == :ready
    ensure
      Service::IntegrationSynchronization.stop(@integration_snapshots)
      health.worker = :stopped unless result == :configuration_error
      WORKER_LOCK.unlock
    end
  end

  def prepare_worker
    health.worker = :starting
    until lifecycle.stopping?
      result = initialize_worker
      return result unless result == :retry

      lifecycle.wait_until(monotonic_now + RETRY_DELAY)
    end
  end

  def initialize_worker
    initialize_dependencies
    log_startup
    :ready
  rescue Service::PortSource::ConfigurationError, Service::Settings::ConfigurationError,
         Service::IntegrationError::InvalidConfiguration => e
    report_worker_failure(:configuration_error, 'startup configuration error; restart after correcting it', e)
    :configuration_error
  rescue StandardError => e
    report_worker_failure(:retrying, 'startup failed; retrying', e)
    :retry
  end

  def supervise_polls
    until lifecycle.stopping?
      begin
        return run_polls
      rescue StandardError => e
        report_worker_failure(:retrying, 'synchronization interrupted; retrying', e)
        lifecycle.wait_until(monotonic_now + RETRY_DELAY)
      end
    end
  end

  def run_polls
    start_downstream_worker if port_source_name == 'proton'
    poll_until_shutdown
  ensure
    @proton_observation = nil
    @proton_observations&.clear
    @proton_observations&.close
    @downstream_worker&.join
  end

  def poll_until_shutdown
    until lifecycle.stopping?
      recover_downstream_worker if @downstream_worker && !@downstream_worker.alive?

      started_at = monotonic_now
      interval = poll_once(started_at)
      return interval if interval == :configuration_error

      deadline = [started_at + interval, monotonic_now + 1].max
      log_poll_wait(interval)
      lifecycle.wait_until(deadline)
    end
  end

  def poll_once(started_at)
    health.worker = :running
    result = run_loop_iteration(started_at)
    return result if result == :configuration_error

    result ? poll_interval : source_retry_interval
  rescue StandardError => e
    @proton_observation = nil if @proton_observations
    report_worker_failure(:retrying, 'poll failed; retrying', e)
    [poll_interval, RETRY_DELAY].min
  end

  def recover_downstream_worker
    @logger.error('Proton downstream worker exited; restarting downstream synchronization')
    start_downstream_worker
  end

  def start_downstream_worker
    @proton_observations = Queue.new
    @downstream_worker = Thread.new { run_downstream_worker }
  end

  def run_downstream_worker
    Thread.current.report_on_exception = false
    while (observation = @proton_observations.pop)
      break if lifecycle.stopping?

      reconcile_proton_port(observation)
    end
  ensure
    health.invalidate_downstream
    Framework::Events.publish(:status_changed)
  end

  def reconcile_proton_port(observation)
    @downstream_log_context = [Thread.current, observation.poll_number]
    @reconciling_generation = observation.generation
    synchronize_port(observation.port)
    Framework::Events.publish(:status_changed)
  rescue StandardError => e
    log_error('Downstream synchronization', e)
  ensure
    @reconciling_generation = nil
    @downstream_log_context = nil
  end

  def lifecycle = Framework::Lifecycle::INSTANCE
  def health = Service::SynchronizationHealth::INSTANCE
  def monotonic_now = Framework::Lifecycle.clock

  def poll_interval
    interval = @config.fetch(:loop_freq)
    port_source_name == 'proton' ? [interval, Service::Proton::MAX_POLL_INTERVAL].min : interval
  end

  def source_retry_interval
    port_source_name == 'proton' ? [poll_interval, RETRY_DELAY].min : poll_interval
  end

  def report_worker_failure(state, label, error)
    health.worker = state
    diagnostic = case error
                 when Service::PortSource::ConfigurationError, Service::Settings::ConfigurationError then error.message
                 else Service::IntegrationError.describe(error)
                 end
    (@logger || SuckerPunch.logger).error("qbop #{label} (#{error.class}): #{diagnostic}")
  rescue StandardError
    warn "qbop #{label} (#{error.class})"
  end

  def initialize_dependencies
    @helpers = Service::Helpers.new
    @logger = @helpers.logger_instance
    @opnsense = @qbit = nil
    @downstream = DOWNSTREAM.transform_values { Downstream.new }
    capture_integrations
    @port_data = Source[name: port_source_name] || Source.find_or_create(name: port_source_name).tap(&:seed_tables)
    @opnsense_data = Source[name: 'opnsense']
    @qbit_data = Source[name: 'qbit']
    Service::SynchronizationConfiguration.capture(@config)
  end

  def capture_integrations
    @integration_snapshots = Service::IntegrationSynchronization.capture { initialize_integrations }
    return unless @port_source && @config[:port_source] == 'gluetun'

    Service::IntegrationSynchronization.record_https_verification(:gluetun_addr, @integration_snapshots, @config)
  end

  def initialize_integrations
    Setting.db.transaction(mode: :immediate) do
      @config = @helpers.env_variables(keys: SOURCE_SETTINGS).dup
      @port_source, @port_source_error = build_port_source
      DOWNSTREAM.each do |address, skip|
        capture_downstream_config(address) unless @helpers.true?(@config[skip])
      end
      @config.freeze
    end
  end

  def build_port_source
    @helpers.bind_integration!(:gluetun_addr, @config) if Service::PortSource.name(@config) == 'gluetun'
    [Service::PortSource.build(@helpers, @config), nil]
  rescue Service::IntegrationDestinations::ConfirmationRequired => e
    [nil, Service::IntegrationSynchronization::ConfigurationChanged.safe(Service::IntegrationError.describe(e))]
  end

  def capture_downstream_config(address)
    target = @downstream.fetch(address)
    target.startup_revision = @helpers.integration_revision(address)
    keys = Service::IntegrationDestinations.keys(address) - [DOWNSTREAM.fetch(address)]
    config = @helpers.env_variables(keys:).slice(*keys)
    Setting.db.transaction(savepoint: true) { @helpers.bind_integration!(address, config) }
    @config.merge!(config)
  rescue StandardError => e
    target.capture_error = e
  end

  def initialize_downstream(address, label)
    target = @downstream.fetch(address)
    return if lifecycle.stopping? || (target.retry_at && monotonic_now < target.retry_at)

    config = downstream_config(address, target)
    yield(config).tap do
      Service::IntegrationSynchronization.record_https_verification(address, @integration_snapshots, config)
    end
  rescue StandardError => e
    defer_downstream_initialization(target, label, e)
  end

  def downstream_config(address, target)
    error = target.capture_error
    return target.config || @config unless error

    raise error if invalid_downstream_config?(error)

    revision = target.startup_revision
    raise Service::IntegrationError::ConfigurationError.safe('Restart to capture integration settings.') unless revision

    config = @config.merge(@helpers.integration_connection(address, expected_revision: revision)).freeze
    Service::IntegrationSynchronization.refresh_revision(address, @integration_snapshots, config)
    target.config = config
    target.capture_error = nil
    config
  end

  def invalid_downstream_config?(error)
    error.is_a?(Service::Settings::ConfigurationError) ||
      error.is_a?(Service::IntegrationError::InvalidConfiguration) ||
      error.is_a?(Service::IntegrationDestinations::StaleRevision)
  end

  def defer_downstream_initialization(target, label, error)
    invalid_config = invalid_downstream_config?(error)
    target.retry_at = invalid_config ? Float::INFINITY : monotonic_now + RETRY_DELAY
    log_error("#{label} #{invalid_config ? 'configuration' : 'initialization'}", error)
    nil
  end

  def log_startup
    @logger.info("starting qbop #{@config[:script_version]} (#{@config[:commit_sha]})")
    @logger.info("Polling #{port_source_label} every #{poll_interval} seconds")
  end

  def run_loop_iteration(started_at = monotonic_now)
    @poll_number = @poll_number.to_i + 1
    @logger.info("---------- #{port_source_label} poll ##{@poll_number} ----------")
    synchronize_from_port_source(started_at)
  rescue Service::Proton::ConfigurationError, Service::IntegrationSynchronization::ConfigurationChanged => e
    @proton_observation = nil if @proton_observations
    report_worker_failure(:configuration_error, 'port source configuration error', e)
    :configuration_error
  ensure
    # Failed checks can make the time-based connection indicators stale.
    Framework::Events.publish(:status_changed)
  end

  def log_poll_wait(interval)
    @logger.info("Next #{port_source_label} poll in up to #{interval} seconds")
  end

  def synchronize_from_port_source(started_at)
    source = :gluetun_addr if port_source_name == 'gluetun'
    port = if source
             with_current_integration(source, port_source_label) { observe_port(started_at) }
           elsif @proton_observations
             handle_port_forwarding
           else
             observe_port(started_at)
           end
    @proton_observations ? offer_proton_port(port, started_at) : synchronize_port(port, source:)
    port
  end

  def offer_proton_port(port, started_at) # rubocop:disable Metrics/MethodLength
    # Keep an in-flight observation eligible through renewals of the same
    # mapping. Losing the mapping or changing ports permanently supersedes it.
    if port
      previous = @proton_observation
      generation = previous&.port == port ? previous.generation : Object.new.freeze
      @proton_observation = Observation.new(port:, generation:, expires_at: started_at + Service::Proton::LEASE_SECONDS,
                                            poll_number: @poll_number)
      health.observed(port, at: started_at, generation:)
    else
      @proton_observation = nil
    end
    @proton_observations.clear
    @proton_observations.push(@proton_observation) if @proton_observation
  end

  def observe_port(started_at)
    port = handle_port_forwarding
    health.observed(port, at: started_at) if port
    port
  end

  def synchronize_port(forwarded_port, source: nil)
    return if forwarded_port.nil? || !target_work_allowed?(forwarded_port)

    with_current_integration(:opnsense_interface_addr, 'OPNsense', source:) { handle_opnsense(forwarded_port, source:) }
    return unless target_work_allowed?(forwarded_port)

    with_current_integration(:qbit_addr, 'qBit', source:) { handle_qbit(forwarded_port, source:) }
  end

  def target_work_allowed?(port)
    return false if lifecycle.stopping?
    return true unless @proton_observations

    observation = @proton_observation
    observation && observation.generation == @reconciling_generation &&
      observation.port == port && monotonic_now < observation.expires_at
  end

  def with_current_integration(address, label, source: nil, &block)
    Service::IntegrationSynchronization.run(address, @integration_snapshots, source:, &block)
  rescue Service::IntegrationSynchronization::ConfigurationChanged => e
    raise if address == :gluetun_addr

    log_error(label, e)
    nil
  rescue Service::IntegrationError => e
    log_error(label, e)
    nil
  end

  def port_source_label
    port_source_name.capitalize
  end

  def port_source_name
    @port_source&.name || Service::PortSource.name(@config)
  end

  def handle_port_forwarding # rubocop:disable Metrics/MethodLength
    raise @port_source_error if @port_source_error

    forwarded_port = read_forwarded_port
    if forwarded_port.nil?
      @logger.error("#{port_source_label} didn't return a forwarded port.")
    else
      changed = persist_port_observation(forwarded_port)
      @logger.info("#{port_source_label} returned the #{'new ' if changed}forwarded port #{forwarded_port}")
    end

    forwarded_port
  rescue Service::Proton::ConfigurationError, Service::IntegrationSynchronization::ConfigurationChanged
    raise
  rescue StandardError => e
    log_error(port_source_label, e)
    nil
  end

  def read_forwarded_port
    port = @port_source.current_port
    return port if port.nil? || valid_forwarded_port?(port)

    raise Service::IntegrationError.safe('forwarded port is outside the valid range')
  end

  def persist_port_observation(forwarded_port) # rubocop:disable Metrics/MethodLength
    @port_data.transaction do
      @port_data.set_last_checked
      previous_port = @port_data.get_current_port
      if previous_port == forwarded_port
        @port_data.set_updated_at unless @port_data.updated?
        @port_data.set_same_port
        false
      else
        record_port_transition(previous_port, forwarded_port)
        @port_data.set_current_port(forwarded_port)
        @port_data.set_updated_at
        true
      end
    end
  end

  def handle_opnsense(forwarded_port, source: nil)
    if @helpers.true?(@config[:opnsense_skip])
      log_sync(:info, 'OPNsense check skipped')
      return
    end

    @opnsense ||= initialize_downstream(:opnsense_interface_addr, 'OPNsense') { |config| Service::Opnsense.new(config) }
    return unless @opnsense

    uuid, action = check_opnsense_alias(forwarded_port, source)
    reconcile_opnsense(action, uuid, forwarded_port) if uuid && target_work_allowed?(forwarded_port)
  rescue StandardError => e
    log_error('OPNsense', e)
  end

  def reconcile_opnsense(action, uuid, port)
    health.invalidate(:opnsense) unless action == :matched
    case action
    when :apply then apply_opnsense_changes(port, uuid)
    when :write then update_opnsense_alias(port, uuid)
    when :matched then mark_reconciled(:opnsense, port)
    end
  end

  def check_opnsense_alias(forwarded_port, source) # rubocop:disable Metrics/MethodLength
    # Retry a failed local observation before accepting another remote read.
    persist_opnsense_read
    uuid = @opnsense.get_alias_uuid
    target = scoped_opnsense_target(opnsense_alias_scope, uuid)
    observe_opnsense_identity(target)
    alias_port = @opnsense.get_alias_value(uuid, exact_port: true)
    observed = record_opnsense_read(target, alias_port)
    Service::IntegrationSynchronization.check_running!(@integration_snapshots, source) if source
    return unless target_work_allowed?(forwarded_port)

    commit_opnsense_completion(alias_port) if @opnsense_completion
    action = opnsense_action(uuid, alias_port, forwarded_port, observed:)
    Service::SynchronizationConfiguration.observe_opnsense(opnsense_alias_scope, target)
    [uuid, action]
  rescue StandardError
    Service::SynchronizationConfiguration.clear_opnsense_observation unless uuid
    raise
  end

  def observe_opnsense_identity(target)
    Service::SynchronizationConfiguration.clear_opnsense_observation(unless_target: target)
    record_opnsense_read(target, nil) if @last_opnsense_read&.first != target
  end

  def record_opnsense_read(target, saved_port)
    # A read can invalidate prior evidence even when its source port has
    # changed during HTTP. Only the current generation can authorize a write.
    evidence = [target, saved_port, Service::SynchronizationConfiguration.opnsense_ack_revision]
    @opnsense_completion = nil if @opnsense_completion != evidence
    observation = [target, saved_port]
    health.invalidate(:opnsense) if @last_opnsense_read != observation
    @last_opnsense_read = @uncommitted_opnsense_read = observation
    persist_opnsense_read
  end

  def persist_opnsense_read
    return unless @uncommitted_opnsense_read

    target, port = @uncommitted_opnsense_read
    observed = opnsense_transaction { persist_opnsense_evidence(target, port) }
    @uncommitted_opnsense_read = nil
    observed
  end

  def persist_opnsense_evidence(target, port)
    if @opnsense_data.counter.opnsense_target != target
      @opnsense_data.clear_opnsense_acknowledgment
      false
    elsif port
      @opnsense_data.observe_opnsense_saved_port(port)
      true
    end
  end

  def opnsense_action(uuid, alias_port, forwarded_port, observed:) # rubocop:disable Metrics/MethodLength,Metrics/AbcSize,Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
    opnsense_transaction do
      next unless target_work_allowed?(forwarded_port)

      select_opnsense_target(uuid, forwarded_port)
      @opnsense_data.observe_opnsense_saved_port(alias_port) unless observed
      pending_port = @opnsense_data.pending_apply_port
      next if @opnsense_data.defer_opnsense_apply_retry?(forwarded_port)
      next if waiting_to_retry_apply?(forwarded_port)

      if alias_port == forwarded_port && @opnsense_data.opnsense_apply_required?(alias_port)
        @opnsense_data.record_opnsense_apply(forwarded_port, opnsense_transition_id(forwarded_port))
        next :apply
      end
      next :write if pending_port == forwarded_port.to_i

      unless pending_port || @opnsense_data.unresolved_opnsense_save_ids(alias_port)
        @opnsense_data.set_current_port(alias_port)
      end
      write = sync_target_port(@opnsense_data, alias_port, forwarded_port, 'OPNsense', 'opnsense')
      next :write if write

      :matched if alias_port == forwarded_port
    end
  end

  def handle_qbit(forwarded_port, source: nil) # rubocop:disable Metrics/MethodLength
    if @helpers.true?(@config[:qbit_skip])
      log_sync(:info, 'qBit check skipped')
      return
    end

    @qbit ||= initialize_downstream(:qbit_addr, 'qBit') { |config| Service::Qbit.new(config) }
    return unless @qbit

    qbt_port = @qbit.qbt_app_preferences
    Service::IntegrationSynchronization.check_running!(@integration_snapshots, source) if source
    return unless target_work_allowed?(forwarded_port)

    reconcile_qbit(qbt_port, forwarded_port)
  rescue StandardError => e
    log_error('qBit', e)
  end

  def reconcile_qbit(current_port, forwarded_port)
    write = @qbit_data.transaction do
      @qbit_data.set_current_port(current_port)
      @qbit_data.set_last_checked if current_port
      sync_target_port(@qbit_data, current_port, forwarded_port, 'qBit', 'qbit')
    end
    return mark_reconciled(:qbit, forwarded_port) if current_port.to_i == forwarded_port

    health.invalidate(:qbit)
    update_qbit_port(forwarded_port) if write && target_work_allowed?(forwarded_port)
  end

  def sync_target_port(source_data, current_port, forwarded_port, source_name, history_source = nil) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength,Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
    current_port = current_port.to_i
    forwarded_port = forwarded_port.to_i

    unless valid_forwarded_port?(forwarded_port)
      log_sync(:info, "#{source_name} rejected #{port_source_label}'s forwarded port " \
                      'as it is not within a valid range of 1-65535')
      return false
    end

    if current_port != forwarded_port
      source_data.increment_attempt
      source_data.change if source_data.attempt >= @config[:required_attempts]
      log_sync(:info, "#{source_name} port #{current_port} does not match #{port_source_label} forwarded port " \
                      "#{forwarded_port}. Attempt #{source_data.attempt} of #{@config[:required_attempts]}.")
      return source_data.change?
    end

    source_data.reset_change if source_data.change?
    source_data.reset_attempt if source_data.attempt != 0
    log_sync(:info, "#{source_name} port #{current_port} matches #{port_source_label} forwarded port #{forwarded_port}")
    source_data.set_current_port(forwarded_port) if forwarded_port != source_data.get_current_port
    source_data.set_updated_at unless source_data.updated?
    source_data.set_same_port
    mark_transition(:mark_synced, history_source, forwarded_port) if history_source
    false
  end

  def opnsense_transaction
    @opnsense_data.transaction do
      # Source observations can prune history references while a request is in flight.
      @opnsense_data.counter.refresh
      yield
    end
  end

  def update_opnsense_alias(forwarded_port, uuid)
    previously_unresolved = opnsense_transaction do
      next unless target_work_allowed?(forwarded_port)

      @opnsense_data.stage_opnsense_save(forwarded_port, opnsense_transition_id(forwarded_port))
    end
    return if previously_unresolved.nil?

    perform_sync_write('opnsense', forwarded_port) { @opnsense.set_alias_value(forwarded_port, uuid) }
    opnsense_transaction { @opnsense_data.confirm_opnsense_save(forwarded_port, previously_unresolved:) }

    log_sync(:info, "OPNsense saved alias port #{forwarded_port}")
    apply_opnsense_changes(forwarded_port, uuid, admitted: true)
  end

  def waiting_to_retry_apply?(port)
    return false unless @opnsense_retry_deadlines

    now = monotonic_now
    @opnsense_retry_deadlines.delete_if { |_target_and_port, deadline| deadline <= now }
    @opnsense_retry_deadlines.key?([@opnsense_target, port])
  end

  def apply_opnsense_changes(forwarded_port, uuid, admitted: false)
    return unless begin_opnsense_apply(forwarded_port, admitted:)

    perform_sync_write('opnsense', forwarded_port) { reconfigure_opnsense_alias(forwarded_port, uuid) }
    @opnsense_completion = [@opnsense_target, forwarded_port, Service::SynchronizationConfiguration.opnsense_ack_revision]
    commit_opnsense_completion(forwarded_port)
  end

  def begin_opnsense_apply(port, admitted:)
    opnsense_transaction do
      # A save already admitted under this lock can finish its apply.
      @opnsense_data.begin_opnsense_apply(port) if admitted || target_work_allowed?(port)
    end
  end

  def commit_opnsense_completion(port)
    complete_opnsense_apply(port)
    @opnsense_completion = nil
    @opnsense_retry_deadlines&.delete([@opnsense_target, port])
    mark_reconciled(:opnsense, port)
    log_sync(:info, 'OPNsense acknowledged reconfigure and saved alias readback matched')
  end

  def complete_opnsense_apply(forwarded_port)
    opnsense_transaction do
      # The transaction may have committed before a notification or caller failed.
      next if @opnsense_data.pending_apply_port.nil? && @opnsense_data.opnsense_acknowledged_port == forwarded_port

      mark_source_updated(@opnsense_data, forwarded_port, 'opnsense')
      PortTransition.mark_opnsense_apply_acknowledged(forwarded_port,
                                                      transition_ids: @opnsense_data.pending_apply_transition_ids,
                                                      target: @opnsense_target)
      @opnsense_data.complete_opnsense_apply(forwarded_port)
    end
  end

  def reconfigure_opnsense_alias(forwarded_port, uuid)
    request_opnsense_reconfigure
    saved_port = @opnsense.get_alias_value(uuid, exact_port: true)
    unless saved_port == forwarded_port.to_i
      raise Service::IntegrationError.safe('OPNsense saved alias port did not match after apply')
    end

    @last_opnsense_read = [@opnsense_target, saved_port]
  rescue StandardError
    (@opnsense_retry_deadlines ||= {})[[@opnsense_target, forwarded_port]] = monotonic_now + OPNSENSE_APPLY_RETRY_DELAY
    record_opnsense_read(@opnsense_target, saved_port) if saved_port
    raise
  end

  def request_opnsense_reconfigure
    response = @opnsense.apply_changes
    result = Service::IntegrationError.json_object(response, 'OPNsense alias apply')
    return if response.status == 200 && result['status'] == 'ok'

    raise Service::IntegrationError.safe('OPNsense did not confirm the alias apply')
  end

  def opnsense_alias_scope
    target = @downstream&.fetch(:opnsense_interface_addr)
    config = target&.config
    return if config.nil? && target&.capture_error

    config ||= @config
    destination = Service::IntegrationDestinations.identity(:opnsense_interface_addr, config[:opnsense_interface_addr])
    Service::SynchronizationConfiguration.opnsense_alias_scope(destination, config[:opnsense_alias_name])
  end

  def scoped_opnsense_target(scope, uuid)
    Digest::SHA256.hexdigest(JSON.generate([scope, uuid.downcase])) if scope
  end

  def select_opnsense_target(uuid, port)
    scope = opnsense_alias_scope
    return unless scope

    @opnsense_target = scoped_opnsense_target(scope, uuid)
    @opnsense_data.select_opnsense_target(@opnsense_target)
    startup_scope = opnsense_startup_scope if @downstream&.fetch(:opnsense_interface_addr)&.config
    PortTransition.identify_opnsense_target(port, @port_source.name, scope, @opnsense_target, startup_scope:)
  end

  def opnsense_startup_scope
    revision = @downstream&.fetch(:opnsense_interface_addr)&.startup_revision
    "startup:#{revision}" if revision
  end

  def opnsense_transition_id(port)
    PortTransition.latest_for_port(port, @port_source.name, target: @opnsense_target)&.id
  end

  def update_qbit_port(forwarded_port)
    status = perform_sync_write('qbit', forwarded_port) { @qbit.qbt_app_set_preferences(forwarded_port).status }

    if status != 200
      PortTransition.mark_error('qbit', forwarded_port, source_name: @port_source.name)
      log_sync(:error, "qBit port was not updated - #{Service::IntegrationError.http_failure(status)}")
      return
    end

    @qbit_data.transaction { mark_source_updated(@qbit_data, forwarded_port, 'qbit') }
    mark_reconciled(:qbit, forwarded_port)
    log_sync(:info, "qBit port has been updated to #{forwarded_port}")
  end

  def mark_reconciled(target, port)
    health.reconciled(target, port, generation: @reconciling_generation)
  end

  def mark_source_updated(source_data, forwarded_port, history_source)
    source_data.reset_change
    source_data.reset_attempt
    source_data.set_current_port(forwarded_port)
    source_data.set_updated_at
    mark_transition(:mark_synced, history_source, forwarded_port)
  end

  def perform_sync_write(history_source, forwarded_port)
    yield
  rescue StandardError
    mark_transition(:mark_error, history_source, forwarded_port)
    raise
  end

  def mark_transition(operation, source, port)
    target = @opnsense_target if source == 'opnsense'
    PortTransition.public_send(operation, source, port, source_name: @port_source.name, target:)
  end

  def record_port_transition(previous_port, new_port)
    target = @downstream&.fetch(:opnsense_interface_addr)
    capture_pending = target&.capture_error && target.config.nil?
    PortTransition.record_transition(
      source_name: @port_source.name,
      previous_port: previous_port,
      new_port: new_port,
      opnsense_target: capture_pending ? opnsense_startup_scope : opnsense_alias_scope,
      opnsense_skipped: capture_pending || @helpers.true?(@config[:opnsense_skip]),
      qbit_skipped: @helpers.true?(@config[:qbit_skip])
    )
  end

  def valid_forwarded_port?(forwarded_port)
    (1..65_535).include?(forwarded_port.to_i)
  end

  def log_error(source_name, error)
    log_sync(:error, "#{source_name} has returned an error:")
    log_sync(:error, Service::IntegrationError.describe(error))
  end

  def log_sync(severity, message)
    # The source can log while downstream is still handling an earlier observation.
    thread, poll_number = @downstream_log_context
    message = "[Proton poll ##{poll_number}] #{message}" if thread == Thread.current && poll_number
    @logger.public_send(severity, message)
  end
end
