# Security and reverse proxies

See the [README](../README.md#authentication) for browser sign-in and API key setup.

## Encrypted credentials and backups

qbop encrypts integration API keys, usernames, and passwords saved in SQLite with AES-256-GCM. The first credential save creates `data/settings_encryption_key.txt`. Browser sessions use a separate `data/session_secret.txt`.

**Stop qbop before backing up or restoring the entire data volume.** Restore the SQLite database and its original encryption key from the same backup. Keep backups private and preserve writable ownership for UID/GID `1234:1234` and mode `0600` for the key and its `.lock` file.

See [credential recovery](upgrading.md#recovering-the-settings-encryption-key) if the key is missing, corrupt, or mismatched.

## Integration URLs and HTTPS upgrades

Gluetun, OPNsense and qBittorrent accept HTTP(S) base URLs with private IP addresses, DNS names, bracketed IPv6 literals and reverse-proxy path prefixes. For example, `https://[fd00::5]:8443/proxy/qbit/` sends qBittorrent API requests under `/proxy/qbit/`. Use the dedicated credential settings and keep query strings, fragments and userinfo out of base URLs. qbop continues to ignore and mask legacy userinfo in `GLUETUN_ADDR`.

qbop verifies HTTPS integration certificates and checks that they match the hostname or IP address in the URL by default. Set `GLUETUN_SSL_VERIFY`, `OPN_SSL_VERIFY`, or `QBIT_SSL_VERIFY` to `false` in ENV or saved Settings to opt out for that integration. ENV takes precedence over saved Settings. HTTPS still encrypts the connection with verification disabled, but an attacker can impersonate the server, intercept credentials, and modify requests or responses. Prefer configuring trust for private certificates. Settings shows a warning for each configured TLS opt-out. qbop logs a warning once per opted-out HTTPS integration per process. OIDC and GitHub always verify certificates.

Configure the final URL directly. qbop rejects integration redirects and leaves failed certificate verification as an error. Explicit `http://` URLs remain supported and carry credentials in plaintext.

For a private CA, add the issuing CA to the trust store available to qbop and make sure the server supplies its intermediate certificates. The certificate needs a subject alternative name for the DNS name or IP address in the configured URL. With Compose, mount a read-only PEM bundle readable by UID `1234` and set `SSL_CERT_FILE` for Ruby/OpenSSL. Include the public CA roots you need in that bundle because it replaces the default CA file for the whole qbop process, including GitHub release checks and OIDC. Recreate qbop after changing its environment or mounted bundle. [Ruby OpenSSL trust store documentation](https://docs.ruby-lang.org/en/master/OpenSSL/X509/Store.html)

Add these entries to the existing Compose service. Merge the environment entries if your file already lists variables.

```yaml
services:
  qbop:
    environment:
      SSL_CERT_FILE: /opt/qbop/trust/ca-bundle.pem
    volumes:
      - ./qbop-ca-bundle.pem:/opt/qbop/trust/ca-bundle.pem:ro
```

### Credential destinations

qbop binds integration credentials to the scheme, host, port and base path. Use [Confirm or move this integration](upgrading.md#confirm-or-move-an-integration) to approve a changed or previously unestablished destination. For legacy prefix handling, see [integration compatibility](upgrading.md#integration-compatibility).

## Diagnostics and caching

In `/api/about`, `tls_verification` shows the configured and running HTTPS verification modes separately. A `null` running value means the worker has no active HTTPS client for that integration. The existing `env_variables` TLS flags stay boolean and use the running mode when available or the configured value otherwise.

Settings shows both verification modes when they differ and warns while a running worker uses unverified HTTPS. The warning remains visible after you enable verification in the configuration, until the worker stops using unverified HTTPS.

Both About responses mask integration credentials as `***`, including `qbit_user` even when blank or unset. Settings and both About responses hide embedded URL credentials and show `[invalid URL]` for malformed addresses or URLs with queries or fragments. Common reverse-proxy paths remain visible. Other paths appear as `/[redacted]` because they can contain tokens.

In the About page's **technical details**, `OPN_ALIAS_NAME` shows the effective alias. In `/api/about`, `opn_alias_name` shows that effective alias and `opn_proton_alias_name` continues reporting the configured legacy value.

qbop sends `Cache-Control: private, no-store` on dynamic pages and API responses, including diagnostics, errors and redirects. Public static files retain their existing cache behavior.

## Browser session security

qbop tracks active browser sessions in SQLite. See [Local authentication](../README.md#local-authentication) for configuring the idle and maximum-age limits.

On restart with changed limits, qbop removes sessions expired under the previous limits before applying the new ones. Existing sessions without a record of their previous limits require sign-in again.

Successful browser navigation and form submissions count as activity. Rejected submissions, their error pages, live refreshes, EventSource connections and static assets do not. When a live session ends, the next check redirects to a sign-in page that requires a deliberate action, including for automatic OIDC deployments. Event streams check before sending notifications and at least every 15 seconds while idle.

Sign-out revokes the current browser session. A password change revokes other browser sessions. Terminal password recovery revokes all browser sessions. API keys remain independent of browser sessions.

## OpenID Connect

Create the local administrator at `/setup` before signing in with OIDC.

### Provider setup

qbop uses standard discovery and Authorization Code flow with PKCE S256, state, nonce, and the `openid email` scopes. Create a confidential provider client and register the exact callback URLs on the `OIDC_PUBLIC_URL` origin.

```text
Callback URL:        https://qbop.example.com/auth/openid_connect/callback
Logout callback URL: https://qbop.example.com/logged-out
```

Add these values to the existing qbop service environment. Keep any other entries your deployment needs, including `WEB_AUTH_ENABLED: "true"` from the sample if you use mapping syntax.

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

### Identity linking

The first successful sign-in requires the administrator's email, explicitly marked as verified by the provider. The stored identity link associates the provider issuer and immutable `sub` subject with the local account ID. The browser session retains the ID token for provider logout.

Later sign-ins use the issuer-and-subject link, so email changes at qbop or the provider do not replace the linked identity. A different subject for an already-linked issuer is denied even if its email matches.

### Local login and automatic redirect

`OIDC_AUTO_REDIRECT=true` starts CSRF-protected OIDC sign-in automatically when local login is disabled. `LOCAL_LOGIN_ENABLED=true` takes precedence to preserve break-glass access. Error and logged-out pages require deliberate user action.

Set `LOCAL_LOGIN_ENABLED=false` to hide the local password form and reject password-login POSTs. With browser authentication enabled, this requires `OIDC_ENABLED=true`. `/setup`, `/account`, the local password hash, and `bundle exec rake user:reset-password` remain intact.

For break-glass access, set `LOCAL_LOGIN_ENABLED=true`, recreate qbop with the updated environment, and sign in locally. If invalid OIDC settings prevent startup, fix them or temporarily set `OIDC_ENABLED=false`.

### Sign-out

OIDC sign-out clears qbop's session and uses the provider's discovered logout endpoint with an `id_token_hint` and the fixed `/logged-out` callback. Without that endpoint, qbop signs out locally but leaves the provider session active.

### Pocket ID example

In Pocket ID, create a confidential client with Authorization Code flow, PKCE, and the `openid email` scopes. Register the [callback URLs above](#provider-setup), use Pocket ID's discovery issuer as `OIDC_ISSUER`, and enter the client ID and secret in qbop. Keep local login enabled until you've tested identity linking and provider logout.

## Browser security and reverse proxies

Keep `CSP_MODE=enforce` in production. qbop restricts scripts, styles, fonts, manifests and live connections to its own origin. It allows embedded data images for terminal.css. Inline scripts, inline styles, JavaScript evaluation, plugins, frames, workers and base URL overrides are blocked. HTMX does not save HTML history snapshots. The browser manages its own back-forward cache separately.

Forms submit locally. For a DNS-based OIDC issuer, `form-action` also allows its HTTPS origin because browsers can check redirects after sign-in and sign-out. Check that the provider's authorization and logout endpoints use the issuer's host and port. Cross-origin redirects can be blocked.

For IP issuers, qbop keeps `form-action 'self'`. Browsers handle IP addresses in CSP inconsistently. After a browser sign-in or sign-out POST, qbop uses an immediate HTTP `Refresh` to the provider only for an exact issuer-origin match. Preserve that header at the proxy and exclude its value from logs, just like `Location`. If navigation stalls, check for blocked automatic redirects, verify the provider endpoints, and use [local recovery](#local-login-and-automatic-redirect) if needed. Changing the issuer changes the identity used for account linking.

qbop also sends `nosniff`, denies iframe embedding (including dashboard panels), and disables camera, microphone, geolocation, payment and USB where supported. HTML pages use `Referrer-Policy: same-origin` so form submissions retain the Origin required by Rack. Redirects and non-HTML responses use `no-referrer`.

For Nginx Proxy Manager, Cloudflare Tunnel or another proxy, expose qbop at the origin root, preserve the public host and scheme, and overwrite untrusted forwarded headers. Keep HSTS at the HTTPS terminator. Direct HTTP still works. Preserve response headers and keep buffering and caching off for `/events`. Multiple enforced CSPs all apply, so check for extra proxy policies or injected scripts.

To diagnose a deployment, temporarily set `CSP_MODE=report-only` and recreate qbop with the updated environment. Inspect the browser console for the blocked resource and directive, then compare the response headers at qbop and the proxy. Test sign-in, sign-out, settings and live updates. Only qbop's CSP switches to reporting. Other headers remain active, and qbop sends no reports to a collector. Fix the provider URLs or proxy configuration, restore `enforce` and recreate qbop.

### Reverse proxies and live connections

Reverse proxies should allow streaming `/events`, disable response buffering/caching there, and use a read timeout longer than the 15-second heartbeat interval. qbop sends `X-Accel-Buffering: no` and `Cache-Control: private, no-store, no-cache`. HTML partials use `private, no-store`.

The default server allows eight live browser connections. Additional connections retry automatically. See [Server process and event limits](architecture.md#server-process-and-event-limits) for custom Puma configurations.
