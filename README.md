![qbop logo](public/images/light/apple-touch-icon-light.png)

# qbop

qbop keeps the forwarded port from ProtonVPN or Gluetun in sync with an OPNsense firewall alias and qBittorrent's listening port. The Docker image includes a web UI and JSON API.

## What qbop does

- Renews a ProtonVPN NAT-PMP lease or reads the forwarded port from Gluetun
- Updates either downstream integration when enabled
- Imports a ProtonVPN WireGuard configuration into an existing OPNsense instance and peer
- Shows live status and logs, and keeps the 500 most recent port transitions

## Contents

- [Requirements and integrations](#requirements-and-integrations)
- [Quick Start](#quick-start)
- [Installation](#installation) and [upgrades](#updating-qbop)
- [Configuration](#configuration) and [ENV variable reference](#env-variables)
- [Integration setup](#integration-setup)
  - [OPNsense API permissions](#opnsense-api-permissions)
- [Authentication](#authentication)
- [ProtonVPN WireGuard importer](#protonvpn-wireguard-importer)
- [API](#api)
- [Troubleshooting](#troubleshooting)
- [Additional documentation](#additional-documentation)
- [License](#license)

## Requirements and integrations

- [Docker Engine](https://docs.docker.com/engine/install/) with Compose and AMD64 or ARM64 Linux containers
- [ProtonVPN](https://protonvpn.com/support/port-forwarding) with NAT-PMP, or [Gluetun](https://github.com/qdm12/gluetun) with port forwarding enabled
- Optional [OPNsense](https://docs.opnsense.org/) and [qBittorrent](https://www.qbittorrent.org/) connections

## Quick Start

1. Clone the repository and open the Compose directory.

   ```bash
   git clone https://github.com/clajiness/qbop
   cd qbop/docker-compose
   ```

2. Review `docker-compose.yml` and configure network access. ProtonVPN is the default and qbop must be routed through its tunnel. For Gluetun, qbop needs access to its control API. See [Integration setup](#integration-setup).
3. Start qbop.

   ```bash
   docker compose up -d
   ```

4. Open `http://<host_ip>:4567/` and create the administrator at `/setup`. Keep the initial setup page on a trusted network.
5. Open **settings**. Under **Application**, set **PORT_SOURCE** to `proton` or `gluetun` and save. Expand the corresponding source section to set its connection values. Expand **OPNsense** and **qBittorrent** to configure them, or save `true` for **OPN_SKIP** or **QBIT_SKIP** to disable either one.
6. Restart qbop to apply the synchronization settings.

   ```bash
   docker compose restart qbop
   ```

The UI stays available while synchronization is being configured. The dashboard uses the same readiness checks as the [authenticated health endpoint](#api). Green means qbop has a fresh forwarded port, has reconciled the saved OPNsense alias, or has synchronized qBittorrent, depending on the row. Red means that check is unready. Gray means the integration is disabled.

Unready rows show a status message and a **View logs** link. The source row can report worker startup, retries, configuration problems, a stopped worker, or a stale forwarded port. Integration rows show when reconciliation is waiting, pending, or failed. If a saved source or integration enablement change requires a restart, the dashboard shows a notice and continues to display readiness for the running configuration.

## Installation

The [Compose sample](docker-compose/docker-compose.yml) uses [`ghcr.io/clajiness/qbop:latest`](https://github.com/clajiness/qbop/pkgs/container/qbop). The `latest` tag tracks the current stable image. Use `main` or a [branch tag](docs/image-publishing.md#development-branch-names) to select a development build.

The sample enables local browser sign-in and mounts named volumes at `/opt/qbop/data/` and `/opt/qbop/log/`. Keep the data volume across container replacements to retain the database, session secret, and settings encryption key.

The image runs as UID/GID `1234:1234`. The sample drops all capabilities, sets no-new-privileges, uses a read-only root with a writable 16 MiB `/tmp`, and gives qbop 16 minutes to stop. For plain Docker, keep the same volume paths and add these options to `docker run` or `docker create`.

```bash
--cap-drop=ALL --security-opt=no-new-privileges:true --read-only \
  --tmpfs=/tmp:rw,nosuid,nodev,noexec,size=16m,mode=1777 --stop-timeout=960
```

Docker checks process liveness with `GET /healthz` over container loopback. A successful check returns an empty HTTP 204. Bearer-authenticated `/api/health` checks synchronization readiness.

### Updating qbop

Before upgrading from v3.7.3, review the [v4.0.0 release notes](docs/releases/v4.0.0.md) for breaking changes, migration requirements, and rollback. For earlier versions, see [Upgrading and recovery](docs/upgrading.md).

1. Schedule the replacement outside a WireGuard import. Run `docker compose stop qbop` **before** backing up the entire data volume, including SQLite sidecars and both secret files. Back up your Compose and ENV files and record the previous image tag or digest.
2. Update the image reference if pinned. Bring over `cap_drop`, `security_opt`, `read_only`, `tmpfs`, and `stop_grace_period: 16m` from the sample. Keep your existing mounts.
3. Check the data and log ownership and modes. Repair legacy volumes if needed. Fresh volumes get the required permissions from the image. [Existing volume permissions](#existing-volume-permissions)
4. Pull the selected image and recreate qbop.

   ```bash
   docker compose pull qbop
   docker compose up -d --force-recreate qbop
   ```

5. Sign in again after the v4.0.0 upgrade. Confirm any required destinations and verify synchronization and API access.

#### Existing volume permissions

Use the host mapping for container UID/GID `1234:1234`, directory mode `0700`, and file mode `0600`. For the repair commands and rootless Docker notes, see [Existing volume permissions](docs/upgrading.md#existing-volume-permissions).

### Image tags

Major and minor tags track their stable release lines. The major, minor, and patch tags associated with v4.0.0 are `v4`, `v4.0`, and `v4.0.0`. Use an immutable `build-<commit-sha12>-<run-id>-<attempt>` tag or an image digest to pin a validated build. Legacy `v2` and `sha-<commit-sha12>` tags remain available.

### Automated container security rebuilds

The daily upstream check can refresh the current stable release's image and release tags after AMD64 and ARM64 validation. Pull and recreate qbop to use a refreshed image. [Rebuild triggers and tag policy](docs/image-publishing.md#rebuilds-and-tag-policy)

## Configuration

Open **settings** at `/settings` and expand a section. The editor covers **Application**, **Browser sessions**, **ProtonVPN**, **Gluetun**, **OPNsense**, **qBittorrent**, and **Logging**. Browser sign-in methods, OIDC, and CSP use ENV.

An environment value takes precedence over a saved Settings override, which takes precedence over the built-in default. **Managed by environment** identifies a disabled editor and the controlling variable. **Save** creates an override even when you save the default. **Clear qbop override** removes an existing saved value, including an inactive override under ENV.

Blank ENV placeholders usually let saved values take effect. Without a saved value, `UI_MODE`, the three `LOG_*` settings, `OPN_SKIP`, `OPN_INTERFACE_ADDR`, `OPN_API_KEY`, `OPN_API_SECRET`, `QBIT_SKIP`, `QBIT_ADDR`, `QBIT_USER`, and `QBIT_PASS` preserve legacy blanks. A blank `PORT_SOURCE` is invalid for the worker. Blank session limits are invalid at app startup. Explicit values such as `false` and `0` override saved values where supported.

For firewall aliases, qbop uses the first populated value from `OPN_ALIAS_NAME`, `OPN_PROTON_ALIAS_NAME`, and the saved alias, in that order. When Settings redacts a saved URL, leave **Replacement URL** blank to keep it, enter the complete URL to replace it, or clear the saved override.

### Restart behavior

After saving a value marked **Restart required**, run `docker compose restart qbop`. `UI_MODE`, `LOG_LINES`, and `LOG_REVERSE` apply on the next request. Recreate the container with `docker compose up -d --force-recreate qbop` after editing Compose ENV.

Changing an effective integration URL or credential pauses its background synchronization until restart. A cycle already using the previous connection can finish before the change is saved. The dashboard and health report the running worker's configuration. Expand **technical details** on **about** to see configured values, the schema and Ruby versions, and the Gemfile. Reload **about** for current uptime.

### Moving from ENV to Settings

To move an ENV-managed setting into the UI, keep its current value handy.

1. Remove the assignment shown in Settings from Compose or its environment source. For aliases, check both `OPN_ALIAS_NAME` and `OPN_PROTON_ALIAS_NAME`.
2. Recreate qbop to apply the new environment and retain its volumes.

   ```bash
   docker compose up -d --force-recreate qbop
   ```

3. Save the value in Settings. Re-enter credentials from their original source, since the UI masks saved credentials. Restart qbop for settings marked **Restart required**.

qbop may use a default or lack a required value until you save the new setting. Transfer any ENV values you want to keep by entering them in Settings.

#### Moving browser session limits from ENV to Settings

Both limits must form a valid pair at each restart, including after a fallback to a saved value or default. Follow the [session limit migration and recovery procedure](docs/upgrading.md#moving-browser-session-limits-from-env-to-settings).

### Encrypted credentials and backups

Stop qbop before backing up or restoring its data volume. Keep the SQLite database and its original `data/settings_encryption_key.txt` together and protect the backup. [Credential storage and recovery](docs/security.md#encrypted-credentials-and-backups)

### Integration URLs and HTTPS upgrades

Use the final HTTP(S) base URL, including any proxy prefix, and enter credentials in their dedicated settings. Integration requests use that URL directly and reject redirects. HTTPS verifies certificates and hostnames by default. Explicit HTTP sends credentials in plaintext. Disabling verification on HTTPS exposes credentials to server impersonation. Use a trusted private CA when needed. OIDC and GitHub always verify certificates. [Private CA setup and TLS behavior](docs/security.md#integration-urls-and-https-upgrades)

#### Confirm or move an integration

Expand the integration in **settings**, open **Confirm or move this integration**, approve the destination and credentials, then select **Test and activate**. The test must succeed before qbop activates the destination. See [destination changes and restore](docs/upgrading.md#confirm-or-move-an-integration) for ENV-managed URLs, legacy prefixes, and **Test and restore**.

### ENV Variables

A blank default means the variable defaults to unset. Supply a value when the enabled integration or sign-in method requires it. See [Integration setup](#integration-setup) and [Authentication](#authentication) for those requirements.

Use `true` or `false` for booleans. Quote them in Compose mapping syntax. Settings validates saved choices, integer ranges, URLs, and nonblank credentials without control characters.

#### Core application settings

| Variable | Default | Description |
| :--- | :--- | :--- |
| `UI_MODE` | `dark` | Web UI mode: `dark` or `light`. |
| `LOOP_FREQ` | `45` | Target seconds between poll starts. Use positive integers. Invalid ENV values resolve to `45`. Proton caps the interval at 45 seconds to renew its 60-second lease. |
| `REQUIRED_ATTEMPTS` | `3` | Number of loops in which a downstream port differs from the selected source's forwarded port before updating that integration. Use 1–10 for either source. ENV values that resolve outside that range use `3`. |
| `PORT_SOURCE` | `proton` | Forwarded-port source: `proton` or `gluetun`. A blank or unsupported ENV value prevents synchronization from starting. |
| `SSL_CERT_FILE` | System CA file | Optional path to a PEM CA bundle for Ruby/OpenSSL, including integrations, OIDC, and GitHub. ENV only. [Private CA setup](docs/security.md#integration-urls-and-https-upgrades) |

#### ProtonVPN settings

| Variable | Default | Description |
| :--- | :--- | :--- |
| `PROTON_GATEWAY` | `10.2.0.1` | ProtonVPN provided gateway IP address. Do not use `http(s)://` or a trailing slash. |

#### Gluetun settings

These settings apply only when `PORT_SOURCE=gluetun`.

| Variable | Default | Description |
| :--- | :--- | :--- |
| `GLUETUN_ADDR` | `http://gluetun:8000` | Reachable HTTP(S) control server URL. Supports a reverse proxy path prefix. Use the dedicated authentication variables. Legacy ENV URL userinfo is ignored and masked in configuration displays. |
| `GLUETUN_API_KEY` | | Control API key sent as `X-API-Key`. Takes precedence over Basic credentials. |
| `GLUETUN_USER` | | HTTP Basic username; requires `GLUETUN_PASS` when no API key is configured. |
| `GLUETUN_PASS` | | HTTP Basic password; requires `GLUETUN_USER` when no API key is configured. If neither authentication method is configured, requests are unauthenticated. |
| `GLUETUN_SSL_VERIFY` | `true` | Verify HTTPS certificates and hostnames. See the [risks of opting out](#integration-urls-and-https-upgrades). |

#### OPNsense settings

| Variable | Default | Description |
| :--- | :--- | :--- |
| `OPN_SKIP` | `false` | Skip OPNsense synchronization and WireGuard import. If `true`, its connection settings are not required. |
| `OPN_INTERFACE_ADDR` | | HTTP(S) base URL for the OPNsense API. Supports a reverse-proxy path prefix. |
| `OPN_API_KEY` | | OPNsense API Key |
| `OPN_API_SECRET` | | OPNsense API Secret |
| `OPN_ALIAS_NAME` | | Preferred firewall alias used for the selected source's forwarded port. A populated value takes precedence over `OPN_PROTON_ALIAS_NAME`. For example, `vpn_forwarded_port`. |
| `OPN_PROTON_ALIAS_NAME` | | Supported backwards-compatible fallback when `OPN_ALIAS_NAME` is unset, empty, or whitespace-only. Existing configurations continue working. |
| `OPN_SSL_VERIFY` | `true` | Verify HTTPS certificates and hostnames. See the [risks of opting out](#integration-urls-and-https-upgrades). |

#### qBittorrent settings

| Variable | Default | Description |
| :--- | :--- | :--- |
| `QBIT_SKIP` | `false` | Skip qBittorrent synchronization. If `true`, its connection settings are not required. |
| `QBIT_ADDR` | | HTTP(S) base URL for the qBittorrent Web API. Supports a reverse-proxy path prefix. |
| `QBIT_API_KEY` | | qBittorrent API key. Takes precedence over `QBIT_USER` and `QBIT_PASS`. Requires [qBittorrent 5.2.0 or newer](https://www.qbittorrent.org/news). |
| `QBIT_USER` | | qBittorrent username. Used when `QBIT_API_KEY` is not set. |
| `QBIT_PASS` | | qBittorrent password. Used when `QBIT_API_KEY` is not set. |
| `QBIT_SSL_VERIFY` | `true` | Verify HTTPS certificates and hostnames. See the [risks of opting out](#integration-urls-and-https-upgrades). |

#### Authentication and OIDC settings

| Variable | Default | Description |
| :--- | :--- | :--- |
| `WEB_AUTH_ENABLED` | `true` | Require browser authentication for the web UI. Disable only if the UI is protected by another trusted access layer. |
| `WEB_SESSION_IDLE_SECONDS` | `1800` | Seconds of inactivity before a browser session expires. Set to `0` to disable the idle limit. Automatic live updates do not count. |
| `WEB_SESSION_MAX_AGE_SECONDS` | `43200` | Seconds after sign-in before a browser session expires, regardless of activity. Set to `0` to disable the maximum age. |
| `LOCAL_LOGIN_ENABLED` | `true` | Offer and accept local password login. This does not remove the local account, setup, account management, or password recovery. |
| `OIDC_ENABLED` | `false` | Enable optional OpenID Connect browser authentication. OIDC is not initialized when disabled. |
| `OIDC_ISSUER` | | HTTPS issuer URL used for standard OIDC discovery, such as `https://id.example.com`. Required when OIDC and browser authentication are enabled. HTTP issuers are rejected, including on loopback. |
| `OIDC_CLIENT_ID` | | Confidential OIDC client identifier. Required when OIDC and browser authentication are enabled. |
| `OIDC_CLIENT_SECRET` | | Confidential OIDC client secret. Required when OIDC and browser authentication are enabled. |
| `OIDC_PUBLIC_URL` | | Externally reachable qbop origin, such as `https://qbop.example.com`, without a path. Used for fixed callback URLs and required when OIDC and browser authentication are enabled. |
| `OIDC_AUTO_REDIRECT` | `false` | Automatically submit the CSRF-protected OIDC sign-in form at `/login` when local login is disabled. Requires `OIDC_ENABLED=true` when browser authentication is enabled. |
| `CSP_MODE` | `enforce` | Apply the [browser security policy](#browser-security-and-reverse-proxies) or use `report-only` for compatibility testing. Other values prevent startup. ENV only. |

#### Logging settings

| Variable | Default | Description |
| :--- | :--- | :--- |
| `LOG_LINES` | `50` | Default number of log lines displayed on `/logs` and `/api/logs`. Save 1–5000 in Settings. Display falls back to `50` for nonpositive values and caps the count at 5000. |
| `LOG_REVERSE` | `false` | Reverse the display order of log lines, showing newest logs at the top when enabled. |
| `LOG_TO_STDOUT` | `false` | Log to stdout instead of the default log directory. See [Logging](#logging) for the effect on `/logs`. |

## Integration setup

### ProtonVPN and OPNsense

Route qbop through ProtonVPN so it can reach `PROTON_GATEWAY` and request a forwarded port. Generate ProtonVPN WireGuard configurations with NAT-PMP (Port Forwarding) enabled and Moderate NAT disabled.

For OPNsense, follow its [WireGuard selective-routing guide](https://docs.opnsense.org/manual/how-tos/wireguard-selective-routing.html). To rotate an existing tunnel using a new ProtonVPN configuration, see the [WireGuard importer](#protonvpn-wireguard-importer).

### OPNsense API permissions

Configure one API key and secret for a dedicated OPNsense user. Grant the privileges for the features you use.

| Feature | Required OPNsense privilege | Privilege ID |
| :--- | :--- | :--- |
| Port synchronization only | Firewall: Alias: Edit | [`page-firewall-alias-edit`](https://github.com/opnsense/core/blob/master/src/opnsense/mvc/app/models/OPNsense/Core/ACL/ACL.xml) |
| WireGuard import only | VPN: WireGuard: Configuration | [`page-wireguard-config`](https://github.com/opnsense/core/blob/master/src/opnsense/mvc/app/models/OPNsense/Wireguard/ACL/ACL.xml) |
| Both features | Both privileges | `page-firewall-alias-edit` and `page-wireguard-config` |

qbop uses the [firewall API](https://docs.opnsense.org/development/api/core/firewall.html) to find, read, update and apply the alias. The [WireGuard API](https://docs.opnsense.org/development/api/core/wireguard.html) calls for discovery, configuration changes, reconfiguration, runtime checks and rollback all use the same WireGuard privilege.

`OPN_SKIP=true` disables both features. For WireGuard import, leave it set to `false`. With only the WireGuard privilege, imports can work, but the background job still attempts alias synchronization when a forwarded port is available and reports an error if the alias is missing or the account lacks access.

**Protect the key and secret.** These privileges also allow changes to other firewall aliases and other WireGuard instances and peers. Each API key inherits its owner's effective privileges. Separate keys for the same user cannot limit access by feature.

#### Create a dedicated account

1. In **System → Access → Users**, click **+** to add `svc_qbop`. Select **Scrambled Password** to discourage interactive login. Keep the account enabled, leave **Login shell** unset and **Authorized Keys** empty, and do not join any administrator groups.
2. Assign only the required **Privileges** from the table and save. For optional source restrictions, leave the user's privileges empty and grant them through a dedicated group under **System → Access → Groups**. Add `svc_qbop` to that group and limit [Source Networks](https://docs.opnsense.org/manual/users.html) to qbop's source network as seen by OPNsense.
3. On the `svc_qbop` row in **Users**, click **Create and download API key for this user**. Store the [key and secret](https://docs.opnsense.org/manual/how-tos/user-local.html#creating-and-maintaining-api-keys) securely. OPNsense provides the secret only once.
4. In **settings → OPNsense**, set `OPN_INTERFACE_ADDR` to the OPNsense HTTPS URL and `OPN_ALIAS_NAME` to the forwarded-port firewall alias. Enter the downloaded `key` and `secret` as `OPN_API_KEY` and `OPN_API_SECRET`.
5. For a private CA, configure trust before connecting. [Integration TLS configuration](#integration-urls-and-https-upgrades)
6. Restart qbop with `docker compose restart qbop` so the background job loads the settings. If you changed Compose environment variables, use `docker compose up -d --force-recreate qbop` instead.

#### Replacing an administrator's API key

Create the dedicated account and replace both credentials as above. Check that qbop synchronizes the port. If you use the importer, check the targets in **tools** and verify the next planned import. Remove the old key in **System → Access → Users → ApiKeys** only if no other application uses it.

### Gluetun

Enable port forwarding for exactly one port. Set **PORT_SOURCE** to `gluetun` under **Application**, then expand **Gluetun** to set **GLUETUN_ADDR** and the credentials. Configure the downstream integrations and restart qbop.

Allow `GET /v1/portforward` in Gluetun's [control server authentication](https://github.com/qdm12/gluetun-wiki/blob/main/setup/advanced/control-server.md#authentication). An API key takes precedence. Basic auth requires both username and password. With neither configured, allow unauthenticated access on Gluetun explicitly.

Gluetun manages the VPN and lease. qbop needs network access to its control API and enabled downstream integrations. Configure qBittorrent's VPN routing separately. The API must return an integer `port` from 1 to 65535, such as `{"port":51820}`. If the response includes a `ports` array, it must contain just that port.

### qBittorrent

Expand **qBittorrent** in **settings**. Save the Web API URL and an API key or login credentials, then restart qbop. qbop updates qBittorrent's listening port to match the selected source. [qBittorrent settings](#qbittorrent-settings)

## Authentication

Browser sign-in and API keys are configured separately. Local login is enabled by default, with optional OIDC.

<a id="browser-authentication"></a>

### Local authentication

An instance without an administrator redirects browser requests to `/setup`. Create the single administrator there, then use `/login` to sign in. Under **settings → account**, follow **manage email and password** to `/account`.

Set `WEB_AUTH_ENABLED=false` only when another trusted access layer protects the UI. This disables `/setup` and `/account`. [API keys](#api-keys) are still required.

Under **settings → Browser sessions**, save the idle and maximum-age limits, then restart. Both accept integers from 0 through 2147483647. The idle limit measures time since qualifying activity. The maximum age measures time since sign-in. A value of `0` disables that limit. Both at `0` disable automatic expiration. If both are positive, idle must be at most maximum age. Automatic live updates never extend idle time, and changing the limits cannot revive expired sessions. [Browser session security](docs/security.md#browser-session-security)

### OpenID Connect

<a id="provider-setup"></a>
<a id="identity-linking"></a>
<a id="sign-out"></a>
<a id="pocket-id-example"></a>

Create the local administrator at `/setup` first. Configure a confidential OIDC client with an HTTPS issuer and register `/auth/openid_connect/callback` and `/logged-out` on the exact public qbop origin. Keep local login enabled while testing sign-in and sign-out. [OIDC setup, identity linking, and Pocket ID example](docs/security.md#openid-connect)

#### Local login and automatic redirect

With browser authentication enabled, disabling local login requires `OIDC_ENABLED=true`. Set `OIDC_AUTO_REDIRECT=true` to start OIDC automatically when local login is off. For local recovery, set `LOCAL_LOGIN_ENABLED=true` and recreate qbop. If invalid OIDC settings prevent startup, correct them or temporarily disable OIDC. [OIDC recovery and sign-out](docs/security.md#local-login-and-automatic-redirect)

### Account recovery

If the administrator password is lost, reset it from the host with the running container:

```bash
docker exec -it qbop bundle exec rake user:reset-password
```

From a shell already inside the container, run:

```bash
bundle exec rake user:reset-password
```

The command resets the existing administrator password. Replace `qbop` in the host command if your container has a different name.

<a id="api-authentication"></a>

### API keys

Every API endpoint, including `/api/health`, requires a Bearer API key even with `WEB_AUTH_ENABLED=false`. A missing, invalid or revoked key receives `401`. A valid key without the required permission receives `403`.

| Scope | Access |
| :--- | :--- |
| `read` (default for new keys) | Stats, health, notifications, About, logs, history and public IP lookup |
| `wireguard` | WireGuard target discovery, configuration import and public-key derivation |
| `both` | Read and WireGuard access |

Under **settings → account**, follow **create and manage api keys** to `/api-keys`. Create a named key, select its scope, and copy the full `qbop_...` value when it appears. Send it as `Authorization: Bearer qbop_...`. When rotating, verify the replacement before revoking the previous key. Protect `/api-keys` with your external access layer if browser authentication is disabled.

Existing keys migrate to `both` and retain their tokens. To narrow access, rotate to a scoped key. Older versions of qbop do not enforce scopes.

## ProtonVPN WireGuard importer

Open **tools** at `/tools` to import a ProtonVPN `.conf` file when rotating an existing OPNsense WireGuard instance and peer.

### Before importing

- Generate the ProtonVPN configuration as described in [Integration setup](#protonvpn-and-opnsense).
- Both the selected instance and peer must be enabled and dedicated to each other, with no other peer or instance associations.
- Grant the dedicated user the WireGuard configuration privilege. Add the alias edit privilege if you also synchronize ports. [OPNsense API permissions](#opnsense-api-permissions)

Select the associated instance and peer, then upload or paste a configuration of at most 16 KiB. The bundled Puma server rejects request bodies over 128 KiB with `413`. This server-wide limit includes JSON encoding and multipart overhead. Send private configuration and keys in request bodies. qbop does not log or return them.

### What changes and what is preserved

qbop updates Proton-managed tunnel fields and keeps OPNsense-local routing, firewall, NAT, interface settings, and instance/peer associations. [Preserved settings and peer naming](docs/wireguard.md#what-changes-and-what-is-preserved)

### Import sequence and rollback

Back up the OPNsense configuration first. qbop attempts rollback after an import fails, but a forced shutdown or concurrent firewall edit can require manual recovery. [Import sequence and recovery limits](docs/wireguard.md#import-sequence-and-rollback)

## API

Open **api docs** at `/api-docs` for endpoints, examples, and status codes. Use an [API key](#api-keys). `/api/health` returns `503` while enabled integrations lack fresh reconciliation for the current forwarded port. The [readiness guide](docs/architecture.md#api-readiness-and-running-settings) covers worker states and pending-restart fields.

Use `POST /api/tools/pubkey` with `{"private_key":"…"}` in the JSON body and a key scoped to `wireguard` or `both`. The former GET endpoint has been removed. For an import, fetch the targets first and send their `destination_revision` with the request.

### Query parameters

Logs and history accept per-request overrides in the UI and API.

- `/logs?lines=500&direction=desc`
- `/history?page=2&per_page=50`

#### Log parameters

Applies to `/logs` and `/api/logs`.

| Parameter | Default | Description |
| :--- | :--- | :--- |
| `lines` | Resolved `LOG_LINES` (built-in `50`) | Number of log lines to show, from 1 to 5000. |
| `direction` | `desc` if resolved `LOG_REVERSE` is true, otherwise `asc` | `asc` shows oldest first, `desc` shows newest first. |

Invalid values use the defaults above. Log counts are capped at 5000.

#### History parameters

Applies to `/history` and `/api/history`.

| Parameter | Default | Description |
| :--- | :--- | :--- |
| `page` | `1` | Page of port transitions to return. Pages beyond the available history use the final page. |
| `per_page` | `25` | Number of transitions per page. Supported values are `25`, `50`, and `100`. |

Invalid pagination values use the defaults above.

<a id="usage"></a>
<a id="operational-details-and-troubleshooting"></a>

## Troubleshooting

- **Gluetun worker reports `configuration_error`.** Check for an invalid control API URL, incomplete Basic credentials, or malformed credential values. Correct the settings and restart. If qbop asks you to confirm the destination, activate it in Settings first. The web UI remains available.
- **Gluetun fails during a poll.** For HTTP 401 or 403, check the credentials and endpoint permissions. For connection or TLS errors, check network reachability and trust. For an invalid response, check that Gluetun returns one forwarded port. qbop keeps the last valid port in its statistics and retries on the next loop.
- **OPNsense shows a red indicator.** Follow the status message and check **logs** for details. The dashboard's **alias port** is the last observed saved value. A successful apply means OPNsense acknowledged reconfiguration and the saved alias matched on readback. The running firewall port is unknown. [Status and recovery details](docs/architecture.md#history-and-synchronization-status)
- **Sign-in or live updates fail behind a proxy.** Check the public origin, forwarded headers, and streaming of `/events`. [Browser security and reverse proxies](docs/security.md#browser-security-and-reverse-proxies)

### Logging

Use **logs** at `/logs` for file output. With `LOG_TO_STDOUT=true`, read new synchronization entries with `docker compose logs qbop`. The browser continues showing the existing `log/qbop.log` contents.

Each polling iteration starts with a numbered separator such as `---------- Proton poll #12 ----------` or `---------- Gluetun poll #12 ----------`. The counter resets when qbop restarts. Gluetun checks downstream integrations in the same loop. Proton renews separately, so OPNsense or qBittorrent messages can appear after a later separator. Match the `[Proton poll #12]` prefix back to the originating source poll.

<a id="architecture-and-implementation"></a>
<a id="upgrading-to-v360"></a>
<a id="upgrading-from-qbop-2x-to-30"></a>
<a id="history-and-synchronization-status"></a>
<a id="opnsense-recovery"></a>
<a id="live-web-updates"></a>
<a id="browser-security-and-reverse-proxies"></a>
<a id="reverse-proxies-and-live-connections"></a>
<a id="server-rendered-live-updates"></a>
<a id="server-process-and-event-limits"></a>

## Additional documentation

- [Architecture and synchronization](docs/architecture.md) covers worker coordination, SQLite, OPNsense reconciliation, live updates, and shutdown.
- [Security and reverse proxies](docs/security.md) covers browser policy, sessions, credentials, TLS, and OIDC.
- [Upgrading and recovery](docs/upgrading.md) covers [v3.6.0](docs/upgrading.md#upgrading-to-v360), [2.x to 3.0](docs/upgrading.md#upgrading-from-qbop-2x-to-30), and settings recovery.
- [WireGuard import and recovery](docs/wireguard.md) covers the apply sequence and rollback.
- [Planned v4.0.0 release notes](docs/releases/v4.0.0.md) cover breaking changes and the upgrade checklist from v3.7.3.
- [Vendored frontend assets](docs/frontend-assets.md), [image publishing](docs/image-publishing.md), and [native AMD64 smoke test](docs/native-amd64-smoke.md) cover maintainer procedures.

## License

qbop is available under the [MIT License](LICENSE).
