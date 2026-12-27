# Architecture and synchronization

For setup and troubleshooting, see the [README](../README.md).

## Worker coordination

Puma starts the jobs after boot. Transient initialization failures retry after five seconds. Invalid source configuration leaves the web app available and synchronization unhealthy until the configuration is corrected and qbop restarts. Gluetun polls at the configured interval and checks downstream integrations in the same loop.

Proton renews its 60-second NAT-PMP lease independently of downstream HTTP work. It caps the interval at 45 seconds and retries a failed renewal in five seconds or at the configured interval if shorter. Each NAT-PMP command has a five-second timeout. The UDP and TCP mappings must return the same port.

Proton hands the newest observation to a separate worker for serial downstream checks. Mutations require a current forwarded-port observation. Renewing the same mapping preserves an in-flight observation's eligibility. Losing the mapping or observing a different port supersedes it. Enabled downstream clients initialize during checks and retry transient constructor failures after at least five seconds. A downstream worker exit clears target readiness until fresh checks succeed. Poll and retry deadlines use a monotonic clock.

## SQLite persistence

The data volume holds `qbop.sqlite3`, including the account, active sessions, API keys, saved settings, synchronization statistics, and port transitions. It also holds the session secret and settings encryption key. Preserve the whole volume, including any SQLite sidecars, as described in [Updating qbop](../README.md#updating-qbop).

## History and synchronization status

History keeps the last 500 forwarded-port transitions across sources. Gluetun uses a source record separate from Proton. See [migration history](upgrading.md#port-source-history-and-pending-applies) for how existing transitions are labeled.

History records downstream synchronization results for OPNsense and qBittorrent:

| Status | Meaning |
| :--- | :--- |
| `pending` | Synchronization has not completed. |
| `synced` | qBittorrent is synchronized with the forwarded port. For new OPNsense reconciliation, qbop received a reconfigure acknowledgment and read back the intended saved port. |
| `error` | The most recent synchronization write failed; check the logs for the detailed reason. |
| `skipped` | The integration was skipped. |

The dashboard indicators use the same per-integration readiness checks as `/api/health`. Green indicates a fresh forwarded-port observation or fresh reconciliation of that port. Red indicates readiness is missing, such as during startup, a port change, pending or failed reconciliation, or after a check expires. Gray indicates an explicitly disabled integration. Red indicators show a status message and a link to Logs. Ports, timestamps, deltas and historical records remain visible for diagnostics.

For an enabled OPNsense integration, `alias port` is the last observed saved port for the configured destination and alias, and `last updated` is the time of the last configuration update. Until the configured target has a usable observation, the panel shows unknown values and API stats use the startup values, including `current_port: 0`. Readiness requires a fresh acknowledged apply or a fresh exact match against the existing acknowledgment for the current forwarded port. Pending apply work can remain visible during port-source outages.

The dashboard reports pending applies and recorded failures for the last observed forwarded port and the configured OPNsense target. History retains earlier reconciliation results.

History keeps the recorded result for each transition. Timestamps in the `opnsense` column record completed configuration work. The running firewall port is unknown. The OPNsense API history fields `status` and `synced_at` retain their existing format. In API stats, `opnsense.current_port` reports the saved alias until the selected target has an acknowledged configuration update. Afterward it reports the tracked configuration port and can lag a later saved change while its apply is pending.

qbop retains the OPNsense historical maximum for time on the same port across destination and alias changes. The dashboard shows the record under `opnsense` in **longest time on same port**, and `/api/stats` reports it in seconds as `records.longest_time_on_same_port.opnsense`.

### OPNsense recovery

qbop records one reconfigure acknowledgment for the selected destination and alias after a fresh read returns exactly the intended saved port. This record avoids redundant reloads across polls and restarts. Changing the target, observing a different saved port, or initiating a reload invalidates it. A read still records drift if its forwarded-port observation was superseded while the read was in flight. A matching saved alias requires an apply when there is pending work or no acknowledgment for that port. The first poll of a matching alias after an upgrade may reload the firewall once. If an acknowledged apply passes exact saved-port readback but its SQLite update fails, qbop retries the local update on a subsequent matching read. A target change or WireGuard mutation invalidates that in-memory result.

The alias reconfigure POST has 60-second socket read and write timeouts. Alias lookup, read, and save use 10 seconds, and all these calls use a five-second connection timeout. A timeout leaves the apply outcome uncertain. Failed or unverified applies start a 60-second monotonic cooldown when the failure is detected. Polls continue reading the saved alias and leave a read-only poll between further retries after consecutive failures. The cooldown applies to the same destination, alias, and port, including when that combination reappears before its deadline. A different target or port can reconcile under the usual locks and current-observation checks. Cooldowns live in the worker process. After a restart, durable pending work can be retried on an eligible poll even if the previous cooldown would still be active.

Reconfigure reloads the whole firewall. A valid acknowledgment and exact saved alias readback are required for reconciliation, but the running firewall configuration remains unknown. OPNsense can keep processing a request after qbop times out, so subsequent work can trigger another reload while the earlier outcome is still unknown. A delayed write can still take effect after an acknowledgment, and changes between reads can go unseen. Each unacknowledged save leaves a recovery marker for its port and alias. Acknowledgment completes local work for the participating transitions while retaining the marker. History retention removes expired transition references, including for inactive destinations.

Committed save and apply intent survives process termination and is available on restart. Observed drift immediately clears readiness. If SQLite cannot commit the acknowledgment invalidation, qbop buffers the observation in memory and retries the local write before accepting another alias read. Forced termination can lose that buffered observation. If the next read after restart matches an older committed acknowledgment, qbop can reuse it. The running firewall configuration remains unknown.

When OPNsense configuration capture fails at startup, history records the port and shows OPNsense as `skipped`. If qbop later resolves the destination from the same startup settings revision, it can associate the current transition with the confirmed alias. Earlier transitions that were never reconciled keep their recorded status.

## API readiness and running settings

`/api/stats` and `/api/health` return the running `port_source`. If the configured source or integration skip flags differ, they also return `configured_port_source` and `restart_required: true`. Other pending settings, such as `LOOP_FREQ` or credentials, are outside that check. The legacy `protonvpn` and `records.longest_time_on_same_port.proton` fields represent the running source. History entries identify their own source.

`/api/health` adds a `worker` field with `starting`, `running`, `retrying`, `configuration_error`, or `stopped`. It returns `503` until the running worker has a fresh forwarded-port observation and each enabled target has reconciled that port. Successful source and target checks stay fresh for up to three effective polling intervals. Proton source freshness also expires at the 60-second lease boundary. Skipped integrations report `"skipped"`. During shutdown, queued requests receive a `503` shutdown response. `/api/stats` continues to expose persisted check times for diagnostics.

## Live web updates

qbop serves terminal.css, HTMX and its SSE extension locally. Browsers need no CDN access. See [frontend assets](frontend-assets.md) for the pinned versions, verification and update procedure.

The dashboard, history, and logs update automatically and keep your pagination and log display choices. Reconnecting fetches the latest state. An expired browser session redirects to login on the next update. Forms and direct page loads also work without JavaScript.

### Server-rendered live updates

The UI uses locally served HTMX 2 and its SSE extension. Each live page opens one `/events` connection using the same browser authentication as normal navigation. Events contain only notification names; authenticated HTML partials read the current database or log file:

```text
job -> committed model change / log write -> publish event -> SSE -> HTMX GET -> server-rendered partial
```

Live logs use the centralized file logger. Changes made to the log file outside qbop do not publish notifications. During bursts, the browser waits 500 ms after the last event before refreshing. Reconnecting refreshes immediately.

The dashboard also fetches `/partials/status` every 15 seconds so readiness can expire on screen between events. It runs one status request at a time and queues only the latest refresh. These requests do not extend the browser session's idle timer.

### Server process and event limits

Run one Puma process with SuckerPunch because live events and synchronization state are process-local. The included `config/puma.rb` allows 16 request threads and eight live browser connections. Keep more request threads than the subscriber limit when customizing Puma.

Duplicate pending events coalesce, and publishers never write to browser sockets. Healthy SSE connections stay open, with a heartbeat every 15 seconds. Disconnects release subscriptions.

## Graceful shutdown

On stop or hot restart, Puma closes SSE subscriptions and qbop declines new requests and background operations. Sleeping jobs wake immediately. An alias save or apply already in progress can finish its reconciliation. If its outcome is uncertain, the stored intent is available on restart.

The background drain allows 150 seconds. A full alias cycle has four ordinary calls (lookup, read, save, and readback) plus the reconfigure POST. Budgeting one five-second connection and one response wait per call gives about 125 seconds. At shutdown, an admitted save and its remaining reconfigure and readback account for about 95 seconds under the same assumptions. Net::HTTP applies these timeouts to individual connection and socket operations. TLS setup, multiple socket operations, and local work can extend the elapsed time beyond those estimates. If the drain expires, committed intent supports recovery on restart. The retry cooldown adds no time to the drain.

Puma allows 15 minutes for HTTP requests, including WireGuard rotation and rollback, before forcing shutdown. The HTTP and background waits run concurrently. Compose allows 16 minutes, leaving time for Puma to finish draining and exit. Idle shutdown normally finishes as soon as the jobs and connections close. Several WireGuard reconfigures can exceed the HTTP budget because each call can wait up to five minutes. Keep the bundled boot and shutdown hooks when customizing Puma.
