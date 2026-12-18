# nns-app

**Per-application private networking on Linux, with an experimental macOS VPN client backend.**

On Linux, `nns-app` creates isolated network namespaces and connects them through
**OpenVPN, WireGuard, AmneziaWG, AnyConnect, other NNS applications**, or managed VPN gateways.
Applications retain their user privileges and receive namespace-local routes, DNS
and a kill switch. On macOS, the **IPv4 WireGuard, OpenVPN and AnyConnect client
subset** is available: a managed kernel `utun`, interface-scoped route and an
opt-in C socket interposer. The macOS backend is **not a network namespace or a
security sandbox**.

Unless noted, the workflows below document the Linux implementation; the
feature-by-feature [Linux vs macOS comparison](#linux-vs-macos-feature-compatibility)
is at the end of this file.

**Current release:** 2.4.177 · **License:** GPL-3.0-or-later · **Platforms:** Linux with systemd (Ubuntu and Fedora tested); experimental macOS WireGuard/OpenVPN/AnyConnect client · **Network stack:** IPv4

## Contents

- [Quick start](#quick-start)
- [Capabilities](#capabilities)
- [Install and upgrade](#install-and-upgrade)
- [Client workflows](#client-workflows)
  - [AnyConnect / OpenConnect client](#anyconnect--openconnect-client)
  - [WireGuard and private DNS](#wireguard-and-private-dns)
  - [Git over a private VPN](#git-over-a-private-vpn)
  - [VPN chaining and inherited networks](#vpn-chaining-and-inherited-networks)
  - [Remote VPN exit](#remote-vpn-exit)
- [VPN servers and gateways](#vpn-servers-and-gateways)
  - [OpenVPN server](#openvpn-server)
  - [VPN-backed gateway](#vpn-backed-gateway)
  - [Cloak transport](#cloak-transport)
  - [AmneziaWG server](#amneziawg-server)
  - [Client management](#client-management)
  - [Browser (web) clients](#browser-web-clients)
- [Operate and troubleshoot](#operate-and-troubleshoot)
- [Backup and restore](#backup-and-restore)
- [Security and limitations](#security-and-limitations)
- [Build and contribute](#build-and-contribute)
- [Linux vs macOS feature compatibility](#linux-vs-macos-feature-compatibility)
  - [macOS install and quick start](#macos-install-and-quick-start)

## Quick start

Install the engine first if you have not already (`sudo ./install_linux`; see
[Install and upgrade](#install-and-upgrade)), then create an application
environment, import a profile, and run a program through that environment:

```bash
nns-app install work-vpn
nns-app add work-vpn ~/work.conf   # .conf: WireGuard or AmneziaWG; .ovpn: OpenVPN; .oc: AnyConnect
nns-app start work-vpn
nns-app status work-vpn
nns-app run work-vpn curl -4 https://api.ipify.org
```

On a fresh host the non-OpenVPN backend tools are add-ons: `nns-app add`
tells you to run `nns-app --install wireguard` or
`nns-app --install openconnect` when the matching binaries are missing.

Run your normal program in place of `curl`. The command retains the configured
application user's privileges and file access; only its network context changes.
When the profile contains **only private IPv4 `AllowedIPs`**, a public IP probe
will not work by design. Use the private destination instead:

```bash
nns-app run work-vpn ip route get 10.77.0.53
nns-app run work-vpn getent ahostsv4 git.corp.example
```

Stop or remove the environment with `nns-app stop work-vpn` or
`nns-app remove work-vpn`. An app marked *started* with split routes
ready is not necessarily able to reach its remote peer; check the handshake
and application service separately.

## Capabilities

| Feature | Description |
| --- | --- |
| Application isolation | Separate network namespace, veth, resolver, routing policy, and kill switch for each app |
| VPN clients | OpenVPN 2.6+, WireGuard, AmneziaWG, and AnyConnect/OpenConnect; full- and split-tunnel IPv4 routes |
| Chaining | Route one VPN through another, or inherit a VPN connection without starting an inner tunnel |
| Private DNS | Honor validated WireGuard `DNS =` and safe `resolvectl` hook declarations within the namespace |
| Git integration | `git-via <app>` routes a repository's SSH transport through the selected app; `git-via -` resets it |
| VPN servers | Host-egress OpenVPN and AmneziaWG; OpenVPN gateways with an upstream VPN exit |
| Browser (web) clients | Per-client HTTPS CONNECT bridges with token authentication and `.nnsweb` bundles for the companion Chrome extension |
| Remote networking | SSH-managed remote exits, managed clients, `.nnslink` bundles, optional Cloak/stunnel transports |
| Operations | Inventory, status, external-IP/geolocation inspection, watchdogs, backups, and repair |

## Install and upgrade

The release archive contains modular `src/` files and a generated standalone
`install_linux`. Install from a **trusted local copy**:

```bash
sudo ./install_linux
nns-app --version
nns-app list
```

To update only the local machine without refreshing managed remote hosts:

```bash
sudo ./install_linux --local-only
```

Installer-managed base packages include `iproute2`, `iptables`, Python 3,
OpenSSL, SSH, OpenVPN, and other runtime dependencies as appropriate.
The installer supports `apt` and `dnf`; it does not automatically add third-party
repositories or install a kernel module for AmneziaWG.
On Fedora, `iptables-nft` is used and firewalld integration manages the
`nns-app` zone and `nns-app-forward` policy.

**Protocol backends beyond OpenVPN are add-ons.** Engine and app installs
never install WireGuard, OpenConnect or AmneziaWG tools automatically;
`nns-app add` suggests the matching command when a profile's backend binaries
are missing:

```bash
nns-app --install wireguard    # wg and wg-quick
nns-app --install openconnect  # AnyConnect and related protocols
nns-app --install amnezia      # AmneziaWG userspace build (Linux: Ubuntu; macOS: builds awg + amneziawg-go from the pinned sources with clang/Go)
```

The AmneziaWG installer explicitly builds `awg`, `awg-quick`, and
`amneziawg-go` from pinned upstream AmneziaWG 3.1 tags. It needs Internet
access and build tools. Other Linux distributions need compatible tools
installed separately; DKMS is not required by the userspace implementation.

**Prerequisites:** systemd, Linux network namespaces, IPv4 forwarding, iptables,
root privileges for network administration, and appropriate SSH/sudo access for
remote management. For Cloak, install `ck-server`/`ck-client` separately.

## Client workflows

### AnyConnect / OpenConnect client

Cisco AnyConnect (and, through the same generic OpenConnect backend, Juniper
`nc`, Pulse/Ivanti `pulse`, GlobalProtect `gp`, Fortinet `fortinet`, F5 `f5` and
Array `array`) runs through `openconnect` inside the app's network namespace.
`nns-app` supplies its own `vpnc-script` replacement, so gateway-pushed
addresses, MTU, routes and DNS are applied only inside the namespace and the
host network stack is never modified. The kill switch permits the gateway's
TLS (TCP) port and **UDP to the whole gateway address**: Cisco advertises the
DTLS port dynamically in the CONNECT response, so the firewall allows UDP by
destination IP rather than guessing a port. DTLS (UDP) is attempted
automatically and falls back to TLS-over-TCP when the network blocks it;
set `dtls=off` in the profile to skip the periodic retries on networks that
permanently filter UDP.

The profile is an nns-app key=value file with the `.oc` extension
(a nns-app convention, not a Cisco format):

```ini
# Corporate AnyConnect gateway
protocol=anyconnect      # optional: anyconnect (default), nc, pulse, gp, fortinet, f5, array
server=https://vpn.example.com   # required; https://host[:port]
user=employee            # optional; required for oc-login or inline credentials
passwd=secret            # optional; stored root-only (0600) like every profile
                         # `password=` is accepted as an alias for `passwd=`
authgroup=Employees      # optional
fingerprint=SHA256:ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:8a   # optional server certificate pin (SHA1:/SHA256:/pin-sha256:)
token-mode=totp          # optional; rsa|totp|hotp|oidc|yubioath
token-secret=base32:JBSWY3DPEHPK3PXP   # optional; TOTP/HOTP secret for unattended OTP
route-mode=split         # optional; split|full, defaults to full
mtu=1400                 # optional; 576..9000
dns=10.99.0.53           # optional; fallback resolvers when the gateway pushes none
dtls=on                  # optional; off skips DTLS retries on networks that block UDP
# Client certificate authentication (optional; replace the bodies below with
# your real certificate and key, and keep both blocks embedded together):
<cert>
-----BEGIN CERTIFICATE-----
MIIBszCCAVmgAwIBAgIUTx+0aGVzdC1jZXJ0IHRlc3QwDQYJKoZIhvcNAQELBQAw
-----END CERTIFICATE-----
</cert>
<key>
-----BEGIN PRIVATE KEY-----
MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCrb3Rlc3Qta2V5
-----END PRIVATE KEY-----
</key>
```

`#` starts a comment on its own line or after a value (`key=value  # note`).
Because of that, a password containing the substring " #" is not
representable inline; use `nns-app oc-login` for such accounts.
`password=` is accepted as an alias for `passwd=`; declaring both is
ambiguous and rejected.
For gateways with a private or self-signed certificate, pin it with
`fingerprint=pin-sha256:<base64>` — the exact value openconnect prints in
its own certificate error — or with the `SHA1:`/`SHA256:` hex forms.

Import and run it like any other profile. The OpenConnect backend is an
add-on: if `openconnect` is missing, `add` reminds you to install it
(`nns-app --install openconnect` on Linux, `brew install openconnect` on
macOS).

```bash
nns-app add corporate ~/corp.oc
nns-app start corporate
nns-app status corporate
nns-app run corporate ssh internal-server
git-via corporate pull
nns-app stop corporate
```

**Authentication.** Only the allow-listed keys above are accepted — helper
scripts, external file references and unknown directives are rejected because
imported profiles are untrusted input. Three credential modes exist, in
priority order:

1. **Session cookie** (`nns-app oc-login corporate`): runs
   `openconnect --authenticate` interactively (password, Duo/SMS push or OTP
   prompts) and stores the resulting cookie root-owned next to the profile.
   The managed service then reconnects unattended until the gateway expires
   the session; run `oc-login` again after expiry. With inline
   `user=`+`passwd=` (optionally `token-secret=`) the cookie is obtained and
   stored **automatically on start**, so the first start authenticates once
   and later restarts skip the gateway's login forms entirely; a cookie the
   gateway rejected is refreshed the same way.
2. **Inline credentials** (`user=` + `passwd=`), optionally with a
   `token-secret` so the one-time code is computed locally. Suitable for
   unattended restarts on gateways without a mandatory interactive second
   factor.
3. **Embedded client certificate** (`<cert>` + `<key>` PEM blocks).

Gateways that mint their session cookie only during the CONNECT exchange (the
`--authenticate` output stays empty) cannot use cookie mode; the backend
detects that once, remembers it, and connects with inline credentials
directly. Some gateways push no DNS resolvers at all; for those, set
`dns=` in the profile so split tunnels still resolve corporate names —
the hook pins a route to each fallback resolver through the tunnel.

Enterprise SSO/browser flows and Cisco HostScan posture assessment that
mandate the proprietary client are not supported. The watchdog distinguishes
expired authentication from network failure: it records `auth-required`
instead of endlessly restarting a backend that needs interactive login, and
`status` points at `oc-login` when authentication is the cause.

Routing is decided by the gateway at connect time: full-tunnel pushes install
a namespace-local default route via the TUN; split-tunnel pushes
(`CISCO_SPLIT_INC_*`) install individual routes. Readiness for AnyConnect is
tunnel-up rather than a public-IP probe, so corporate tunnels that block
arbitrary Internet still report online. Because authentication is multi-stage
HTTP, `start` waits at least 30 seconds (instead of the 5-second default) for
the AnyConnect tunnel; raise `READY_TIMEOUT` in the app config for unusually
slow gateways. On macOS the same model uses a managed `utun`, `/32` address
confinement and interface-scoped routes; pushed DNS becomes the per-app
resolver used by `nns-app run` (or set an override with `nns-app dns`).

### WireGuard and private DNS

Two safe ways to configure a WireGuard or AmneziaWG private DNS resolver are
supported. **Use one method per profile.** The addresses and names below are
illustrative only.

**Standard WireGuard DNS** sends all DNS queries to the VPN resolver and adds a
search suffix:

```ini
[Interface]
Address = 10.77.0.20/24
DNS = 10.77.0.53, corp.example
```

**Route-only DNS** sends only `corp.example` and its subdomains to the private
resolver; other queries use the application's configured fallback DNS servers,
subject to the kill switch:

```ini
[Interface]
PostUp = resolvectl dns %i 10.77.0.53
PostUp = resolvectl domain %i '~corp.example'
PostDown = resolvectl revert %i
```

`nns-app` **validates but does not execute** these precise hook forms. It
extracts the DNS policy and removes hooks before passing the profile to
`wg-quick`/`awg-quick`. Other shell hooks are rejected. The private DNS server
must be reachable via the profile's IPv4 `AllowedIPs`; private DNS queries are
never redirected outside the tunnel if that resolver is unreachable.

Namespace DNS uses a local resolver at `127.0.0.53` and a namespace-specific
`/etc/resolv.conf`. On systems with `nss-resolve`, a namespace-specific
`nsswitch.conf` selects `hosts: files dns` so Git/SSH/glibc resolution does not
accidentally use the host's `systemd-resolved` socket. Neither host file is
modified. For a private-only split tunnel, public DNS may intentionally be
unavailable unless the private server can answer those names.

### Git over a private VPN

In the Git repository that needs private SSH access:

```bash
nns-app start work-vpn
cd ~/src/project
git-via work-vpn
git pull
git fetch
git push
```

To switch namespace, run `git-via other-vpn`. To restore the previous
repository-local SSH setting (or remove the override if none existed):

```bash
git-via -
```

`git-via` only changes the current repository's `core.sshCommand`; it does
**not** alter global Git configuration or HTTPS remotes. Run it without
`sudo`. If needed, inspect the effective command with
`git config --show-origin --get core.sshCommand`. The selected NNS app must
be running when SSH connects. Environment-level Git/SSH overrides may still
take precedence.

For HTTPS remotes, run Git itself inside the namespace:

```bash
nns-app run work-vpn git -C ~/src/project pull
```

### VPN chaining and inherited networks

Use one VPN tunnel to carry another:

```bash
nns-app install upstream-vpn
nns-app add upstream-vpn ~/upstream.ovpn
nns-app start upstream-vpn

nns-app install downstream-vpn --via upstream-vpn
nns-app add downstream-vpn ~/downstream.ovpn
nns-app start downstream-vpn
```

Alternatively, use the upstream tunnel directly from a second namespace,
without running a second VPN client:

```bash
nns-app install dev-sandbox --backend inherit --via upstream-vpn
nns-app start dev-sandbox
nns-app run dev-sandbox curl -4 https://api.ipify.org
```

An inherited namespace requires an upstream NNS app (not `host`). Dependency
cycles are rejected and the kill switch prevents a fallback through the host
uplink. All app environments have separate names and lifecycles.

### Remote VPN exit

For a managed VPN exit on another Linux host:

```bash
nns-app install remote-work via --remote user@remote.example
nns-app add remote-work ~/provider.ovpn
nns-app run remote-work curl -4 https://api.ipify.org
```

The remote host receives a managed provider exit and private gateway; the
local client connects through a supervised SSH-forwarded OpenVPN control
channel. SSH access and appropriate non-interactive sudo permissions are
required. Remote upgrades reject downgrading a newer destination engine.

To select a publicly listed VPN Gate relay instead of supplying a profile:

```bash
nns-app add work-vpn any
nns-app add work-vpn any JP
```

Availability and trust of volunteer relays vary. In automatic-remote mode,
relay selection and probing occur on the remote host.

For explicitly registered remote gateway clients:

```bash
nns-app remote add remote-one --ssh user@remote.example
nns-app remote connect remote-one --client laptop --name remote-client
nns-app remote sync remote-client
nns-app remote rotate remote-client
nns-app remote status remote-one
```

Manual gateways support direct, stunnel and Cloak transport. Versioned
`.nnslink` bundles convey validated connection settings. Automatic remote
SSH forwarding is distinct from exported public OpenVPN profiles.

## VPN servers and gateways

### OpenVPN server

Create a server that routes clients through the host's Internet connection:

```bash
nns-app install office-server --server \
  --listen udp:1194 --public vpn.example.net:1194 \
  --pool 10.253.50.0/24 --dns "1.1.1.1 9.9.9.9"

nns-app export ovpn office-server --client laptop \
  --fixed-ip --split-tunnel --output ~/laptop.ovpn
```

`--listen tcp:443` selects TCP. Without `--listen`, the application selects an
available UDP port. Supply `--public` if clients connect through DNS, NAT, or
a load balancer. Configure router/cloud ingress and forwarding separately.
Re-running `install <name> --server` preserves its CA and client identities;
re-export profiles when public endpoints or transports change.

### VPN-backed gateway

A managed OpenVPN gateway can route client traffic through another app's VPN:

```bash
nns-app gateway create relay-gateway --via upstream-vpn
nns-app start relay-gateway
nns-app export ovpn relay-gateway --client phone --full-tunnel \
  --output ~/phone.ovpn
```

Change the existing gateway's exit without reissuing its client credentials:

```bash
sudo nns-app set-via relay-gateway other-vpn
nns-app status relay-gateway
```

For vendor/embedded OpenVPN clients, `nns-app export ovpn … --embedded`
produces a conservative profile (single-cipher line, no DCO/auth-nocache
directives) for **any** server: on modern tls-crypt-v2 servers the transport
layer stays tls-crypt-v2, only the client-side directives are simplified.

Active clients briefly disconnect during upstream switching. The gateway
attempts to restore the previous configuration if the switch fails. `host`
selects direct host egress. AmneziaWG servers currently support host exit only.

Dependent gateways recover automatically from upstream restarts: the online
unit's start transaction re-enqueues them (`ExecStartPost`), the transport
unit `Upholds=` the online unit across any restart, and a failed online
probe retries every 30 s until the data path returns.

The public listener remains on the host; the gateway's decrypted client
traffic uses its configured exit. Consequently, `nns-app run <gateway>
<command>` executes in the egress context, not the listener context.

#### Private-only exit

When the `--via` upstream is a private-only app (split-tunnel profile with
the kill switch enabled — no public Internet exit), the gateway no longer
promises a default route to its OpenVPN clients. Instead it automatically
inherits the upstream's routing and DNS policy: client profiles receive the
upstream's private networks as routes and its DNS servers and split-DNS
domains as `dhcp-option` settings, with no `redirect-gateway`. Exported
profiles carry the same policy client-side (marked `nns-app private-only`),
so on the client machine:

```bash
sudo nns-app gateway create bitblaze-gw --via bitblaze
nns-app gateway client export bitblaze-gw --client laptop --output laptop.ovpn
# on the client host:
sudo nns-app add laptop laptop.ovpn
nns-app start laptop            # no -i, no manual DNS, kill switch intact
```

Such clients are classified as split: start readiness, the watchdog
(`ready-split`), status, and the namespace split-DNS proxy all use the
client-side routes instead of probing public Internet connectivity.

### Cloak transport

Cloak can protect a TCP OpenVPN listener (requires separately provisioned
Cloak binaries):

```bash
sudo nns-app install protected-server --server \
  --transport cloak --listen tcp:443 \
  --public vpn.example.net:443 --server-name www.example.org

nns-app export ovpn protected-server --client laptop \
  --split-tunnel --output ~/protected-laptop.ovpn
```

Export produces both `.ovpn` and `.cloak.json` files. Start `ck-client`
locally with the exported transport configuration, and import the `.ovpn`
profile in a compatible OpenVPN client. The client OpenVPN connection uses
the local Cloak forward rather than the public listener directly.

### AmneziaWG server

```bash
sudo nns-app install awg-server --server --amnezia \
  --listen udp:51821 --public vpn.example.net:51821 \
  --client-to-client=on

nns-app export awg awg-server --client laptop \
  --split-tunnel --output ~/laptop-awg.conf
```

Each exported native AmneziaWG profile has its own keys and the appropriate
server obfuscation settings. Use an AmneziaWG-compatible client, not standard
WireGuard or an OpenVPN application. `--full-tunnel` uses `0.0.0.0/0`.
Reinstalling an existing server preserves peer keys and parameters; listener
and pool migrations are not currently performed in place.

### Client management

```bash
nns-app list clients
nns-app status laptop                  # when client name is unique
nns-app status office-server/laptop     # unambiguous
sudo nns-app client status office-server laptop
sudo nns-app fixed-ip office-server laptop on
sudo nns-app route-mode office-server laptop split
sudo nns-app client-to-client office-server on
sudo nns-app client export office-server laptop --full-tunnel \
  --output ~/laptop-full.ovpn
sudo nns-app client revoke office-server laptop
sudo nns-app client remove office-server laptop
```

Client listings show **IP** instead of **Created**. For connected OpenVPN
clients, IP is the current virtual address reported by OpenVPN; for connected
AmneziaWG peers, it is the peer's assigned address. Offline clients show
an assigned fixed IP if one exists, otherwise `-`. `status <client>` reports
connection state, current and fixed IPs separately, real/peer address, transfer
counters, timestamps, routing, and credential metadata without exposing keys.
If two gateways have a client with the same name, use `status <gateway>/<client>`
or `client status <gateway> <client>`. macOS VPN-server client management remains
unsupported.

Fixed IPs are assigned on the server, not embedded in exported OpenVPN
profiles. Split routes keep clients' default Internet paths; full routes push
the VPN's default IPv4 route and DNS. Client-to-client access is disabled by
default; enabling it may restart OpenVPN and disable DCO. Client removal
revokes credentials before deleting managed metadata. Exported files may
remain on client machines but revoked credentials cannot authenticate.

**Destructive action:** `nns-app remove <server>` permanently removes server
CA/private keys and managed client records. Back up before removing it.

### Browser (web) clients

A **web client** is a gateway client for a browser instead of a VPN peer. It
never connects to the OpenVPN/AmneziaWG server and holds no certificate: the
gateway runs a per-client HTTPS CONNECT bridge, the browser authenticates
with a per-client token, and the bridge egresses through the gateway's own
exit (host uplink, or the gateway's `--via` VPN for VPN-backed gateways).

```bash
sudo nns-app gateway client add relay-gateway laptop --access web
sudo nns-app gateway client export relay-gateway laptop \
  --format nnsweb --output ~/laptop.nnsweb
# The bridge is enabled and started automatically by `add`; it retries
# until the gateway data plane and upstream tunnel are ready.
sudo nns-app gateway web status relay-gateway laptop
```

Adding the client enables and starts its bridge unit
(`nns-web@<gateway>.<client>.service`) for the current boot and future ones;
`gateway web stop|start` is only needed for manual control. `gateway start`
re-arms enabled bridges as soon as the data plane is ready. A per-gateway
checker (`nns-web-check@<gateway>.timer`) verifies the data plane every
minute and rebuilds it if an upstream app restart orphaned the transit
veth. Web clients never open an OpenVPN session, so `list`/`status` report
their connectivity from the bridge's recorded activity instead of the
OpenVPN status log (the extension refreshes its session every few minutes
while connected).

To use a publicly trusted certificate for browsers, install the pair on the
gateway — bridges restart automatically to pick it up:

```bash
sudo nns-app gateway web cert relay-gateway fullchain.pem privkey.pem
```

The exported `.nnsweb` bundle carries the bridge endpoint, the client token
and the bridge certificate; a browser extension imports it and steers browser
traffic at the bridge via `chrome.proxy` (HTTPS proxy, WebRTC leak guard).
Traffic scope is the browser only — other applications are not affected, and
the bridge terminates TLS at the gateway, so the gateway is a trust boundary:
keep it yours. Rotation replaces the token and bumps the generation;
`revoke`/`remove` stop the bridge and invalidate the token.

The bridge listens on a per-client port (45000+) opened in the host firewall
while it runs. Its certificate is generated self-signed per gateway; browsers
will reject it until you install a publicly trusted pair (for example Let's
Encrypt) at `/etc/nns-app/gateways/<gateway>/web/web.crt` + `web.key` and
restart the bridge. The bundle pins the certificate, so non-browser clients
can verify it even when self-signed.

The companion Chrome extension lives in [`chrome/`](chrome/) (MV3; load it
unpacked from `chrome://extensions`). It imports `.nnsweb` bundles and steers
the browser at the bridge via `chrome.proxy`, with a WebRTC leak guard and
fail-closed behavior when the bridge is unreachable. Chrome validates the
bridge certificate against the OS trust store, and MV3 extensions cannot
inject proxy credentials, so the first connect asks for the client name and
token in Chrome's native proxy login dialog (cached afterwards) — see
[chrome/README.md](chrome/README.md) for the exact steps.

## Operate and troubleshoot

Inspect and manage environments:

```bash
nns-app list
nns-app list namespaces
nns-app list gateways
nns-app list clients
nns-app list all
nns-app status work-vpn
nns-app myip work-vpn
nns-app myloc work-vpn
nns-app myloc --json
sudo nns-app repair
sudo nns-app repair --local-only
```

`myip` describes the namespace and route context. `myloc` queries the public
Internet exit using ip-api.com (unencrypted HTTP, non-commercial usage limit
of 45 requests/minute per exit) and falls back to ipwho.is (HTTPS) when
ip-api.com is unreachable. The working provider is remembered per network
namespace and tried first on later runs. Host-exit gateways are probed from
the host network namespace; when the calling shell is in another namespace
(or the host namespace cannot be verified), nns-app re-runs itself with sudo
automatically. A private-only split tunnel may have no
public exit at all. An `active` tunnel service does not prove peer reachability.

Check DNS and WireGuard without changing host networking:

```bash
nns-app run work-vpn cat /etc/resolv.conf
nns-app run work-vpn getent ahostsv4 git.corp.example
nns-app run work-vpn dig @10.77.0.53 git.corp.example A
sudo ip netns exec nns-work-vpn wg show
systemctl status nns-dns@work-vpn.service --no-pager
sudo journalctl -u nns-openvpn@work-vpn.service -n 50 --no-pager
```

For OpenVPN, `nns-app status` reports readiness and recent connectivity
checks. Full-tunnel OpenVPN apps can automatically test and recover from a
verified TLS/HTTPS transfer stall by trying smaller TUN MTUs. Recovery is
bounded; failure restores the original MTU. Set `AUTO_MTU="off"` in
`/etc/nns-app/<app>/<app>.cfg` to disable it; clear `TUN_MTU` and restart
to return to profile defaults. The watchdog restarts failed backends with
cooldowns and avoids restarting children while their upstream is offline.

`status` escalates a persistently silent OpenVPN endpoint: when the watchdog
has exhausted its retries, the handshake has never completed, and the endpoint
host still answers ping from the host network, the health reads `UNREACHABLE`
and the diagnosis points at a provider-side server rotation or re-key —
download a fresh profile and run `nns-app add <app> <new-profile>`.

If a WireGuard app resolves private names only intermittently while the
tunnel service stays active and direct queries work from the host, check
whether the profile's keypair is in use in more than one place (a host-level
`wg-quick` interface, another app, or another machine). The server keeps one
endpoint per peer key, so every rekey roams it to the most recent instance
and the others are blackholed until their next rekey. Use one keypair per
device, or run only one instance of the profile at a time.

The app configuration also supports `KILLSWITCH`, `AUTOSTART`, `UPSTREAM_APP`,
`DNS_SERVERS`, `DISABLE_IPV6`, `WATCHDOG_MODE`, and related settings. Files are
root-owned and validated. Network and firewall resources are owned by nns-app;
cloud firewall policies or router port forwarding are **not** configured.

`AUTOSTART=on` starts an app at every boot. With `AUTOSTART=off` (default) an
app that was running when the system shut down is restored at boot; explicitly
stopping it with `nns-app stop` disables boot start until it is started again.
Configured gateways are always enabled and come back at every boot.

## Backup and restore

```bash
sudo nns-app backup --output /var/backups/nns-app.tar.gz
sudo ./install_linux restore /var/backups/nns-app.tar.gz
# Restore without starting saved services:
sudo ./install_linux restore /var/backups/nns-app.tar.gz --no-start
```

The backup contains managed configuration, keys, identities, and service
state. Treat it as highly sensitive: restrict file access and encrypt at rest
and in transit. Restore validates structure and hashes. Remote hosts require
their own backups. Changes in public IPs, firewall rules, and NAT after a
migration must be handled separately.

## Security and limitations

- **No arbitrary VPN script execution:** unsafe OpenVPN directives and
  WireGuard/AmneziaWG hooks are rejected. The narrowly accepted DNS hooks
  are parsed as data and never executed.
- **Per-namespace enforcement:** kill switches block non-VPN fallback.
  Disabling the kill switch changes this guarantee, particularly for split
  tunnels and DNS.
- **Credentials:** private material is root-owned, and managed SSH connections
  use pinned host keys. Never commit real VPN profiles or keys to the repo.
- **IPv4 focus:** IPv6-only profiles and IPv6 server forwarding are not
  supported; this is not a general site-to-site router.
- **Operational limits:** VPN Gate and obfuscation transports cannot guarantee
  availability or reachability through every network. Test your actual kernel,
  firewall and VPN backend before relying on the deployment.

## Build and contribute

```bash
./build.sh   # Linux -> install_linux; macOS -> install_macos with bundled binaries
make test    # Linux regression suite, or macOS static/mocked tests
```

Linux source is organized into ordered `src/[0-9][0-9]-*.sh` modules.
The Linux-built ZIP includes prebuilt `install_linux`; running the same
`build.sh` on macOS generates the self-contained `install_macos` (which is
not cross-compiled or included in this Linux-built archive). Both installers
are in the repository root beside `build.sh`. See
[CONTRIBUTING.md](CONTRIBUTING.md) for trust boundaries, lifecycle invariants,
resource ownership and test expectations.

## Linux vs macOS feature compatibility

The Linux and macOS backends are separate implementations. Linux feature
behavior is carried over from 2.0; 2.2 added the AnyConnect/OpenConnect
backend and 2.4 added browser (web) gateway clients. The macOS backend is an
experimental client implementation, not a fork of the Linux modules.

| Feature / command | Linux (systemd) | macOS (experimental) |
| --- | --- | --- |
| `install <app>`, `add <app> profile` | Supported | Supported for **WireGuard `.conf`**, **OpenVPN `.ovpn`** and **AnyConnect `.oc`** |
| `start`, `stop`, `status`, `list`, `remove` | Supported (CLI self-elevates via a sudo prompt) | Supported; `start/stop/restart/recover` self-elevate via a sudo prompt |
| `run <app> command` | General Linux network namespace | **Compatible unsandboxed IPv4 executables only**: DYLD interposition for TCP, plus native bind options for `ping`, `nc`, `ssh`/`scp`/`sftp`, `curl`, `dig` and `traceroute`. In-scope hostnames for `ping`/`nc`/`ssh`/`scp`/`sftp` are resolved via the per-app VPN resolver and substituted numerically, since SIP binaries ignore DYLD injection |
| Host network impact | Host default route unchanged; namespace/veth/firewall infrastructure | Default route and DNS unchanged; **creates system-visible `utun` + interface-scoped route** |
| VPN clients: WireGuard | Supported | Supported (`wireguard-go`, `wg`, `wg-quick strip`) |
| VPN clients: OpenVPN | Supported | Experimental client (`openvpn --route-noexec`; inline certs only) |
| VPN clients: AmneziaWG | Supported | Supported via `nns-app --install amnezia` (builds `awg` + `amneziawg-go` from pinned sources on the Mac) |
| VPN clients: AnyConnect / OpenConnect | Supported (`openconnect`, generic backend: `anyconnect`, `nc`, `pulse`, `gp`, `fortinet`, `f5`, `array`) | Supported (`openconnect` + managed `utun`; cookie or inline credentials) |
| Interactive gateway login (`oc-login`) | `nns-app oc-login <app>` stores a session cookie for unattended restarts | Supported |
| Separate namespace / routing domain | True Linux `ip netns` | **No**: shared macOS kernel network stack |
| Per-app routing | Namespace routes | `IP_BOUND_IF` + source IP + interface-scoped route for intercepted TCP; native source/interface binding for supported SIP tools |
| DNS isolation | Namespace-specific resolver and NSS policy | Limited IPv4 A queries in injected `getaddrinfo()`, via optional VPN DNS; no host DNS changes |
| DNS search domains, CNAME chains, IPv6/AAAA, DNS-over-TCP | Linux resolver behavior | Not fully implemented; DNS responses containing an A record supported |
| UDP / ICMP / IPv6 app traffic | IPv4 UDP/ICMP via namespace; IPv6 policy depends on settings | No general routing or isolation. `ping`, `traceroute`, `nc` and `dig` work only through their native bind options; IPv6 is unsupported. |
| `git-via <app|->` (SSH) | Supported | Supported for compatible **Homebrew OpenSSH**; Apple-protected SSH unsupported |
| Git via HTTPS | `nns-app run <app> git ...` | Experimental with compatible Homebrew Git/curl and configured private DNS |
| `myip` | Supported | Supported for host or app egress; app probe requires Internet via the tunnel |
| `myloc` | Supported | Supported for host or app egress via `ip-api.com` (HTTPS fallback `ipwho.is`); app probe requires Internet via the tunnel |
| VPN chaining, inherited networks, `set-via` | Supported | Not implemented |
| Managed OpenVPN/AWG servers and gateways | Supported | Not implemented |
| Browser (web) gateway clients | Supported (per-client HTTPS bridge) | Not implemented |
| Remote exit, `.nnslink`, clients, export/revoke | Supported | Not implemented |
| Backup/restore, repair, watchdog, timers | Supported | Not implemented; macOS has limited `recover` cleanup command |
| Kill switch / network leak prevention | Namespace-based policy enforcement | **Not guaranteed**: SIP tools without a bind option and child processes can bypass the launcher |
| Firewall modifications | Per-namespace/system integration | **None (no PF)** |
| System DNS modifications | None; namespace-specific DNS | None; resolver hook only within compatible injected processes. SIP tools use the system resolver. |

### macOS install and quick start

The macOS installer is created on macOS, once per target architecture:
`./build.sh` compiles `nns-run` and `libnnsbind.dylib`, then embeds the binaries
and Darwin CLI in a **single executable `install_macos`** next to `build.sh`.
Installing it requires no sources, compiler or build step. Homebrew is the
prerequisite for runtime dependencies (`wireguard-go`, `wireguard-tools`,
`openvpn`, Homebrew curl and OpenSSH), which `install_macos` installs when
missing. `openconnect` is an on-demand add-on: `nns-app add` suggests
`brew install openconnect` when an `.oc` profile needs it.

macOS has no background watchdog (no launchd by design); when a VPN engine
exits, `status`/`list` report the app as `STALE` and `nns-app run` /
`git-via` **auto-restart it** before executing — falling back to an
interactive sudo prompt when run/git have no cached credentials, with all
status output on stderr so the git SSH channel is never corrupted. Privileged
commands (`start`, `stop`, `restart`, `recover`, `--install amnezia`)
self-elevate through a sudo prompt. WireGuard/AmneziaWG apps route by the
profile `AllowedIPs`: destinations outside those networks (local VMs, LAN
peers) connect directly while in-scope traffic rides the tunnel, and the
profile `MTU` is honored on the utun instead of a fixed 1420. The Linux-built release ZIP contains `install_linux`;
run `./build.sh` on your Mac to produce its platform-specific `install_macos`
(do not copy a Linux or other-architecture binary in its place).

WireGuard profiles need an IPv4 `[Interface] Address` and peer `AllowedIPs` that
cover the private destination. OpenVPN profiles must be self-contained `.ovpn`
files with inline certificates/keys (no `up`/`down` scripts); `start` runs
`openvpn --route-noexec` so pulled routes do not replace the host default.
Do not reuse the same tunnel IP for two managed instances.

```bash
# On macOS, only when the prebuilt install_macos is not already provided:
./build.sh
sudo ./install_macos
nns-app --version

nns-app install work-vpn
nns-app add work-vpn ~/work-wg.conf    # or ~/work.ovpn, or ~/corp.oc
# If profile DNS is absent, specify the reachable VPN resolver:
nns-app dns work-vpn 10.3.1.1
nns-app start work-vpn
nns-app status work-vpn
nns-app run work-vpn /opt/homebrew/opt/curl/bin/curl -4 -vk https://gitlab.example.internal/
# SIP-protected tools receive their native bind option automatically.
# Prefer numeric addresses: hostname lookup in these tools still uses the host resolver.
nns-app run work-vpn ping -c 3 10.3.1.10
nns-app run work-vpn nc -vz 10.3.1.10 22
nns-app run work-vpn ssh user@10.3.1.10
nns-app stop work-vpn
```

`install` creates a user-owned configuration directory under
`~/Library/Application Support/nns-app/apps/`; `add` copies the profile with
permissions `0600`. `start` brings up WireGuard (`wireguard-go`), OpenVPN or
AnyConnect (`openconnect`), records the tunnel IPv4/`utun`, and adds **only**
a route scoped to that interface. It does **not** execute profile shell
hooks, change the unscoped default route, enable PF, create Unix groups, or
modify host DNS. AnyConnect uses a generated nns-app hook in place of
`vpnc-script`, so pushed routes stay interface-scoped and pushed DNS becomes
the per-app resolver hint. Runtime metadata is under
`/var/run/nns-app-macos/<uid>/`. `stop` removes the scoped route **before**
closing the tunnel. If interrupted, `nns-app recover <app>` retries
cleanup.

`myip` and `myloc` are available without an app name for the host’s current
egress, or with an app name to probe the selected tunnel. An app probe runs
Homebrew `curl` through the same interposer and therefore only works when the
profile’s `AllowedIPs` and VPN gateway permit Internet egress; a split-tunnel
profile can resolve names and reach VPN hosts but has no public exit to report.
`myloc` queries the free `ip-api.com` HTTP endpoint, falls back to the
`ipwho.is` HTTPS endpoint when the primary is unreachable or rate-limited,
and needs `python3` for normalization and formatting. `NNS_MYLOC_URL` and
`NNS_MYLOC_FALLBACK_URLS` (space-separated, empty disables fallback) override
the probe endpoints. The provider that last answered for a given egress
(host or app) is remembered and tried first on later runs. App-scoped `myip`/`myloc` resolve only these fixed public probe
names on the host and pass the numeric address to `curl --resolve`; this
keeps a broken or unrouted private VPN resolver from blocking a public-exit
diagnostic. Normal `nns-app run` hostname resolution is unchanged.

`nns-app run` must be invoked **without sudo**. The C helper sets `IP_BOUND_IF`
and binds the selected VPN IPv4 source on supported `connect()` sockets.
The DNS hook intercepts `getaddrinfo()` and sends IPv4 A queries to the
per-app VPN resolver, when configured. If no private DNS server is configured,
non-numeric non-localhost hostname lookup fails rather than falling back to
host DNS within compatible processes. It does not implement system-wide DNS,
DNS search suffixes, DNS TCP fallback, or a universal DNS leak blocker.

Apple SIP-protected platform binaries ignore `DYLD_INSERT_LIBRARIES`, so the
launcher also understands the native bind switches of common network tools:
`ping` and `nc` get `-b <utun>`, `ssh` gets `-b <vpn-ip>`, `scp`/`sftp` get
`-o BindAddress=<vpn-ip>`, `curl` gets `--interface <utun>`, `wget` gets
`--bind-address=<vpn-ip>`, `rsync` gets `--address=<vpn-ip>`, `dig` gets
`-b <vpn-ip>`, `traceroute` gets `-s <vpn-ip>`, and `openssl s_client` gets
`-bind <vpn-ip>:0`. These options make the tool's own socket use the
interface-scoped route, which is why `nns-app run work-vpn /sbin/ping 10.3.1.10`
works without injection. A bind or source option supplied by the user is
preserved, and loopback/link-local/multicast destinations are left on the host
stack. `ping6` and `traceroute6` are rejected because the backend is IPv4-only.
Apple platform binaries without a known bind option (`host`, `nslookup`,
`telnet`, most GUI apps) print a warning and still use ordinary host
connectivity; set `NNS_BIND_QUIET=1` to hide that warning. Shell scripts that
spawn commands, Network.framework clients, and child helpers are also unbound.

For Git over SSH, use a compatible Homebrew OpenSSH binary rather than
Apple's protected `/usr/bin/ssh`:

```bash
cd ~/src/private-repo
git-via work-vpn
git pull
git-via -           # restore prior repository-local SSH command
```

Apple System Integrity Protection/hardened executables, apps using different
socket APIs, child helper services and traffic without a native bind option
may ignore this launcher and use ordinary host connectivity. SIP-protected
tools also use the macOS resolver for hostnames; use numeric addresses or a
compatible Homebrew client when private DNS matters. **Do not interpret
`nns-app run` on macOS as secure or fail-closed isolation** until an OS-level
interception and blocking backend has been implemented and verified.
Start/stop may also send system network-change notifications because `utun`
exists in the shared stack.

Do not run `install_linux` on macOS: it is a Linux-only installer.
The release provides OS-specific installers; `build.sh` generates **only the
installer for its current OS**. Prebuilt macOS installers should be distributed
for their target architectures, not cross-built on Linux. If you still
have a standalone `nns-wg.sh` prototype running, stop it with that prototype's
`down` command before starting the integrated backend (to avoid duplicating
its VPN source address).

License: GNU GPL v3.0 or later ([LICENSE](LICENSE)). Release-series highlights:
[CHANGELOG.md](CHANGELOG.md).
