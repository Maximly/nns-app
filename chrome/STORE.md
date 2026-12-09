# Chrome Web Store listing — nns-app Web Client

## Short description (max 132 characters — 114 used)

Routes Chrome traffic through your own nns-app gateway (.nnsweb profiles). Self-hosted, browser-only, fail-closed.

## Detailed description (16,000 character budget)

Connects Chrome to a web client provisioned on your own nns-app gateway — a
self-hosted, per-browser tunnel that uses your WireGuard, OpenVPN or
AmneziaWG exit instead of a rented proxy service.

Import the .nnsweb bundle exported by "nns-app gateway client export
--format nnsweb", press Connect, and Chrome's traffic rides your gateway's
tunnel: your exit IP, your DNS, your rules. No account with a VPN vendor, no
shared proxy fleet, no one in the middle you don't already trust with your
network.

WHY THIS EXISTS

Browser "VPN" extensions are proxy redirectors: they move your traffic to a
vendor's servers, which decrypt connection metadata there. nns-app Web
Client moves it to a bridge running on a gateway you control, so the trust
boundary is your own infrastructure. If you run an nns-app gateway (or want
to), the browser becomes just another client type — like an OpenVPN client,
but with a token instead of a certificate.

HOW IT WORKS

- The gateway runs a per-client HTTPS CONNECT bridge: one port per client,
  token authentication, no certificate inspection.
- The extension configures Chrome's proxy to that bridge; DNS resolves on
  the gateway side, like any proxy.
- HTTPS traffic passes through as an encrypted CONNECT tunnel — end-to-end
  encryption preserved, no MITM.
- While connected, non-proxied WebRTC UDP is disabled so the real IP cannot
  leak around the tunnel; the previous setting is restored on disconnect.
- Fail-closed: if the bridge dies, traffic stops rather than falling back to
  a direct connection, and the badge flips OFF so you can see it.

FEATURES

- Import .nnsweb profiles (gateway, client, generation, endpoint, token).
- Multiple profiles, one active at a time; switch in two clicks.
- No proxy login dialog, ever: the extension answers Chrome's proxy
  authentication challenges automatically with the profile's credential
  (webRequestAuthProvider), so every tunnel proves possession of the
  credential — no IP-based session authorization.
- ON/OFF badge and live status with health checks; the extension re-checks
  the bridge periodically and reconnects automatically when it returns.
- No background activity while disconnected.

REQUIREMENTS

- A reachable nns-app gateway with a web client enabled:
  "sudo nns-app gateway client add <gateway> <client> --access web" then
  "sudo nns-app gateway web start <gateway> <client>".
- A certificate Chrome trusts for the bridge. The gateway generates a
  self-signed certificate by default; either install a publicly trusted
  (Let's Encrypt) pair on the gateway, or add the self-signed certificate
  shipped in the bundle to your OS trust store. Until then Chrome refuses
  the proxy connection — that is Chrome validating TLS, not a defect.
- The gateway must be reachable on the client's bridge port (45000+).

WHAT THIS IS NOT

- Not a system-wide VPN: only Chrome traffic is affected; other
  applications keep their normal routes.
- Not an anonymity service and not a vendor VPN: the exit is whatever your
  gateway's tunnel provides.
- Not a filtering proxy: it never decrypts HTTPS.

PERMISSIONS EXPLAINED

- proxy: point Chrome at your gateway's bridge. This is the extension's
  entire job.
- privacy: disable non-proxied WebRTC UDP while connected (leak guard) and
  restore the previous policy on disconnect.
- storage: keep imported profiles and connection state locally in Chrome.
  Nothing leaves the browser except browsing traffic, which goes to your
  gateway.
- alarms: re-check the bridge periodically so a recovered gateway
  reconnects without user action.
- webRequest + webRequestAuthProvider: answer the gateway's proxy
  authentication challenges automatically with the profile's credential.
  The handler answers only challenges from the configured gateway and
  never inspects, records or analyzes browsing activity; website logins
  and other proxies are untouched.
- Host access (http/https): required to observe the gateway's proxy
  authentication challenges for tunneled requests. Credentials go only to
  the gateway, never to websites.

FAQ

Q: Chrome reports a proxy connection failure or certificate error.
A: The bridge certificate is not trusted yet. Install a publicly trusted
certificate on the gateway, or add the bundle's certificate to your OS
trust store, then retry.

Q: A login dialog asks for proxy credentials.
A: With Chrome 124+ no dialog appears: the extension answers the
gateway's authentication challenge automatically. If the dialog still
appears, the credential was rejected — re-import the current .nnsweb
bundle (the token may have been rotated) and connect again.

Q: Does it hide my IP from the gateway?
A: No. The gateway is the exit and terminates the proxy TLS; it can see
connection metadata (and plaintext for plain-HTTP sites). Keep the gateway
yours.

Q: What happens if the gateway goes offline?
A: Browser traffic stops until it returns or you disconnect. The design
fails closed; it never leaks around the tunnel. If another extension takes
over Chrome's proxy settings, the popup says UNPROTECTED instead of
claiming traffic is blocked.

Open source, GPL-3.0-or-later. The gateway server software and the
extension sources live in the nns-app repository; issues and contributions
are welcome there.

## Listing fields

- Category: Productivity (or Utilities)
- Language: English (add translations as needed)
- Store icon: chrome/icons/icon128.png (regenerate with tools/gen-chrome-icons.py)
- Marketing/press asset: chrome/icons/icon512.png
- Screenshots: popup connected + popup with an imported profile
- Homepage / support: the nns-app repository URL

## Review notes (for the publisher, not the listing)

The extension is single-purpose: it configures Chrome's proxy settings from
a user-imported configuration file and nothing else. Keep the privacy
practices fields consistent with the description above: no data collected,
no remote code, no tracking; all traffic goes to the user's own gateway.
