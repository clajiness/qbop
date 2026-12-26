# Upgrading and recovery

Start with [Updating qbop](../README.md#updating-qbop). For v4.0.0 migration and rollback steps from v3.7.3, see the [v4.0.0 upgrade checklist](releases/v4.0.0.md#upgrade-checklist).

## Existing volume permissions

Stop qbop with `docker compose stop qbop` before changing either volume. On the Docker host, set `DATA_DIR` and `LOG_DIR` to your existing bind paths or to the volume mountpoints reported by `docker volume inspect`. With rootless Docker or user namespace remapping, substitute the host IDs that map to container UID/GID `1234:1234` in the `chown` command.

```bash
sudo find "$DATA_DIR" "$LOG_DIR" -xdev \( -type d -o -type f \) -exec chown 1234:1234 {} +
sudo find "$DATA_DIR" "$LOG_DIR" -xdev -type d -exec chmod 0700 {} +
sudo find "$DATA_DIR" "$LOG_DIR" -xdev -type f -exec chmod 0600 {} +
```

These repairs keep the SQLite database and any sidecars, session secret, settings encryption key, lock files, and log history in place. Keep each volume mounted at its original path when recreating the container.

## Upgrading to v3.6.0

v3.6.0 adds database-backed Settings through migration 010, which qbop applies at startup. Keep your existing Compose configuration and [update qbop](../README.md#updating-qbop). You can [move settings into the UI](../README.md#moving-from-env-to-settings) when you want to manage them there.

Rolling back migration 010 drops saved settings. An image with migrations up to 009 rejects a database already at 010. For a downgrade, use the older image with a compatible pre-upgrade data backup and Compose configuration.

## Upgrading from qbop 2.x to 3.0

qbop 3.0 enables browser login by default and replaces inbound API Basic Auth with Bearer keys.

1. Stop qbop before backing up the data volume. Save the Compose configuration and remove obsolete `BASIC_AUTH_*` variables. If another trusted access layer protects the UI, you can set `WEB_AUTH_ENABLED=false` before starting qbop.
2. [Update qbop](../README.md#updating-qbop). Startup applies the migrations. With browser authentication enabled, create the administrator at `/setup`.
3. Create an [API key](../README.md#api-keys) and update every client and health check to send `Authorization: Bearer qbop_...`, even when browser authentication is disabled.
4. Verify the web UI, history, integrations, and authenticated API.

### Port-source history and pending applies

Migration 008 labels existing port history `proton`. New installations record the initial assignment. Upgraded installations add entries from the next change. Migration 009 adds saved OPNsense pending-apply state.

Reversing migrations 008 or 009 removes port-source history metadata or saved OPNsense pending-apply state. Restore a compatible pre-upgrade backup when downgrading.

## Integration compatibility

When the saved address matches the configured address on upgrade, qbop preserves the legacy destination. Gluetun keeps its prefix. Legacy OPNsense and qBittorrent clients used the origin root even when their configured address contained a prefix. qbop keeps that routing until you explicitly activate the base path. A different ENV override or a destination with no established prior address requires confirmation before qbop sends credentials.

On upgrade, pending work without a recorded destination is archived with its transition references before selecting a target. The original history keeps its recorded outcome. qbop opens new work for the currently configured target through the usual destination checks. Check archived pending applies on the original firewall and alias.

## Confirm or move an integration

1. Open **Settings**, expand the integration and choose **Confirm or move this integration**. Enter the new base URL or leave it blank to confirm the configured URL, including any prefix. Enter new credentials or explicitly authorize the configured ones. The API-key method takes precedence over username and password where supported.
2. Choose **Test and activate**. qbop authenticates and reads the candidate API before saving. Failed validation and closing the form leave the saved configuration intact. If integration settings change during the test, reload Settings and try again.
3. Restart qbop to resume background port synchronization for an integration whose running configuration changed. A WireGuard operation already in progress uses its original connection for both import and rollback. Reload WireGuard targets before submitting another import. API clients must send the `destination_revision` returned with their target list.

For an ENV-managed destination, retain the previous Compose or environment file, set the candidate address and credentials together, and recreate qbop. In Settings, confirm the ENV destination and authorize its configured credentials. qbop blocks authentication to a changed destination until that test succeeds. If you cancel or the test fails, restore the previous environment and recreate qbop. This flow uses the original ENV precedence throughout and needs no intermediate startup with empty credentials.

qbop retains one previous set of saved address and encrypted credential overrides. Use **Test and restore** to validate and reactivate them. The form shows the transport mode for the probe, which uses the current configured TLS setting. Restore the old ENV values first if the previous configuration depended on them. If qbop never established the previous address, enter it explicitly before restoring its saved credentials. Each successful move replaces the previous backup, and **Discard previous settings** removes it. Credentials held only in ENV must be recovered from the environment source.

Pending OPNsense applies stay with their original destination and alias. If you restore that target, qbop retries its pending apply when the alias still matches the desired port. Transition history remains available across target changes. See [OPNsense recovery](architecture.md#opnsense-recovery).

## Moving browser session limits from ENV to Settings

Before removing either ENV assignment, check the pair that qbop will use on restart. For the removed value, qbop uses a saved Settings override or the default of `1800` seconds idle and `43200` seconds maximum age. If both limits are positive, idle must be at most maximum age. A value of `0` disables that limit. Remove the assignment entirely because a blank value is invalid.

Move one limit at a time and keep the pair valid at each restart. If a fallback would make the pair invalid, adjust the other limit before removing the assignment, or move that other limit first. For example, if idle is `120` in ENV and maximum age is saved as `120`, raise the saved maximum age to at least `1800` first. Then remove the idle ENV assignment, recreate qbop, and save idle as `120` in Settings. You can then restore the desired maximum age and restart qbop.

If an invalid pair prevents startup, restore the last working ENV values or temporarily set both ENV variables to a valid pair such as `1800` and `43200`. Recreate qbop with the existing volumes. Use Settings to clear incompatible saved overrides, then remove the temporary ENV assignments in a sequence that keeps the fallback pair valid.

## Recovering the settings encryption key

If the key is missing, corrupt, or mismatched, restore the original from backup. Login and Settings remain available, but synchronization and credential replacement can fail until recovery.

If you cannot recover the original key, clear every saved integration credential, including usernames, and use **Discard previous settings** for any retained integration configurations. Then stop qbop and remove the corrupt settings key file. Start qbop, re-enter the credentials, then restart to apply them. qbop reuses a valid settings key or generates one when the key file and dependent records are both absent. Keep the browser session secret separate.
