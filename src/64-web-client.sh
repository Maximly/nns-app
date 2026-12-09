# nns-app source module: web (browser) gateway clients and their HTTPS bridge.
#
# A web client never connects to the gateway's OpenVPN/AmneziaWG server. The
# browser authenticates to a per-client HTTPS CONNECT bridge running on the
# gateway host; the bridge egresses through the gateway's own uplink (the host
# exit, or the gateway's VIA_APP tunnel for VPN-backed gateways). Credentials
# are a per-client bearer token issued at add time and shipped in the exported
# .nnsweb bundle instead of an OpenVPN certificate.

gateway_web_dir() {
    printf '%s/web\n' "$(gateway_dir "$1")"
}

# Web bridges listen on per-client ports allocated from a fixed range.
gateway_web_port_base() { printf '45000\n'; }

gateway_web_port_in_use() {
    local gateway=$1 port=$2 file candidate
    shopt -s nullglob
    for file in "$(gateway_clients_dir "$gateway")"/*/client.cfg; do
        candidate=$(awk -F= '/^WEB_PORT=/{gsub(/"/, "", $2); print $2; exit}' "$file" 2>/dev/null || true)
        [[ "$candidate" == "$port" ]] && return 0
    done
    shopt -u nullglob
    return 1
}

gateway_web_port_allocate() {
    local gateway=$1 port
    for ((port = $(gateway_web_port_base); port < $(gateway_web_port_base) + 1000; port++)); do
        gateway_web_port_in_use "$gateway" "$port" || {
            printf '%s\n' "$port"
            return 0
        }
    done
    die "No free web client port remains in the $(gateway_web_port_base)-$(( $(gateway_web_port_base) + 999 )) range."
}

# The web bridge certificate is gateway-scoped, not client-scoped. A missing
# pair is generated self-signed; an operator may replace web.crt/web.key with
# a publicly trusted pair (e.g. Let's Encrypt) without touching client state.
gateway_web_cert_ensure() {
    local gateway=$1 dir cert key tmp rc=0 san
    dir=$(gateway_web_dir "$gateway")
    cert="$dir/web.crt"
    key="$dir/web.key"
    if [[ -f "$cert" && -f "$key" ]]; then
        openssl x509 -in "$cert" -noout >/dev/null 2>&1 ||
            die "Web bridge certificate is invalid: $cert"
        openssl pkey -in "$key" -noout >/dev/null 2>&1 ||
            die "Web bridge private key is invalid: $key"
        return 0
    fi
    install -d -o root -g root -m 0750 "$dir" || rc=1
    san="DNS:${PUBLIC_HOST}"
    [[ "${PUBLIC_HOST}" =~ ^[0-9.]+$ ]] && san="IP:${PUBLIC_HOST}"
    tmp=$(mktemp) || rc=1
    if (( rc == 0 )); then
        {
            printf '[req]\ndistinguished_name=dn\nx509_extensions=v3\nprompt=no\n'
            printf '[dn]\nCN=%s\n' "${PUBLIC_HOST}"
            printf '[v3]\nsubjectAltName=%s\n' "$san"
        } >"$tmp" || rc=1
    fi
    if (( rc == 0 )); then
        openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 825 \
            -keyout "$key" -out "$cert" -config "$tmp" >/dev/null 2>&1 || rc=1
    fi
    rm -f "$tmp"
    if (( rc != 0 )); then
        rm -f "$cert" "$key"
        die "Failed to generate the web bridge certificate for gateway '$gateway'."
    fi
    chown root:root "$cert" "$key" || rc=1
    chmod 0644 "$cert" || rc=1
    chmod 0600 "$key" || rc=1
    (( rc == 0 )) || die "Failed to secure the web bridge certificate for gateway '$gateway'."
    log "Generated a self-signed web bridge certificate for gateway '$gateway'."
}

gateway_web_cert_self_signed() {
    local cert=$1 subject issuer
    subject=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null | sed 's/^subject=//')
    issuer=$(openssl x509 -in "$cert" -noout -issuer 2>/dev/null | sed 's/^issuer=//')
    [[ -n "$subject" && "$subject" == "$issuer" ]]
}

gateway_web_client_add() {
    require_root
    local gateway=$1 client=$2 staging final port token rc=0
    validate_gateway_name "$gateway"
    validate_gateway_client_name "$client"
    acquire_lock "gateway-$gateway"
    load_gateway_cfg "$gateway"
    final=$(gateway_client_dir "$gateway" "$client")
    if [[ -e "$final" ]]; then
        release_lock "gateway-$gateway"
        die "Gateway client '$client' already exists."
    fi

    gateway_web_cert_ensure "$gateway" || rc=1
    (( rc == 0 )) && port=$(gateway_web_port_allocate "$gateway") || rc=1
    (( rc == 0 )) && token=$(openssl rand -hex 32) || rc=1
    [[ -n "$token" ]] || rc=1
    staging=$(mktemp -d "$(gateway_clients_dir "$gateway")/.${client}.web.XXXXXX")

    if (( rc == 0 )); then
        cat >"$staging/client.cfg" <<CLIENT_CFG_EOF || rc=1
CLIENT_NAME="$client"
STATUS="active"
ACCESS="web"
WEB_PORT="$port"
WEB_TOKEN="$token"
CERT_SERIAL=""
CLOAK_UID=""
FIXED_IP=""
ROUTE_MODE="full"
CREATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
GENERATION="1"
CLIENT_CFG_EOF
    fi

    if (( rc == 0 )); then
        chown -R root:root "$staging" || rc=1
        chmod 0700 "$staging" || rc=1
        chmod 0600 "$staging/client.cfg" || rc=1
    fi
    if (( rc == 0 )); then
        mv "$staging" "$final" || rc=1
    fi

    if (( rc != 0 )); then
        rm -rf "$staging"
        release_lock "gateway-$gateway"
        die "Failed to issue web client '$client'; no client was installed."
    fi

    release_lock "gateway-$gateway"
    log "Added web client '$client' to gateway '$gateway' (port $port)."
    log "Export it with:"
    log "  sudo nns-app gateway client export $gateway $client --format nnsweb --output ~/$gateway-$client.nnsweb"
    log "Start the browser bridge with:"
    log "  sudo nns-app gateway web start $gateway $client"
}

# The .nnsweb bundle is plain JSON (0600, like exported OpenVPN profiles which
# contain private keys). The bundled CA certificate is the bridge certificate
# itself, so non-browser clients can pin it even when self-signed.
gateway_web_client_export() {
    local gateway=$1 client=$2 output=$3 cert
    validate_gateway_name "$gateway"
    validate_gateway_client_name "$client"
    load_gateway_cfg "$gateway"
    gateway_client_load "$gateway" "$client"
    [[ "${ACCESS:-openvpn}" == web ]] ||
        die "Client '$client' is not a web client."
    [[ "${STATUS:-}" == active ]] ||
        die "Client '$client' is revoked and cannot be exported."
    [[ -n "${WEB_PORT:-}" && -n "${WEB_TOKEN:-}" ]] ||
        die "Client '$client' has no web credentials; rotate it."
    cert="$(gateway_web_dir "$gateway")/web.crt"
    [[ -f "$cert" ]] ||
        die "Web bridge certificate is missing for gateway '$gateway'; repair the gateway."
    python3 - "$output" "$gateway" "$client" "${PUBLIC_HOST:-}" "$WEB_PORT" \
        "${GENERATION:-1}" "$WEB_TOKEN" "$cert" <<'PY_NNS_WEB_BUNDLE'
import json
import os
import pathlib
import sys

out, gateway, client, host, port, generation, token, cert = sys.argv[1:]
data = {
    "format": "nnsweb",
    "version": 1,
    "gateway": gateway,
    "client": client,
    "generation": int(generation),
    "endpoint": {"host": host, "port": int(port), "scheme": "https"},
    "auth": {"username": client, "token": token},
    "ca": pathlib.Path(cert).read_text(encoding="utf-8"),
}
payload = json.dumps(data, indent=2, sort_keys=True) + "\n"
if out == "-":
    sys.stdout.write(payload)
else:
    path = pathlib.Path(out)
    path.write_text(payload, encoding="utf-8")
    os.chmod(out, 0o600)
PY_NNS_WEB_BUNDLE
    if gateway_web_cert_self_signed "$cert"; then
        warn "The web bridge certificate is self-signed; browsers will reject it."
        warn "Install a publicly trusted certificate pair at $(gateway_web_dir "$gateway")/web.crt"
        warn "(and web.key), then restart the bridge."
    fi
    [[ "$output" == - ]] || log "Exported web client '$client' from gateway '$gateway' as nnsweb."
}

gateway_web_client_rotate() {
    require_root
    local gateway=$1 client=$2 token generation cfg tmp restart=no
    validate_gateway_name "$gateway"
    validate_gateway_client_name "$client"
    acquire_lock "gateway-$gateway"
    load_gateway_cfg "$gateway"
    gateway_client_load "$gateway" "$client"
    [[ "${ACCESS:-openvpn}" == web ]] ||
        die "Client '$client' is not a web client."
    [[ "${STATUS:-}" == active ]] ||
        die "Client '$client' is revoked and cannot be rotated."
    token=$(openssl rand -hex 32) || {
        release_lock "gateway-$gateway"
        die "Failed to generate a replacement web token."
    }
    generation=$(( ${GENERATION:-1} + 1 ))
    cfg=$(gateway_client_dir "$gateway" "$client")/client.cfg
    tmp=$(mktemp)
    awk -v token="$token" -v generation="$generation" '
        /^WEB_TOKEN=/ { print "WEB_TOKEN=\"" token "\""; done_t=1; next }
        /^GENERATION=/ { print "GENERATION=\"" generation "\""; done_g=1; next }
        { print }
        END {
            if (!done_t) print "WEB_TOKEN=\"" token "\""
            if (!done_g) print "GENERATION=\"" generation "\""
        }
    ' "$cfg" >"$tmp"
    install -o root -g root -m 0600 "$tmp" "$cfg"
    rm -f "$tmp"
    systemctl is-active --quiet "nns-web@${gateway}.${client}.service" && restart=yes
    release_lock "gateway-$gateway"
    if [[ "$restart" == yes ]]; then
        systemctl restart "nns-web@${gateway}.${client}.service" ||
            warn "Client '$client' was rotated, but its web bridge failed to restart."
    fi
    log "Rotated web client '$client' on gateway '$gateway' to generation $generation."
}

gateway_web_client_revoke() {
    require_root
    local gateway=$1 client=$2 unit cfg tmp revoked_at
    validate_gateway_name "$gateway"
    validate_gateway_client_name "$client"
    acquire_lock "gateway-$gateway"
    load_gateway_cfg "$gateway"
    gateway_client_load "$gateway" "$client"
    [[ "${ACCESS:-openvpn}" == web ]] ||
        die "Client '$client' is not a web client."
    [[ "${STATUS:-}" == active ]] ||
        die "Client '$client' is already revoked."
    unit="nns-web@${gateway}.${client}.service"
    if systemctl is-active --quiet "$unit"; then
        systemctl stop "$unit" ||
            warn "Could not stop the web bridge for '$client'; host firewall rules may remain."
    fi
    systemctl disable "$unit" >/dev/null 2>&1 || true
    revoked_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    cfg=$(gateway_client_dir "$gateway" "$client")/client.cfg
    tmp=$(mktemp)
    awk -v revoked_at="$revoked_at" '
        /^STATUS=/ { print "STATUS=\"revoked\""; found_status=1; next }
        /^REVOKED_AT=/ { next }
        /^WEB_TOKEN=/ { print "WEB_TOKEN=\"\""; found_token=1; next }
        { print }
        END {
            if (!found_status) print "STATUS=\"revoked\""
            if (!found_token) print "WEB_TOKEN=\"\""
            print "REVOKED_AT=\"" revoked_at "\""
        }
    ' "$cfg" >"$tmp"
    install -o root -g root -m 0600 "$tmp" "$cfg"
    rm -f "$tmp"
    release_lock "gateway-$gateway"
    log "Revoked web client '$client' on gateway '$gateway'; bridge stopped and token invalidated."
}

gateway_web_client_start() {
    require_root
    local gateway=$1 client=$2 unit
    validate_gateway_name "$gateway"
    validate_gateway_client_name "$client"
    acquire_lock "gateway-$gateway" shared
    load_gateway_cfg "$gateway"
    gateway_client_load "$gateway" "$client"
    [[ "${ACCESS:-openvpn}" == web ]] ||
        die "Client '$client' is not a web client."
    [[ "${STATUS:-}" == active ]] ||
        die "Client '$client' is revoked and cannot be started."
    [[ -n "${WEB_PORT:-}" && -n "${WEB_TOKEN:-}" ]] ||
        die "Client '$client' has no web credentials; rotate it."
    gateway_web_cert_ensure "$gateway" || {
        release_lock "gateway-$gateway"
        die "Web bridge certificate is unavailable for gateway '$gateway'."
    }
    release_lock "gateway-$gateway"
    unit="nns-web@${gateway}.${client}.service"
    systemctl enable --now "$unit" >/dev/null 2>&1 ||
        die "Failed to start the web bridge for '$client'. Check: systemctl status $unit"
    log "Web bridge for '$client' is starting on ${PUBLIC_HOST}:${WEB_PORT}/tcp."
    log "Import the exported .nnsweb bundle into the browser extension and connect."
}

gateway_web_client_stop() {
    require_root
    local gateway=$1 client=$2 unit
    validate_gateway_name "$gateway"
    validate_gateway_client_name "$client"
    unit="nns-web@${gateway}.${client}.service"
    systemctl stop "$unit" ||
        warn "Could not stop the web bridge for '$client' on gateway '$gateway'."
    systemctl disable "$unit" >/dev/null 2>&1 || true
    log "Stopped the web bridge for '$client' on gateway '$gateway'."
}

gateway_web_client_status() {
    require_root
    local gateway=$1 client=$2 unit state
    validate_gateway_name "$gateway"
    validate_gateway_client_name "$client"
    acquire_lock "gateway-$gateway" shared
    load_gateway_cfg "$gateway"
    gateway_client_load "$gateway" "$client"
    [[ "${ACCESS:-openvpn}" == web ]] ||
        die "Client '$client' is not a web client."
    unit="nns-web@${gateway}.${client}.service"
    state=$(systemctl is-active "$unit" 2>/dev/null || true)
    [[ -n "$state" ]] || state=unknown
    printf 'Client:            %s\nGateway:           %s\nAccess:            web\n' \
        "$client" "$gateway"
    printf 'Status:            %s\nBridge service:    %s\n' \
        "${STATUS:-unknown}" "$state"
    printf 'Web endpoint:      %s:%s/https\n' \
        "${PUBLIC_HOST:-unknown}" "${WEB_PORT:--}"
    printf 'Generation:        %s\nToken:             %s\n' \
        "${GENERATION:-1}" "$([[ -n "${WEB_TOKEN:-}" ]] && echo present || echo revoked)"
    release_lock "gateway-$gateway"
}

# Data-plane helpers. The bridge marks its own egress sockets (SO_MARK), so no
# host-side iptables mark rules are needed: an fwmark policy rule sends marked
# packets into the gateway's existing ROUTE_TABLE, and the upstream namespace
# accepts/NATs only traffic carrying the per-gateway mark. For host-exit
# gateways the bridge egresses through the host's own default route instead.
gateway_web_mark() {
    printf '%d\n' $(( 0x6E730000 | (ROUTE_TABLE & 0xFFFF) ))
}

gateway_web_names_hex() {
    local hex
    hex=${HOST_FWD_CHAIN#NGH}
    printf '%s\n' "${hex%F}"
}

gateway_web_data_plane_up() {
    local gateway=$1 runtime upstream_ns upstream_tun host_ip mark hex
    local web_fwd web_nat comment_fwd comment_nat
    if [[ ! -f "$(gateway_runtime_file "$gateway")" ]]; then
        gateway_up "$gateway"
    fi
    runtime=$(gateway_runtime_file "$gateway")
    [[ -f "$runtime" ]] ||
        die "Gateway '$gateway' data plane is not ready; run: sudo nns-app gateway start $gateway"
    upstream_ns=$(runtime_read_value "$runtime" UPSTREAM_NS_RUNTIME 2>/dev/null || true)
    upstream_tun=$(runtime_read_value "$runtime" UPSTREAM_TUN_RUNTIME 2>/dev/null || true)
    [[ -n "$upstream_ns" && -n "$upstream_tun" ]] ||
        die "Gateway '$gateway' upstream tunnel is not ready; start its VPN app first."
    host_ip=${TRANSIT_HOST_ADDR%/*}
    mark=$(gateway_web_mark)
    hex=$(gateway_web_names_hex)
    web_fwd="NGN${hex}FW"
    web_nat="NGN${hex}NW"
    comment_fwd="nns-app:gateway:${gateway}:web-forward"
    comment_nat="nns-app:gateway:${gateway}:web-nat"

    if ! ip rule show | grep -Fq "fwmark $(printf '0x%x' "$mark")"; then
        ip rule add priority "$RULE_PRIORITY" fwmark "$mark" lookup "$ROUTE_TABLE" ||
            die "Could not install the web egress policy rule for gateway '$gateway'."
    fi

    netns_chain_ensure "$upstream_ns" filter "$web_fwd"
    ip netns exec "$upstream_ns" iptables -w -t filter -A "$web_fwd" \
        -i "$GATEWAY_VETH_NS" -s "$host_ip" -o "$upstream_tun" \
        -m mark --mark "$mark" -j ACCEPT
    ip netns exec "$upstream_ns" iptables -w -t filter -A "$web_fwd" \
        -i "$upstream_tun" -d "$host_ip" -o "$GATEWAY_VETH_NS" \
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    ip netns exec "$upstream_ns" iptables -w -t filter -A "$web_fwd" -j RETURN
    netns_jump_add_once "$upstream_ns" filter FORWARD "$web_fwd" "$comment_fwd"

    netns_chain_ensure "$upstream_ns" nat "$web_nat"
    ip netns exec "$upstream_ns" iptables -w -t nat -A "$web_nat" \
        -s "$host_ip" -o "$upstream_tun" -m mark --mark "$mark" -j MASQUERADE
    ip netns exec "$upstream_ns" iptables -w -t nat -A "$web_nat" -j RETURN
    netns_jump_add_once "$upstream_ns" nat POSTROUTING "$web_nat" "$comment_nat"
}

gateway_web_data_plane_down() {
    local gateway=$1 runtime upstream_ns mark hex web_fwd web_nat
    local comment_fwd comment_nat
    mark=$(gateway_web_mark)
    hex=$(gateway_web_names_hex)
    web_fwd="NGN${hex}FW"
    web_nat="NGN${hex}NW"
    comment_fwd="nns-app:gateway:${gateway}:web-forward"
    comment_nat="nns-app:gateway:${gateway}:web-nat"

    while ip rule show | grep -Fq "fwmark $(printf '0x%x' "$mark")"; do
        ip rule del priority "$RULE_PRIORITY" fwmark "$mark" lookup "$ROUTE_TABLE" 2>/dev/null || break
    done

    runtime=$(gateway_runtime_file "$gateway")
    [[ -f "$runtime" ]] || return 0
    upstream_ns=$(runtime_read_value "$runtime" UPSTREAM_NS_RUNTIME 2>/dev/null || true)
    [[ -n "$upstream_ns" ]] || return 0

    netns_jump_delete_all "$upstream_ns" filter FORWARD "$web_fwd" "$comment_fwd"
    netns_jump_delete_all "$upstream_ns" nat POSTROUTING "$web_nat" "$comment_nat"
    ip netns exec "$upstream_ns" iptables -w -t filter -F "$web_fwd" 2>/dev/null || true
    ip netns exec "$upstream_ns" iptables -w -t filter -X "$web_fwd" 2>/dev/null || true
    ip netns exec "$upstream_ns" iptables -w -t nat -F "$web_nat" 2>/dev/null || true
    ip netns exec "$upstream_ns" iptables -w -t nat -X "$web_nat" 2>/dev/null || true
}

gateway_web_firewall_marker() {
    printf 'nns-app:gateway:%s:web-input\n' "$1"
}

gateway_web_firewall_up() {
    local gateway=$1 port=$2 marker
    marker=$(gateway_web_firewall_marker "$gateway")
    if iptables -w -t filter -C INPUT -p tcp --dport "$port" \
        -m comment --comment "$marker" -j ACCEPT 2>/dev/null; then
        return 0
    fi
    iptables -w -t filter -I INPUT 1 -p tcp --dport "$port" \
        -m comment --comment "$marker" -j ACCEPT ||
        die "Could not open the host firewall for web client port $port."
    if ufw_is_active; then
        warn "UFW is active; also run: sudo ufw allow $port/tcp"
    fi
}

gateway_web_firewall_down() {
    local gateway=$1 port=$2 marker
    [[ "$port" =~ ^[0-9]+$ ]] || return 0
    marker=$(gateway_web_firewall_marker "$gateway")
    while iptables -w -t filter -C INPUT -p tcp --dport "$port" \
        -m comment --comment "$marker" -j ACCEPT 2>/dev/null; do
        iptables -w -t filter -D INPUT -p tcp --dport "$port" \
            -m comment --comment "$marker" -j ACCEPT 2>/dev/null || break
    done
}

# systemd entry points: instance is "<gateway>.<client>".
web_parse_instance() {
    local instance=$1
    [[ "$instance" == *.* ]] ||
        die "Web bridge instance must be <gateway>.<client>, got '$instance'."
    WEB_INSTANCE_GATEWAY=${instance%%.*}
    WEB_INSTANCE_CLIENT=${instance#*.}
    validate_gateway_name "$WEB_INSTANCE_GATEWAY"
    validate_gateway_client_name "$WEB_INSTANCE_CLIENT"
}

web_up_exec() {
    require_root
    local instance=$1 port
    web_parse_instance "$instance"
    load_gateway_cfg "$WEB_INSTANCE_GATEWAY"
    gateway_client_load "$WEB_INSTANCE_GATEWAY" "$WEB_INSTANCE_CLIENT"
    [[ "${ACCESS:-openvpn}" == web ]] ||
        die "Client '$WEB_INSTANCE_CLIENT' is not a web client."
    [[ "${STATUS:-}" == active ]] ||
        die "Client '$WEB_INSTANCE_CLIENT' is revoked; the web bridge cannot start."
    port=${WEB_PORT:-}
    [[ "$port" =~ ^[0-9]+$ ]] ||
        die "Client '$WEB_INSTANCE_CLIENT' has no web port; rotate or re-add it."
    gateway_web_cert_ensure "$WEB_INSTANCE_GATEWAY"
    gateway_web_firewall_up "$WEB_INSTANCE_GATEWAY" "$port"
    if [[ "${VIA_APP:-host}" != host ]]; then
        gateway_web_data_plane_up "$WEB_INSTANCE_GATEWAY"
    fi
    log "Web client '$WEB_INSTANCE_CLIENT' data plane is ready on port $port/tcp."
}

web_down_exec() {
    require_root
    local instance=$1
    web_parse_instance "$instance"
    if [[ ! -f "$(gateway_cfg_file "$WEB_INSTANCE_GATEWAY")" ]]; then
        log "Gateway '$WEB_INSTANCE_GATEWAY' config is gone; web teardown skipped."
        return 0
    fi
    load_gateway_cfg "$WEB_INSTANCE_GATEWAY"
    if [[ -f "$(gateway_client_dir "$WEB_INSTANCE_GATEWAY" "$WEB_INSTANCE_CLIENT")/client.cfg" ]] &&
       gateway_client_load "$WEB_INSTANCE_GATEWAY" "$WEB_INSTANCE_CLIENT" 2>/dev/null; then
        gateway_web_firewall_down "$WEB_INSTANCE_GATEWAY" "${WEB_PORT:-}"
    fi
    if [[ "${VIA_APP:-host}" != host ]]; then
        gateway_web_data_plane_down "$WEB_INSTANCE_GATEWAY"
    fi
    log "Web client '$WEB_INSTANCE_CLIENT' teardown complete."
}

web_proxy_exec() {
    require_root
    local instance=$1 cert key mark=0
    web_parse_instance "$instance"
    load_gateway_cfg "$WEB_INSTANCE_GATEWAY"
    gateway_client_load "$WEB_INSTANCE_GATEWAY" "$WEB_INSTANCE_CLIENT"
    [[ "${ACCESS:-openvpn}" == web ]] ||
        die "Client '$WEB_INSTANCE_CLIENT' is not a web client."
    [[ "${STATUS:-}" == active ]] ||
        die "Client '$WEB_INSTANCE_CLIENT' is revoked; the web bridge cannot serve it."
    [[ "${WEB_PORT:-}" =~ ^[0-9]+$ && -n "${WEB_TOKEN:-}" ]] ||
        die "Client '$WEB_INSTANCE_CLIENT' has no web credentials; rotate it."
    cert="$(gateway_web_dir "$WEB_INSTANCE_GATEWAY")/web.crt"
    key="$(gateway_web_dir "$WEB_INSTANCE_GATEWAY")/web.key"
    [[ -f "$cert" && -f "$key" ]] ||
        die "Web bridge certificate is missing for gateway '$WEB_INSTANCE_GATEWAY'."
    [[ "${VIA_APP:-host}" == host ]] || mark=$(gateway_web_mark)
    exec python3 - "$WEB_PORT" "$WEB_INSTANCE_CLIENT" "$WEB_TOKEN" \
        "$cert" "$key" "$mark" <<'PY_NNS_WEB_PROXY'
"""nns-app web client bridge: HTTPS CONNECT proxy with token auth.

Egress: when a mark is given (VPN-backed gateway), every upstream socket is
marked with SO_MARK before connect so the gateway's fwmark policy rule routes
it through the upstream VPN namespace. A mark of 0 leaves host routing.
"""
import base64
import hmac
import select
import socket
import ssl
import struct
import sys
import threading

port = int(sys.argv[1])
client = sys.argv[2]
token = sys.argv[3]
cert, key = sys.argv[4], sys.argv[5]
mark = int(sys.argv[6])

RESP_407 = (
    b"HTTP/1.1 407 Proxy Authentication Required\r\n"
    b"Proxy-Authenticate: Basic realm=\"nns-app\"\r\n"
    b"Content-Length: 0\r\n"
    b"Connection: close\r\n\r\n"
)
RESP_400 = (
    b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
)
RESP_502 = (
    b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
)


def log(message):
    print("nns-web[%s]: %s" % (client, message), file=sys.stderr, flush=True)


def check_auth(head):
    for raw in head.split(b"\r\n")[1:]:
        if b":" not in raw:
            continue
        name, _, value = raw.partition(b":")
        if name.strip().lower() != b"proxy-authorization":
            continue
        scheme, _, credentials = value.strip().partition(b" ")
        if scheme.lower() != b"basic":
            return False
        try:
            decoded = base64.b64decode(credentials).decode("utf-8")
        except Exception:
            return False
        user, _, password = decoded.partition(":")
        return hmac.compare_digest(user, client) and hmac.compare_digest(password, token)
    return False


def relay(conn, upstream):
    conn.settimeout(None)
    upstream.settimeout(None)
    conn_eof = upstream_eof = False
    while True:
        watch = []
        if not conn_eof:
            watch.append(conn)
        if not upstream_eof:
            watch.append(upstream)
        if not watch:
            break
        try:
            readable, _, _ = select.select(watch, [], [], 120)
        except (OSError, ValueError):
            break
        if not readable:
            break
        for src in readable:
            dst = upstream if src is conn else conn
            try:
                data = src.recv(65536)
            except (OSError, ssl.SSLError):
                data = b""
            if not data:
                if src is conn:
                    conn_eof = True
                    try:
                        upstream.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass
                else:
                    upstream_eof = True
                    try:
                        conn.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass
                continue
            try:
                dst.sendall(data)
            except (OSError, ssl.SSLError):
                if src is conn:
                    conn_eof = True
                else:
                    upstream_eof = True


def connect_target(target):
    """Open a marked upstream connection for 'host:port' or an absolute URL."""
    if target.startswith(b"http://"):
        rest = target[len(b"http://"):]
        authority, _, _ = rest.partition(b"/")
    else:
        authority = target
    host, _, port_s = authority.rpartition(b":")
    port_n = int(port_s) if port_s.isdigit() else 80
    if not host or not (1 <= port_n <= 65535):
        raise ValueError("bad target %r" % target)
    infos = socket.getaddrinfo(
        host.decode("ascii", "replace"), port_n, socket.AF_INET, socket.SOCK_STREAM)
    upstream = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    if mark:
        # SO_MARK routes this socket through the gateway fwmark rule.
        upstream.setsockopt(socket.SOL_SOCKET, 36, struct.pack("=I", mark))
    upstream.settimeout(15)
    upstream.connect(infos[0][4])
    return upstream


def handle(tls_conn):
    try:
        tls_conn.settimeout(15)
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = tls_conn.recv(4096)
            if not chunk:
                return
            buf += chunk
            if len(buf) > 16384:
                tls_conn.sendall(RESP_400)
                return
        head, _, tail = buf.partition(b"\r\n\r\n")
        request_line, _, _ = head.partition(b"\r\n")
        parts = request_line.split()
        if len(parts) < 3 or parts[0].upper() != b"CONNECT" and \
                not parts[1].startswith(b"http://"):
            tls_conn.sendall(RESP_400)
            return
        if not check_auth(head):
            tls_conn.sendall(RESP_407)
            return
        if parts[0].upper() == b"CONNECT":
            try:
                upstream = connect_target(parts[1])
            except (OSError, ValueError, ssl.SSLError) as exc:
                log("connect to %s failed: %s" % (parts[1], exc))
                tls_conn.sendall(RESP_502)
                return
            tls_conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        else:
            # Absolute-form proxy request (e.g. curl for http:// URLs through
            # an HTTPS proxy): rewrite to origin-form, drop hop-by-hop proxy
            # headers and force connection close so the relay ends cleanly.
            try:
                upstream = connect_target(parts[1])
            except (OSError, ValueError, ssl.SSLError) as exc:
                log("connect to %s failed: %s" % (parts[1], exc))
                tls_conn.sendall(RESP_502)
                return
            target = parts[1].decode("ascii", "replace")
            path = target.split("/", 3)[3] if target.count("/") >= 3 else ""
            if not path.startswith("/"):
                path = "/" + path
            forwarded = []
            for raw in head.split(b"\r\n")[1:]:
                if b":" not in raw:
                    continue
                name, _, value = raw.partition(b":")
                low = name.strip().lower()
                if low in (b"proxy-authorization", b"proxy-connection", b"connection"):
                    continue
                forwarded.append(raw)
            forwarded.append(b"Connection: close")
            outgoing = (
                parts[0] + b" " + path.encode("utf-8") + b" " + parts[2] + b"\r\n"
                + b"\r\n".join(forwarded) + b"\r\n\r\n" + tail
            )
            upstream.sendall(outgoing)
        relay(tls_conn, upstream)
        try:
            upstream.close()
        except OSError:
            pass
    except (OSError, ssl.SSLError) as exc:
        log("tunnel error: %s" % (exc,))
    finally:
        try:
            tls_conn.close()
        except OSError:
            pass


def main():
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(cert, key)
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("0.0.0.0", port))
    listener.listen(64)
    log("bridge listening on port %d (mark 0x%x)" % (port, mark))
    while True:
        try:
            conn, _ = listener.accept()
        except OSError:
            continue
        try:
            tls_conn = context.wrap_socket(conn, server_side=True)
        except (OSError, ssl.SSLError):
            conn.close()
            continue
        worker = threading.Thread(target=handle, args=(tls_conn,), daemon=True)
        worker.start()


if __name__ == "__main__":
    main()
PY_NNS_WEB_PROXY
}
