# nns-app Chrome extension

Routes **Chrome's** traffic through an nns-app gateway web client. There is
no local daemon: the bridge runs on the gateway host (see the main README,
"Browser (web) clients"), and this extension only steers the browser at it.

## Install

1. On the gateway, provision a web client:

   ```bash
   sudo nns-app gateway client add relay-gateway laptop --access web
   sudo nns-app gateway client export relay-gateway laptop \
     --format nnsweb --output ~/laptop.nnsweb
   # The bridge is enabled and started automatically by `add`; check with:
   sudo nns-app gateway web status relay-gateway laptop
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
  production): install the pair with
  `sudo nns-app gateway web cert <gateway> fullchain.pem privkey.pem`
  (bridges restart automatically), or replace `web.crt`/`web.key` by hand
  and restart the bridge. Then no client-side trust changes are needed.

The bundle's `ca` field is informational: Chrome extensions cannot pin a
proxy certificate, so trust must come from the OS store.

## Connecting (no proxy login dialog)

On Connect the extension enables the proxy, verifies Chrome applied the
exact requested endpoint, and checks the tunnel end to end: the bridge's
`/healthz` answers 200 only after its own marked egress probe (TCP + TLS +
HTTP against canaries) succeeds or recent tunnel traffic proves the path.
The badge shows `ON` only after that verification passes. A periodic alarm
(5 minutes) re-checks and self-heals: if the bridge goes down the badge
shows `!` while the proxy stays configured (fail-closed), and it flips
back to `ON` by itself when the bridge returns. The proxy is cleared only
by an explicit Disconnect. The WebRTC leak guard is verified after being
set; if another extension or policy blocks it, the popup warns explicitly.

Authentication is **strict per-connection Basic by default**
(`WEB_STRICT_AUTH=1`): every tunnel must present the client credential.
Chrome's 407 challenges are answered automatically by the extension via
`webRequest.onAuthRequired` (Chrome 124+), so browsing stays dialog-free
with no IP sessions and no session registration. The classic Basic
credential also serves non-browser clients (curl and similar). Legacy
mode (`WEB_STRICT_AUTH=0`) restores IP-session authorization for
environments where the auth handler cannot run.

The health probe tries the configured canary (`WEB_CANARY`, default
`example.com:443`) and then a built-in fallback list
(`WEB_CANARY_FALLBACKS`; `one.one.one.one:443`, `www.google.com:443`):
VPN exits block individual destinations, so any single successful
exchange proves the path. Canary certificates are verified against the
system CA store; `WEB_CANARY_INSECURE=1` disables verification for
self-signed test canaries.

## Packaging

`./build.sh` (or `make chrome-package`) builds `install_chrome` at the
repository root, next to `install_linux` and `install_macos`: a
self-contained sideload installer with the packaged extension embedded. The
packaged manifest carries the nns-app release version (`version` reduced to
Chrome's dot-separated integers, `version_name` full). Chrome has no
single-file extension import and blocks silent off-store installs, so the
installer:

- unpacks the embedded extension zip into the standard application data
  location — macOS `~/Library/Application Support/nns-app/chrome-extension`,
  Linux `~/.local/share/nns-app/chrome-extension` — and keeps it there:
  Chrome loads unpacked extensions *in place* from their directory, so the
  folder is the installed extension and must persist. On macOS the
  chrome://extensions file picker hides `~/Library`: press **Cmd+Shift+G**
  and paste the folder path (the installer prints this tip). It also
  attempts `--load-extension` on launch (works on Chromium/Chrome for
  Testing; Chrome 137+ ignores the flag, so it also opens
  `chrome://extensions` with the exact folder for the one manual
  **Load unpacked** click);
- when given a `.nnsweb` bundle or PEM file, extracts the bridge
  certificate and adds it to the OS trust store: macOS system keychain
  (`security add-trusted-cert`, via sudo), Debian/Ubuntu
  `update-ca-certificates`, Fedora/RHEL `update-ca-trust`, plus the user
  NSS database via `certutil` so Chrome sees it on Linux;
- `--uninstall` removes the extension directory (trusted certificates are
  left in place; remove the extension in `chrome://extensions` too).

```bash
./install_chrome ~/Downloads/laptop.nnsweb
```

Run it as your regular user (the certificate step elevates itself), then
fully restart Chrome. When a bundle is given, the installer also copies it
into the extension directory as `preload.json` (0600, deletable afterwards),
and the extension imports it automatically on first run — after the
**Load unpacked** click only **Connect** remains, with no manual bundle
import in the popup. Chrome blocks fully silent extension installs outside
the Web Store and enterprise policies — unpacked extensions are path-based,
and external CRX installs were removed for off-store extensions on all
platforms — so the single "Load unpacked" click cannot be removed.

Publishing to the Chrome Web Store later needs the submission zip; it is
not a build artifact, but regenerates in one command:

```bash
python3 tools/package-chrome.py . install_chrome.zip
```

## What the extension does

- `chrome.proxy` fixed HTTPS proxy at `endpoint.host:endpoint.port`
  (TLS to the bridge, CONNECT passthrough — no MITM; HTTPS stays
  end-to-end encrypted).
- Token-registered IP sessions at the bridge (`/register`) so no proxy
  login dialog appears; the classic Basic credential remains the fallback.
- Health-validated state: `connecting` → `connected` only after the
  bridge's `/healthz` answers; a periodic alarm refreshes sessions and
  recovers automatically.
- WebRTC leak guard: `webRTCIPHandlingPolicy = disable_non_proxied_udp`
  while connected, previous value restored on disconnect (persisted, so
  service-worker restarts cannot lose it).
- Fail-closed: if the bridge becomes unreachable, the proxy stays
  configured so traffic stops instead of leaking; the badge shows `!` and
  the popup explains what to check (bridge status, port reachability,
  certificate trust). Disconnect restores direct browsing.
- Scope is the browser only. Other applications, DNS outside the browser,
  and non-HTTP(S) traffic are unaffected.

## Troubleshooting ERR_PROXY_CONNECTION_FAILED

Chrome cannot connect to the bridge at all. Work through:

1. **Is the bridge running?** On the gateway (Linux — gateway/server
   features are Linux-only): `sudo nns-app gateway web status <gw> <client>`
   and `systemctl status nns-web@<gw>.<client>.service`. The unit restarts
   itself until the gateway data plane and upstream tunnel are ready.
2. **Is the port reachable from this machine?** `nc -vz <gateway-ip> <port>`
   — check cloud security groups and the host firewall; the bridge opens
   its own host rule while running (`nns-app:gateway:<gw>:web-input`).
3. **Is the certificate trusted?** Chrome validates the HTTPS proxy's
   certificate. Self-test from the client with the same validation Chrome
   applies:

   ```bash
   jq -r .ca laptop.nnsweb > web.crt
   curl -v --max-time 10 -x https://<gateway-ip>:<port> -U "client:TOKEN" \
     --proxy-cacert web.crt https://example.com -o /dev/null
   ```

   If that fails with a certificate error, trust `web.crt` in the OS store
   (see "Certificate trust" above) and fully restart Chrome. If it
   succeeds, the bridge is healthy and the problem is elsewhere (for
   example another proxy extension holding `chrome.proxy` control —
   check `chrome://extensions` and disable other proxy managers).
4. **Self-test on the gateway** to isolate network from bridge problems:

   ```bash
   curl -fsS --max-time 10 -x https://127.0.0.1:<port> -U "client:TOKEN" \
     --proxy-insecure https://example.com -o /dev/null && echo OK
   ```

## Limitations / roadmap

- No per-site split routing yet (the proxy is fixed for everything); a PAC
  mode with bypass lists is a natural next step.
- Legacy mode (`WEB_STRICT_AUTH=0`) is IP-scoped: browsers behind the
  same NAT share an active session. Default strict mode has no such
  limitation. Revoking/rotating the client restarts the bridge.
- Publishing on the Chrome Web Store needs a privacy policy and a
  justification for the `proxy`, `webRequest` and `webRequestAuthProvider`
  permissions; loading unpacked has no such requirements.
