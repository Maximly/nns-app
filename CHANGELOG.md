# Changelog

Highlights are grouped by major release series. Individual patch and minor releases are intentionally omitted.

## 2.4 — Browser (web) gateway clients (2026)

- Added a third gateway client access kind: `nns-app gateway client add
  <gateway> <client> --access web` provisions a browser client with no
  OpenVPN certificate — a per-client token and dedicated bridge port
  (45000+) instead. The gateway runs a per-client HTTPS CONNECT bridge
  (`nns-web@<gateway>.<client>.service`) with Basic token authentication
  and TLS terminated by a gateway-scoped certificate (self-signed by
  default; replace `web/web.crt` + `web.key` with a publicly trusted pair
  for browsers).
- `gateway client export … --format nnsweb` (the default for web clients)
  writes an `.nnsweb` JSON bundle: endpoint, token, generation and the
  bridge certificate for pinning. Format and access kind are validated in
  both directions — web clients cannot export `.ovpn`/`.nnslink`, and
  tunnel clients cannot export `.nnsweb`.
- Web bridge egress honors the gateway's exit: host uplink for host-exit
  gateways; for VPN-backed (`--via`) gateways the bridge marks its sockets
  (`SO_MARK`) so the host-side fwmark policy rule routes them through the
  gateway's table, while the upstream namespace accepts and NATs by the
  gateway's dedicated transit source address — source-only, exactly like
  the OpenVPN pool path, with the mark never required inside the
  namespace. Bridge teardown removes its rules, chains and firewall
  opening; a dead bridge fails closed rather than leaking around the VPN.
- `gateway client add … --access web` enables and starts the bridge
  automatically (the unit retries until the gateway data plane and upstream
  tunnel are ready, and `gateway start` re-arms enabled bridges);
  `gateway web start|stop|status` provides manual control, and
  `gateway web cert <gateway> <cert.pem> <key.pem>` installs an
  operator-supplied (for example Let's Encrypt) certificate pair,
  validating it before restarting the bridges. `rotate` replaces the token
  and restarts the bridge; `revoke` stops it and invalidates the token;
  `client list`/`client status` show the access kind, endpoint and bridge
  state.
- Web clients work on OpenVPN and AmneziaWG gateways alike; the browser
  half is platform-independent, so Linux and macOS clients are identical.
- Added the companion Chrome extension under `chrome/` (Manifest V3): it
  imports `.nnsweb` bundles, steers the browser at the bridge through
  `chrome.proxy`, applies the WebRTC leak guard while connected, and fails
  closed when the bridge is unreachable. The first connect uses Chrome's
  native proxy login (client name + token, cached afterwards) because MV3
  extensions cannot supply proxy credentials. `build.sh` builds
  `install_chrome`, a self-contained sideload installer with the packaged
  extension embedded (release version wired into the manifest): it unpacks
  to `~/Library/Application Support/nns-app/chrome-extension` on macOS and
  `~/.local/share/nns-app/chrome-extension` on Linux (printing the
  Cmd+Shift+G tip for the macOS file picker, which hides `~/Library`),
  attempts `--load-extension`, and, given a `.nnsweb` bundle or PEM file,
  trusts the bridge certificate on macOS (system keychain) and Linux
  (update-ca-certificates / update-ca-trust / NSS). A supplied bundle is
  also copied into the extension directory as `preload.json`, which the
  extension auto-imports on first run, so after the Load unpacked click
  only Connect remains. Authentication is strict per-connection Basic by
  default (`WEB_STRICT_AUTH=1`): every tunnel proves possession of the
  client credential, IP sessions no longer authorize anything by default
  (legacy mode remains as an explicit opt-out), and the extension answers
  Chrome's 407 challenges automatically via `webRequest.onAuthRequired`
  (Chrome 124+) — no dialogs, no IP authorization, no session
  registration. The auth handler is challenge-scoped (proxy only, the
  connected or pending profile's gateway, effective proxy endpoint
  verified before credentials are supplied), retries are counted per
  request, a pending profile covers the initial-auth race, failed gateway
  switches keep reporting the still-applied previous connection, periodic
  recovery revalidates proxy ownership and the WebRTC guard, and
  re-importing the connected profile disconnects first so the stored
  configuration can never diverge from the applied one. The health probe
  verifies canary certificates against the system CA store
  (`WEB_CANARY_INSECURE=1` opts out for self-signed test canaries), and
  individual proxy errors no longer flip the badge: the end-to-end health
  check alone arbitrates the blocked state. Service worker restarts are
  fail-closed: an unchanged preload import never disturbs a running
  connection, the pending connect profile is persisted and reconciled
  after a restart, auth retry state is cleaned up when requests complete
  or fail, proxy-form endpoint failures challenge (407) so the auth
  handler can answer them, losing proxy ownership reports an honest
  UNPROTECTED state instead of claiming traffic is blocked, and a failed
  WebRTC guard shows a W badge. Service worker restarts now reconcile the
  EFFECTIVE proxy with stored state (a worker that died between applying
  the proxy and recording the connection is completed from the applied
  configuration, not stale storage), preload is a one-time bootstrap that
  never overwrites rotated credentials or resurrects removed profiles
  (tombstoned), replacing the connected profile rotates credentials
  transactionally without clearing the proxy (endpoint changes require an
  explicit disconnect), ownership loss keeps the connection intent and is
  re-asserted the moment chrome.proxy.settings.onChange reports the
  extension's proxy again, and tunnel health ground truth requires actual
  bytes to flow (bare TCP connects no longer count). The bridge's verdict
  is the ONLY connectivity evidence: answering an auth challenge proves
  nothing about egress and can no longer override a failed health check;
  worker restarts without a matching effective proxy transition to the
  honest UNPROTECTED state instead of keeping a stale ON; profile removal
  and replacement are driven by connection INTENT, so removing the
  intent-held profile while unprotected also clears the underlying proxy;
  proxy-change events process ownership loss immediately (only owned-proxy
  re-verification is debounced); and removed-profile tombstones are part
  of the storage defaults. Recovery requests coalesce into one running
  and one pending operation (a storm can no longer delay Disconnect),
  restart reconciliation stays in the connecting state until verification
  completes, the auth handler reads the persisted pending profile on cold
  start, every ownership transition is processed immediately, and preload
  imports the profile and completion flag in a single atomic storage
  write. Proxy conflicts with other VPN extensions are now named
  explicitly on connect ("another proxy/VPN extension, for example
  DotVPN, controls Chrome's proxy — disable it and press Connect"), the
  popup watches every background call and reports a dead or hung service
  worker instead of silently dead buttons, and restart verification is
  bounded so a stalled health fetch can never hold the worker hostage.
  `/healthz` became an
  end-to-end probe: the direct form
  requires the bearer token, and it answers 200 only after a marked
  egress TCP connect, TLS handshake, and HTTP exchange against the
  canary succeed; the probe falls back across a built-in canary list
  (`example.com`, Cloudflare, Google) because VPN exits block individual
  destinations, and any single success proves the path; successful tunnel
  traffic within five minutes is ground truth and reports healthy even
  when every canary is blocked, and each answered auth challenge re-checks
  the bridge promptly, so the badge clears as soon as real browsing flows
  again. Individual proxy errors no longer flip the badge (dead hosts
  behind the tunnel fail the same way): the end-to-end health check alone
  arbitrates the blocked state, and auth-challenge retries are counted per
  request, so normal browsing never trips the rejection cap,
  so the extension distinguishes bridge reachability,
  authentication, and upstream failure, and the extension state machine
  was rebuilt: connection state is transactional (never Disconnected while
  a proxy is set), the selected profile is separate from the connected
  profile, connected profiles are removed only after a controlled
  disconnect, all operations serialize through a generation counter, the
  proxy is cleared only by an explicit disconnect, and WebRTC control is
  released rather than re-written on disconnect. A headless Node test
  harness (`tests/test-chrome-extension.sh`) covers connect failure,
  fail-closed reconnect, recovery classification, profile switching,
  disconnect semantics, Chrome restart and concurrent operations. Adding a
  web client also enables a per-gateway checker timer
  (`nns-web-check@<gateway>.timer`) that verifies the data plane every
  minute and rebuilds it when an upstream app restart recreated the
  namespace and orphaned the transit veth; the checker timer is armed by
  every bridge start, so clients created before the checker existed are
  covered too. Web clients never open an OpenVPN session, so
  `list`/`status` report their connectivity from the bridge's recorded
  activity with a 15-minute window. The Web Store submission zip is
  regenerated on demand with `tools/package-chrome.py`.

## 2.2 — AnyConnect / OpenConnect backend (2026)

- Added a generic OpenConnect VPN backend on Linux: Cisco AnyConnect is the
  first validated protocol, and `nc`, `pulse`, `gp`, `fortinet`, `f5` and
  `array` share the same plumbing. `openconnect` runs inside the managed
  network namespace with an nns-app `vpnc-script` replacement, so pushed
  addresses, MTU, routes and DNS stay namespace-local and the host network
  stack is untouched. `nns-app add` accepts `.oc` key=value profiles
  (`server=`, `user=`, `passwd=` (alias `password=`), `authgroup=`,
  `fingerprint=` (`SHA1:`/`SHA256:` hex pins and openconnect's own
  `pin-sha256:` base64 form), `token-mode=`/`token-secret=`, `route-mode=`,
  `mtu=`, inline `<cert>`/`<key>` blocks); anything else is rejected as
  untrusted input.
- Added `nns-app oc-login <app>`: interactive `openconnect --authenticate`
  (password, push or OTP prompts) stores a session cookie for unattended
  restarts; the backend prefers the cookie, then inline credentials, and the
  data-path watchdog records `auth-required` instead of looping on expired
  sessions. TOTP/HOTP secrets let gateways with one-time codes restart
  without interaction.
- Kill-switch endpoint pinning, split-tunnel handling, MTU auto-repair,
  watchdog, status diagnosis (`AnyConnect state`, DTLS, tunnel DNS,
  authentication mode), `myip`/`myloc`, `list` (`vpn-client/oc`) and
  VPN chaining all support the new backend. OpenVPN remains the only
  default-installed protocol; WireGuard and OpenConnect tools are add-ons
  installed on demand with `nns-app --install wireguard` /
  `nns-app --install openconnect` (mirroring the existing
  `--install amnezia`), and `nns-app add` suggests the matching command
  when a profile's backend binaries are missing. On macOS `install_macos`
  likewise no longer installs openconnect; `add`/`start` point at
  `brew install openconnect`.

  The macOS backend gained engine-aliveness guards: a dead VPN engine
  (its utun is gone) is reported as STALE instead of "started", `run`
  refuses stale or utun-reused state instead of routing through the wrong
  tunnel, and `nns-app run`/`git-via` restart a stale app automatically
  via passwordless sudo before executing the command.

  `nns-app export ovpn ... --embedded` now works for any OpenVPN server,
  including modern tls-crypt-v2 ones: the profile carries conservative
  vendor-compatible directives (single-cipher line, no DCO/auth-nocache)
  while the transport layer follows the server's own mode. The
  `nns-app client export` subcommand accepts `--embedded` the same way.
- macOS: AnyConnect support with `openconnect` (Homebrew), a managed `utun`,
  `/32` address confinement, interface-scoped routes for pushed split
  networks, a generated hook instead of `vpnc-script` (no host DNS/route
  changes), `oc-login`, and pushed-DNS hand-off to the per-app resolver.

## 2.1.7 — Experimental macOS WireGuard/OpenVPN client backend (2026)

- Client inventories now show IP instead of creation time; live OpenVPN/AWG
  addresses take precedence over configured fixed addresses. Added detailed
  `status <client>` / `client status <gateway> <client>` including connection
  information, traffic counters, and metadata (also for managed remote clients).

- Added a separate macOS installer and Bash 3-compatible CLI for WireGuard and
  OpenVPN clients (`install/add/start/stop/status/list/run/remove/recover/dns/myip/myloc/git-via`).
  OpenVPN uses `--route-noexec` with self-contained `.ovpn` profiles (inline
  certs; no up/down scripts).
- Uses an owned kernel `utun`, IPv4 address, an interface-scoped route, and a C
  interposer for selected TCP sockets. Host default route, DNS, PF rules and
  Unix groups remain unmodified.
- `run` inserts native bind options for SIP-protected `ping`, `nc`,
  `ssh`/`scp`/`sftp`, `curl`, `wget`, `rsync`, `dig`, `traceroute` and
  `openssl s_client`; warns on unbound Apple platform tools and bare `git`
  (prefer `git-via`); `NNS_BIND_QUIET=1` suppresses warnings. Preserves
  user-supplied bind/source options and leaves localhost on the host stack.
- Added a constrained per-app IPv4 A DNS resolver through the selected VPN
  in compatible injected processes; no system DNS changes.
- Added macOS `myloc` for host or per-app egress via `ip-api.com`, and made
  `myip` optional-name (host by default, app when named). App probes still
  require Internet egress through the VPN profile. Public probe hostnames are
  resolved on the host and passed to `curl --resolve`, so an unrouted private
  VPN DNS address does not hide a working public exit.
- `myloc` on Linux and macOS now falls back to the `ipwho.is` HTTPS
  geolocation endpoint when the primary `ip-api.com` probe is unreachable or
  rate-limited, and reports which provider answered. Probe endpoints are
  overridable via `NNS_MYLOC_URL` and `NNS_MYLOC_FALLBACK_URLS`. The provider
  that last answered for a given egress (network namespace or macOS app) is
  remembered and tried first on later runs.
- Private-only gateways: an OpenVPN gateway whose `--via` upstream is a
  split-tunnel app with the kill switch enabled no longer pushes
  `redirect-gateway`; it inherits the upstream's private networks and DNS
  policy (servers and split-DNS domains) into server pushes and exported
  client profiles (marked `nns-app private-only`). On client hosts such
  profiles classify as split tunnels, so start readiness, the watchdog
  (`ready-split`), status and the namespace split-DNS proxy use client-side
  routes instead of demanding public Internet connectivity.
- Added an explicit Linux/macOS feature comparison and macOS static/mock tests.
- Linux feature implementation preserved from 2.0.16. The Darwin backend is
  experimental and has weaker process isolation than Linux namespaces.

## 2.x — Unified private networking (2026)

- Unified management of VPN apps, host-exit servers, gateways, clients and routing, including inventory, health checks, `run`, `set-via`, export and revocation.
- Added OpenVPN and AmneziaWG servers, Cloak transport, client-specific addresses, split/full routes and optional client-to-client access.
- Improved WireGuard/AmneziaWG split-tunnel support and DNS isolation: validated profile DNS settings and safe `resolvectl` hooks, namespace DNS proxy, and NSS overrides for Git/SSH hostname resolution.
- Added `git-via <app>` to route a repository's SSH connections through an NNS app, with `git-via -` to restore its prior settings.
- Added automatic gateway endpoint configuration, full-state backup/restore, safer remote upgrades and in-place server configuration reconciliation.
- Hardened private-key handling, AppArmor compatibility, kill switches, DNS routing and service lifecycle cleanup.

## 1.x — Per-application VPN namespaces (2026)

- Introduced isolated Linux network namespaces with per-app routing, DNS configuration, kill switches, and OpenVPN/WireGuard profile support.
- Added application launch and lifecycle commands, VPN Gate relay selection, status reporting and basic client profile export.
- Introduced VPN chaining, inherited namespaces, remote gateways, `.nnslink` bundles, and direct/stunnel/Cloak transports.
- Added automated remote VPN exits, SSH-forwarded private gateways, credential management and remote synchronization.
- Improved reliability with watchdogs, recovery tools, Snap/desktop compatibility, modular builds and regression tests.
