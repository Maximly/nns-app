# nns-app source module: command execution and detailed status reporting.
mount_type_at() {
    local path=$1
    awk -v path="$path" '
        $5 == path {
            for (i = 1; i <= NF; i++) {
                if ($i == "-") {
                    print $(i + 1)
                    exit
                }
            }
        }
    ' /proc/self/mountinfo
}

prepare_namespaced_snap_mounts() {
    # `ip netns exec` creates a private mount namespace for per-namespace
    # configuration binds. Snap launchers also require cgroup2 and securityfs
    # there. These mounts are command-local and disappear when it exits.
    local current_type

    # These are kernel-managed virtual-filesystem paths.  `install -d -m`
    # chmods directories even when they already exist, which fails on sysfs
    # and aborts `nns-app run` under `set -e`.  `mkdir -p` is intentionally
    # used without a mode so existing mount points are left untouched.
    local mountpoint
    for mountpoint in /sys/fs/cgroup /sys/kernel/security; do
        if ! mkdir -p -- "$mountpoint"; then
            warn "Could not prepare $mountpoint inside the command mount namespace; Snap applications may fail."
        fi
    done

    current_type=$(mount_type_at /sys/fs/cgroup)
    if [[ "$current_type" != cgroup2 ]]; then
        if ! mount -t cgroup2 cgroup2 /sys/fs/cgroup; then
            warn "Could not mount cgroup2 inside the command mount namespace; Snap applications may fail."
        fi
    fi

    current_type=$(mount_type_at /sys/kernel/security)
    if [[ "$current_type" != securityfs ]]; then
        if ! mount -t securityfs securityfs /sys/kernel/security; then
            warn "Could not mount securityfs inside the command mount namespace; Snap applications may fail."
        fi
    fi
}


run_command_path() {
    local command_name=$1 candidate

    if [[ "$command_name" == */* ]]; then
        printf '%s\n' "$command_name"
        return 0
    fi

    candidate=$(PATH=/usr/local/bin:/usr/bin:/bin:/snap/bin type -P -- "$command_name" 2>/dev/null || true)
    [[ -n "$candidate" ]] || return 1
    printf '%s\n' "$candidate"
}

path_is_snap_wrapper() {
    local path=$1 first_line
    [[ -f "$path" && -r "$path" ]] || return 1

    # Ubuntu transition packages such as /usr/bin/firefox are ordinary shell
    # wrappers even though the real application is a Snap.  Restrict content
    # inspection to scripts so an unrelated native ELF binary is never
    # classified from incidental string data.
    IFS= read -r first_line <"$path" || true
    [[ "$first_line" == '#!'* ]] || return 1

    LC_ALL=C head -c 16384 -- "$path" 2>/dev/null |
        grep -aEq '(/snap/bin/|/var/lib/snapd/snap/bin/|/usr/lib/snapd/snap-confine|/usr/bin/snap([[:space:]]|$)|(^|[[:space:]])snap[[:space:]]+run([[:space:]]|$))'
}

command_needs_namespaced_snap_mounts() {
    local command_name=$1 candidate canonical

    candidate=$(run_command_path "$command_name" 2>/dev/null || true)
    [[ -n "$candidate" ]] || return 1

    # Preserve the pre-canonical path because /snap/bin/<app> usually resolves
    # to /usr/bin/snap and the alias path itself is useful evidence.
    case "$candidate" in
        /snap/bin/*|/var/lib/snapd/snap/bin/*)
            return 0
            ;;
    esac

    canonical=$(readlink -f -- "$candidate" 2>/dev/null || true)
    case "$canonical" in
        /usr/bin/snap|/usr/lib/snapd/snap|/usr/lib/snapd/snap-confine|/snap/*)
            return 0
            ;;
    esac

    # Commands such as `firefox` can resolve to a distro-owned transition
    # wrapper under /usr/bin rather than /snap/bin/firefox.  Detect that
    # wrapper explicitly so Snap's tracking cgroup and securityfs are prepared
    # before the wrapper hands control to snap-confine.
    path_is_snap_wrapper "$candidate" && return 0
    if [[ -n "$canonical" && "$canonical" != "$candidate" ]]; then
        path_is_snap_wrapper "$canonical" && return 0
    fi

    return 1
}

# A non-Snap desktop application can launch a Snap helper later through the
# desktop session (the common example is an OAuth flow doing
# `xdg-open https://...`, which GNOME dispatches to Snap Firefox).  At that
# point the process is already unprivileged inside the private mount namespace,
# so it is too late to add Snap's required cgroup2/securityfs mounts.  Detect a
# real graphical desktop session up front and prepare descendant compatibility
# before dropping privileges.  Requiring both a display and the session bus
# avoids changing headless/SSH runs that merely carry one stale desktop value.
desktop_session_can_launch_helpers() {
    [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]] || return 1
    [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]]
}

run_context_needs_snap_compat() {
    local command_name=$1

    command_needs_namespaced_snap_mounts "$command_name" && return 0
    desktop_session_can_launch_helpers
}

dns_proxy_exec() {
    require_root
    local app=$1
    validate_app_name "$app"
    load_cfg "$app"

    ip netns list | awk '{print $1}' | grep -Fxq "$NS_NAME" ||
        die "Namespace '$NS_NAME' does not exist for the DNS compatibility proxy."

    local profile policy split_servers="" split_domains="" vpn_type default_dns reverse_zones=""
    vpn_type=$(vpn_type_for_app "$app" 2>/dev/null || true)
    default_dns=${DNS_SERVERS:-}
    if [[ "$vpn_type" == wireguard || "$vpn_type" == amneziawg ]]; then
        profile="$(profiles_dir "$app")/$DEFAULT_PROFILE"
        policy=$(wireguard_profile_dns_policy "$profile") ||
            die "Invalid WireGuard DNS policy for '$app'."
        if [[ -n "$policy" ]]; then
            split_servers=${policy%%$'\n'*}
            split_domains=${policy#*$'\n'}
        fi
    elif [[ "$vpn_type" == openvpn ]]; then
        # Private-only OpenVPN clients carry their DNS policy as
        # dhcp-option DNS/DOMAIN lines in the managed profile.
        profile="$(profiles_dir "$app")/$DEFAULT_PROFILE"
        policy=$(openvpn_profile_dns_policy "$profile" 2>/dev/null || true)
        if [[ -n "$policy" ]]; then
            split_servers=${policy%%$'\n'*}
            split_domains=${policy#*$'\n'}
            if [[ "$split_domains" == "." ]]; then
                # All queries belong to the tunnel: the profile's DNS
                # servers are the default forwarders, with no split list.
                default_dns=$split_servers
                split_servers=""
                split_domains=""
            else
                # Split DNS: public queries stay on the configured servers,
                # with the host's own resolvers appended as a fallback for
                # uplinks that block direct access to public resolvers.
                local host_ns candidate
                host_ns=$(awk '/^[[:space:]]*nameserver[[:space:]]+/{ for (i=2;i<=NF;i++) if ($i !~ /^127\./ && $i != "::1") printf "%s ", $i }' /etc/resolv.conf 2>/dev/null)
                for candidate in $host_ns; do
                    [[ " $default_dns " == *" $candidate "* ]] ||
                        default_dns="${default_dns:+$default_dns }$candidate"
                done
            fi
        fi
    fi

    # Reverse (PTR) lookups for hosts inside the tunneled networks must use
    # the private upstreams, not public DNS. Derive one in-addr.arpa zone per
    # routed network (octet-aligned, /8-/24 granularity).
    if app_split_tunnel "$app" && [[ -n "$split_servers" ]]; then
        local networks
        networks=$(app_profile_networks "$app" 2>/dev/null || true)
        reverse_zones=$(python3 - "$networks" <<'PY_REVERSE_ZONES'
import ipaddress
import sys

zones = []
for raw in sys.argv[1].splitlines():
    parts = raw.split()
    if len(parts) != 2:
        continue
    try:
        net = ipaddress.ip_network("%s/%s" % (parts[0], parts[1]), strict=False)
    except ValueError:
        continue
    if net.version != 4 or net.prefixlen == 0:
        continue
    octets = str(net.network_address).split(".")
    if net.prefixlen == 32:
        count = 4
    elif net.prefixlen > 24:
        count = 3
    else:
        count = max((net.prefixlen + 7) // 8, 1)
    zones.append(".".join(reversed(octets[:count])) + ".in-addr.arpa")
print(" ".join(dict.fromkeys(zones)))
PY_REVERSE_ZONES
        )
    fi

    # Snap reuses a persistent mount namespace and can therefore see the
    # host's systemd-resolved stub (127.0.0.53) instead of the resolver file
    # bind-mounted by `ip netns exec`.  Run a tiny proxy on that address inside
    # the application network namespace.  It binds as root, then permanently
    # drops to nobody before forwarding any packet, so the pre-tunnel
    # root-only DNS exception cannot leak application DNS around the kill
    # switch while the VPN is down.
    exec "$(ip_binary)" netns exec "$NS_NAME" \
        /usr/bin/python3 - "$default_dns" "$split_servers" "$split_domains" "$reverse_zones" <<'PY_NNS_DNS_PROXY'
from __future__ import annotations

import ipaddress
import os
import pwd
import signal
import socket
import socketserver
import struct
import sys
import threading
import time

LISTEN_ADDRESS = "127.0.0.53"
LISTEN_PORT = 53
UPSTREAM_PORT = 53
MAX_DNS_PACKET = 65535
# Resolver clients configured with 'options timeout:2' abandon a query after
# roughly two seconds, so a single slow upstream attempt wastes that window.
# Split the budget across retries instead: one fast attempt that catches a
# slow responder, plus a retry that survives transient UDP loss on the tunnel
# and brief SERVFAIL/REFUSED episodes on a corporate DNS server. The per-attempt
# timeouts are derived below; the total budget stays under the client window.
QUERY_ATTEMPTS = 2
QUERY_BUDGET = 1.9

upstreams: list[tuple[str, int]] = []
for item in sys.argv[1].split():
    try:
        address = ipaddress.ip_address(item)
    except ValueError:
        continue
    if address.version == 4:
        upstreams.append((str(address), UPSTREAM_PORT))

if not upstreams:
    raise SystemExit("nns-app DNS proxy requires at least one IPv4 DNS server")

# A private DNS server is selected only for matching QNAME suffixes. There is
# no fallback to ordinary DNS for private names, even if that server is down.
private_upstreams = [(address, UPSTREAM_PORT) for address in sys.argv[2].split()]
private_domains = tuple(suffix.lower() for suffix in sys.argv[3].split())
private_reverse_zones = tuple(
    suffix.lower() for suffix in sys.argv[4].split()
) if len(sys.argv) > 4 else ()
if bool(private_upstreams) != bool(private_domains):
    raise SystemExit("incomplete namespace split DNS policy")


def dns_question_name(packet: bytes) -> str | None:
    # Require a conventional single-question query with uncompressed QNAME.
    # Malformed or compressed questions are discarded rather than leaking to
    # an untrusted default resolver.
    if len(packet) < 17 or struct.unpack_from("!H", packet, 4)[0] != 1:
        return None
    offset = 12
    labels = []
    while offset < len(packet):
        length = packet[offset]
        offset += 1
        if length == 0:
            if offset + 4 > len(packet):
                return None
            try:
                return b".".join(labels).decode("ascii").lower()
            except UnicodeDecodeError:
                return None
        if length > 63 or offset + length > len(packet) or len(labels) >= 127:
            return None
        labels.append(packet[offset:offset + length])
        offset += length
    return None


def dns_upstreams(packet: bytes) -> list[tuple[str, int]]:
    name = dns_question_name(packet)
    if name is None:
        return []
    if private_domains and any(suffix == "." or name == suffix or name.endswith("." + suffix)
                               for suffix in private_domains):
        return private_upstreams
    if (private_upstreams and private_reverse_zones and name.endswith(".in-addr.arpa") and
            any(name == zone or name.endswith("." + zone) for zone in private_reverse_zones)):
        # PTR lookups for tunneled networks belong to the private resolvers,
        # not to public DNS.
        return private_upstreams
    return upstreams


def recv_exact(sock: socket.socket, size: int) -> bytes:
    chunks: list[bytes] = []
    remaining = size
    while remaining:
        chunk = sock.recv(remaining)
        if not chunk:
            raise ConnectionError("short DNS-over-TCP read")
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def dns_rcode(packet: bytes) -> int:
    if len(packet) < 4:
        return -1
    return packet[3] & 0x0F


def dns_retryable(packet: bytes) -> bool:
    # SERVFAIL/REFUSED often reflect a transient upstream condition; retrying
    # once is cheap and turns many brief episodes into a successful answer.
    return dns_rcode(packet) in (2, 5)


def _skip_dns_name(packet: bytes, offset: int) -> int:
    while True:
        if offset >= len(packet):
            raise ValueError("truncated DNS name")
        length = packet[offset]
        if length == 0:
            return offset + 1
        if length & 0xC0 == 0xC0:
            return offset + 2
        offset += 1 + length


def strip_edns(payload: bytes) -> bytes:
    # Remove EDNS0 OPT pseudo-records from the additional section, producing a
    # plain RFC 1035 query. Legacy corporate DNS servers and stateful
    # firewalls sometimes blackhole OPT-bearing queries; the macOS client's
    # resolver never sends EDNS0 and therefore never hits that failure mode.
    # Anything unparseable is returned verbatim rather than mangled.
    try:
        if len(payload) < 12:
            return payload
        qd, an, ns, ar = struct.unpack_from("!HHHH", payload, 4)
        offset = 12
        for _ in range(qd):
            offset = _skip_dns_name(payload, offset) + 4
        for _ in range(an + ns):
            offset = _skip_dns_name(payload, offset)
            if offset + 10 > len(payload):
                return payload
            rdlen = struct.unpack_from("!H", payload, offset + 8)[0]
            offset += 10 + rdlen
        if ar == 0 or offset >= len(payload):
            return payload
        additional_start = offset
        kept = []
        for _ in range(ar):
            start = offset
            offset = _skip_dns_name(payload, offset)
            if offset + 10 > len(payload):
                return payload
            rtype = struct.unpack_from("!H", payload, offset)[0]
            rdlen = struct.unpack_from("!H", payload, offset + 8)[0]
            offset += 10 + rdlen
            if offset > len(payload):
                return payload
            if rtype != 41:
                kept.append(payload[start:offset])
        if len(kept) == ar:
            return payload
        out = bytearray(payload[:additional_start])
        struct.pack_into("!H", out, 10, len(kept))
        for chunk in kept:
            out += chunk
        return bytes(out)
    except (ValueError, struct.error):
        return payload


def _log_failure(payload: bytes, upstream_list: list[tuple[str, int]]) -> None:
    name = dns_question_name(payload) or "<unparsed>"
    targets = ",".join(f"{a}:{p}" for a, p in upstream_list)
    print(f"nns-dns: no answer for {name} from {targets}", file=sys.stderr, flush=True)


def _log_fallback(payload: bytes, upstream: tuple[str, int]) -> None:
    name = dns_question_name(payload) or "<unparsed>"
    print(f"nns-dns: resolved {name} via {upstream[0]} without EDNS0 (fallback)",
          file=sys.stderr, flush=True)


# Small in-memory answer cache. A corporate DNS service that briefly black
# outs for seconds at a time must not take down git/SSH name resolution.
# Answers are cached for the record's own TTL, capped at CACHE_TTL_CAP — the
# same behaviour as a standard caching resolver (systemd-resolved masks these
# episodes on whole-host setups exactly this way). While the upstream is
# unreachable, an expired entry is served stale for up to CACHE_STALE_MAX
# seconds. Responses are rewritten to carry the current query ID, as any
# forwarding resolver does.
CACHE_TTL_CAP = 3600.0
CACHE_STALE_MAX = 300.0
_cache_lock = threading.Lock()
_cache: dict[tuple[str, int, int], tuple[bytes, float]] = {}


def _question_key(packet: bytes) -> tuple[str, int, int] | None:
    name = dns_question_name(packet)
    if name is None or len(packet) < 16:
        return None
    try:
        offset = _skip_dns_name(packet, 12)
        qtype, qclass = struct.unpack_from("!HH", packet, offset)
    except (ValueError, struct.error):
        return None
    return (name, qtype, qclass)


def _min_answer_ttl(packet: bytes) -> int | None:
    try:
        if len(packet) < 12:
            return None
        qd, an, ns, _ar = struct.unpack_from("!HHHH", packet, 4)
        offset = 12
        for _ in range(qd):
            offset = _skip_dns_name(packet, offset) + 4
        ttl = None
        for _ in range(an + ns):
            offset = _skip_dns_name(packet, offset)
            if offset + 10 > len(packet):
                return None
            rr_ttl = struct.unpack_from("!I", packet, offset + 4)[0]
            offset += 10 + struct.unpack_from("!H", packet, offset + 8)[0]
            if offset > len(packet):
                return None
            if ttl is None or rr_ttl < ttl:
                ttl = rr_ttl
        return ttl
    except (ValueError, struct.error):
        return None


def _rewrite_id(response: bytes, query: bytes) -> bytes:
    if len(response) < 2 or len(query) < 2:
        return response
    out = bytearray(response)
    out[0] = query[0]
    out[1] = query[1]
    return bytes(out)


def _cache_store(payload: bytes, response: bytes) -> None:
    if dns_rcode(response) != 0 or len(response) < 3:
        return
    if response[2] & 0x02:  # truncated answers are not cached
        return
    key = _question_key(payload)
    if key is None:
        return
    ttl = _min_answer_ttl(response)
    lifetime = min(float(ttl or 10), CACHE_TTL_CAP)
    if lifetime <= 0:
        return
    with _cache_lock:
        _cache[key] = (response, time.monotonic() + lifetime)


def _cache_lookup(payload: bytes, allow_stale: bool) -> bytes | None:
    key = _question_key(payload)
    if key is None:
        return None
    now = time.monotonic()
    with _cache_lock:
        entry = _cache.get(key)
        if entry is None:
            return None
        response, expiry = entry
        if now - expiry > CACHE_STALE_MAX:
            _cache.pop(key, None)
            return None
        if now <= expiry or allow_stale:
            return response
    return None


def _log_stale(payload: bytes) -> None:
    name = dns_question_name(payload) or "<unparsed>"
    print(f"nns-dns: serving stale answer for {name} (upstream unreachable)",
          file=sys.stderr, flush=True)


def attempt_timeout() -> float:
    return QUERY_BUDGET / QUERY_ATTEMPTS


def attempt_payload(payload: bytes, attempt: int, fallback: bool) -> bytes:
    # The first attempt always forwards the client query verbatim so
    # EDNS-capable servers are unaffected. The fallback attempt for private
    # resolvers drops the OPT record to match plain-query clients (macOS).
    if attempt > 0 and fallback:
        return strip_edns(payload)
    return payload


def forward_udp(payload: bytes) -> bytes | None:
    cached = _cache_lookup(payload, allow_stale=False)
    if cached is not None:
        return _rewrite_id(cached, payload)
    upstream_list = dns_upstreams(payload)
    fallback = bool(private_upstreams) and upstream_list == private_upstreams
    for upstream in upstream_list:
        for attempt in range(QUERY_ATTEMPTS):
            wire = attempt_payload(payload, attempt, fallback)
            try:
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                    sock.settimeout(attempt_timeout())
                    sock.sendto(wire, upstream)
                    response, _ = sock.recvfrom(MAX_DNS_PACKET)
                    if dns_retryable(response) and attempt + 1 < QUERY_ATTEMPTS:
                        continue
                    if attempt > 0 and wire != payload:
                        _log_fallback(payload, upstream)
                    _cache_store(payload, response)
                    return response
            except OSError:
                continue
    stale = _cache_lookup(payload, allow_stale=True)
    if stale is not None:
        _log_stale(payload)
        return _rewrite_id(stale, payload)
    _log_failure(payload, upstream_list)
    return None


def forward_tcp(payload: bytes) -> bytes | None:
    cached = _cache_lookup(payload, allow_stale=False)
    if cached is not None:
        return _rewrite_id(cached, payload)
    upstream_list = dns_upstreams(payload)
    fallback = bool(private_upstreams) and upstream_list == private_upstreams
    for upstream in upstream_list:
        for attempt in range(QUERY_ATTEMPTS):
            wire = attempt_payload(payload, attempt, fallback)
            request = struct.pack("!H", len(wire)) + wire
            try:
                with socket.create_connection(upstream, timeout=attempt_timeout()) as sock:
                    sock.settimeout(attempt_timeout())
                    sock.sendall(request)
                    response_size = struct.unpack("!H", recv_exact(sock, 2))[0]
                    response = recv_exact(sock, response_size)
                    if dns_retryable(response) and attempt + 1 < QUERY_ATTEMPTS:
                        continue
                    if attempt > 0 and wire != payload:
                        _log_fallback(payload, upstream)
                    _cache_store(payload, response)
                    return response
            except (ConnectionError, OSError, struct.error):
                continue
    stale = _cache_lookup(payload, allow_stale=True)
    if stale is not None:
        _log_stale(payload)
        return _rewrite_id(stale, payload)
    _log_failure(payload, upstream_list)
    return None


class ThreadingUDPServer(socketserver.ThreadingMixIn, socketserver.UDPServer):
    daemon_threads = True
    allow_reuse_address = True


class ThreadingTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    allow_reuse_address = True


class UDPHandler(socketserver.BaseRequestHandler):
    def handle(self) -> None:
        payload, server_socket = self.request
        response = forward_udp(payload)
        if response is not None:
            server_socket.sendto(response, self.client_address)


class TCPHandler(socketserver.BaseRequestHandler):
    def handle(self) -> None:
        try:
            request_size = struct.unpack("!H", recv_exact(self.request, 2))[0]
            payload = recv_exact(self.request, request_size)
            response = forward_tcp(payload)
            if response is not None:
                self.request.sendall(struct.pack("!H", len(response)) + response)
        except (ConnectionError, OSError, struct.error):
            return


udp_server = ThreadingUDPServer((LISTEN_ADDRESS, LISTEN_PORT), UDPHandler)
tcp_server = ThreadingTCPServer((LISTEN_ADDRESS, LISTEN_PORT), TCPHandler)

nobody = pwd.getpwnam("nobody")
os.setgroups([])
os.setgid(nobody.pw_gid)
os.setuid(nobody.pw_uid)

stop_event = threading.Event()
for handled_signal in (signal.SIGTERM, signal.SIGINT):
    signal.signal(handled_signal, lambda _signum, _frame: stop_event.set())

threads = [
    threading.Thread(target=udp_server.serve_forever, name="nns-dns-udp", daemon=True),
    threading.Thread(target=tcp_server.serve_forever, name="nns-dns-tcp", daemon=True),
]
for thread in threads:
    thread.start()

print(
    f"nns-app DNS compatibility proxy listening on {LISTEN_ADDRESS}:{LISTEN_PORT}; "
    f"upstreams={','.join(address for address, _port in upstreams)}; "
    f"private={','.join(private_domains)} via {','.join(address for address, _port in private_upstreams)}",
    flush=True,
)

# A silent serve_forever death leaves a zombie unit that systemd sees as
# "running" while it answers nothing (ICMP port-unreachable to clients).
# Monitor both listener threads: exit non-zero so the unit's Restart=on-failure
# policy replaces the proxy within seconds.
while not stop_event.wait(10):
    if not all(thread.is_alive() for thread in threads):
        print("nns-app DNS proxy: a listener thread exited unexpectedly; exiting for restart.",
              file=sys.stderr, flush=True)
        os._exit(1)
udp_server.shutdown()
tcp_server.shutdown()
udp_server.server_close()
tcp_server.server_close()
PY_NNS_DNS_PROXY
}

ensure_snap_dns_proxy() {
    local app=$1 unit="nns-dns@${app}.service"

    # Clear a stale start-limit from previous proxy crashes so a healthy
    # re-start is never refused by systemd's rate limiting.
    systemctl reset-failed "$unit" >/dev/null 2>&1 || true
    if ! systemctl start "$unit"; then
        journalctl -u "$unit" -n 30 -o cat --no-pager >&2 2>/dev/null || true
        die "Could not start the namespace DNS compatibility proxy for Snap application '$app'."
    fi
    systemctl is-active --quiet "$unit" || {
        journalctl -u "$unit" -n 30 -o cat --no-pager >&2 2>/dev/null || true
        die "Namespace DNS compatibility proxy for '$app' is not running."
    }
}

compose_user_run_path() {
    # sudo normally replaces PATH with secure_path. Restore the caller's PATH
    # for the final unprivileged process, then append standard system command
    # directories so tools such as ip/ifconfig remain discoverable even when
    # the desktop session supplied a minimal PATH.
    local caller_path=${1:-}
    local system_path=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin

    if [[ -n "$caller_path" ]]; then
        printf '%s:%s\n' "$caller_path" "$system_path"
    else
        printf '%s\n' "$system_path"
    fi
}

# Shared minimal environment and non-root execution for namespace apps and
# host-exit gateways. Never run a caller-supplied command as root.
exec_run_as_user() {
    local app=$1 user=$2
    shift 2
    [[ -n "$user" && "$user" != root ]] ||
        die "Cannot identify an unprivileged run user. Invoke nns-app as your user, or set NNS_APP_USER when running directly as root."
    id "$user" >/dev/null 2>&1 || die "Run user '$user' does not exist."
    (( $(id -u "$user") != 0 )) || die "Refusing to run '$app' command as root."
    local uid gid home shell run_path
    uid=$(id -u "$user")
    gid=$(id -g "$user")
    home=$(getent passwd "$user" | cut -d: -f6)
    shell=$(getent passwd "$user" | cut -d: -f7)
    [[ -n "$shell" ]] || shell=/bin/bash
    run_path=$(compose_user_run_path "${NNS_APP_RUN_PATH:-}")

    local env_args=(
        "HOME=$home"
        "USER=$user"
        "LOGNAME=$user"
        "SHELL=$shell"
        "PATH=$run_path"
        "XDG_RUNTIME_DIR=/run/user/$uid"
        "NNS_APP_CONTEXT=$app"
    )
    local name value
    # Preserve the desktop-session identity and D-Bus environment needed by
    # Electron/Chromium safeStorage to select GNOME Keyring or KWallet.  The
    # command still receives a clean allow-listed environment; no loader or
    # shell-startup variables are carried across the root boundary.
    for name in DISPLAY WAYLAND_DISPLAY XAUTHORITY DBUS_SESSION_BUS_ADDRESS \
                XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP XDG_SESSION_TYPE \
                DESKTOP_SESSION GDMSESSION GNOME_DESKTOP_SESSION_ID \
                GNOME_KEYRING_CONTROL KDE_FULL_SESSION KDE_SESSION_VERSION \
                XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME \
                XDG_CONFIG_DIRS XDG_DATA_DIRS \
                LANG LANGUAGE LC_ALL TERM COLORTERM SSH_AUTH_SOCK; do
        value=${!name-}
        [[ -z "$value" ]] || env_args+=("$name=$value")
    done

    exec /usr/bin/setpriv \
        --reuid="$uid" \
        --regid="$gid" \
        --init-groups \
        -- \
        /usr/bin/env -i "${env_args[@]}" "$@"
}

run_user_exec() {
    require_root
    local app=$1
    shift
    (( $# > 0 )) || die "_run-user requires an app and command."
    validate_app_name "$app"
    load_cfg "$app"

    # Refuse direct invocation: this helper is valid only after `ip netns exec`
    # has entered the application environment's network namespace.
    local current_netns expected_netns
    if ! current_netns=$(namespace_ref_id /proc/self/ns/net); then
        die "Cannot identify the current network namespace."
    fi
    if ! expected_netns=$(namespace_ref_id "/run/netns/$NS_NAME"); then
        die "Cannot identify the configured namespace '$NS_NAME'."
    fi
    [[ "$current_netns" == "$expected_netns" ]] ||
        die "_run-user is not inside the expected namespace '$NS_NAME'."

    # Prepare Snap's mount prerequisites for a direct Snap launch or for a
    # graphical desktop run that can spawn a Snap descendant later via
    # xdg-open/GIO/D-Bus.  The latter must happen here, while still root inside
    # the command-local mount namespace; a later unprivileged helper cannot
    # repair the tracking-cgroup/securityfs view itself.
    if run_context_needs_snap_compat "$1"; then
        prepare_namespaced_snap_mounts
    fi

    exec_run_as_user "$app" "$APP_USER" "$@"
}

run_in_app() {
    require_root
    local app=$1
    shift
    (( $# > 0 )) || die "run requires a command line."
    validate_app_name "$app"
    load_cfg "$app"

    if ! systemctl is-active --quiet "nns-netns@${app}.service"; then
        if [[ "${REMOTE_MODE:-}" == auto ]]; then
            log "Starting automatic remote environment '$app'..."
            start_app "$app" off __default__ ||
                die "Automatic remote environment '$app' could not be started."
            load_cfg "$app"
        else
            die "'$app' is stopped. Start it first."
        fi
    fi
    ip netns list | awk '{print $1}' | grep -Fxq "$NS_NAME" ||
        die "Namespace '$NS_NAME' does not exist."
    ensure_namespace_dns_nsswitch "$app"

    if bool_on "$KILLSWITCH"; then
        systemctl is-active --quiet "nns-openvpn@${app}.service" ||
            die "VPN service for '$app' is not running."
        if ! vpn_route_ready "$app"; then
            local run_type
            run_type=$(vpn_type_for_app "$app" 2>/dev/null || true)
            if [[ "$run_type" == anyconnect ]]; then
                die "VPN tunnel for '$app' is not ready; the AnyConnect session may be re-authenticating. Check: nns-app status $app"
            else
                die "VPN tunnel for '$app' is not ready."
            fi
        fi
        wait_online "$app" 2 ||
            die "VPN data path for '$app' is not online yet."
    fi

    if app_has_split_dns "$app"; then
        activate_namespace_split_dns "$app"
    fi

    # Snap keeps its own persistent mount namespace and can bypass the resolver
    # file that `ip netns exec` bind-mounts.  A non-Snap desktop application may
    # launch a Snap browser later through xdg-open/GIO, so start the namespace
    # DNS compatibility proxy for the same direct-or-descendant condition used
    # by _run-user's mount preparation.
    if run_context_needs_snap_compat "$1"; then
        ensure_snap_dns_proxy "$app"
    fi

    # `ip netns exec` supplies the namespace-specific resolver bind. The
    # internal helper prepares Snap-required mounts, then drops permanently to
    # APP_USER without shell re-parsing or eval.
    exec "$(ip_binary)" netns exec "$NS_NAME" \
        "$ENGINE_PATH" _run-user "$app" "$@"
}


# A gateway's data egress is its configured VIA_APP. The gateway itself lives
# in the host network namespace: it does not provide an ip-netns target.
# Host-exit servers execute commands in the host context (unprivileged);
# VPN-exit gateways execute in their upstream app namespace with its kill switch.
run_in_gateway() {
    require_root
    local gateway=$1 caller via
    shift
    (( $# > 0 )) || die "run requires a command line."
    validate_gateway_name "$gateway"
    load_gateway_cfg "$gateway"
    via=$VIA_APP
    systemctl is-active --quiet "nns-gateway@${gateway}.service" ||
        die "Gateway app '$gateway' is stopped. Start it first."
    if [[ "$via" != host ]]; then
        # `run_in_app` checks the upstream VPN state, namespace, kill switch
        # and DNS/Snap integration before dropping privileges.
        run_in_app "$via" "$@"
    else
        caller=${NNS_APP_USER:-${SUDO_USER:-}}
        exec_run_as_user "$gateway" "$caller" "$@"
    fi
}


myip_route_snapshot_current() {
    "$(ip_binary)" -4 route get 1.1.1.1 2>/dev/null |
        awk 'NR == 1 {
            dev = via = src = ""
            for (i = 1; i <= NF; i++) {
                if ($i == "dev" && i < NF) dev = $(i + 1)
                else if ($i == "via" && i < NF) via = $(i + 1)
                else if ($i == "src" && i < NF) src = $(i + 1)
            }
            if (dev != "" || via != "" || src != "") {
                printf "%s|%s|%s\n", dev, via, src
            }
            exit
        }'
}

myip_route_snapshot_namespace() {
    local ns=$1
    "$(ip_binary)" -n "$ns" -4 route get 1.1.1.1 2>/dev/null |
        awk 'NR == 1 {
            dev = via = src = ""
            for (i = 1; i <= NF; i++) {
                if ($i == "dev" && i < NF) dev = $(i + 1)
                else if ($i == "via" && i < NF) via = $(i + 1)
                else if ($i == "src" && i < NF) src = $(i + 1)
            }
            if (dev != "" || via != "" || src != "") {
                printf "%s|%s|%s\n", dev, via, src
            }
            exit
        }'
}

myip_external_current() {
    local url=${1:-https://api.ipify.org} value
    value=$(/usr/bin/curl -4fsS --connect-timeout 2 --max-time 5 "$url" 2>/dev/null || true)
    value=${value//$'\r'/}
    value=${value//$'\n'/}
    [[ "$value" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    printf '%s\n' "$value"
}

myip_external_namespace() {
    local ns=$1 url=${2:-https://api.ipify.org} value
    value=$("$(ip_binary)" netns exec "$ns" /usr/bin/curl -4fsS \
        --connect-timeout 2 --max-time 5 "$url" 2>/dev/null || true)
    value=${value//$'\r'/}
    value=${value//$'\n'/}
    [[ "$value" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    printf '%s\n' "$value"
}

myip_host_namespace() {
    local current host
    current=$(namespace_ref_id /proc/self/ns/net 2>/dev/null || true)
    host=$(namespace_ref_id /proc/1/ns/net 2>/dev/null || true)
    [[ -n "$current" && "$current" == "$host" ]]
}

myip_ssh_host() {
    local target=${1:-}
    [[ -n "$target" ]] || return 1
    printf '%s\n' "${target##*@}"
}

myip_app_route_path() {
    local app=$1 route_iface=$2 route_gateway=$3 type=$4 runtime_via=$5
    local remote_host remote_port endpoint_host endpoint_port endpoint_proto profile_file

    if [[ "$runtime_via" != host ]]; then
        printf "app:%s -> %s%s -> upstream:%s -> Internet\n" \
            "$app" "${route_iface:-route}" \
            "${route_gateway:+ via $route_gateway}" "$runtime_via"
        return 0
    fi

    if [[ "${REMOTE_MODE:-}" == auto ]]; then
        remote_host=${TRANSPORT_REMOTE_HOST:-}
        [[ -n "$remote_host" ]] || remote_host=$(myip_ssh_host "${TRANSPORT_SSH_TARGET:-}" 2>/dev/null || true)
        remote_port=${TRANSPORT_REMOTE_PORT:-22}
        printf "app:%s -> %s -> SSH:%s:%s -> gateway:%s -> exit:%s -> provider VPN -> Internet\n" \
            "$app" "${route_iface:-tunnel}" "${remote_host:-remote-host}" "$remote_port" \
            "${REMOTE_GATEWAY:-managed}" "${REMOTE_EXIT_APP:-managed}"
        return 0
    fi

    case "$type" in
        openvpn)
            if [[ "${TRANSPORT_TYPE:-direct}" != direct ]]; then
                printf "app:%s -> %s -> %s:%s:%s -> OpenVPN -> Internet\n" \
                    "$app" "${route_iface:-tunnel}" "${TRANSPORT_TYPE:-transport}" \
                    "${TRANSPORT_REMOTE_HOST:-remote-host}" "${TRANSPORT_REMOTE_PORT:-unknown}"
                return 0
            fi
            if [[ -n "${DEFAULT_PROFILE:-}" ]]; then
                profile_file="$(profiles_dir "$app")/$DEFAULT_PROFILE"
                if [[ -f "$profile_file" ]]; then
                    IFS='|' read -r endpoint_host endpoint_port endpoint_proto < <(
                        profile_endpoints "$profile_file" 2>/dev/null | head -n 1 || true
                    )
                fi
            fi
            if [[ -n "${endpoint_host:-}" ]]; then
                printf "app:%s -> %s -> OpenVPN:%s:%s/%s -> Internet\n" \
                    "$app" "${route_iface:-tunnel}" "$endpoint_host" "$endpoint_port" "$endpoint_proto"
            else
                printf "app:%s -> %s -> OpenVPN -> Internet\n" "$app" "${route_iface:-tunnel}"
            fi
            ;;
        anyconnect)
            if [[ -n "${DEFAULT_PROFILE:-}" ]]; then
                profile_file="$(profiles_dir "$app")/$DEFAULT_PROFILE"
                if [[ -f "$profile_file" ]]; then
                    IFS='|' read -r endpoint_host endpoint_port endpoint_proto < <(
                        profile_endpoints "$profile_file" 2>/dev/null | head -n 1 || true
                    )
                fi
            fi
            if [[ -n "${endpoint_host:-}" ]]; then
                printf "app:%s -> %s -> AnyConnect:%s:%s/%s -> Internet\n" \
                    "$app" "${route_iface:-tunnel}" "$endpoint_host" "$endpoint_port" "$endpoint_proto"
            else
                printf "app:%s -> %s -> AnyConnect -> Internet\n" "$app" "${route_iface:-tunnel}"
            fi
            ;;
        wireguard|amneziawg)
            printf "app:%s -> %s -> %s -> Internet\n" "$app" "${route_iface:-tunnel}" "$(vpn_type_label "$type")"
            ;;
        inherit)
            printf "app:%s -> %s -> inherited route -> Internet\n" "$app" "${route_iface:-veth}"
            ;;
        *)
            printf "app:%s -> %s -> Internet\n" "$app" "${route_iface:-route}"
            ;;
    esac
}

myip_report_host() {
    local route dev gateway local_ip external_ip path context_label=${1:-host}
    route=$(myip_route_snapshot_current 2>/dev/null || true)
    IFS='|' read -r dev gateway local_ip <<<"$route"
    external_ip=$(myip_external_current 2>/dev/null || true)

    if [[ -n "$gateway" ]]; then
        path="host -> gateway:$gateway -> ${dev:-interface} -> Internet"
    elif [[ -n "$dev" ]]; then
        path="host -> $dev -> Internet"
    else
        path="host -> no IPv4 default route"
    fi

    printf 'Context:           %s\n' "$context_label"
    printf 'Local IPv4:        %s\n' "${local_ip:-unavailable}"
    printf 'External IPv4:     %s\n' "${external_ip:-unavailable}"
    printf 'Route interface:   %s\n' "${dev:-unavailable}"
    printf 'Default gateway:   %s\n' "${gateway:-direct or unavailable}"
    printf 'Route path:        %s\n' "$path"
}

myip_report_app() {
    local app=$1 mode=${2:-namespace}
    validate_app_name "$app"
    load_cfg "$app"

    local state=stopped route="" dev="" gateway="" local_ip="" external_ip=""
    local type type_label configured_via runtime_via namespace_ip path remote_host remote_port
    type=$(vpn_type_for_app "$app" 2>/dev/null || true)
    type_label=$(vpn_type_label "${type:-unknown}")
    configured_via=$(effective_via_for_app "$app" __default__ 2>/dev/null || printf 'host')
    runtime_via=$configured_via
    if (( EUID == 0 )) && [[ -r "$RUN_DIR/${app}.env" ]]; then
        runtime_via=$(runtime_via_for_app "$app" 2>/dev/null || printf '%s' "$configured_via")
    fi

    if [[ "$mode" == current ]]; then
        state=started
        route=$(myip_route_snapshot_current 2>/dev/null || true)
        external_ip=$(myip_external_current "${EXTERNAL_IP_URL:-https://api.ipify.org}" 2>/dev/null || true)
    elif [[ -e "/run/netns/$NS_NAME" ]] && systemctl is-active --quiet "nns-netns@${app}.service"; then
        state=started
        route=$(myip_route_snapshot_namespace "$NS_NAME" 2>/dev/null || true)
        if ! app_split_tunnel "$app"; then
            external_ip=$(myip_external_namespace "$NS_NAME" "${EXTERNAL_IP_URL:-https://api.ipify.org}" 2>/dev/null || true)
        fi
    fi

    IFS='|' read -r dev gateway local_ip <<<"$route"
    namespace_ip=${NS_ADDR%%/*}
    if [[ "$state" != started ]]; then
        path="app:$app -> stopped (no active route)"
    elif [[ -z "$route" ]]; then
        path="app:$app -> route not ready"
    else
        path=$(myip_app_route_path "$app" "$dev" "$gateway" "$type" "$runtime_via")
        if [[ "$mode" != current ]] && app_split_tunnel "$app"; then
            path="app:$app -> selected AllowedIPs -> $(wireguard_iface_name "$app") -> VPN peer (other destinations blocked by kill switch when enabled)"
        fi
    fi

    printf 'Context:           app\n'
    printf 'Application:       %s\n' "$app"
    printf 'State:             %s\n' "$state"
    printf 'Local IPv4:        %s\n' "${local_ip:-unavailable}"
    printf 'Namespace IPv4:    %s\n' "${namespace_ip:-unavailable}"
    printf 'External IPv4:     %s\n' "${external_ip:-unavailable}"
    printf 'Route interface:   %s\n' "${dev:-unavailable}"
    printf 'Default gateway:   %s\n' "${gateway:-direct or unavailable}"
    printf 'Backend:           %s\n' "$type_label"
    if app_split_tunnel "$app"; then
        if [[ "$(vpn_type_for_app "$app" 2>/dev/null || true)" == openvpn ]]; then
            printf 'Routing mode:      split (client routes only)\n'
            printf 'VPN tunnel:        %s\n' "${dev:-unavailable}"
        elif [[ "$(vpn_type_for_app "$app" 2>/dev/null || true)" == anyconnect ]]; then
            printf 'Routing mode:      split (gateway-pushed routes only)\n'
            printf 'VPN tunnel:        %s\n' "${dev:-unavailable}"
        else
            printf 'Routing mode:      split (IPv4 AllowedIPs only)\n'
            printf 'VPN tunnel:        %s\n' "$(wireguard_iface_name "$app")"
        fi
        printf 'VPN reachability:  not verified by external-IP probe\n'
    fi
    printf 'Configured via:    %s\n' "$configured_via"
    printf 'Runtime via:       %s\n' "$runtime_via"

    if [[ "${REMOTE_MODE:-}" == auto ]]; then
        remote_host=${TRANSPORT_REMOTE_HOST:-}
        [[ -n "$remote_host" ]] || remote_host=$(myip_ssh_host "${TRANSPORT_SSH_TARGET:-}" 2>/dev/null || true)
        remote_port=${TRANSPORT_REMOTE_PORT:-22}
        printf 'Remote host:       %s:%s\n' "${remote_host:-unknown}" "$remote_port"
        printf 'Remote gateway:    %s\n' "${REMOTE_GATEWAY:-unknown}"
        printf 'Remote exit:       %s\n' "${REMOTE_EXIT_APP:-unknown}"
        printf 'Remote transport:  %s\n' "${TRANSPORT_TYPE:-ssh}"
    elif [[ "${TRANSPORT_TYPE:-direct}" != direct ]]; then
        printf 'Transport endpoint:%s:%s\n' \
            "${TRANSPORT_REMOTE_HOST:-unknown}" "${TRANSPORT_REMOTE_PORT:-unknown}"
        printf 'Transport:         %s\n' "${TRANSPORT_TYPE:-unknown}"
    fi

    printf 'Route path:        %s\n' "$path"
}

# A gateway represents an OpenVPN server, not an application namespace.
# Its public listening address and its actual outbound address are independent:
# the former may be DNS/NAT, while the latter is the host or upstream VPN exit.
myip_report_gateway() {
    local name=$1 unit_state via state route="" dev="" route_gateway="" local_ip="" external_ip=""
    local upstream_ns="" exit_label endpoint route_path
    validate_gateway_name "$name"
    load_gateway_cfg "$name"
    via=$VIA_APP

    unit_state=$(systemctl is-active "nns-gateway@${name}.service" 2>/dev/null || true)
    state=stopped
    [[ "$unit_state" == active ]] && state=active
    if [[ "${TRANSPORT:-direct}" == ssh ]]; then
        endpoint="$PUBLIC_HOST:$PUBLIC_PORT/ssh"
    else
        endpoint="$PUBLIC_HOST:$PUBLIC_PORT/$LISTEN_PROTO"
    fi

    if [[ "$via" == host ]]; then
        exit_label=host
        # The caller may be inside an app namespace. Probing its current
        # route/IP would falsely report that namespace as the host's exit.
        if myip_host_namespace; then
            route=$(myip_route_snapshot_current 2>/dev/null || true)
            external_ip=$(myip_external_current 2>/dev/null || true)
        fi
    else
        exit_label="app:$via"
        if app_is_started "$via"; then
            upstream_ns=$(cfg_read_value "$via" NS_NAME 2>/dev/null || true)
            if [[ -n "$upstream_ns" ]]; then
                route=$(myip_route_snapshot_namespace "$upstream_ns" 2>/dev/null || true)
                external_ip=$(myip_external_namespace "$upstream_ns" 2>/dev/null || true)
            fi
        fi
    fi
    IFS='|' read -r dev route_gateway local_ip <<<"$route"

    if [[ "$state" != active ]]; then
        route_path="gateway:$name -> stopped (clients cannot use this server)"
    elif [[ -z "$route" ]]; then
        route_path="gateway:$name -> $exit_label -> exit route unavailable"
    else
        route_path="VPN clients -> gateway:$name -> $exit_label -> ${dev:-interface} -> Internet"
    fi

    printf 'Context:           gateway\n'
    printf 'Gateway:           %s\n' "$name"
    printf 'State:             %s\n' "$state"
    if [[ "${GATEWAY_BACKEND:-openvpn}" == amneziawg ]]; then
        printf 'Backend:           AmneziaWG 3.1 server\n'
    else
        printf 'Backend:           OpenVPN server\n'
    fi
    printf 'Public endpoint:   %s\n' "$endpoint"
    printf 'Client pool:       %s\n' "$CLIENT_POOL"
    printf 'Server tunnel:     %s\n' "$GATEWAY_TUN"
    printf 'Client-to-client:  %s\n' "$CLIENT_TO_CLIENT"
    printf 'Exit:              %s\n' "$exit_label"
    printf 'Exit local IPv4:   %s\n' "${local_ip:-unavailable}"
    printf 'Exit external IPv4:    %s\n' "${external_ip:-unavailable}"
    printf 'Route interface:   %s\n' "${dev:-unavailable}"
    printf 'Default gateway:   %s\n' "${route_gateway:-direct or unavailable}"
    printf 'Route path:        %s\n' "$route_path"
}

# Used before sudo re-exec: ordinary host-exit gateway IP reporting can read
# its root-owned configuration (validated by load_gateway_cfg) without privilege.
myip_host_gateway_readable() {
    local name=${1:-}
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ ]] || return 1
    [[ -r "$(gateway_cfg_file "$name")" ]] || return 1
    (load_gateway_cfg "$name" >/dev/null 2>&1 && [[ "$VIA_APP" == host ]])
}

myip_command() {
    local requested_app=${1:-} detected_app

    if [[ -n "$requested_app" ]]; then
        # Application and gateway names occupy separate config trees. The
        # installer prevents collisions, and gateways are listed by default.
        if [[ "$requested_app" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ &&
              -f "$(gateway_cfg_file "$requested_app")" ]]; then
            myip_report_gateway "$requested_app"
        else
            require_root
            myip_report_app "$requested_app" namespace
        fi
        return 0
    fi

    detected_app=$(current_nns_app 2>/dev/null || true)
    # The run helper sets a non-privileged context hint after entering the
    # namespace. Use it only when the current namespace is not the host and
    # namespace-file inspection could not identify the app directly.
    if [[ -z "$detected_app" && -n "${NNS_APP_CONTEXT:-}" ]] && ! myip_host_namespace; then
        if [[ "${NNS_APP_CONTEXT:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ &&
              -f "$(cfg_file "$NNS_APP_CONTEXT")" ]]; then
            detected_app=$NNS_APP_CONTEXT
        fi
    fi

    if [[ -n "$detected_app" ]]; then
        myip_report_app "$detected_app" current
    elif myip_host_namespace; then
        myip_report_host host
    else
        myip_report_host 'unmanaged network namespace'
    fi
}


human_bytes() {
    local value=${1:-0}
    [[ "$value" =~ ^[0-9]+$ ]] || value=0
    if command -v numfmt >/dev/null 2>&1; then
        numfmt --to=iec-i --suffix=B "$value" 2>/dev/null || printf '%sB' "$value"
    else
        printf '%sB' "$value"
    fi
}

unit_current_log() {
    local unit=$1 lines=${2:-200} invocation
    invocation=$(systemctl show "$unit" -p InvocationID --value 2>/dev/null || true)

    if [[ "$invocation" =~ ^[0-9a-fA-F]{32}$ ]] && [[ "$invocation" != 00000000000000000000000000000000 ]]; then
        journalctl -b -n "$lines" -o cat --no-pager \
            "_SYSTEMD_INVOCATION_ID=$invocation" 2>/dev/null || true
    else
        journalctl -b -u "$unit" -n "$lines" -o cat --no-pager 2>/dev/null || true
    fi
}

print_status_log_cut() {
    local title=$1 file=$2 pattern=$3 fallback=${4:-12}
    local matched

    [[ -s "$file" ]] || return 0
    matched=$(grep -Ei "$pattern" "$file" 2>/dev/null | tail -n 24 || true)

    printf '\n%s\n' "$title"
    if [[ -n "$matched" ]]; then
        printf '%s\n' "$matched"
    else
        tail -n "$fallback" "$file"
    fi
}

openvpn_status_diagnosis() {
    local log_file=$1
    if grep -Eqi 'AUTH_FAILED|authentication failed' "$log_file"; then
        printf 'OpenVPN authentication was rejected.'
    elif grep -Eqi 'VERIFY ERROR|certificate verification failed|Cannot load certificate|private key password' "$log_file"; then
        printf 'OpenVPN certificate or private-key validation failed.'
    elif grep -Eqi 'Options error|Unrecognized option|Exiting due to fatal error' "$log_file"; then
        printf 'OpenVPN rejected the profile or runtime options.'
    elif grep -Eqi 'Connection refused|Network is unreachable|No route to host|connect.*failed: Connection timed out|TCP connection.*failed' "$log_file"; then
        printf 'The VPN endpoint transport connection failed.'
    elif grep -Eq 'TCP connection established' "$log_file" &&
         ! grep -Eq 'TLS: Initial packet|Peer Connection Initiated' "$log_file"; then
        printf 'TCP connected, but no OpenVPN/TLS response arrived; the path may be filtering OpenVPN or the port is not serving OpenVPN.'
    elif grep -Eq 'Peer Connection Initiated' "$log_file" &&
         ! grep -Eq 'Initialization Sequence Completed' "$log_file"; then
        printf 'OpenVPN TLS is established, but initialization or pushed configuration has not completed.'
    elif grep -Eq 'Initialization Sequence Completed' "$log_file"; then
        printf 'OpenVPN initialized, but the namespace data path is not currently usable.'
    elif grep -Eq 'Attempting to establish' "$log_file"; then
        printf 'OpenVPN is still trying to establish the endpoint transport connection.'
    else
        printf 'OpenVPN is running, but no completed handshake was found in the current service invocation.'
    fi
}

# Endpoint-rotation heuristic for OpenVPN: the endpoint host answers ICMP
# while the OpenVPN control channel has stayed silent long enough for the
# watchdog to exhaust its retries. That combination is the signature of a
# provider that moved or re-keyed the server, leaving the pinned profile
# stale. Prints the escalated diagnosis, or nothing.
openvpn_endpoint_rotation_diagnosis() {
    local log_file=$1 watchdog_result=$2 watchdog_failures=$3 watchdog_limit=$4 app=$5
    shift 5
    local endpoint host port proto ip probes=0
    if [[ "$watchdog_result" != cooldown ]] && (( watchdog_failures < watchdog_limit )); then
        return 0
    fi
    grep -Eq 'TLS Error: TLS key negotiation failed' "$log_file" || return 0
    for endpoint in "$@"; do
        IFS='|' read -r host port proto <<<"$endpoint"
        [[ -n "$host" ]] || continue
        if [[ "$host" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            ip=$host
        else
            ip=$(getent ahostsv4 "$host" 2>/dev/null | awk 'NR==1{print $1}')
        fi
        [[ -n "$ip" ]] || continue
        if ping -c 1 -W 1 "$ip" >/dev/null 2>&1; then
            printf 'The VPN endpoint host (%s) answers ping, but the OpenVPN handshake has failed through the whole watchdog retry window: the server was likely moved or re-keyed. Download a fresh profile from the provider and run: nns-app add %s <new-profile>' "$ip" "$app"
            return 0
        fi
        (( ++probes >= 3 )) && break
    done
    return 0
}

openconnect_status_diagnosis() {
    local log_file=$1
    # Only terminal markers are diagnosed. "Login failed." / "signer not
    # found" appear on every healthy connection to multi-attempt gateways
    # (first form submission rejected, pin fallback after the trust check).
    if grep -Eqi 'Failed to complete authentication|Failed to obtain WebVPN cookie|Cookie was rejected by server|not authorized|is no longer valid|401 Unauthorized|User input required in non-interactive mode' "$log_file"; then
        printf 'AnyConnect authentication failed or the session expired; run: nns-app oc-login <app>'
    elif grep -Eqi 'SSL connection failure|None of the [0-9]+ fingerprint|Error in the certificate' "$log_file"; then
        printf 'AnyConnect server certificate verification failed; add fingerprint= to the profile (the openconnect log shows the exact pin-sha256 value) or fix the system trust store.'
    elif grep -Eqi 'Failed to connect|getaddrinfo|Connection refused|Network is unreachable|No route to host|connection timed out' "$log_file"; then
        printf 'The AnyConnect gateway is unreachable.'
    elif grep -Eq 'Connected (as|tun)' "$log_file"; then
        printf 'AnyConnect connected, but the namespace data path is not currently usable.'
    else
        printf 'AnyConnect is running, but no established connection was found in the current service invocation.'
    fi
}

status_remote_topology() {
    local app=$1 alias owner output
    # Caller already loaded the app configuration.
    alias=${REMOTE_ALIAS:-}
    owner=${REMOTE_OWNER_ID:-}
    printf '\nRemote topology:\n'
    if [[ -z "$alias" || -z "$owner" ]]; then
        printf '  unavailable: automatic-remote management metadata is incomplete\n'
        return 0
    fi
    if output=$(remote_auto_command "$alias" topology "$owner" 2>/dev/null); then
        printf '%s\n' "$output"
    else
        printf '  unavailable: remote host is unreachable or its nns-app helper is older than %s\n' "$VERSION"
    fi
}

status_app() {
    require_root
    local app=$1
    validate_app_name "$app"
    load_cfg "$app"

    local ns_unit="nns-netns@${app}.service"
    local vpn_unit="nns-openvpn@${app}.service"
    local profile_name=${DEFAULT_PROFILE:-}
    local profile_file=""
    local type="" type_label="unknown"
    local configured_via runtime_via
    local ns_state vpn_state ns_sub vpn_sub ns_result vpn_result
    local ns_pid vpn_pid ns_since vpn_since restarts
    local namespace_exists="no"
    local route_iface="" local_ip="" external_ip="" ping_ok="no"
    local health="STOPPED" diagnosis="" rotated_diagnosis=""
    local tmpdir ns_log vpn_log
    local endpoint_line endpoint_count=0
    local upstream_health="not applicable"
    local watchdog_timer_state watchdog_armed watchdog_failures watchdog_limit watchdog_result
    local watchdog_last_restart watchdog_total_restarts watchdog_last_restart_text="never"
    local dns_proxy_state

    configured_via=$(effective_via_for_app "$app" __default__)
    runtime_via=$(runtime_via_for_app "$app" 2>/dev/null || printf '%s' "$configured_via")

    type=$(vpn_type_for_app "$app" 2>/dev/null || true)
    if [[ "${REMOTE_MODE:-}" == auto &&
          ( -z "${DEFAULT_PROFILE:-}" || -z "${VPN_TYPE:-}" ) ]]; then
        type_label="pending remote deployment"
    else
        type_label=$(vpn_type_label "${type:-unknown}")
    fi
    if [[ "$type" == inherit ]]; then
        profile_name="inherited:${configured_via}"
    elif [[ -n "$profile_name" ]]; then
        profile_file="$(profiles_dir "$app")/$profile_name"
    fi

    ns_state=$(systemctl is-active "$ns_unit" 2>/dev/null || true)
    vpn_state=$(systemctl is-active "$vpn_unit" 2>/dev/null || true)
    ns_sub=$(systemctl show "$ns_unit" -p SubState --value 2>/dev/null || true)
    vpn_sub=$(systemctl show "$vpn_unit" -p SubState --value 2>/dev/null || true)
    ns_result=$(systemctl show "$ns_unit" -p Result --value 2>/dev/null || true)
    vpn_result=$(systemctl show "$vpn_unit" -p Result --value 2>/dev/null || true)
    ns_pid=$(systemctl show "$ns_unit" -p MainPID --value 2>/dev/null || true)
    vpn_pid=$(systemctl show "$vpn_unit" -p MainPID --value 2>/dev/null || true)
    ns_since=$(systemctl show "$ns_unit" -p ActiveEnterTimestamp --value 2>/dev/null || true)
    vpn_since=$(systemctl show "$vpn_unit" -p ActiveEnterTimestamp --value 2>/dev/null || true)
    restarts=$(systemctl show "$vpn_unit" -p NRestarts --value 2>/dev/null || true)
    dns_proxy_state=$(systemctl is-active "nns-dns@${app}.service" 2>/dev/null || true)
    watchdog_timer_state=$(systemctl is-active "nns-watchdog@${app}.timer" 2>/dev/null || true)
    watchdog_state_load "$app"
    watchdog_armed=$WD_ARMED
    watchdog_failures=$WD_FAILURES
    watchdog_result=$WD_LAST_RESULT
    watchdog_last_restart=$WD_LAST_RESTART
    watchdog_total_restarts=$WD_TOTAL_RESTARTS
    watchdog_limit=$(watchdog_numeric_setting "${WATCHDOG_FAILURES:-3}" 3 1 20)
    if (( watchdog_last_restart > 0 )); then
        local watchdog_age=$(( $(date +%s) - watchdog_last_restart ))
        (( watchdog_age < 0 )) && watchdog_age=0
        watchdog_last_restart_text="$(format_duration "$watchdog_age") ago"
    fi

    [[ -e "/run/netns/$NS_NAME" ]] && namespace_exists="yes"

    tmpdir=$(mktemp -d)
    ns_log="$tmpdir/netns.log"
    vpn_log="$tmpdir/vpn.log"
    unit_current_log "$ns_unit" 160 >"$ns_log"
    unit_current_log "$vpn_unit" 240 >"$vpn_log"

    if [[ "$ns_state" == active && "$namespace_exists" == yes ]]; then
        route_iface=$(vpn_route_iface "$app" 2>/dev/null || true)
        local_ip=$(vpn_local_ipv4 "$app" 2>/dev/null || true)

        if [[ -n "$route_iface" ]] && ! app_split_tunnel "$app"; then
            external_ip=$(ip netns exec "$NS_NAME" curl -4fsS \
                --connect-timeout 2 --max-time 4 \
                "$EXTERNAL_IP_URL" 2>/dev/null || true)
            if ip netns exec "$NS_NAME" ping -c 1 -W 1 1.1.1.1 >/dev/null 2>&1; then
                ping_ok="yes"
            fi
        fi
    fi

    if [[ "${REMOTE_MODE:-}" == auto &&
          ( -z "${DEFAULT_PROFILE:-}" || -z "${VPN_TYPE:-}" ) ]]; then
        health="PENDING"
        diagnosis="Remote access is configured, but no provider profile has been deployed. Run: nns-app add $app /path/to/profile.ovpn"
    elif [[ "$ns_state" == failed || "$ns_result" == failed ]]; then
        health="FAILED"
        diagnosis="Network namespace setup failed."
    elif [[ "$ns_state" != active || "$namespace_exists" != yes ]]; then
        if [[ "$ns_state" == activating ]]; then
            health="STARTING"
            diagnosis="The network namespace service is still starting."
        else
            health="STOPPED"
            diagnosis="The application namespace is not running."
        fi
    elif [[ "$vpn_state" == failed || "$vpn_result" == failed ]]; then
        health="FAILED"
        diagnosis="The VPN backend service failed."
    elif [[ "$vpn_state" != active ]]; then
        if [[ "$vpn_state" == activating ]]; then
            health="STARTING"
            diagnosis="The VPN backend service is still starting."
        else
            health="OFFLINE"
            diagnosis="The namespace is active, but the VPN backend is not running."
        fi
    elif [[ -z "$route_iface" ]]; then
        health="STARTING"
        case "$type" in
            openvpn) diagnosis=$(openvpn_status_diagnosis "$vpn_log") ;;
            anyconnect) diagnosis=$(openconnect_status_diagnosis "$vpn_log") ;;
            wireguard|amneziawg) diagnosis="$(vpn_type_label "$type") is running, but its interface or AllowedIPs routes are not ready." ;;
            inherit) diagnosis="The inherited upstream data path is not ready." ;;
            *) diagnosis="The network backend is active, but no usable route exists." ;;
        esac
    elif app_split_tunnel "$app"; then
        if wait_online "$app" 2; then
            health="READY"
            diagnosis="Split-tunnel routes are installed; peer connectivity is not verified."
        else
            health="STARTING"
            diagnosis="The split-tunnel interface is up, but the AllowedIPs route is not ready."
        fi
    elif [[ -n "$external_ip" || "$ping_ok" == yes ]]; then
        health="ONLINE"
        if [[ -n "$external_ip" ]]; then
            diagnosis="The tunnel route and external data path are working."
        else
            diagnosis="The tunnel passes IP traffic, but the external-IP service did not answer."
        fi
    else
        health="OFFLINE"
        case "$type" in
            openvpn) diagnosis=$(openvpn_status_diagnosis "$vpn_log") ;;
            anyconnect) diagnosis=$(openconnect_status_diagnosis "$vpn_log") ;;
            wireguard|amneziawg) diagnosis="The $(vpn_type_label "$type") interface exists, but the Internet data-path probe failed." ;;
            inherit) diagnosis="The upstream route exists, but the inherited Internet data-path probe failed." ;;
            *) diagnosis="The tunnel exists, but the Internet data-path probe failed." ;;
        esac
    fi

    # Endpoint host answers ping while the OpenVPN control channel stayed
    # silent through the whole watchdog retry window: the provider most
    # likely rotated or re-keyed the server, so the pinned profile is stale.
    if [[ "$type" == openvpn && "${TRANSPORT_TYPE:-direct}" == direct &&
          "$runtime_via" == host &&
          ( "$health" == STARTING || "$health" == OFFLINE ) &&
          -n "$profile_file" && -f "$profile_file" ]]; then
        rotated_diagnosis=$(openvpn_endpoint_rotation_diagnosis \
            "$vpn_log" "$watchdog_result" "$watchdog_failures" "$watchdog_limit" \
            "$app" $(profile_endpoints "$profile_file" 2>/dev/null || true))
        if [[ -n "$rotated_diagnosis" ]]; then
            health="UNREACHABLE"
            diagnosis="$rotated_diagnosis"
        fi
    fi

    if [[ "$runtime_via" != host ]]; then
        if app_is_started "$runtime_via" && vpn_route_ready "$runtime_via"; then
            upstream_health="ready"
        elif app_is_started "$runtime_via"; then
            upstream_health="started but tunnel not ready"
        else
            upstream_health="stopped or failed"
        fi
    fi

    printf 'Application:       %s\n' "$app"
    printf 'Health:            %s\n' "$health"
    printf 'Diagnosis:         %s\n' "$diagnosis"
    printf 'Profile:           %s\n' "${profile_name:-not configured}"
    printf 'Backend:           %s\n' "$type_label"
    if [[ "$type" == openvpn ]]; then
        printf 'Transport:         %s\n' "${TRANSPORT_TYPE:-direct}"
    fi
    if [[ "${REMOTE_MODE:-}" == auto ]]; then
        printf 'Remote mode:       automatic\n'
        printf 'Remote target:     %s\n' "${TRANSPORT_SSH_TARGET:-unknown}"
        printf 'Remote exit:       %s\n' "${REMOTE_EXIT_APP:-unknown}"
        printf 'Remote gateway:    %s/%s\n' "${REMOTE_GATEWAY:-unknown}" "${REMOTE_CLIENT:-unknown}"
    fi
    printf 'Configured via:    %s\n' "$configured_via"
    printf 'Runtime via:       %s\n' "$runtime_via"
    if [[ "$runtime_via" != host ]]; then
        printf 'Upstream health:   %s\n' "$upstream_health"
    fi
    printf 'Namespace:         %s (%s)\n' "$NS_NAME" "$namespace_exists"
    printf 'Namespace service: %s/%s; result=%s; pid=%s\n' \
        "${ns_state:-unknown}" "${ns_sub:-unknown}" "${ns_result:-unknown}" "${ns_pid:-0}"
    printf 'VPN service:       %s/%s; result=%s; pid=%s; restarts=%s\n' \
        "${vpn_state:-unknown}" "${vpn_sub:-unknown}" "${vpn_result:-unknown}" \
        "${vpn_pid:-0}" "${restarts:-0}"
    if watchdog_enabled_for_type "$type"; then
        printf 'Watchdog:          %s; timer=%s; armed=%s; failures=%s/%s; restart attempts=%s\n' \
            "${WATCHDOG_MODE:-auto}" "${watchdog_timer_state:-inactive}" "$watchdog_armed" \
            "$watchdog_failures" "$watchdog_limit" "$watchdog_total_restarts"
        printf 'Watchdog result:   %s; last restart=%s\n' \
            "$watchdog_result" "$watchdog_last_restart_text"
    else
        printf 'Watchdog:          disabled\n'
    fi
    [[ -z "$ns_since" ]] || printf 'Namespace active:  %s\n' "$ns_since"
    [[ -z "$vpn_since" ]] || printf 'VPN active:        %s\n' "$vpn_since"
    if app_split_tunnel "$app"; then
        if [[ "$type" == openvpn ]]; then
            printf 'Routing mode:      split (client routes only; no Internet probe)\n'
        elif [[ "$type" == anyconnect ]]; then
            printf 'Routing mode:      split (gateway-pushed routes; no Internet probe)\n'
        else
            printf 'Routing mode:      split (AllowedIPs only; no Internet probe)\n'
        fi
    fi
    printf 'Kill switch:       %s\n' "${KILLSWITCH:-unknown}"
    printf 'DNS servers:       %s\n' "${DNS_SERVERS:-not configured}"
    if [[ "$type" == wireguard || "$type" == amneziawg || "$type" == openvpn ]]; then
        local dns_policy="" routed_dns="" routed_domains=""
        if [[ -n "${DEFAULT_PROFILE:-}" && -f "$(profiles_dir "$app")/$DEFAULT_PROFILE" ]]; then
            dns_policy=$(app_profile_dns_policy "$app" 2>/dev/null || true)
        fi
        if [[ -n "$dns_policy" ]]; then
            routed_dns=${dns_policy%%$'\n'*}
            routed_domains=${dns_policy#*$'\n'}
            if [[ "$routed_domains" == "." ]]; then
                printf 'Profile DNS:       %s (all queries through VPN)\n' "$routed_dns"
            else
                printf 'Split DNS domains: %s\n' "$routed_domains"
                printf 'Split DNS servers: %s\n' "$routed_dns"
            fi
        fi
    fi
    if [[ "$dns_proxy_state" == active ]]; then
        printf 'Namespace DNS:     proxy active on 127.0.0.53:53\n'
    else
        printf 'Namespace DNS:     proxy inactive (on demand / split DNS start)\n'
    fi
    printf 'Tunnel interface:  %s\n' "${route_iface:-not ready}"
    if [[ "$type" == openvpn ]]; then
        local current_tun_mtu=""
        if [[ -n "$route_iface" && "$namespace_exists" == yes ]]; then
            current_tun_mtu=$(ip -n "$NS_NAME" -o link show dev "$route_iface" 2>/dev/null |
                awk '{for (i=1;i<=NF;i++) if ($i=="mtu") {print $(i+1); exit}}')
        fi
        printf 'Tunnel MTU:        %s (auto-check %s; saved %s)\n' \
            "${current_tun_mtu:-not available}" "${AUTO_MTU:-on}" "${TUN_MTU:-none}"
        local mtu_check_state=""
        if [[ -f "$RUN_DIR/${app}.mtu-check" ]]; then
            mtu_check_state=$(head -n 1 "$RUN_DIR/${app}.mtu-check" 2>/dev/null || true)
        fi
        [[ -z "$mtu_check_state" ]] || printf 'Auto MTU result:   %s\n' "$mtu_check_state"
    fi
    printf 'Tunnel IPv4:       %s\n' "${local_ip:-not assigned}"
    printf 'External IPv4:     %s\n' "${external_ip:-unavailable}"
    printf 'Ping data path:    %s\n' "$ping_ok"

    if [[ "$type" == openvpn && "${TRANSPORT_TYPE:-direct}" != direct ]]; then
        printf 'Transport endpoint:%s:%s/tcp\n' "$TRANSPORT_REMOTE_HOST" "$TRANSPORT_REMOTE_PORT"
        printf 'Local wrapper:     127.0.0.1:%s\n' "$TRANSPORT_LOCAL_PORT"
    fi

    if [[ -n "$profile_file" && -f "$profile_file" ]]; then
        printf 'Profile file:      %s\n' "$profile_file"
        local endpoint_host endpoint_port endpoint_proto
        while IFS='|' read -r endpoint_host endpoint_port endpoint_proto; do
            [[ -n "$endpoint_host" && -n "$endpoint_port" && -n "$endpoint_proto" ]] || continue
            endpoint_count=$((endpoint_count + 1))
            if [[ "$endpoint_port" == 0 ]]; then
                endpoint_line="${endpoint_proto^^} ${endpoint_host}:any"
            else
                endpoint_line="${endpoint_proto^^} ${endpoint_host}:${endpoint_port}"
            fi
            if (( endpoint_count == 1 )); then
                printf 'Endpoint:          %s\n' "$endpoint_line"
            elif (( endpoint_count <= 4 )); then
                printf '                   %s\n' "$endpoint_line"
            fi
        done < <(profile_endpoints "$profile_file" 2>/dev/null || true)
        if (( endpoint_count > 4 )); then
            printf '                   ... %d more\n' "$((endpoint_count - 4))"
        fi
    fi

    if [[ "$type" == openvpn ]]; then
        local actual_remote
        actual_remote=$(grep -E 'TCPv[46]_CLIENT link remote|UDPv[46]_CLIENT link remote|Peer Connection Initiated' \
            "$vpn_log" | tail -n 1 || true)
        [[ -z "$actual_remote" ]] || printf 'Current OpenVPN:   %s\n' "$actual_remote"

        if grep -Eq 'Initialization Sequence Completed' "$vpn_log"; then
            printf 'OpenVPN handshake: completed\n'
        elif grep -Eq 'Peer Connection Initiated' "$vpn_log"; then
            printf 'OpenVPN handshake: TLS peer connected; initialization incomplete\n'
        elif grep -Eq 'TLS: Initial packet' "$vpn_log"; then
            printf 'OpenVPN handshake: TLS started\n'
        elif grep -Eq 'TCP connection established' "$vpn_log"; then
            printf 'OpenVPN handshake: transport connected; no TLS response\n'
        else
            printf 'OpenVPN handshake: not established\n'
        fi
    elif [[ "$type" == anyconnect ]]; then
        local oc_connected oc_cookie_file oc_tunnel_dns
        oc_connected=$(grep -E 'Connected as [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$vpn_log" 2>/dev/null | tail -n 1 || true)
        [[ -z "$oc_connected" ]] || printf 'AnyConnect state:  %s\n' "$oc_connected"
        if grep -Eq 'Established DTLS' "$vpn_log"; then
            printf 'AnyConnect DTLS:   established\n'
        elif grep -Eq 'DTLS' "$vpn_log"; then
            printf 'AnyConnect DTLS:   negotiating or failed (falling back to TLS)\n'
        fi
        oc_cookie_file=$(anyconnect_cookie_path "$app" 2>/dev/null || true)
        if [[ -n "$oc_cookie_file" && -s "$oc_cookie_file" ]]; then
            printf 'Authentication:    saved session cookie\n'
        else
            printf 'Authentication:    profile credentials\n'
        fi
        oc_tunnel_dns=$(awk '/^[[:space:]]*nameserver[[:space:]]+/ {
            for (i=2;i<=NF;i++) printf "%s ", $i }' "/etc/netns/$NS_NAME/resolv.conf" 2>/dev/null || true)
        [[ -z "$oc_tunnel_dns" ]] || printf 'Tunnel DNS:        %s\n' "$oc_tunnel_dns"
    elif [[ ( "$type" == wireguard || "$type" == amneziawg ) && -n "$route_iface" ]]; then
        local latest now age peer_count wg_endpoint rx_bytes tx_bytes wg_cmd=wg
        [[ "$type" != amneziawg ]] || wg_cmd=awg
        latest=$(ip netns exec "$NS_NAME" "$wg_cmd" show "$route_iface" latest-handshakes 2>/dev/null |
            awk '$2 > latest { latest=$2 } END { print latest+0 }')
        peer_count=$(ip netns exec "$NS_NAME" "$wg_cmd" show "$route_iface" peers 2>/dev/null |
            awk 'NF { count++ } END { print count+0 }')
        wg_endpoint=$(ip netns exec "$NS_NAME" "$wg_cmd" show "$route_iface" endpoints 2>/dev/null |
            awk '{$1=""; sub(/^ /, ""); if ($0 != "(none)") print}' |
            paste -sd ', ' -)
        IFS=' ' read -r rx_bytes tx_bytes < <(
            ip netns exec "$NS_NAME" "$wg_cmd" show "$route_iface" transfer 2>/dev/null |
            awk '{rx+=$2; tx+=$3} END {print rx+0, tx+0}'
        )

        printf '%s peers:   %s\n' "$(vpn_type_label "$type")" "${peer_count:-0}"
        printf '%s endpoint:%s%s\n' "$(vpn_type_label "$type")" "${wg_endpoint:+ }" "${wg_endpoint:- unavailable}"
        if [[ "${latest:-0}" -gt 0 ]]; then
            now=$(date +%s)
            age=$((now - latest))
            (( age < 0 )) && age=0
            printf 'Latest handshake:  %s ago\n' "$(format_duration "$age")"
        else
            printf 'Latest handshake:  never\n'
        fi
        printf 'Transfer:          RX %s; TX %s\n' \
            "$(human_bytes "${rx_bytes:-0}")" "$(human_bytes "${tx_bytes:-0}")"
    fi

    if [[ "${REMOTE_MODE:-}" == auto ]]; then
        status_remote_topology "$app"
    fi

    if [[ "$health" == ONLINE ]]; then
        print_status_log_cut \
            "Recent successful backend markers:" "$vpn_log" \
            'Initialization Sequence Completed|Peer Connection Initiated|WireGuard interface .* active|latest handshake|Connected tun|Established DTLS' 8
    else
        print_status_log_cut \
            "Important namespace log cuts:" "$ns_log" \
            'error|warning|failed|invalid|no such|stale|endpoint|upstream|ready|iptables|nft|route' 14
        print_status_log_cut \
            "Important VPN log cuts:" "$vpn_log" \
            'error|warning|failed|fatal|AUTH_FAILED|VERIFY ERROR|TLS:|TLS Error|TCP connection|Attempting to establish|Peer Connection|Initialization Sequence|WireGuard|AmneziaWG|wg-quick|awg-quick|RTNETLINK|handshake|endpoint|timed out|refused|unreachable|Login failed|Connected tun|Established DTLS|cookie' 18
    fi

    rm -rf "$tmpdir"
}

list_apps_header() {
    printf '%-18s %-9s %-11s %-12s %s\n' "Name" "Status" "Backend" "Via" "Online"
    printf '%-18s %-9s %-11s %-12s %s\n' "------------------" "---------" "-----------" "------------" "-----------------------------------------------"
}

list_apps() {
    require_root
    install -d -o root -g root -m 0755 "$BASE_DIR" "$RUN_DIR"

    local found=0 dir app status profile local_ip external online via type type_label
    shopt -s nullglob
    for dir in "$BASE_DIR"/*; do
        [[ -d "$dir" ]] || continue
        app=$(basename "$dir")
        [[ -f "$(cfg_file "$app")" ]] || continue
        if (( ! found )); then
            list_apps_header
            found=1
        fi

        load_cfg "$app"
        profile=${DEFAULT_PROFILE:-none}
        type=$(vpn_type_for_app "$app" 2>/dev/null || true)
        if [[ "$type" == inherit ]]; then
            profile="inherited"
        else
            profile=${profile%.ovpn}
            profile=${profile%.conf}
            profile=${profile%.oc}
        fi
        type_label=$(vpn_type_label "${type:-unknown}")
        status=stopped
        via=$(effective_via_for_app "$app" __default__)
        online="$profile | -"

        if app_is_started "$app"; then
            status=started
            via=$(runtime_via_for_app "$app")
            if [[ "$via" != host ]] && ! app_is_started "$via"; then
                via="${via}!"
            fi
            local_ip=$(vpn_local_ipv4 "$app" 2>/dev/null || true)
            [[ -n "$local_ip" ]] || local_ip="-"
            external=""
            if app_split_tunnel "$app"; then
                if wait_online "$app" 1; then external="split routes ready"; else external="split route not ready"; fi
            elif vpn_route_ready "$app"; then
                local ns
                ns=$(cfg_read_value "$app" NS_NAME 2>/dev/null || true)
                external=$(ip netns exec "$ns" curl -4fsS \
                           --connect-timeout 2 --max-time 4 "$EXTERNAL_IP_URL" 2>/dev/null || true)
            fi
            [[ -n "$external" ]] || external="offline"
            online="$profile | $local_ip -> $external"
        fi

        printf '%-18s %-9s %-11s %-12s %s\n' \
            "$app" "$status" "$type_label" "$via" "$online"
    done

    if (( ! found )) && [[ "${1:-}" != --quiet-empty ]]; then
        log "No NNS apps installed."
    fi
}

list_gateway_record_print() {
    local record=$1 gateway kind state via endpoint active revoked connected source
    IFS='|' read -r _ gateway kind state via endpoint active revoked connected source <<<"$record"
    printf '%-22s %-9s %-8s %-20s %-28s %-11s %-9s %s\n' \
        "$gateway" "$state" "$kind" "$via" "$endpoint" \
        "${active}/${revoked}" "$connected" "$source"
}

list_client_record_print() {
    local record=$1 client status gateway endpoint ip connected source
    IFS='|' read -r _ client status gateway endpoint ip connected source <<<"$record"
    # Previous remotely deployed engines emitted Created in this field.
    # Never present their timestamp as a VPN address during rolling upgrades.
    if [[ "$ip" != - && ! "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        ip=-
    fi
    printf '%-24s %-10s %-22s %-28s %-10s %-20s %s\n' \
        "$client" "$status" "$gateway" "$endpoint" "$connected" "$ip" "$source"
}

list_remote_auto_records() {
    # $1 is inventory-gateways or inventory-clients. Emit machine-readable
    # records for automatic-remote apps configured on this local host. A read
    # failure is represented as a WARN record so list remains useful offline.
    local operation=$1 dir app alias owner key output
    declare -A seen=()
    shopt -s nullglob
    for dir in "$BASE_DIR"/*; do
        [[ -d "$dir" ]] || continue
        app=$(basename "$dir")
        [[ -f "$(cfg_file "$app")" ]] || continue
        load_cfg "$app"
        [[ "${REMOTE_MODE:-}" == auto ]] || continue
        alias=${REMOTE_ALIAS:-}
        owner=${REMOTE_OWNER_ID:-}
        [[ -n "$alias" && -n "$owner" ]] || continue
        key="$alias|$owner"
        [[ -z "${seen[$key]+x}" ]] || continue
        seen[$key]=1
        if output=$(remote_auto_command "$alias" "$operation" "$owner" 2>/dev/null); then
            while IFS= read -r record; do
                [[ -n "$record" ]] || continue
                # Replace the generic remote source with the local app name;
                # this is the association users know on the client machine.
                if [[ "$record" == GATEWAY\|* ]]; then
                    record=${record%|remote}"|remote:$app"
                elif [[ "$record" == CLIENT\|* ]]; then
                    record=${record%|remote}"|remote:$app"
                fi
                printf '%s\n' "$record"
            done <<<"$output"
        else
            printf 'WARN|%s|%s\n' "$app" "$operation"
        fi
    done
    shopt -u nullglob
}

list_gateways_header() {
    printf '%-22s %-9s %-8s %-20s %-28s %-11s %-9s %s\n' \
        'Gateway' 'Status' 'Type' 'Via' 'Endpoint' 'Clients A/R' 'Connected' 'Source'
    printf '%-22s %-9s %-8s %-20s %-28s %-11s %-9s %s\n' \
        '----------------------' '---------' '--------' '--------------------' \
        '----------------------------' '-----------' '---------' '----------------'
}

list_external_clients_header() {
    printf '%-24s %-10s %-22s %-28s %-10s %-20s %s\n' \
        'Client' 'Status' 'Gateway' 'Endpoint' 'Connected' 'IP' 'Source'
    printf '%-24s %-10s %-22s %-28s %-10s %-20s %s\n' \
        '------------------------' '----------' '----------------------' \
        '----------------------------' '----------' '--------------------' '----------------'
}

list_gateways_overview() {
    require_root
    local dir gateway record found=0 app operation quiet_empty=off local_only=off opt
    for opt in "$@"; do
        case "$opt" in
            --quiet-empty) quiet_empty=on ;;
            --local-only) local_only=on ;;
            *) die "Unknown gateway inventory option '$opt'." ;;
        esac
    done

    shopt -s nullglob
    for dir in "$GATEWAY_BASE_DIR"/*; do
        [[ -f "$dir/gateway.cfg" ]] || continue
        gateway=$(basename "$dir")
        record=$(gateway_inventory_record "$gateway" local)
        if (( ! found )); then
            list_gateways_header
            found=1
        fi
        list_gateway_record_print "$record"
    done
    shopt -u nullglob

    if [[ "$local_only" == off ]]; then
        while IFS= read -r record; do
            [[ -n "$record" ]] || continue
            if (( ! found )); then
                list_gateways_header
                found=1
            fi
            if [[ "$record" == WARN\|* ]]; then
                IFS='|' read -r _ app operation <<<"$record"
                printf '%-22s %-9s %-8s %-20s %-28s %-11s %-9s %s\n' \
                    '-' 'offline' '-' '-' '-' '-' '-' "remote:$app"
                continue
            fi
            list_gateway_record_print "$record"
        done < <(list_remote_auto_records inventory-gateways)
    fi

    if (( ! found )) && [[ "$quiet_empty" == off ]]; then
        log 'No managed gateways configured.'
    fi
}

list_external_clients_overview() {
    require_root
    local dir gateway record found=0 app operation

    shopt -s nullglob
    for dir in "$GATEWAY_BASE_DIR"/*; do
        [[ -f "$dir/gateway.cfg" ]] || continue
        gateway=$(basename "$dir")
        while IFS= read -r record; do
            [[ -n "$record" ]] || continue
            if (( ! found )); then
                list_external_clients_header
                found=1
            fi
            list_client_record_print "$record"
        done < <(gateway_external_client_records "$gateway" local)
    done
    shopt -u nullglob

    while IFS= read -r record; do
        [[ -n "$record" ]] || continue
        if (( ! found )); then
            list_external_clients_header
            found=1
        fi
        if [[ "$record" == WARN\|* ]]; then
            IFS='|' read -r _ app operation <<<"$record"
            printf '%-24s %-10s %-22s %-28s %-10s %-20s %s\n' \
                '-' 'offline' '-' '-' '-' '-' "remote:$app"
            continue
        fi
        list_client_record_print "$record"
    done < <(list_remote_auto_records inventory-clients)

    if (( ! found )) && [[ "${1:-}" != --quiet-empty ]]; then
        log 'No external gateway clients configured.'
    fi
}

# A single managed-object inventory: a namespace VPN client and a managed
# OpenVPN server/gateway are all nns-app apps, distinguished by Type. Exported
# client credentials are *not* apps and live in a separate inventory.
list_instance_header() {
    printf '%-20s %-18s %-9s %-13s %-42s %s\n' \
        'Name' 'Type' 'Status' 'Via' 'Endpoint / Online' 'Source'
    printf '%-20s %-18s %-9s %-13s %-42s %s\n' \
        '--------------------' '------------------' '---------' '-------------' \
        '------------------------------------------' '----------'
}

list_local_instance_records() {
    local dir app profile vpn_type status via local_ip external online
    local gateway record kind state endpoint active revoked connected source app_type
    local -A probe_kind=() probe_pid=() probe_file=()
    local -a probe_apps=()
    local out='' papp val ns tmpf
    shopt -s nullglob
    for dir in "$BASE_DIR"/*; do
        [[ -d "$dir" ]] || continue
        app=${dir##*/}
        [[ -f "$(cfg_file "$app")" ]] || continue
        load_cfg "$app"
        profile=${DEFAULT_PROFILE:-none}
        vpn_type=$(vpn_type_for_app "$app" 2>/dev/null || true)
        if [[ "$vpn_type" == inherit ]]; then
            profile=inherited
        else
            profile=${profile%.ovpn}
            profile=${profile%.conf}
            profile=${profile%.oc}
        fi
        case "$vpn_type" in
            openvpn) app_type=vpn-client/ovpn ;;
            wireguard) app_type=vpn-client/wg ;;
            amneziawg) app_type=vpn-client/awg ;;
            anyconnect) app_type=vpn-client/oc ;;
            inherit) app_type=vpn-client/inherit ;;
            *) app_type=vpn-client ;;
        esac
        status=stopped
        via=$(effective_via_for_app "$app" __default__)
        online="$profile | -"
        if app_is_started "$app"; then
            status=started
            via=$(runtime_via_for_app "$app")
            if [[ "$via" != host ]] && ! app_is_started "$via"; then
                via="${via}!"
            fi
            local_ip=$(vpn_local_ipv4 "$app" 2>/dev/null || true)
            [[ -n "$local_ip" ]] || local_ip=-
            if app_split_tunnel "$app"; then
                # Resolved in the probe pass; the row carries a token so the
                # slow checks never delay rendering of the rest.
                online="$profile | $local_ip -> @EXTERNAL:$app@"
                probe_kind[$app]=split
                probe_apps+=("$app")
            elif vpn_route_ready "$app"; then
                online="$profile | $local_ip -> @EXTERNAL:$app@"
                probe_kind[$app]=full
                ns=$(cfg_read_value "$app" NS_NAME 2>/dev/null || true)
                tmpf=$(mktemp)
                probe_file[$app]=$tmpf
                ( ip netns exec "$ns" curl -4fsS \
                    --connect-timeout 2 --max-time 4 "$EXTERNAL_IP_URL" \
                    >"$tmpf" 2>/dev/null ) &
                probe_pid[$app]=$!
                probe_apps+=("$app")
            else
                online="$profile | $local_ip -> offline"
            fi
        fi
        out+="$app|$app_type|$status|$via|$online|local"$'\n'
    done

    # Resolve the connectivity probes. Full-tunnel probes already run in
    # parallel in the background, so N apps cost ~6s total, not 6s each;
    # announce the pause instead of leaving the CLI looking hung.
    if (( ${#probe_apps[@]} )); then
        printf 'Checking tunnel connectivity of running apps (a few seconds)…\n' >&2
        for papp in "${probe_apps[@]}"; do
            case "${probe_kind[$papp]}" in
                split)
                    if wait_online "$papp" 1; then
                        val='split routes ready'
                    else
                        val='split route not ready'
                    fi
                    ;;
                full)
                    wait "${probe_pid[$papp]}" 2>/dev/null || true
                    val=$(cat "${probe_file[$papp]}" 2>/dev/null || true)
                    rm -f "${probe_file[$papp]}"
                    [[ -n "$val" ]] || val=offline
                    ;;
            esac
            out=${out//"@EXTERNAL:$papp@"/"$val"}
        done
    fi

    for dir in "$GATEWAY_BASE_DIR"/*; do
        [[ -f "$dir/gateway.cfg" ]] || continue
        gateway=${dir##*/}
        record=$(gateway_inventory_record "$gateway" local)
        IFS='|' read -r _ gateway kind state via endpoint active revoked connected source <<<"$record"
        if [[ "$(gateway_cfg_value "$gateway" GATEWAY_BACKEND)" == amneziawg ]]; then
            app_type=amneziawg-server
        elif [[ "$via" == host ]]; then
            app_type=openvpn-server
        else
            app_type=openvpn-gateway
        fi
        out+="$gateway|$app_type|$state|$via|$endpoint|local"$'\n'
    done
    shopt -u nullglob
    printf '%s' "$out"
}

list_instance_record_print() {
    local row=$1 app type status via info source
    IFS='|' read -r app type status via info source <<<"$row"
    printf '%-20s %-18s %-9s %-13s %-42s %s\n' \
        "$app" "$type" "$status" "$via" "$info" "$source"
}

list_inventory_objects() {
    require_root
    local view=$1 record emitted=0 rows='' gateway kind state via endpoint active revoked connected source
    # Collect records before printing the header so an empty inventory stays
    # a single line, rather than rendering empty tables.
    rows=$(list_local_instance_records)
    if [[ "$view" == all ]]; then
        while IFS= read -r record; do
            [[ -n "$record" ]] || continue
            if [[ "$record" == WARN\|* ]]; then
                IFS='|' read -r _ gateway _ <<<"$record"
                rows+="${rows:+$'\n'}$gateway|remote-gateway|offline|-|-|remote:$gateway"
            else
                IFS='|' read -r _ gateway kind state via endpoint active revoked connected source <<<"$record"
                rows+="${rows:+$'\n'}$gateway|remote-gateway|$state|$via|$endpoint|$source"
            fi
        done < <(list_remote_auto_records inventory-gateways)
    fi
    if [[ -n "$rows" ]]; then
        printf 'Apps:\n'
        list_instance_header
        while IFS= read -r record; do
            [[ -n "$record" ]] || continue
            list_instance_record_print "$record"
        done <<<"$rows"
        emitted=1
    fi
    if [[ "$view" == all ]]; then
        rows=$(list_external_clients_overview --quiet-empty)
        if [[ -n "$rows" ]]; then
            (( ! emitted )) || printf '\n'
            printf 'Exported clients:\n%s\n' "$rows"
            emitted=1
        fi
    fi
    if (( ! emitted )); then
        if [[ "$view" == managed ]]; then
            log 'No apps configured.'
        else
            log 'No apps or exported clients configured.'
        fi
    fi
}

list_managed_objects() { list_inventory_objects managed; }
list_all_objects() { list_inventory_objects all; }
