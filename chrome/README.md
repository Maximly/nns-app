# nns-app Chrome extension

Routes **Chrome's** traffic through an nns-app gateway web client. There is
no local daemon: the bridge runs on the gateway host (see the main README,
"Browser (web) clients"), and this extension only steers the browser at it.

## Install

1. On the gateway, provision and start a web client:

   ```bash
   sudo nns-app gateway client add relay-gateway laptop --access web
   sudo nns-app gateway client export relay-gateway laptop \
     --format nnsweb --output ~/laptop.nnsweb
   sudo nns-app gateway web start relay-gateway laptop
   ```

2. Copy `laptop.nnsweb` to this machine.
3. Open `chrome://extensions`, enable **Developer mode**, click
   **Load unpacked** and select this `chrome/` directory.
4. Click the nns-app icon, **Import .nnsweb**, pick the bundle, then
   **Connect**.

## Certificate trust (required for the default self-signed bridge)

Chrome validates the HTTPS proxy's certificate against the OS trust store,
and the gateway generates a self-signed certificate by default. Until the
certificate is trusted, the proxy connection is refused. Pick one:

- **Trust the bridge certificate on this machine.** Extract it from the
  bundle (`jq -r .ca laptop.nnsweb > web.crt`) or take
  `/etc/nns-app/gateways/<gateway>/web/web.crt` from the server, then:

  - macOS: `sudo security add-trusted-cert -d -r trustRoot -k
    /Library/Keychains/System.keychain web.crt`
  - Linux: `sudo cp web.crt /usr/local/share/ca-certificates/nns-web.crt &&
    sudo update-ca-certificates`
  - Windows: `certmgr.msc` → Trusted Root Certification Authorities → Import.

- **Use a publicly trusted certificate on the gateway** (recommended for
  production): replace `web.crt`/`web.key` with a Let's Encrypt pair and
  restart the bridge. Then no client-side trust changes are needed.

The bundle's `ca` field is informational: Chrome extensions cannot pin a
proxy certificate, so trust must come from the OS store.

## First connect: the proxy login dialog

MV3 extensions cannot supply proxy credentials programmatically
(`chrome.webRequest.onAuthRequired` is enterprise-only), so Chrome shows its
native proxy login prompt on the first request. Fill in:

- username: the client name (shown in the popup),
- password: the token (popup → **Copy token**).

Chrome caches the credential for the proxy origin, so later connects are
silent. Rotating the client on the gateway invalidates the cached token —
re-enter the new one when prompted.

## Packaging

`./build.sh` (or `make chrome-package`) builds `install_chrome.zip` at the
repository root, next to `install_linux` and `install_macos`. The packaged
manifest carries the nns-app release version: `version` is VERSION reduced
to Chrome's dot-separated integers, `version_name` holds the full version
string. Chrome has no single-file extension import: distribute the zip and
have users unzip it, then **Load unpacked**; or submit the same zip to the
Chrome Web Store for true one-click installs. A `.crx` packed outside the
store is rejected on modern Chrome, so the zip is the right artifact.

## What the extension does

- `chrome.proxy` fixed HTTPS proxy at `endpoint.host:endpoint.port`
  (TLS to the bridge, CONNECT passthrough — no MITM; HTTPS stays
  end-to-end encrypted).
- WebRTC leak guard: `webRTCIPHandlingPolicy = disable_non_proxied_udp`
  while connected, previous value restored on disconnect.
- Fail-closed: if the bridge goes away, browser traffic stops instead of
  leaking; the badge flips to OFF on proxy errors.
- Scope is the browser only. Other applications, DNS outside the browser,
  and non-HTTP(S) traffic are unaffected.

## Limitations / roadmap

- No per-site split routing yet (the proxy is fixed for everything); a PAC
  mode with bypass lists is a natural next step.
- The one-time login dialog could be eliminated by adding a token-registered
  per-IP session ACL to the bridge (`POST /register` + short-lived
  allowlisting) — a small gateway-side change, not a browser change.
- Publishing on the Chrome Web Store needs a privacy policy and a
  justification for the `proxy` permission; loading unpacked has no such
  requirements.
