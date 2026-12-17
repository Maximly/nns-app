#!/usr/bin/env bash
# Unit tests for the OpenVPN endpoint-rotation heuristic in `nns-app status`:
# a persistently silent endpoint whose host still answers ping is escalated to
# Health UNREACHABLE with a "download a fresh profile" hint, while transient
# failures and path outages keep the plain diagnosis.
set -Eeuo pipefail
IFS=$'\n\t'
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export NNS_APP_SOURCE_ONLY=1 NNS_APP_LOCK_DIR="$TMP/locks"
# shellcheck source=/dev/null
source "$ROOT/install_linux"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

cat >"$TMP/rotated.log" <<'EOF_ROTATED'
UDPv4 link remote: [AF_INET]185.224.3.69:50148
TLS Error: TLS key negotiation failed to occur within 60 seconds (check your network connectivity)
TLS Error: TLS handshake failed
SIGUSR1[soft,tls-error] received, process restarting
EOF_ROTATED

cat >"$TMP/healthy.log" <<'EOF_HEALTHY'
Initialization Sequence Completed
EOF_HEALTHY

# Endpoint host alive + watchdog exhausted -> rotation hint with the app name.
(
    ping() { printf '%s\n' "$*" >>"$TMP/ping.log"; return 0; }
    out=$(openvpn_endpoint_rotation_diagnosis \
        "$TMP/rotated.log" cooldown 7 3 hidemy "185.224.3.69|50148|udp")
    grep -Fq 'nns-app add hidemy' <<<"$out" || fail 'rotation hint missing the add command'
    grep -Fq '185.224.3.69' <<<"$out" || fail 'rotation hint missing the endpoint host'
)
grep -Fq '185.224.3.69' "$TMP/ping.log" || fail 'ping was not probed with the endpoint IP'

# Failures reaching the limit without cooldown also escalate.
(
    ping() { return 0; }
    out=$(openvpn_endpoint_rotation_diagnosis \
        "$TMP/rotated.log" restarted 3 3 hidemy "185.224.3.69|50148|udp")
    [[ -n "$out" ]] || fail 'failures-at-limit did not escalate'
)

# Watchdog not yet exhausted: even a dead endpoint must keep the plain text.
(
    ping() { return 0; }
    out=$(openvpn_endpoint_rotation_diagnosis \
        "$TMP/rotated.log" restarted 1 3 hidemy "185.224.3.69|50148|udp")
    [[ -z "$out" ]] || fail 'flagged before watchdog exhaustion'
)

# Endpoint host silent too: a path outage must not be mislabeled as rotation.
(
    ping() { return 1; }
    out=$(openvpn_endpoint_rotation_diagnosis \
        "$TMP/rotated.log" cooldown 7 3 hidemy "185.224.3.69|50148|udp")
    [[ -z "$out" ]] || fail 'path outage mislabeled as rotation'
)

# A completed handshake must never escalate, whatever the watchdog state.
(
    ping() { return 0; }
    out=$(openvpn_endpoint_rotation_diagnosis \
        "$TMP/healthy.log" cooldown 7 3 hidemy "185.224.3.69|50148|udp")
    [[ -z "$out" ]] || fail 'healthy log escalated'
)

# Hostname endpoints are resolved before probing.
(
    ping() { printf '%s\n' "$*" >>"$TMP/ping-host.log"; return 0; }
    getent() { printf '203.0.113.9 STREAM vpn.example\n'; }
    out=$(openvpn_endpoint_rotation_diagnosis \
        "$TMP/rotated.log" cooldown 7 3 hidemy "vpn.example|50148|udp")
    [[ -n "$out" ]] || fail 'hostname endpoint not escalated'
)
grep -Fq '203.0.113.9' "$TMP/ping-host.log" || fail 'ping did not use the resolved address'

echo "endpoint-rotation status tests passed"
