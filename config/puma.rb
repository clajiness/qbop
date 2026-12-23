require_relative '../framework/lifecycle'

# SuckerPunch and UI notifications share one process. Each SSE body occupies a
# request thread; the eight-subscriber cap leaves eight threads for ordinary HTTP.
workers 0
threads 2, 16
http_content_length_limit 128 * 1024
force_shutdown_after Framework::Lifecycle::HTTP_GRACE

after_booted do
  # The state hook drains jobs before Puma exits. This is SuckerPunch's exit fallback.
  SuckerPunch.shutdown_timeout = 1
  Qbop.perform_async
  CheckForNewReleases.perform_async
end

# Puma emits these server states outside its signal traps, before and after
# draining requests. The background and request grace periods run concurrently.
@config.events.register(:state) do |state|
  lifecycle = Framework::Lifecycle::INSTANCE
  case state
  when :stop, :restart, :halt
    lifecycle.shutdown
  when :done
    lifecycle.shutdown
    lifecycle.wait_for_background
  end
end
