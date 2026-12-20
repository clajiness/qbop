# Frontend assets

The [manifest](../.github/frontend-assets.json) records the pinned files, supported majors, upstream projects, sources, SHA-256 digests and licenses. The layout loads HTMX before its SSE extension, then terminal.css before the theme and qbop overrides. Docker copies `public/` and `licenses/` into the image. Startup and image builds use the checked-in files directly.

## Verify and monitor

Run from the repository root with the project's Ruby version.

```sh
ruby .github/scripts/frontend_assets.rb verify
ruby .github/scripts/frontend_assets.rb check
```

`verify` runs offline in CI. It compares the manifest with the layout, vendor directories, licenses and file digests. This detects changes relative to a reviewed manifest. Upstream authenticity requires a separate check when importing a release. The layout and assets share an origin and release, so browser SRI would repeat pins in the same trust boundary. A party able to replace both could also replace the SRI values.

`check` also reads public package metadata over HTTPS. It compares stable numeric releases within each supported major and lists higher majors separately. Review compatibility manually, especially for pre-1.0 CSS. Registry failures produce an unavailable result and a failed check. New releases appear in the summary without failing a build, opening issues or creating repeated alerts.

**Actions → Upstream security rebuild** runs this read-only job daily, independently of image publication. To check manually without running image jobs, choose **Run workflow** and enable **assets_only**. The monitor uses no registry credentials and downloads no release artifacts.

## Update one dependency

1. Open the project's changelog or commit history from the report. Check advisories, the [SSE compatibility guidance](https://htmx.org/extensions/sse/) and license changes. Keep HTMX on 2.x.
2. Choose the package and version explicitly. The example below reproduces the HTMX import using the public registry, Ruby and tar. For SSE use `htmx-ext-sse` and `dist/sse.js`. For CSS use `terminal.css` and `dist/terminal.min.css`.
3. Check the archive digest before extracting any files. Compare the artifact with the independently served pinned distribution URL from the manifest, adjusted for the new version.

```sh
set -e
pkg=htmx.org
version=2.0.11
file=dist/htmx.min.js
work=$(mktemp -d)
curl -fsSL "https://registry.npmjs.org/$pkg/$version" -o "$work/release.json"
curl -fsSL "https://registry.npmjs.org/$pkg/-/$pkg-$version.tgz" -o "$work/release.tgz"
ruby -rjson -ropenssl -e '
  dist = JSON.parse(File.read(ARGV[0])).fetch("dist")
  actual = "sha512-" + OpenSSL::Digest::SHA512.file(ARGV[1]).base64digest
  abort "Archive mismatch" unless actual == dist.fetch("integrity")
' "$work/release.json" "$work/release.tgz"
tar -xOf "$work/release.tgz" "package/$file" > "$work/asset"
tar -xOf "$work/release.tgz" package/LICENSE > "$work/LICENSE"
curl -fsSL "https://cdn.jsdelivr.net/npm/$pkg@$version/$file" -o "$work/distribution"
cmp "$work/asset" "$work/distribution"
shasum -a 256 "$work/asset"
```

4. Cross-check published upstream hashes where available. The registry signs the package name, version and integrity digest. For this import, all three registry signatures verified against the [registry public keys](https://registry.npmjs.org/-/npm/v1/keys). Registry signatures attest to registry distribution. They do not establish author identity. The HTMX hash matched the official SSE instructions. Those instructions hash the **minified** extension, while qbop uses the unminified file from the same verified archive. The terminal.css file matched the former pinned unpkg response and its SHA-512 SRI value.
5. Copy the verified artifact unchanged into the appropriate vendor directory under its new versioned filename. Check the license against `licenses/`. Update the version, source, local path and SHA-256 in the manifest and the corresponding reference in `views/layout.erb`. Remove the old file. Check for external imports, fonts, images and source maps.
6. Run `verify`, `bundle exec rspec`, `bundle exec rubocop . .github/scripts` and `git diff --check`. In a disposable browser session check both themes, login, Settings, dashboard, logs, history pagination, live refresh and SSE reconnection. Inspect failed requests, external resources and console errors before review.

## Recheck OIDC browser navigation

1. Run `bundle exec rspec spec/framework/{authentication_config,oidc_authentication,application}_spec.rb`. For browser checks use a fresh copy with empty `data/` and `log/`, a clean environment, `VERSION=development` and only loopback integration mocks. Start production Puma with `bundle exec puma -e production -b tcp://127.0.0.1:4567`. Create a disposable administrator at `/setup`.
2. Use an isolated HTTPS test provider with discovery, RS256 signing, JWKS, userinfo and RP-initiated logout. Issue a verified email matching the administrator. Register `http://127.0.0.1:4567/auth/openid_connect/callback` and `http://127.0.0.1:4567/logged-out`. Trust the test certificate only in the disposable environment. Use a separate port for the provider.
3. Set `OIDC_PUBLIC_URL=http://127.0.0.1:4567`, `OIDC_ENABLED=true`, the test client credentials, `OIDC_AUTO_REDIRECT=true` and `CSP_MODE=enforce`. Repeat with the provider advertising its exact issuer at `https://localhost:8443`, `https://127.0.0.1:8443` and `https://[::1]:8443`. Match the bind address and certificate to each issuer. Restart qbop after each change.
4. In fresh Firefox and Chromium profiles, test local recovery and manual OIDC with `LOCAL_LOGIN_ENABLED=true`, then automatic login with it disabled. Verify PKCE S256, state, nonce, the signed callback, a Settings save and provider logout. Deny authorization once and verify that only a deliberate retry starts another request.
5. Check for CSP violations and duplicate submissions. DNS issuers use a 302 redirect. For IP issuers, qbop keeps `form-action 'self'` and completes the local form POST with a no-store HTML response and an immediate `Refresh` to the provider. Confirm the destination receives no referrer. Repeat IPv6 in `report-only` mode and check that only the CSP header name changes. Avoid recording cookie values, redirect headers or token-bearing URLs.

## Verify browser session revocation

CS4-01 is covered by the application and active-session specs. Run these against the current patched application using disposable data.

```sh
bundle exec rspec spec/framework/{active_sessions,application,event_stream,oidc_authentication}_spec.rb
```

The delayed-response tests hold a passive response until the browser finishes a sign-in or sign-out. Neither delayed response should contain a session cookie. After sign-out, protected requests must still require authentication. After sign-in, an earlier anonymous response must leave the new session usable. The expired-session tests also verify that touch operations never recreate a row or restore an expired one.

In the synthetic OIDC browser setup above, open the dashboard and observe live refreshes. With a short test idle limit, let the session expire without navigating. Check that the live stream closes and the sign-in page waits for user action, even with automatic OIDC enabled. In a fresh session, interrupt only the stream connection and verify that it reconnects and refreshes the dashboard. Repeat in Firefox and Chromium. Record response statuses and whether cookies were set without recording cookie values or token-bearing URLs.
