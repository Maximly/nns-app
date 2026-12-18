#!/usr/bin/env bash
# Web gateway clients: --access web lifecycle, .nnsweb export, data-plane
# plumbing, and a live HTTPS CONNECT bridge smoke test.
set -Eeuo pipefail
IFS=$'\n\t'
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TEST_TMP=$(mktemp -d)
trap cleanup EXIT
cleanup() {
    [[ -z "${BRIDGE_PID:-}" ]] || kill "$BRIDGE_PID" 2>/dev/null || true
    [[ -z "${HTTP_PID:-}" ]] || kill "$HTTP_PID" 2>/dev/null || true
    rm -rf "$TEST_TMP"
}
export NNS_APP_SOURCE_ONLY=1
source "$ROOT/install_linux"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { :; }
warn() { :; }
require_root() { :; }
reexec_as_root_if_needed() { :; }
acquire_lock() { :; }
release_lock() { :; }
gateway_dir() { printf '%s/gateways/%s\n' "$TEST_TMP" "$1"; }
gateway_cfg_file() { printf '%s/gateways/%s/gateway.cfg\n' "$TEST_TMP" "$1"; }
gateway_clients_dir() { printf '%s/gateways/%s/clients\n' "$TEST_TMP" "$1"; }
gateway_client_dir() { printf '%s/gateways/%s/clients/%s\n' "$TEST_TMP" "$1" "$2"; }
gateway_runtime_file() { printf '%s/runtime/gateways/%s/runtime.env\n' "$TEST_TMP" "$1"; }
gateway_runtime_dir() { printf '%s/runtime/gateways/%s\n' "$TEST_TMP" "$1"; }
load_gateway_cfg() {
    reset_gateway_cfg_vars
    # shellcheck disable=SC1090
    source "$(gateway_cfg_file "$1")"
}
gateway_client_load() {
    local path
    path="$(gateway_client_dir "$1" "$2")/client.cfg"
    [[ -f "$path" ]] || die "Missing client '$2'."
    reset_gateway_client_vars
    # shellcheck disable=SC1090
    source "$path"
}
gateway_client_live_records() { return 0; }
gateway_write_server_config() { :; }
gateway_write_transport_config() { :; }
ufw_is_active() { return 1; }
managed_client_status_by_name() {
    gateway_client_status "${1%%/*}" "${1#*/}"
}
# Tests run unprivileged: drop owner/group handling and skip chown.
install() {
    local args=()
    while (( $# > 0 )); do
        case "$1" in
            -o|--owner|-g|--group) shift 2 ;;
            *) args+=("$1"); shift ;;
        esac
    done
    /usr/bin/install "${args[@]}"
}
chown() { :; }
# macOS readlink lacks -m.
readlink() {
    if [[ "${1:-}" == -m ]]; then
        /usr/bin/python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "${@: -1}"
    else
        command readlink "$@"
    fi
}

SYSTEMCTL_LOG="$TEST_TMP/systemctl.log"
: >"$SYSTEMCTL_LOG"
systemctl() {
    ( IFS=' '; printf 'systemctl %s\n' "$*" ) >>"$SYSTEMCTL_LOG"
    case "$1" in
        is-active) [[ "${TEST_BRIDGE_ACTIVE:-off}" == on ]] || return 1 ;;
    esac
    return 0
}

IP_LOG="$TEST_TMP/ip.log"
IPT_LOG="$TEST_TMP/ipt.log"
: >"$IP_LOG"
: >"$IPT_LOG"
ip() {
    local arg check=0
    ( IFS=' '; printf 'ip %s\n' "$*" ) >>"$IP_LOG"
    for arg in "$@"; do
        [[ "$arg" == -C ]] && check=1
    done
    if [[ "$1" == rule && "$2" == show && -f "$TEST_TMP/rule.present" ]]; then
        printf '32765:\tfrom all fwmark %s lookup %s\n' \
            "$(printf '0x%x' "$TEST_RULE_MARK")" "$TEST_RULE_TABLE"
    fi
    if [[ "$1" == rule && "$2" == del ]]; then
        rm -f "$TEST_TMP/rule.present"
    fi
    if [[ "$1" == route && "$2" == show ]]; then
        # The data-plane verify expects the policy table's default route.
        printf 'default via 10.239.0.6 dev nghcafebabe metric 10\n'
    fi
    (( check )) && return 1
    return 0
}
iptables() {
    local arg check=0
    ( IFS=' '; printf 'iptables %s\n' "$*" ) >>"$IPT_LOG"
    for arg in "$@"; do
        [[ "$arg" == -C ]] && check=1
    done
    (( check )) && return 1
    return 0
}

mkdir -p "$TEST_TMP/gateways/webgw/clients" "$TEST_TMP/gateways/viaweb/clients"
cat >"$TEST_TMP/gateways/webgw/gateway.cfg" <<'EOF'
GATEWAY_BACKEND=openvpn
TRANSPORT=direct
OPENVPN_COMPAT=modern
PUBLIC_HOST=198.51.100.40
PUBLIC_PORT=1194
LISTEN_PROTO=udp
VIA_APP=host
ROUTE_TABLE=22001
RULE_PRIORITY=12001
HOST_FWD_CHAIN=NGHdeadbeefF
EOF
cat >"$TEST_TMP/gateways/viaweb/gateway.cfg" <<'EOF'
GATEWAY_BACKEND=openvpn
TRANSPORT=direct
OPENVPN_COMPAT=modern
PUBLIC_HOST=198.51.100.41
PUBLIC_PORT=1194
LISTEN_PROTO=udp
VIA_APP=vpnapp
ROUTE_TABLE=22002
RULE_PRIORITY=12002
HOST_FWD_CHAIN=NGHcafebabeF
TRANSIT_HOST_ADDR=10.239.0.2/30
GATEWAY_VETH_NS=nviaweb0
EOF

client_cfg_value() {
    local gw=$1 client=$2 key=$3 value
    value=$(grep "^${key}=" "$(gateway_client_dir "$gw" "$client")/client.cfg" | head -n1)
    value=${value#*=}
    printf '%s\n' "${value//\"/}"
}

# --- add: token/port state, no OpenVPN certificate material ----------------
main gateway client add webgw browser --access web >/dev/null
cfg=$(gateway_client_dir webgw browser)/client.cfg
[[ -f "$cfg" ]] || fail 'web client.cfg missing'
grep -Fq 'ACCESS="web"' "$cfg" || fail 'ACCESS not recorded as web'
[[ "$(client_cfg_value webgw browser WEB_PORT)" == 45000 ]] || fail 'first web port is not 45000'
[[ "$(client_cfg_value webgw browser GENERATION)" == 1 ]] || fail 'generation not 1'
token_a=$(client_cfg_value webgw browser WEB_TOKEN)
[[ ${#token_a} == 64 ]] || fail 'web token is not 256-bit hex'
[[ ! -f "$(gateway_client_dir webgw browser)/client.crt" ]] || fail 'web client got a certificate'
[[ -f "$(gateway_dir webgw)/web/web.crt" && -f "$(gateway_dir webgw)/web/web.key" ]] ||
    fail 'gateway web certificate not generated'
if ( main gateway client add webgw browser --access web ) >/dev/null 2>&1; then
    fail 'duplicate web client accepted'
fi
main gateway client add webgw carol --access web >/dev/null
[[ "$(client_cfg_value webgw carol WEB_PORT)" == 45001 ]] || fail 'second web port is not 45001'
if ( main gateway client add webgw dave --fixed-ip ) >/dev/null 2>&1; then
    fail 'invalid fixed-ip option accepted'
fi
# add enables and starts the bridge unit automatically.
grep -Fq 'systemctl enable nns-web@webgw.browser.service' "$SYSTEMCTL_LOG" ||
    fail 'add did not enable the bridge unit'
grep -Fq 'systemctl start nns-web@webgw.browser.service' "$SYSTEMCTL_LOG" ||
    fail 'add did not start the bridge unit'
grep -Fq 'systemctl enable nns-web-check@webgw.timer' "$SYSTEMCTL_LOG" ||
    fail 'add did not enable the data-plane checker timer'
# gateway data plane bring-up re-arms enabled bridges.
restarts_before=$(grep -c 'systemctl restart nns-web@webgw.browser.service' "$SYSTEMCTL_LOG" || true)
gateway_web_units_restart webgw >/dev/null
[[ "$(grep -c 'systemctl restart nns-web@webgw.browser.service' "$SYSTEMCTL_LOG" || true)" -gt "$restarts_before" ]] ||
    fail 'gateway data plane did not re-arm the bridge'

# --- list/status show the access kind --------------------------------------
out=$(main gateway client list webgw)
grep -Fq 'Access' <<<"$out" || fail 'client list has no Access column'
grep -Fq 'browser' <<<"$out" && grep -Fq 'web' <<<"$out" || fail 'web client missing from list'
out=$(main gateway client status webgw browser)
grep -Fq 'Access:            web' <<<"$out" || fail 'status has no web access line'
grep -Fq 'Web endpoint:      198.51.100.40:45000/https' <<<"$out" || fail 'status has no web endpoint'
grep -Fq 'Bridge service:' <<<"$out" || fail 'status has no bridge service line'

# --- export: .nnsweb bundle, format/access matrix ---------------------------
main gateway client export webgw browser --format nnsweb --output "$TEST_TMP/browser.nnsweb" >/dev/null
[[ -f "$TEST_TMP/browser.nnsweb" ]] || fail 'nnsweb bundle not exported'
[[ "$(stat -f '%Lp' "$TEST_TMP/browser.nnsweb" 2>/dev/null || stat -c '%a' "$TEST_TMP/browser.nnsweb")" == 600 ]] ||
    fail 'nnsweb bundle permissions are not 0600'
python3 - "$TEST_TMP/browser.nnsweb" "$token_a" <<'PY_CHECK_BUNDLE'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
assert data["format"] == "nnsweb", data
assert data["version"] == 1, data
assert data["gateway"] == "webgw" and data["client"] == "browser", data
assert data["endpoint"]["host"] == "198.51.100.40", data
assert data["endpoint"]["port"] == 45000, data
assert data["endpoint"]["scheme"] == "https", data
assert data["auth"]["username"] == "browser", data
assert data["auth"]["token"] == sys.argv[2], data
assert "BEGIN CERTIFICATE" in data["ca"], data
print("bundle ok")
PY_CHECK_BUNDLE
if ( main gateway client export webgw browser --format ovpn --output "$TEST_TMP/x.ovpn" ) >/dev/null 2>&1; then
    fail 'web client exported as ovpn'
fi
if ( main gateway client export webgw browser --format nnslink --output "$TEST_TMP/x.nnslink" ) >/dev/null 2>&1; then
    fail 'web client exported as nnslink'
fi
if ( main gateway client export webgw browser --format nnsweb --fixed-ip --output "$TEST_TMP/x2.nnsweb" ) >/dev/null 2>&1; then
    fail 'web export accepted --fixed-ip'
fi
if ( main gateway client export webgw browser --format nnsweb --output "$TEST_TMP/browser.nnsweb" ) >/dev/null 2>&1; then
    fail 'occupied output overwritten'
fi
# auto format resolves to nnsweb for web clients.
main gateway client export webgw browser --output "$TEST_TMP/auto.nnsweb" >/dev/null
[[ -f "$TEST_TMP/auto.nnsweb" ]] || fail 'auto format did not pick nnsweb'

# --- operator-supplied certificate installation -----------------------------
op_cert="$TEST_TMP/op.crt"
op_key="$TEST_TMP/op.key"
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 2 \
    -keyout "$op_key" -out "$op_cert" -subj "/CN=198.51.100.40" 2>/dev/null
old_cert=$(shasum "$(gateway_web_dir webgw)/web.crt" | awk '{print $1}')
main gateway web cert webgw "$op_cert" "$op_key" >/dev/null
new_cert=$(shasum "$(gateway_web_dir webgw)/web.crt" | awk '{print $1}')
[[ -n "$new_cert" && "$new_cert" != "$old_cert" ]] || fail 'operator certificate not installed'
restarts_before=$(grep -c 'systemctl restart nns-web@webgw.browser.service' "$SYSTEMCTL_LOG" || true)
main gateway web cert webgw "$op_cert" "$op_key" >/dev/null
[[ "$(grep -c 'systemctl restart nns-web@webgw.browser.service' "$SYSTEMCTL_LOG" || true)" -gt "$restarts_before" ]] ||
    fail 'cert install did not restart the bridge'
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 2 \
    -keyout "$TEST_TMP/bad.key" -out "$TEST_TMP/bad.crt" -subj "/CN=x" 2>/dev/null
if ( main gateway web cert webgw "$op_cert" "$TEST_TMP/bad.key" ) >/dev/null 2>&1; then
    fail 'mismatched certificate pair accepted'
fi
if ( main gateway web cert webgw "$TEST_TMP/missing.crt" "$TEST_TMP/missing.key" ) >/dev/null 2>&1; then
    fail 'missing certificate pair accepted'
fi

# --- rotate: token replaced, generation bumped, bridge restarted ------------
TEST_BRIDGE_ACTIVE=on
main gateway client rotate webgw browser >/dev/null
TEST_BRIDGE_ACTIVE=off
token_b=$(client_cfg_value webgw browser WEB_TOKEN)
[[ -n "$token_b" && "$token_b" != "$token_a" ]] || fail 'rotate did not replace the token'
[[ "$(client_cfg_value webgw browser GENERATION)" == 2 ]] || fail 'rotate did not bump the generation'
grep -Fq 'systemctl restart nns-web@webgw.browser.service' "$SYSTEMCTL_LOG" ||
    fail 'rotate did not restart the bridge'

# --- revoke: bridge stopped, token invalidated, status revoked --------------
TEST_BRIDGE_ACTIVE=on
main gateway client revoke webgw browser >/dev/null
TEST_BRIDGE_ACTIVE=off
grep -Fq 'STATUS="revoked"' "$(gateway_client_dir webgw browser)/client.cfg" || fail 'revoke lost'
[[ -z "$(client_cfg_value webgw browser WEB_TOKEN)" ]] || fail 'revoke kept the token'
grep -Fq 'systemctl stop nns-web@webgw.browser.service' "$SYSTEMCTL_LOG" ||
    fail 'revoke did not stop the bridge'
if ( main gateway client rotate webgw browser ) >/dev/null 2>&1; then
    fail 'revoked web client rotated'
fi
if ( main gateway client export webgw browser --format nnsweb --output "$TEST_TMP/y.nnsweb" ) >/dev/null 2>&1; then
    fail 'revoked web client exported'
fi
main gateway client remove webgw browser >/dev/null
[[ ! -e "$(gateway_client_dir webgw browser)" ]] || fail 'web client files not deleted'

# --- via-upstream data plane: exact rule plumbing ---------------------------
TEST_RULE_TABLE=22002
TEST_RULE_MARK=$(( 0x6E730000 | (22002 & 0xFFFF) ))
mkdir -p "$(dirname "$(gateway_runtime_file viaweb)")"
printf 'UPSTREAM_NS_RUNTIME=ns1\nUPSTREAM_TUN_RUNTIME=tun0\n' \
    >"$(gateway_runtime_file viaweb)"
main gateway client add viaweb proxy --access web >/dev/null
web_up_exec viaweb.proxy >/dev/null
grep -Fq "ip rule add priority 12002 fwmark $TEST_RULE_MARK lookup 22002" "$IP_LOG" ||
    fail 'web egress fwmark rule not installed'
grep -Fq -- "-s 10.239.0.2 -o tun0 -j ACCEPT" "$IP_LOG" ||
    fail 'upstream accept rule not installed'
grep -Fq -- "-s 10.239.0.2 -o tun0 -j MASQUERADE" "$IP_LOG" ||
    fail 'upstream NAT rule not installed'
# Namespace rules must be source-only (the mark stays host-side).
if grep -Fq -- '-m mark --mark' "$IP_LOG"; then
    fail 'namespace rules must not require the fwmark'
fi
grep -Fq 'nns-app:gateway:viaweb:web-forward' "$IP_LOG" ||
    fail 'web forward chain not jumped'
grep -Fq 'nns-app:gateway:viaweb:web-nat' "$IP_LOG" ||
    fail 'web NAT chain not jumped'
grep -Fq 'nns-app:gateway:viaweb:web-input' "$IPT_LOG" ||
    fail 'web port not opened in host firewall'
touch "$TEST_TMP/rule.present"
web_down_exec viaweb.proxy >/dev/null
grep -Fq "ip rule del priority 12002 fwmark $TEST_RULE_MARK lookup 22002" "$IP_LOG" ||
    fail 'web egress fwmark rule not removed'
grep -Fq -- '-X NGNcafebabeFW' "$IP_LOG" || fail 'web forward chain not removed'
grep -Fq -- '-X NGNcafebabeNW' "$IP_LOG" || fail 'web NAT chain not removed'
# The periodic checker re-applies the data plane without a full rebuild.
rm -f "$TEST_TMP/rule.present"
web_check_exec viaweb >/dev/null
grep -Fq "ip rule add priority 12002 fwmark $TEST_RULE_MARK lookup 22002" "$IP_LOG" ||
    fail 'web checker did not re-apply the fwmark rule'

# --- web clients work on AmneziaWG gateways too -----------------------------
mkdir -p "$TEST_TMP/gateways/awgweb/clients"
cat >"$TEST_TMP/gateways/awgweb/gateway.cfg" <<'EOF'
GATEWAY_BACKEND=amneziawg
TRANSPORT=direct
PUBLIC_HOST=198.51.100.42
PUBLIC_PORT=51820
LISTEN_PROTO=udp
VIA_APP=host
ROUTE_TABLE=22003
RULE_PRIORITY=12003
HOST_FWD_CHAIN=NGHfeedfaceF
EOF
main gateway client add awgweb peer --access web >/dev/null
main gateway client export awgweb peer --format nnsweb --output "$TEST_TMP/awg.nnsweb" >/dev/null
[[ -f "$TEST_TMP/awg.nnsweb" ]] || fail 'nnsweb export failed on AWG gateway'
python3 - "$TEST_TMP/awg.nnsweb" <<'PY_CHECK_AWG'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
assert data["gateway"] == "awgweb" and data["client"] == "peer", data
assert data["endpoint"]["port"] == 45000, data
PY_CHECK_AWG
main client revoke awgweb peer >/dev/null
main client remove awgweb peer >/dev/null
[[ ! -e "$(gateway_client_dir awgweb peer)" ]] || fail 'AWG web client not removed'

# --- live bridge: sessions, healthz and CONNECT against a local server ------
# localgw uses PUBLIC_HOST=127.0.0.1 so the bridge's self-target endpoints
# (/healthz, /register through the proxy) are reachable in the test.
mkdir -p "$TEST_TMP/gateways/localgw/clients"
cat >"$TEST_TMP/gateways/localgw/gateway.cfg" <<'EOF'
GATEWAY_BACKEND=openvpn
TRANSPORT=direct
OPENVPN_COMPAT=modern
PUBLIC_HOST=127.0.0.1
PUBLIC_PORT=1194
LISTEN_PROTO=udp
VIA_APP=host
ROUTE_TABLE=22004
RULE_PRIORITY=12004
HOST_FWD_CHAIN=NGHabcd1234F
EOF
main gateway client add localgw browser --access web >/dev/null
token=$(client_cfg_value localgw browser WEB_TOKEN)
port=$(client_cfg_value localgw browser WEB_PORT)
mkdir -p "$(gateway_runtime_dir localgw)"
: >"$TEST_TMP/http_port"
python3 - "$TEST_TMP" \
    "$(gateway_web_dir localgw)/web.crt" "$(gateway_web_dir localgw)/web.key" \
    >"$TEST_TMP/http_port" 2>"$TEST_TMP/http.err" <<'PY_HTTP' &
import http.server
import os
import ssl
import sys
import threading
os.chdir(sys.argv[1])
with open("payload.txt", "w", encoding="utf-8") as fh:
    fh.write("nns-web-payload\n")

class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

plain = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Quiet)
tls = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Quiet)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(sys.argv[2], sys.argv[3])
tls.socket = ctx.wrap_socket(tls.socket, server_side=True)
threading.Thread(target=plain.serve_forever, daemon=True).start()
print("%d %d" % (plain.server_address[1], tls.server_address[1]), flush=True)
tls.serve_forever()
PY_HTTP
HTTP_PID=$!
for _ in $(seq 1 100); do
    [[ -s "$TEST_TMP/http_port" ]] && break
    sleep 0.1
done
http_port=$(awk '{print $1}' "$TEST_TMP/http_port")
tls_port=$(awk '{print $2}' "$TEST_TMP/http_port")
[[ "$http_port" =~ ^[0-9]+$ && "$tls_port" =~ ^[0-9]+$ ]] ||
    fail 'no local HTTP/TLS port'
# The egress canary is the local TLS server, so the end-to-end probe
# (marked connect + TLS handshake + HTTP exchange) is exercised
# deterministically without external Internet access. Fallbacks are
# disabled so the failure case below cannot accidentally hit the Internet.
# This segment covers the legacy (session) mode; the strict mode is
# exercised in a dedicated segment below.
printf 'WEB_CANARY="127.0.0.1:%s"\nWEB_CANARY_FALLBACKS=""\nWEB_CANARY_INSECURE="1"\nWEB_STRICT_AUTH="0"\n' "$tls_port" \
    >>"$(gateway_client_dir localgw browser)/client.cfg"
: >"$TEST_TMP/bridge.log"
( web_proxy_exec localgw.browser ) >"$TEST_TMP/bridge.log" 2>&1 &
BRIDGE_PID=$!
ready=off
for _ in $(seq 1 100); do
    grep -Fq 'bridge listening' "$TEST_TMP/bridge.log" && {
        ready=on
        break
    }
    sleep 0.1
done
[[ "$ready" == on ]] || { cat "$TEST_TMP/bridge.log" "$TEST_TMP/http.err"; fail 'bridge did not become ready'; }
# Fresh bridge with no activity: not connected.
if gateway_web_client_connected localgw browser 2>/dev/null; then
    fail 'web client reported connected with no bridge activity'
fi

# No credentials: the tunnel must be refused (client credential required).
if curl -fsS --max-time 15 -x "https://127.0.0.1:$port" --proxy-insecure \
    "http://127.0.0.1:$http_port/payload.txt" >/dev/null 2>&1; then
    fail 'bridge accepted a connection with no credentials'
fi
# A wrong Basic credential is refused.
if curl -fsS --max-time 15 -x "https://127.0.0.1:$port" \
    -U "browser:wrong-token" --proxy-insecure \
    "http://127.0.0.1:$http_port/payload.txt" >/dev/null 2>&1; then
    fail 'bridge accepted a wrong Basic token'
fi
# Wrong bearer token is rejected on the register endpoint.
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 --insecure --noproxy '*' \
    -X POST "https://127.0.0.1:$port/register" -H 'Authorization: Bearer wrong')
[[ "$code" == 403 ]] || { cat "$TEST_TMP/bridge.log"; fail "register with a wrong token returned $code"; }
resp_headers=$(curl -sS --max-time 15 --insecure --noproxy '*' -i -X POST \
    "https://127.0.0.1:$port/register" -H "Authorization: Bearer $token")
grep -Fq '"ok": true' <<<"$resp_headers" || fail "register failed: $resp_headers"
grep -Fqi 'access-control-allow-origin: *' <<<"$resp_headers" ||
    fail 'register response lacks CORS headers'
# CORS preflight for the extension's cross-origin endpoint calls.
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 --insecure --noproxy '*' \
    -X OPTIONS "https://127.0.0.1:$port/register" \
    -H 'Origin: chrome-extension://test' -H 'Access-Control-Request-Method: POST' \
    -H 'Access-Control-Request-Headers: authorization')
[[ "$code" == 204 ]] || fail "CORS preflight returned $code"
preflight=$(curl -sSI --max-time 15 --insecure --noproxy '*' -X OPTIONS \
    "https://127.0.0.1:$port/register" -H 'Origin: chrome-extension://test' \
    -H 'Access-Control-Request-Method: POST' -H 'Access-Control-Request-Headers: authorization')
grep -Fqi 'access-control-allow-origin: *' <<<"$preflight" || fail 'preflight lacks ACAO'
# A registered IP session authorizes the tunnel (the dialog-free browser
# flow) — the extension registers with the bundle token before enabling the
# proxy, so the tunnel needs no Proxy-Authorization header.
body=$(curl -fsS --max-time 15 -x "https://127.0.0.1:$port" --proxy-insecure \
    "http://127.0.0.1:$http_port/payload.txt")
[[ "$body" == nns-web-payload ]] || fail "session tunnel body mismatch: $body"
# The classic Basic credential authorizes tunnels.
body=$(curl -fsS --max-time 15 -x "https://127.0.0.1:$port" \
    -U "browser:$token" --proxy-insecure "http://127.0.0.1:$http_port/payload.txt")
[[ "$body" == nns-web-payload ]] || fail "basic-auth tunnel body mismatch: $body"
# Health endpoint through the proxy works on the session alone and probes
# the marked egress against the configured canary (the local HTTP server).
health=$(curl -fsS --max-time 15 -x "https://127.0.0.1:$port" --proxy-insecure \
    "http://127.0.0.1:$port/healthz")
[[ "$health" == nns-web-ok ]] || fail "healthz mismatch: $health"
# Self-target CONNECT path (--proxytunnel forces CONNECT for http targets).
health2=$(curl -fsS --max-time 15 --proxytunnel -i \
    -x "https://127.0.0.1:$port" --proxy-insecure \
    "http://127.0.0.1:$port/healthz")
grep -Fq 'nns-web-ok' <<<"$health2" || fail "self-target healthz mismatch: $health2"
grep -Fqi 'access-control-allow-origin: *' <<<"$health2" ||
    fail 'self-target healthz lacks CORS headers'
# Bridge activity is recorded, so host-side connectivity reporting works.
gateway_web_client_connected localgw browser || fail 'web client not connected after activity'
state_file=$(gateway_web_client_state_file localgw browser)
[[ -f "$state_file" ]] || fail 'bridge activity state file missing'
[[ "$(cat "$state_file")" =~ ^[0-9]+$ ]] || fail 'bridge activity state file is not an epoch'
# Egress probe must report upstream failure distinctly (502 + marker body).
kill "$BRIDGE_PID" 2>/dev/null || true
wait "$BRIDGE_PID" 2>/dev/null || true
printf 'WEB_CANARY="127.0.0.1:1"\n' >>"$(gateway_client_dir localgw browser)/client.cfg"
: >"$TEST_TMP/bridge2.log"
( web_proxy_exec localgw.browser ) >"$TEST_TMP/bridge2.log" 2>&1 &
BRIDGE_PID=$!
ready=off
for _ in $(seq 1 100); do
    grep -Fq 'bridge listening' "$TEST_TMP/bridge2.log" && { ready=on; break; }
    sleep 0.1
done
[[ "$ready" == on ]] || { cat "$TEST_TMP/bridge2.log"; fail 'second bridge did not become ready'; }
egress=$(curl -sS --max-time 20 -x "https://127.0.0.1:$port" \
    -U "browser:$token" --proxy-insecure \
    "http://127.0.0.1:$port/healthz" -w '|%{http_code}')
if ! grep -Fq 'nns-web-egress-failed|502' <<<"$egress"; then
    echo "cfg: $(grep WEB_CANARY "$(gateway_client_dir localgw browser)/client.cfg" | tr '\n' ' ')"
    echo "bridge2.log:"; cat "$TEST_TMP/bridge2.log"
    fail "egress probe did not report upstream failure: $egress"
fi
# --- strict mode (the default): per-connection credentials only ----------
kill "$BRIDGE_PID" 2>/dev/null || true
wait "$BRIDGE_PID" 2>/dev/null || true
printf 'WEB_STRICT_AUTH="1"\n' >>"$(gateway_client_dir localgw browser)/client.cfg"
: >"$TEST_TMP/bridge3.log"
( web_proxy_exec localgw.browser ) >"$TEST_TMP/bridge3.log" 2>&1 &
BRIDGE_PID=$!
ready=off
for _ in $(seq 1 100); do
    grep -Fq 'bridge listening' "$TEST_TMP/bridge3.log" && { ready=on; break; }
    sleep 0.1
done
[[ "$ready" == on ]] || { cat "$TEST_TMP/bridge3.log"; fail 'third bridge did not become ready'; }
# A registered IP session must NOT authorize tunnels in strict mode.
if curl -fsS --max-time 15 -x "https://127.0.0.1:$port" --proxy-insecure \
    "http://127.0.0.1:$http_port/payload.txt" >/dev/null 2>&1; then
    fail 'strict mode authorized a tunnel by IP session'
fi
# The Basic credential authorizes tunnels in strict mode.
strict_body=$(curl -fsS --max-time 15 -x "https://127.0.0.1:$port" \
    -U "browser:$token" --proxy-insecure "http://127.0.0.1:$http_port/payload.txt")
[[ "$strict_body" == nns-web-payload ]] || fail "strict basic tunnel mismatch: $strict_body"
# Tunneled healthz without credentials must CHALLENGE (407), so Chrome's
# onAuthRequired handler can supply credentials — never a plain 403.
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
    -x "https://127.0.0.1:$port" --proxy-insecure "http://127.0.0.1:$port/healthz")
[[ "$code" == 407 ]] || fail "strict healthz without credentials returned $code (want 407)"
# Tunneled healthz with the credential works end to end.
strict_health=$(curl -fsS --max-time 15 -x "https://127.0.0.1:$port" \
    -U "browser:$token" --proxy-insecure "http://127.0.0.1:$port/healthz")
[[ "$strict_health" == nns-web-ok ]] || fail "strict healthz mismatch: $strict_health"
kill "$BRIDGE_PID" "$HTTP_PID" 2>/dev/null || true
wait "$BRIDGE_PID" "$HTTP_PID" 2>/dev/null || true
BRIDGE_PID=; HTTP_PID=

# --- stale-unit and egress-rule regression guards ---------------------------
# A gateway restart must only (re)start bridge units of active WEB clients;
# tunnel or revoked clients must never revive stale units whose failing
# teardown churns the shared web egress rule.
gw=gwtest
mkdir -p "$(gateway_clients_dir "$gw")/webok" \
    "$(gateway_clients_dir "$gw")/webrev" \
    "$(gateway_clients_dir "$gw")/ovpnclient"
printf 'ACCESS="web"\nSTATUS="active"\n' >"$(gateway_client_dir "$gw" webok)/client.cfg"
printf 'ACCESS="web"\nSTATUS="revoked"\n' >"$(gateway_client_dir "$gw" webrev)/client.cfg"
printf 'ACCESS="openvpn"\nSTATUS="active"\n' >"$(gateway_client_dir "$gw" ovpnclient)/client.cfg"
before_lines=$(wc -l <"$SYSTEMCTL_LOG" | tr -d ' ')
gateway_web_units_restart "$gw"
delta=$(tail -n +$((before_lines + 1)) "$SYSTEMCTL_LOG")
grep -Fq 'systemctl restart nns-web@gwtest.webok.service' <<<"$delta" ||
    fail 'active web client bridge was not restarted'
grep -Fq 'ovpnclient' <<<"$delta" &&
    fail 'tunnel client revived a stale bridge unit'
grep -Fq 'webrev' <<<"$delta" &&
    fail 'revoked client revived a stale bridge unit'

# A stale bridge unit (not a web client, or revoked) must disable itself
# instead of dying in a restart loop. (No subshells here: with `set -e`,
# bash 3.2 propagates an `exit` inside `( ) || true` to the parent.)
load_gateway_cfg() { :; }
gateway_client_load() {
    ACCESS=$mode
    [[ "$mode" == revoked ]] && STATUS=revoked || STATUS=active
}
die() { return 1; }
for mode in openvpn revoked; do
    before_lines=$(wc -l <"$SYSTEMCTL_LOG" | tr -d ' ')
    web_up_exec 'hidemy-mob.alphone' 2>/dev/null || true
    delta=$(tail -n +$((before_lines + 1)) "$SYSTEMCTL_LOG")
    grep -Fq 'systemctl disable --now nns-web@hidemy-mob.alphone.service' <<<"$delta" ||
        fail "stale web unit ($mode) did not self-disable"
done
mode=web
before_lines=$(wc -l <"$SYSTEMCTL_LOG" | tr -d ' ')
web_up_exec 'hidemy-mob.alphone' 2>/dev/null || true
delta=$(tail -n +$((before_lines + 1)) "$SYSTEMCTL_LOG")
grep -Fq 'disable --now' <<<"$delta" &&
    fail 'active web client bridge self-disabled'

# The web egress check must notice a missing policy rule or a missing
# upstream-ns web chain, and stay silent when everything is present.
# A fake `ip` in PATH responds to the exact probes the function issues.
mkdir -p "$(dirname "$(gateway_runtime_file "$gw")")" "$TEST_TMP/bin"
printf 'UPSTREAM_NS_RUNTIME=nns-x\n' >"$(gateway_runtime_file "$gw")"
cat >"$TEST_TMP/bin/ip" <<'EOF_FAKE_IP'
#!/bin/bash
case "$*" in
    *'route show table'*) echo 'default via 10.0.0.1 dev veth0 metric 10' ;;
    *'rule show'*)
        if [[ "${RULE_PRESENT:-1}" == 1 ]]; then
            printf '12001:\tfrom all fwmark 0x6e7355f1 lookup 22001\n'
        fi ;;
    *'netns exec'*)
        if [[ "${CHAIN_PRESENT:-1}" == 1 ]]; then
            echo '-N NGNabcFW'
            exit 0
        fi
        exit 1 ;;
    *) exit 0 ;;
esac
EOF_FAKE_IP
chmod +x "$TEST_TMP/bin/ip"
(
    export PATH="$TEST_TMP/bin:$PATH"
    export ROUTE_TABLE=22001 HOST_FWD_CHAIN=NGHabcF
    export RULE_PRESENT=1 CHAIN_PRESENT=1
    unset -f ip
    gateway_web_egress_rules_missing "$gw" &&
        fail 'healthy web egress reported missing'
    export RULE_PRESENT=0
    gateway_web_egress_rules_missing "$gw" ||
        fail 'missing policy rule not detected'
    export RULE_PRESENT=1 CHAIN_PRESENT=0
    gateway_web_egress_rules_missing "$gw" ||
        fail 'missing upstream-ns web chain not detected'
)

printf 'Web gateway client lifecycle and bridge tests passed.\n'
