require_relative '../service/integration_error'
require_relative '../framework/lifecycle'

class CheckForNewReleases # rubocop:disable Style/Documentation
  include SuckerPunch::Job
  CHECK_INTERVAL = 60 * 60 * 6

  def perform
    Framework::Lifecycle::INSTANCE.run_background { check_releases }
  end

  private

  def check_releases
    initialize_dependencies
    @logger.info('[CheckForNewReleases] starting new releases job...')

    run_loop_iteration until Framework::Lifecycle::INSTANCE.stopping?
  end

  def initialize_dependencies
    @helpers = Service::Helpers.new
    @github = Service::Github.new
    @logger = @helpers.logger_instance
  end

  def run_loop_iteration # rubocop:disable Metrics/MethodLength
    @logger.info('[CheckForNewReleases] checking for new releases...')

    unless @helpers.release_build?
      persist_notification(nil, false)
      @logger.info("[CheckForNewReleases] #{@helpers.app_version} build does not track release updates")
      return
    end

    tag = @github.get_most_recent_tag
    update_available = @helpers.update_available?(tag)
    persist_notification(tag, update_available)
    log_update_status(update_available)
  rescue StandardError => e
    log_error(e)
  ensure
    sleep_until_next_check
  end

  def persist_notification(tag, update_available)
    Notification.update_or_create(
      { name: 'update_available' },
      info: tag,
      active: update_available
    )
  end

  def log_update_status(update_available)
    if update_available
      @logger.info('[CheckForNewReleases] an update is available')
    else
      @logger.info('[CheckForNewReleases] no update available')
    end
  end

  def log_error(error)
    @logger.error('[CheckForNewReleases] error while checking for releases:')
    @logger.error(Service::IntegrationError.describe(error))
  end

  def sleep_until_next_check
    @logger.info('[CheckForNewReleases] sleeping for 6 hours')
    Framework::Lifecycle::INSTANCE.wait_until(Framework::Lifecycle.clock + CHECK_INTERVAL)
  end
end
