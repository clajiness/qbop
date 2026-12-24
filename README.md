![qbop logo](public/images/light/apple-touch-icon-light.png)

# qbop

qbop synchronizes a forwarded port from ProtonVPN or Gluetun with OPNsense and qBittorrent. Its Docker image provides a web UI and API at `http://<host_ip>:4567/`.

See [Quick Start](#quick-start) for a new installation or [Updating qbop](#updating-qbop) for an existing one.

## What qbop does

- Maintains a ProtonVPN NAT-PMP lease or reads the forwarded port from Gluetun
- Updates OPNsense firewall aliases and qBittorrent's listening port when those integrations are enabled
- Imports a ProtonVPN WireGuard configuration into an existing OPNsense instance and peer
- Keeps the 500 most recent port transitions and their synchronization status

## Contents

- [Requirements and integrations](#requirements-and-integrations)
- [Quick Start](#quick-start)
- [Installation](#installation)
- [Updating qbop](#updating-qbop)
- [Configuration](#configuration)
- [Integration setup](#integration-setup)
  - [OPNsense API permissions](#opnsense-api-permissions)
- [Authentication](#authentication)
- [ProtonVPN WireGuard importer](#protonvpn-wireguard-importer)
- [API](#api)
- [Upgrading to v3.6.0](#upgrading-to-v360)
- [Upgrading from qbop 2.x to 3.0](#upgrading-from-qbop-2x-to-30)
- [Operational details and troubleshooting](#operational-details-and-troubleshooting)
- [Architecture and implementation](#architecture-and-implementation)

## Requirements and integrations

- [Docker Engine](https://docs.docker.com/engine/install/) running Linux containers on AMD64 or ARM64
- [ProtonVPN](https://protonvpn.com/support/port-forwarding) for the default NAT-PMP source, or [Gluetun](https://github.com/passteque/gluetun) with port forwarding enabled
- Optional [OPNsense](https://docs.opnsense.org/) and [qBittorrent](https://www.qbittorrent.org/) integrations. Use `OPN_SKIP=true` or `QBIT_SKIP=true` to skip an integration.

## Quick Start

1. Clone the repository and open the Compose directory:

   ```bash
   git clone https://github.com/clajiness/qbop
   cd qbop/docker-compose
   ```

2. Review `docker-compose.yml` and your networking. Route qbop through ProtonVPN in the default mode, or give it access to Gluetun's control API in Gluetun mode. The sample expects that network access to be configured separately. See [Integration setup](#integration-setup).
3. Start qbop:

   ```bash
   docker compose up -d
   ```

4. Open `http://<host_ip>:4567/` and create the administrator at `/setup`.
5. In **Settings**, use Proton and adjust its gateway if needed, or select Gluetun and enter its control API settings. Configure or skip OPNsense and qBittorrent.
6. Restart qbop to apply the synchronization settings.

   ```bash
   docker compose restart qbop
   ```

The UI stays available during setup. Status indicators and `/api/health` reflect [successful synchronization checks](#api) as they complete.

## Installation

The [Compose sample](docker-compose/docker-compose.yml) uses the [published image](https://github.com/clajiness/qbop/pkgs/container/qbop) and enables local browser login. It mounts `data` at `/opt/qbop/data/` and `log` at `/opt/qbop/log/`. Keep the data volume across replacements to retain the database, session secret, and settings encryption key. See [Encrypted credentials and backups](#encrypted-credentials-and-backups).

The image runs as UID/GID `1234:1234`. The Compose sample drops all capabilities, enables `no-new-privileges`, and mounts the root filesystem read-only with a writable 16 MiB `/tmp`. For plain Docker, keep your existing volume mounts and add these options when creating the container.

```bash
--cap-drop=ALL --security-opt=no-new-privileges:true --read-only \
  --tmpfs=/tmp:rw,nosuid,nodev,noexec,size=16m,mode=1777 --stop-timeout=960
```

Docker checks process liveness with `GET /healthz` over container loopback. A successful check returns an empty HTTP 204. The authenticated `/api/health` endpoint continues to report synchronization readiness.

### Updating qbop

See the [v4.0.0 release notes](docs/releases/v4.0.0.md) for breaking changes and the upgrade checklist from v3.7.3.

1. Back up your Compose file and data volume. Update any pinned release tag or digest and copy `cap_drop`, `security_opt`, `read_only`, `tmpfs`, and `stop_grace_period: 16m` from the sample into your Compose file.
2. Before recreating qbop, check the existing data and log volumes or bind mounts. [Repair permissions](#existing-volume-permissions) if ownership differs from container UID/GID `1234:1234` or if the modes differ from `0700` for directories and `0600` for files. For example, 7B can leave directories at `0755` and the database and log at `0644`. Fresh Docker volumes receive the required ownership and modes from the image.
3. Pull the image and recreate qbop with the same mounts. Schedule the first replacement outside a WireGuard import because the outgoing process still uses its previous shutdown behavior.

```bash
docker compose pull qbop
docker compose up -d --force-recreate qbop
```

For older installations, see the notes for [v3.6.0 settings and migrations](#upgrading-to-v360) and [2.x to 3.0 authentication changes](#upgrading-from-qbop-2x-to-30).

#### Existing volume permissions

Stop qbop with `docker compose stop qbop` before changing either volume. On the Docker host, set `DATA_DIR` and `LOG_DIR` to your existing bind paths or to the volume mountpoints reported by `docker volume inspect`. With rootless Docker or user namespace remapping, substitute the host IDs that map to container UID/GID `1234:1234` in the `chown` command.

```bash
sudo find "$DATA_DIR" "$LOG_DIR" -xdev \( -type d -o -type f \) -exec chown 1234:1234 {} +
sudo find "$DATA_DIR" "$LOG_DIR" -xdev -type d -exec chmod 0700 {} +
sudo find "$DATA_DIR" "$LOG_DIR" -xdev -type f -exec chmod 0600 {} +
```

These repairs keep the SQLite database and any sidecars, session secret, settings encryption key, lock files, and log history in place. Keep each volume mounted at its original path when recreating the container.

### Image tags

- `latest` tracks the newest stable release.
- Major and minor tags track their release lines. For v4.0.0, those tags are `v4` and `v4.0`. The exact tag `v4.0.0` selects that release.
- `main` and [branch tags](docs/image-publishing.md#development-branch-names) track development builds.
- `build-<commit-sha12>-<run-id>-<attempt>` identifies an immutable, validated build.
- Legacy `v2` and `sha-<commit-sha12>` tags remain available for older deployments.

### Automated container security rebuilds

**Upstream security rebuild** checks the latest stable release daily and builds a fresh image when its Ruby base-image digest changes or publication is incomplete. It refreshes Debian packages using the released source, pinned Ruby version, and locked gems. Changes to Ruby or gem versions ship in a new qbop release.

After AMD64 and ARM64 checks pass, the workflow refreshes the current release's exact, minor, major, and `latest` tags. [Update qbop](#updating-qbop) to pick up the refreshed image. See the [publishing runbook](docs/image-publishing.md) for forced refreshes and recovery from interrupted publication.

## Configuration

Use **Settings** at `/settings` to save application, browser session expiration, integration, and logging values in SQLite, or manage them through Compose environment variables. Sign-in methods and OIDC use environment variables.

An authoritative environment variable takes precedence over a saved setting, which takes precedence over the default. Environment-managed controls are read-only.

**Save** creates a database override, even when you save the displayed default. **Clear qbop override** removes the saved value even while an ENV variable takes precedence. Manage environment variables separately in Compose.

When Settings hides part of a saved URL, leave **Replacement URL** blank to keep the current address. Enter a complete URL to replace it, or use **Clear qbop override** to remove it.

Empty ENV placeholders generally let saved values take effect. Some retain their legacy blank behavior when no saved value exists. An explicitly blank `PORT_SOURCE` fails startup, and an explicit boolean `false` overrides the saved value. For firewall aliases, qbop uses the first populated value from `OPN_ALIAS_NAME`, `OPN_PROTON_ALIAS_NAME`, and the saved alias, in that order.

### Restart behavior

Run `docker compose restart qbop` after saving a setting marked **Restart required**. `UI_MODE`, `LOG_LINES`, and `LOG_REVERSE` apply on the next request.

Changing an effective integration URL or credential pauses that integration's background synchronization until restart. A cycle already working with the previous connection can finish before the settings change is saved.

Status and health use the running job's settings. Settings shows both TLS verification values when the configured and running modes differ. Open **technical details** on the About page for the configured values, database schema version, Ruby version, and complete Gemfile. See [API](#api) for pending-restart metadata.

### Moving from ENV to Settings

To move an ENV-managed setting into the UI:

1. Remove the assignment shown in Settings from Compose or its environment source. For aliases, check both `OPN_ALIAS_NAME` and `OPN_PROTON_ALIAS_NAME`.
2. Recreate qbop to apply the new environment and retain its volumes.

   ```bash
   docker compose up -d --force-recreate qbop
   ```

3. Save the value in Settings. Re-enter credentials from their original source, since the UI masks saved credentials. Restart qbop for settings marked **Restart required**.

qbop may use a default or lack a required value until you save the new setting. Transfer any ENV values you want to keep by entering them in Settings.

#### Moving browser session limits from ENV to Settings

Before removing either ENV assignment, check the pair that qbop will use on restart. For the removed value, qbop uses a saved Settings override or the default of `1800` seconds idle and `43200` seconds maximum age. If both limits are positive, idle must be at most maximum age. A value of `0` disables that limit. Remove the assignment entirely because a blank value is invalid.

Move one limit at a time and keep the pair valid at each restart. If a fallback would make the pair invalid, adjust the other limit before removing the assignment, or move that other limit first. For example, if idle is `120` in ENV and maximum age is saved as `120`, raise the saved maximum age to at least `1800` first. Then remove the idle ENV assignment, recreate qbop, and save idle as `120` in Settings. You can then restore the desired maximum age and restart qbop.

If an invalid pair prevents startup, restore the last working ENV values or temporarily set both ENV variables to a valid pair such as `1800` and `43200`. Recreate qbop with the existing volumes. Use Settings to clear incompatible saved overrides, then remove the temporary ENV assignments in a sequence that keeps the fallback pair valid.

### Encrypted credentials and backups

qbop encrypts integration API keys, usernames, and passwords saved in SQLite with AES-256-GCM. The first credential save creates `data/settings_encryption_key.txt`. Browser sessions use a separate `data/session_secret.txt`.

**Stop qbop before backing up or restoring the entire data volume.** Restore the SQLite database and its original encryption key from the same backup. Keep backups private and preserve writable ownership for UID/GID `1234` and mode `0600` for the key and its `.lock` file.

If the key is missing, corrupt, or mismatched, restore the original from backup. Login and Settings remain available, but synchronization and credential replacement can fail until recovery.

If you cannot recover the original key, clear every saved integration credential, including usernames, and use **Discard previous settings** for any retained integration configurations. Then stop qbop and remove the corrupt settings key file. Start qbop, re-enter the credentials, then restart to apply them. qbop reuses a valid settings key or generates one when the key file and dependent records are both absent. Keep the browser session secret separate.

### Integration URLs and HTTPS upgrades

Gluetun, OPNsense and qBittorrent accept HTTP(S) base URLs with private IP addresses, DNS names, bracketed IPv6 literals and reverse-proxy path prefixes. For example, `https://[fd00::5]:8443/proxy/qbit/` sends qBittorrent API requests under `/proxy/qbit/`. Use the dedicated credential settings and keep query strings, fragments and userinfo out of base URLs. qbop continues to ignore and mask legacy userinfo in `GLUETUN_ADDR`.

qbop verifies HTTPS integration certificates and checks that they match the hostname or IP address in the URL by default. Set `GLUETUN_SSL_VERIFY`, `OPN_SSL_VERIFY`, or `QBIT_SSL_VERIFY` to `false` in ENV or saved Settings to opt out for that integration. ENV takes precedence over saved Settings. HTTPS still encrypts the connection with verification disabled, but an attacker can impersonate the server, intercept credentials, and modify requests or responses. Prefer configuring trust for private certificates. Settings shows a warning for each configured TLS opt-out. qbop logs a warning once per opted-out HTTPS integration per process. OIDC and GitHub always verify certificates.

Configure the final URL directly. qbop does not follow integration redirects or retry failed certificate verification with verification disabled or over HTTP. Explicit `http://` URLs remain supported and carry credentials in plaintext.

For a private CA, add the issuing CA to the trust store available to qbop and make sure the server supplies its intermediate certificates. The certificate needs a subject alternative name for the DNS name or IP address in the configured URL. With Compose, mount a read-only PEM bundle readable by UID `1234` and set `SSL_CERT_FILE` for Ruby/OpenSSL. Include the public CA roots you need in that bundle because it replaces the default CA file for the whole qbop process, including GitHub release checks and OIDC. Recreate qbop after changing its environment or mounted bundle. [Ruby OpenSSL trust store documentation](https://docs.ruby-lang.org/en/master/OpenSSL/X509/Store.html)

```yaml
services:
  qbop:
    environment:
      SSL_CERT_FILE: /opt/qbop/trust/ca-bundle.pem
    volumes:
      - ./qbop-ca-bundle.pem:/opt/qbop/trust/ca-bundle.pem:ro
```

#### Confirm or move an integration

qbop binds credentials to the scheme, host, port and base path. On upgrade, it preserves a legacy destination when the saved address matches the configured address. Gluetun keeps its existing prefix. Legacy OPNsense and qBittorrent clients sent requests from the origin root even when their configured address contained a prefix. qbop keeps using the root until you explicitly activate a new base path. A different ENV override or a destination with no established prior address requires confirmation before qbop sends credentials.

1. Open **Settings**, expand the integration and choose **Confirm or move this integration**. Enter the new base URL or leave it blank to confirm the configured URL, including any prefix. Enter new credentials or explicitly authorize the configured ones. The API-key method takes precedence over username and password where supported.
2. Choose **Test and activate**. qbop authenticates and reads the candidate API before saving. Failed validation and closing the form leave the saved configuration intact. If integration settings change during the test, reload Settings and try again.
3. Restart qbop to resume background port synchronization for an integration whose running configuration changed. A WireGuard operation already in progress uses its original connection for both import and rollback. Reload WireGuard targets before submitting another import. API clients must send the `destination_revision` returned with their target list.

For an ENV-managed destination, retain the previous Compose or environment file, set the candidate address and credentials together, and recreate qbop. In Settings, confirm the ENV destination and authorize its configured credentials. qbop blocks authentication to a changed destination until that test succeeds. If you cancel or the test fails, restore the previous environment and recreate qbop. This flow uses the original ENV precedence throughout and needs no intermediate startup with empty credentials.

qbop retains one previous set of saved address and encrypted credential overrides. Use **Test and restore** to validate and reactivate them. The form shows the transport mode for the probe, which uses the current configured TLS setting. Restore the old ENV values first if the previous configuration depended on them. If qbop never established the previous address, enter it explicitly before restoring its saved credentials. Each successful move replaces the previous backup, and **Discard previous settings** removes it. Credentials held only in ENV must be recovered from the environment source.

Pending OPNsense applies are tied to the original destination and alias. If you restore that target, qbop retries its pending apply when the alias still matches the desired port. qbop preserves transition history when the target changes. After upgrading, check pending applies recorded by older versions on the original firewall because those records lack a destination assignment.

### ENV Variables

A blank default means you must supply a value when the integration requires it. See [Integration setup](#integration-setup) and [Authentication](#authentication) for those requirements.

Settings validates booleans, integer ranges, and nonblank credentials without control characters. See [Integration URLs and HTTPS upgrades](#integration-urls-and-https-upgrades) for connection settings and credential binding.

#### Core application settings

| Variable | Default | Description |
| :--- | :--- | :--- |
| `UI_MODE` | `dark` | Web UI mode: `dark` or `light`. |
| `LOOP_FREQ` | `45` | Target seconds between poll starts. Accepts positive integers. Proton caps the interval at 45 seconds to renew its 60-second lease. |
| `REQUIRED_ATTEMPTS` | `3` | Number of loops in which a downstream port differs from the selected source's forwarded port before updating that integration. Range: 1–10; shared by both sources. |
| `PORT_SOURCE` | `proton` | Forwarded-port source: `proton` or `gluetun`. A present blank ENV value or unsupported source fails startup. |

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
| `OPN_SKIP` | `false` | [`true`/`false`] Skip OPNsense synchronization and WireGuard import. If `true`, its connection settings are not required. |
| `OPN_INTERFACE_ADDR` | | HTTP(S) base URL for the OPNsense API. Supports a reverse-proxy path prefix. |
| `OPN_API_KEY` | | OPNsense API Key |
| `OPN_API_SECRET` | | OPNsense API Secret |
| `OPN_ALIAS_NAME` | | Preferred firewall alias used for the selected source's forwarded port. A populated value takes precedence over `OPN_PROTON_ALIAS_NAME`. For example, `vpn_forwarded_port`. |
| `OPN_PROTON_ALIAS_NAME` | | Supported backwards-compatible fallback when `OPN_ALIAS_NAME` is unset, empty, or whitespace-only. Existing configurations continue working. |
| `OPN_SSL_VERIFY` | `true` | Verify HTTPS certificates and hostnames. See the [risks of opting out](#integration-urls-and-https-upgrades). |

The About page displays the effective alias under `OPN_ALIAS_NAME` in **technical details**, and `/api/about` returns it as `opn_alias_name`. The existing `opn_proton_alias_name` API field continues showing the configured legacy value.

#### qBittorrent settings

| Variable | Default | Description |
| :--- | :--- | :--- |
| `QBIT_SKIP` | `false` | [`true`/`false`] Skip qBittorrent synchronization. If `true`, its connection settings are not required. |
| `QBIT_ADDR` | | HTTP(S) base URL for the qBittorrent Web API. Supports a reverse-proxy path prefix. |
| `QBIT_API_KEY` | | qBittorrent API key. If set, this is used instead of `QBIT_USER` and `QBIT_PASS`. Requires qBittorrent 5.2.0 or newer. |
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
| `CSP_MODE` | `enforce` | Apply the [browser security policy](#browser-security-and-reverse-proxies) or use `report-only` for compatibility testing. Other values prevent startup. |

#### Logging settings

| Variable | Default | Description |
| :--- | :--- | :--- |
| `LOG_LINES` | `50` | Default number of log lines displayed on `/logs` and `/api/logs`. Saved values: 1–5000. |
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
4. In qbop **Settings** or Compose, set `OPN_INTERFACE_ADDR` to the OPNsense HTTPS URL and `OPN_ALIAS_NAME` to the forwarded-port firewall alias. Enter the downloaded `key` and `secret` as `OPN_API_KEY` and `OPN_API_SECRET`.
5. Use a certificate that matches the URL hostname or IP address. For a private CA, configure trust before connecting. [Integration TLS configuration](#integration-urls-and-https-upgrades)
6. Restart qbop with `docker compose restart qbop` so the background job loads the settings. If you changed Compose environment variables, use `docker compose up -d --force-recreate qbop` instead.

#### Replacing an administrator's API key

Keep your existing qbop installation, firewall aliases, NAT rules and WireGuard configuration.

1. Follow the steps above to create the account, generate a new key, replace both credentials and restart qbop.
2. Confirm that qbop synchronizes the forwarded port. If you use the importer, check that `/tools` lists the expected instance and peer, then verify the next planned import succeeds.
3. After confirming successful operation, remove the old key from **System → Access → Users → ApiKeys** only if no other application uses it.

### Gluetun

Enable port forwarding for exactly one port in Gluetun. Select `PORT_SOURCE=gluetun`, enter a reachable `GLUETUN_ADDR` and any credentials, configure the downstream integrations, then restart qbop. Use [Gluetun settings](#gluetun-settings) for the same configuration in Compose.

Allow `GET /v1/portforward` in Gluetun's [control server authentication](https://github.com/qdm12/gluetun-wiki/blob/main/setup/advanced/control-server.md#authentication). An API key takes precedence. Basic auth requires both username and password. With neither configured, Gluetun must explicitly allow unauthenticated access. Invalid URLs or credentials prevent the synchronization job from starting.

Gluetun manages the VPN and lease. qbop needs network access to its control API and the enabled downstream integrations. Configure qBittorrent's VPN routing separately.

The API must return an integer `port` from 1 to 65535, such as `{"port":51820}`. If it includes a `ports` array, that array must contain just the same port. On a failed check, qbop retains the last valid state and retries on the next loop.

### qBittorrent

Save the [qBittorrent connection and authentication settings](#qbittorrent-settings) and restart qbop. qbop updates its listening port to match the selected source.

## Authentication

Browser sign-in and API keys are configured separately. Local login is enabled by default, with optional OIDC.

<a id="browser-authentication"></a>

### Local authentication

An instance without an administrator redirects browser requests to `/setup`. Create the single administrator there, then use `/login` to sign in and `/account` to manage email and password.

Set `WEB_AUTH_ENABLED=false` only when another trusted access layer protects the UI. This disables `/setup` and `/account`. [API keys](#api-keys) are still required.

qbop generates the browser session secret in the persistent data volume.

Browser sessions also have active records in SQLite. The upgrade that introduces active sessions asks existing browser users to sign in again. It preserves administrator credentials, OIDC identity links and API keys.

Configure the limits under **Settings → Browser sessions** or through ENV, then restart qbop. The idle limit measures time since the last qualifying activity. The maximum age measures time since sign-in, regardless of activity. Both accept integers from 0 through 2147483647. Set either to `0` to disable it independently. When both are `0`, qbop disables automatic browser session expiration. When both are enabled, the idle limit must be at most the maximum age. ENV takes precedence, including an explicit `0`. An explicitly blank ENV value is invalid.

On restart with changed limits, qbop removes sessions expired under the previous limits before applying the new ones. Existing sessions without a record of their previous limits require sign-in again.

Successful browser navigation and form submissions count as activity. Rejected submissions, their error pages, live refreshes, EventSource connections and static assets do not. When a live session ends, the next check redirects to a sign-in page that requires a deliberate action, including for automatic OIDC deployments. Event streams check before sending notifications and at least every 15 seconds while idle.

Sign-out revokes the current browser session. A password change revokes other browser sessions. Terminal password recovery revokes all browser sessions. API keys remain independent of browser sessions.

### OpenID Connect

Create the local administrator at `/setup` before signing in with OIDC.

#### Provider setup

qbop uses standard discovery and Authorization Code flow with PKCE S256, state, nonce, and the `openid email` scopes. Create a confidential provider client and register these exact URLs, using `OIDC_PUBLIC_URL` as the origin:

```text
Callback URL:        https://qbop.example.com/auth/openid_connect/callback
Logout callback URL: https://qbop.example.com/logged-out
```

Generic configuration example:

```yaml
environment:
  OIDC_ENABLED: "true"
  OIDC_ISSUER: "https://id.example.com"
  OIDC_CLIENT_ID: "qbop-client"
  OIDC_CLIENT_SECRET: "replace-with-provider-generated-secret"
  OIDC_PUBLIC_URL: "https://qbop.example.com"
  OIDC_AUTO_REDIRECT: "false"
  LOCAL_LOGIN_ENABLED: "true"
```

Set `OIDC_PUBLIC_URL` to qbop's external origin; qbop does not infer it from proxy headers. Only loopback development origins may use HTTP. The issuer must use HTTPS and serve its discovery document without redirects.

Use the provider's exact issuer URL, including any tenant path. Prefer a DNS hostname. IPv4 and bracketed IPv6 literals such as `https://[2001:db8::1]:8443/tenant` also work with a certificate valid for that address. Keep local recovery enabled until you have tested sign-in and sign-out through your proxy. See [browser security](#browser-security-and-reverse-proxies) for IP issuer requirements.

Discovered authorization, token, userinfo, JWKS, and logout endpoints must use HTTPS. qbop rejects URLs with credentials or fragments. Back-channel endpoints can use different HTTPS hosts. Use the issuer origin for browser authorization and logout.

#### Identity linking

The first successful sign-in requires the administrator's email, explicitly marked as verified by the provider. qbop stores only the provider issuer, immutable `sub` subject, and local account ID.

Later sign-ins use the issuer-and-subject link, so email changes at qbop or the provider do not replace the linked identity. A different subject for an already-linked issuer is denied even if its email matches.

#### Local login and automatic redirect

`OIDC_AUTO_REDIRECT=true` starts CSRF-protected OIDC sign-in automatically when local login is disabled. `LOCAL_LOGIN_ENABLED=true` takes precedence to preserve break-glass access. Error and logged-out pages require deliberate user action.

Set `LOCAL_LOGIN_ENABLED=false` to hide the local password form and reject password-login POSTs. With browser authentication enabled, this requires `OIDC_ENABLED=true`. `/setup`, `/account`, the local password hash, and `bundle exec rake user:reset-password` remain intact.

For break-glass access, set `LOCAL_LOGIN_ENABLED=true`, restart or redeploy qbop, and sign in locally. If invalid OIDC settings prevent startup, fix them or temporarily set `OIDC_ENABLED=false`.

#### Sign-out

OIDC sign-out clears qbop's session and uses the provider's discovered logout endpoint with an `id_token_hint` and the fixed `/logged-out` callback. Without that endpoint, qbop signs out locally but leaves the provider session active.

#### Pocket ID example

In Pocket ID, create a confidential client with Authorization Code flow, PKCE, and the `openid email` scopes. Register the [callback URLs above](#provider-setup), use Pocket ID's discovery issuer as `OIDC_ISSUER`, and enter the client ID and secret in qbop. Keep local login enabled until you've tested identity linking and provider logout.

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

To configure an API client:

1. Open `/api-keys` from the web UI.
2. Create a named key, choose its scope, and copy the complete `qbop_...` value. qbop shows it once.
3. Send it in the `Authorization` header.

   ```http
   Authorization: Bearer qbop_xxxxxxxxx
   ```

4. When rotating a key, verify the replacement before revoking the old one.

The scope migration assigns `both` to existing keys and preserves their tokens. To narrow access, create a scoped replacement, switch the client, verify it, then revoke the original. Older qbop versions do not enforce API key scopes.

If you disable browser authentication, protect `/api-keys` and the rest of the UI with your external access layer.

## ProtonVPN WireGuard importer

Use `/tools` to import a ProtonVPN `.conf` file when rotating an existing OPNsense WireGuard instance and peer.

### Before importing

- Generate the ProtonVPN configuration as described in [Integration setup](#protonvpn-and-opnsense).
- Both the selected instance and peer must be enabled and dedicated to each other, with no other peer or instance associations.
- Grant the dedicated user the WireGuard configuration privilege. Add the alias edit privilege if you also synchronize ports. [OPNsense API permissions](#opnsense-api-permissions)

Select the associated instance and peer, then upload or paste a configuration of at most 16 KiB. The bundled Puma server rejects request bodies over 128 KiB with `413`. This server-wide limit includes JSON encoding and multipart overhead. Send private configuration and keys in request bodies. qbop does not log or return them.

### What changes and what is preserved

qbop updates Proton WireGuard credentials, tunnel addresses within the adopted tunnel's existing address-family policy, and the peer endpoint/AllowedIPs. OPNsense-local DNS, gateway, routing behavior, firewall rules, NAT, and interface assignments are preserved, as is the peer's existing instance association.

You can optionally rename the peer using a validated name derived from Proton's server identifier comment: for example, `# US-IL#661` becomes `Proton_US-IL661`. Without that option, the existing peer name is preserved exactly.

### Import sequence and rollback

The import waits for each OPNsense apply and reports the result. qbop coordinates imports and rollback with background alias synchronization and OPNsense settings changes. A lock in the data volume also prevents overlapping imports. A competing import receives `409`. If a settings change or migration reports that OPNsense is busy, retry after the current operation finishes.

During an import, qbop:

1. Disables the instance and applies that state.
2. Verifies that its interface is absent from OPNsense's WireGuard runtime state.
3. Updates the peer first and the instance second.
4. Applies the new configuration while the instance remains disabled.
5. Re-enables the instance and applies again.
6. Verifies that the runtime instance and peer use the imported public keys, without requiring a fresh handshake.

qbop checks the original configuration and keys needed for rollback before disabling the instance. If an import fails after changes begin, qbop tries to restore the peer and instance configuration while the instance is disabled. It reapplies the original enabled state, verifies the previous runtime keys, and reports any incomplete rollback. The rollback snapshot lives in request memory. If Puma forces shutdown, the process is killed, or several slow OPNsense calls exhaust the grace period, the instance may be disabled or the saved and runtime configurations may differ. Keep an OPNsense configuration backup before rotating. Use it to check or restore the instance, peer, enabled state, and runtime if an import or rollback is interrupted. Concurrent edits on OPNsense can also require manual recovery.

## API

Open `/api-docs` for endpoint descriptions, examples, and status codes. Create an [API key](#api-keys) before sending requests. Logs and history accept the web UI's [query parameters](#query-parameters).

The deprecated `GET /api/tools/pubkey` endpoint has been removed. Update clients to use `POST /api/tools/pubkey` with `{"private_key":"…"}` in the JSON body and a key scoped to `wireguard` or `both`. The response still contains `public_key`.

`/api/stats` and `/api/health` return the running `port_source`. If the configured source or integration skip flags differ, they also return `configured_port_source` and `restart_required: true`. Other pending settings, such as `LOOP_FREQ` or credentials, are outside that check. The legacy `protonvpn` and `records.longest_time_on_same_port.proton` fields represent the running source. History entries identify their own source.

`/api/health` adds a `worker` field with `starting`, `running`, `retrying`, `configuration_error`, or `stopped`. It returns `503` until the current process has a fresh forwarded-port observation and each enabled target has reconciled that port. A successful target check stays fresh for three effective polling intervals. Proton source freshness also expires at the 60-second lease boundary. Skipped integrations report `"skipped"`. During shutdown, queued requests receive a `503` shutdown response. `/api/stats` continues to expose persisted check times for diagnostics.

The browser About page shows configured values. Settings warns while a running worker uses unverified HTTPS, including after verification is enabled in the configuration and before qbop restarts. In `/api/about`, `tls_verification` shows the configured and running HTTPS verification modes separately. A `null` running value means the worker has no active HTTPS client for that integration. The existing `env_variables` TLS flags stay boolean and use the running mode when available or the configured value otherwise.

Both About responses mask integration credentials as `***`, including `qbit_user` even when blank or unset. Settings and both About responses hide embedded URL credentials and show `[invalid URL]` for malformed addresses or URLs with queries or fragments. Common reverse-proxy paths remain visible. Other paths appear as `/[redacted]` because they can contain tokens.

qbop sends `Cache-Control: private, no-store` on dynamic pages and API responses, including diagnostics, errors and redirects. Public static files retain their existing cache behavior.

## Upgrading to v3.6.0

v3.6.0 adds database-backed Settings through migration 010, which qbop applies at startup. Keep your existing Compose configuration and [update qbop](#updating-qbop). You can [move settings into the UI](#moving-from-env-to-settings) when you want to manage them there.

Rolling back migration 010 drops saved settings. An image with migrations up to 009 rejects a database already at 010. For a downgrade, use the older image with a compatible pre-upgrade data backup and Compose configuration.

## Upgrading from qbop 2.x to 3.0

qbop 3.0 enables browser login by default and replaces inbound API Basic Auth with Bearer keys.

1. Back up the data volume and Compose configuration and remove obsolete `BASIC_AUTH_*` variables. If another trusted access layer protects the UI, you can set `WEB_AUTH_ENABLED=false` before starting qbop.
2. [Update qbop](#updating-qbop). Startup applies the migrations. With browser authentication enabled, create the administrator at `/setup`.
3. Create an [API key](#api-keys) and update every client and health check to send `Authorization: Bearer qbop_...`, even when browser authentication is disabled.
4. Verify the web UI, history, integrations, and authenticated API.

<a id="usage"></a>

## Operational details and troubleshooting

Downgrading across migrations 008 or 009 removes port-source history metadata or saved OPNsense pending-apply state. Restore a pre-upgrade backup when downgrading.

### History and synchronization status

History keeps the last 500 forwarded-port transitions across sources. Migration labels existing history `proton`, and Gluetun uses a separate source record. New installations record the initial assignment. Upgraded installations add entries from the next change.

Stats and history show downstream synchronization status for OPNsense and qBittorrent:

| Status | Meaning |
| :--- | :--- |
| `pending` | Synchronization has not completed. |
| `synced` | qBittorrent is synchronized with the forwarded port. For new OPNsense reconciliation, qbop received a reconfigure acknowledgment and read back the intended saved port. |
| `error` | The most recent synchronization write failed; check the logs for the detailed reason. |
| `skipped` | The integration was skipped. |

The dashboard labels skipped integrations `disabled`. For an enabled OPNsense integration, `alias port` is the last observed saved port for the configured destination and alias. The panel also shows the current apply status and the time of the last configuration update. Until the configured target has a usable observation, the panel shows unknown values and API stats use the startup values, including `current_port: 0`. Health requires a fresh acknowledged apply or an exact saved-alias match to the existing acknowledgment for the current forwarded port. After a successful read, the panel can still show `pending` during port-source outages.

History keeps the recorded result for each transition. Timestamps in the `opnsense` column record completed configuration work. The running firewall port is unknown. The OPNsense API history fields `status` and `synced_at` retain their existing format. In API stats, `opnsense.current_port` reports the saved alias until the selected target has an acknowledged configuration update. Afterward it reports the tracked configuration port and can lag a later saved change while its apply is pending.

qbop retains the OPNsense historical maximum for time on the same port across destination and alias changes. The browser shows the record under `opnsense` in the longest-time section, and `/api/stats` reports it in seconds as `records.longest_time_on_same_port.opnsense`.

#### OPNsense recovery

qbop records one reconfigure acknowledgment for the selected destination and alias after a fresh read returns exactly the intended saved port. This record avoids redundant reloads across polls and restarts. Changing the target, observing a different saved port, or initiating a reload invalidates it. A read still records drift if its forwarded-port observation was superseded while the read was in flight. A matching saved alias requires an apply when there is pending work or no acknowledgment for that port. The first poll of a matching alias after an upgrade may reload the firewall once. If an acknowledged apply passes exact saved-port readback but its SQLite update fails, qbop retries the local update on a subsequent matching read. A target change or WireGuard mutation invalidates that in-memory result. After a failed apply, qbop waits at least five seconds before retrying the same alias and port in that process. During repeated failures it also leaves a read-only poll between further retries.

Reconfigure reloads the whole firewall. Its response and the saved alias readback cannot establish which configuration the running firewall loaded. A delayed write can still take effect after an acknowledgment, and changes between reads can go unseen. Each unacknowledged save leaves a recovery marker for its port and alias. Acknowledgment completes local work for the participating transitions while retaining the marker. History retention removes expired transition references, including for inactive destinations.

Committed save and apply intent survives process termination and is available on restart. Observed drift immediately clears readiness. If SQLite cannot commit the acknowledgment invalidation, qbop buffers the observation in memory and retries the local write before accepting another alias read. Forced termination can lose that buffered observation. If the next read after restart matches an older committed acknowledgment, qbop can reuse it. The running firewall configuration remains unknown.

On upgrade, pending work without a recorded destination is archived with its transition references before selecting a target. The original history keeps its recorded outcome. qbop opens new work for the currently configured target through the usual destination checks.

When OPNsense configuration capture fails at startup, history records the port and shows OPNsense as `skipped`. If qbop later resolves the destination from the same startup settings revision, it can associate the current transition with the confirmed alias. Earlier transitions that were never reconciled keep their recorded status.

### Live web updates

qbop serves terminal.css, HTMX and its SSE extension locally. Browsers need no CDN access. See [frontend assets](docs/frontend-assets.md) for the pinned versions, verification and update procedure.

Stats, history, and logs update automatically and keep your pagination and log display choices. Reconnecting fetches the latest state. An expired browser session redirects to login on the next update. Forms and direct page loads also work without JavaScript.

Reload About for current uptime.

### Browser security and reverse proxies

Keep `CSP_MODE=enforce` in production. qbop restricts scripts, styles, fonts, manifests and live connections to its own origin. It allows embedded data images for terminal.css. Inline scripts, inline styles, JavaScript evaluation, plugins, frames, workers and base URL overrides are blocked. HTMX does not save HTML history snapshots. The browser manages its own back-forward cache separately.

Forms submit locally. For a DNS-based OIDC issuer, `form-action` also allows its HTTPS origin because browsers can check redirects after sign-in and sign-out. Check that the provider's authorization and logout endpoints use the issuer's host and port. Cross-origin redirects can be blocked.

For IP issuers, qbop keeps `form-action 'self'`. Browsers handle IP addresses in CSP inconsistently. After a browser sign-in or sign-out POST, qbop uses an immediate HTTP `Refresh` to the provider only for an exact issuer-origin match. Preserve that header at the proxy and exclude its value from logs, just like `Location`. If navigation stalls, check for blocked automatic redirects, verify the provider endpoints, and use [local recovery](#local-login-and-automatic-redirect) if needed. Changing the issuer changes the identity used for account linking.

qbop also sends `nosniff`, denies iframe embedding (including dashboard panels), and disables camera, microphone, geolocation, payment and USB where supported. HTML pages use `Referrer-Policy: same-origin` so form submissions retain the Origin required by Rack. Redirects and non-HTML responses use `no-referrer`.

For Nginx Proxy Manager, Cloudflare Tunnel or another proxy, expose qbop at the origin root, preserve the public host and scheme, and overwrite untrusted forwarded headers. Keep HSTS at the HTTPS terminator. Direct HTTP still works. Preserve response headers and keep buffering and caching off for `/events`. Multiple enforced CSPs all apply, so check for extra proxy policies or injected scripts.

To diagnose a deployment, temporarily set `CSP_MODE=report-only` and restart. Inspect the browser console for the blocked resource and directive, then compare the response headers at qbop and the proxy. Test sign-in, sign-out, settings and live updates. Only qbop's CSP switches to reporting. Other headers remain active, and qbop sends no reports to a collector. Fix the provider URLs or proxy configuration, restore `enforce` and restart.

### Query Parameters

Query parameters are per-request overrides and do not change saved settings or environment variables.

Examples:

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

### Logging

With `LOG_TO_STDOUT=true`, new entries go to container stdout, so `/logs` continues to show only the existing `log/qbop.log` contents. File changes made outside qbop do not publish notifications.

### Reverse proxies and live connections

Reverse proxies should allow streaming `/events`, disable response buffering/caching there, and use a read timeout longer than the 15-second heartbeat interval. qbop sends `X-Accel-Buffering: no` and `Cache-Control: private, no-store, no-cache`. HTML partials use `private, no-store`.

The default server allows eight live browser connections. Additional connections retry automatically. See [Server process and event limits](#server-process-and-event-limits) for custom Puma configurations.

## Architecture and implementation

### Server-rendered live updates

The UI uses locally served HTMX 2 and its SSE extension. Each live page opens one `/events` connection using the same browser authentication as normal navigation. Events contain only notification names; authenticated HTML partials read the current database or log file:

```text
job -> committed model change / log write -> publish event -> SSE -> HTMX GET -> server-rendered partial
```

Live logs use the centralized file logger. During bursts, the browser debounces log refreshes until 500ms after the last event; reconnect refreshes remain immediate.

### Server process and event limits

Run one Puma process with SuckerPunch because live events and synchronization state are process-local. The included `config/puma.rb` allows 16 request threads and eight live browser connections. Keep more request threads than the subscriber limit when customizing Puma.

Duplicate pending events coalesce, and publishers never write to browser sockets. Healthy SSE connections stay open, with a heartbeat every 15 seconds. Disconnects release subscriptions.

Puma starts the jobs after boot. Transient initialization failures retry after five seconds. Invalid source configuration leaves the web app available and synchronization unhealthy until you correct the configuration and restart. Gluetun uses the configured interval. Proton renews independently of downstream HTTP work and retries a failed renewal within the poll schedule with a five-second retry interval or the configured interval if shorter. Each NAT-PMP command has a five-second timeout. Downstream checks run serially and require a current forwarded-port observation to start a mutation. Enabled clients initialize in the downstream checks and retry transient constructor failures after at least five seconds. Disabled clients are skipped. A downstream worker exit clears target readiness until fresh checks succeed. Poll and retry deadlines use a monotonic clock.

On stop or hot restart, Puma closes SSE subscriptions and qbop declines new requests and background operations. Sleeping jobs wake immediately. An alias save or apply already in progress can finish its reconciliation. If its outcome is uncertain, the stored intent is available on restart.

The background drain allows 90 seconds, covering a normal full alias lookup, read, save, apply and readback at the integration timeouts. Puma allows 15 minutes for HTTP requests, including WireGuard rotation and rollback, before forcing shutdown. The HTTP and background waits run concurrently. Compose allows 16 minutes, leaving time for Puma to finish draining and exit. Idle shutdown normally finishes as soon as the jobs and connections close. Several WireGuard reconfigures can exceed the HTTP budget because each call can wait up to five minutes. Keep the bundled boot and shutdown hooks when customizing Puma.

## License

qbop is available under the [MIT License](LICENSE).
