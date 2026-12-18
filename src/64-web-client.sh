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

    # The bridge starts itself: enable for boot and start now. If the gateway
    # data plane or the upstream tunnel is not ready yet, the unit retries
    # (StartLimitIntervalSec=0) until it can bind, then serves.
    unit="nns-web@${gateway}.${client}.service"
    systemctl enable "$unit" >/dev/null 2>&1 ||
        warn "Could not enable $unit for boot start."
    systemctl enable "nns-web-check@${gateway}.timer" >/dev/null 2>&1 ||
        warn "Could not enable the web data-plane checker for gateway '$gateway'."
    if ! systemctl start "$unit" >/dev/null 2>&1; then
        warn "The web bridge will keep retrying until the gateway data plane and upstream tunnel are ready."
    fi

    log "Added web client '$client' to gateway '$gateway' (port $port)."
    log "Export it with:"
    log "  sudo nns-app gateway client export $gateway $client --format nnsweb --output ~/$gateway-$client.nnsweb"
    log "The bridge is enabled and starting; use 'nns-app gateway web status $gateway $client' to watch it."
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

# (Re)start every enabled web bridge of a gateway. Called after the gateway
# data plane comes up so bridges unblock the moment their exit exists.
gateway_web_units_restart() {
    local gateway=$1 cdir client unit state
    shopt -s nullglob
    for cdir in "$(gateway_clients_dir "$gateway")"/*; do
        [[ -f "$cdir/client.cfg" ]] || continue
        client=$(basename "$cdir")
        gateway_client_load "$gateway" "$client" 2>/dev/null || continue
        # Only active web clients own a bridge unit. Restarting a unit for
        # a tunnel or revoked client revives a stale service whose failing
        # start teardown would churn the shared web egress rule.
        [[ "${ACCESS:-openvpn}" == web && "${STATUS:-}" == active ]] || continue
        unit="nns-web@${gateway}.${client}.service"
        # A disabled unit for an ACTIVE web client is a broken state the
        # enable-at-add should have prevented: repair it instead of
        # skipping, or the bridge stays dead across every restart.
        if ! systemctl is-enabled "$unit" >/dev/null 2>&1; then
            warn "Web bridge unit $unit is not enabled; re-enabling it."
            systemctl enable "$unit" >/dev/null 2>&1 ||
                warn "Could not re-enable $unit."
        fi
        state=$(systemctl is-active "$unit" 2>/dev/null || true)
        if [[ "$state" == failed ]]; then
            systemctl reset-failed "$unit" >/dev/null 2>&1 || true
        fi
        systemctl restart "$unit" 2>/dev/null || true
    done
    shopt -u nullglob
}

# Install an operator-supplied certificate pair (e.g. Let's Encrypt) for the
# web bridge and restart enabled bridges so it takes effect immediately.
gateway_web_cert_install() {
    require_root
    local gateway=$1 cert_src=$2 key_src=$3 dir cert_pub key_pub
    validate_gateway_name "$gateway"
    [[ -n "$cert_src" && -n "$key_src" ]] ||
        die "Usage: nns-app gateway web cert <gateway> <certificate.pem> <private-key.pem>"
    [[ -f "$cert_src" && -f "$key_src" ]] ||
        die "Certificate or key file does not exist."
    openssl x509 -in "$cert_src" -noout >/dev/null 2>&1 ||
        die "Not a valid X.509 certificate: $cert_src"
    openssl pkey -in "$key_src" -noout >/dev/null 2>&1 ||
        die "Not a valid private key: $key_src"
    cert_pub=$(openssl x509 -in "$cert_src" -noout -pubkey 2>/dev/null |
        openssl pkey -pubin -outform DER 2>/dev/null |
        openssl dgst -sha256 2>/dev/null || true)
    key_pub=$(openssl pkey -in "$key_src" -pubout 2>/dev/null |
        openssl pkey -pubin -outform DER 2>/dev/null |
        openssl dgst -sha256 2>/dev/null || true)
    [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]] ||
        die "Certificate and private key do not match."
    [[ -d "$(gateway_dir "$gateway")" ]] || die "Gateway '$gateway' is not configured."
    dir=$(gateway_web_dir "$gateway")
    install -d -o root -g root -m 0750 "$dir"
    install -o root -g root -m 0644 "$cert_src" "$dir/web.crt"
    install -o root -g root -m 0600 "$key_src" "$dir/web.key"
    gateway_web_units_restart "$gateway"
    log "Installed a new web bridge certificate for gateway '$gateway'."
    if gateway_web_cert_self_signed "$dir/web.crt"; then
        warn "The installed certificate is self-signed; browsers will still require OS trust."
    fi
}

# Data-plane helpers. The bridge marks its own egress sockets (SO_MARK) so
# the host-side fwmark policy rule can route them into the gateway's
# ROUTE_TABLE. Inside the upstream namespace the mark is deliberately NOT
# required: the gateway's transit host address is a dedicated per-gateway
# /30, so the accept/NAT rules match on source alone — the same source-only
# style the working OpenVPN pool path uses. For host-exit gateways the
# bridge egresses through the host's own default route instead.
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
        # Rebuild via the gateway service when it runs (a direct gateway_up
        # would tear down the live OpenVPN tun); otherwise build it directly.
        if systemctl is-active --quiet "nns-gateway@${gateway}.service"; then
            systemctl restart "nns-gateway@${gateway}.service" ||
                die "Could not restart the gateway service to build the data plane for '$gateway'."
        else
            gateway_up "$gateway"
        fi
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
        -i "$GATEWAY_VETH_NS" -s "$host_ip" -o "$upstream_tun" -j ACCEPT
    ip netns exec "$upstream_ns" iptables -w -t filter -A "$web_fwd" \
        -i "$upstream_tun" -d "$host_ip" -o "$GATEWAY_VETH_NS" \
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    ip netns exec "$upstream_ns" iptables -w -t filter -A "$web_fwd" -j RETURN
    netns_jump_add_once "$upstream_ns" filter FORWARD "$web_fwd" "$comment_fwd"

    netns_chain_ensure "$upstream_ns" nat "$web_nat"
    ip netns exec "$upstream_ns" iptables -w -t nat -A "$web_nat" \
        -s "$host_ip" -o "$upstream_tun" -j MASQUERADE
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

gateway_web_client_state_file() {
    printf '%s/web-%s.state\n' "$(gateway_runtime_dir "$1")" "$2"
}

# Last activity epoch recorded by the bridge (session registrations and
# authorized tunnels; the extension refreshes its session every few minutes).
gateway_web_client_activity() {
    local file last
    file=$(gateway_web_client_state_file "$1" "$2")
    [[ -f "$file" ]] || return 1
    last=$(cat "$file" 2>/dev/null || true)
    [[ "$last" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$last"
}

gateway_web_client_connected() {
    local last now
    last=$(gateway_web_client_activity "$1" "$2" 2>/dev/null || true)
    [[ -n "$last" ]] || return 1
    now=$(date +%s)
    (( now - last <= 900 ))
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

# Verify the gateway data plane is complete: runtime record, the policy
# table's default route, and the transit veth peer inside the upstream
# namespace. An upstream app restart recreates the namespace and destroys
# the veth; a failed gateway start tears the table down without rebuilding
# it. Either leaves the bridge serving with its marked egress blackholed
# (connections fail) until someone restarts the gateway.
#
# Repair goes through the gateway SERVICE, never a direct gateway_up call
# while it runs: gateway_up tears down the live OpenVPN tun, which is only
# safe during the service's own start sequence.
gateway_web_data_plane_verify() {
    local gateway=$1 runtime upstream_ns broken=no
    if [[ ! -f "$(gateway_runtime_file "$gateway")" ]] ||
       ! ip route show table "$ROUTE_TABLE" 2>/dev/null | grep -Fq 'default via'; then
        broken=yes
    else
        runtime=$(gateway_runtime_file "$gateway")
        upstream_ns=$(runtime_read_value "$runtime" UPSTREAM_NS_RUNTIME 2>/dev/null || true)
        [[ -z "$upstream_ns" ]] && broken=yes
        if [[ "$broken" == no ]] &&
           ! ip netns exec "$upstream_ns" ip link show "$GATEWAY_VETH_NS" >/dev/null 2>&1; then
            broken=yes
        fi
    fi
    [[ "$broken" == no ]] && return 0
    local state now last
    state=$(systemctl is-active "nns-gateway@${gateway}.service" 2>/dev/null || true)
    if [[ "$state" == activating || "$state" == deactivating ]]; then
        # Mid-transition: the veth/table are legitimately absent for a
        # moment. Do not queue another restart on top of the running one —
        # the next tick re-checks once the transition settles.
        return 0
    fi
    # Rate-limit repairs: transient flaps must not restart the gateway
    # (and drop its VPN clients) more often than every 5 minutes.
    now=$(date +%s)
    last=$(cat "$(gateway_web_client_state_file "$gateway" __repair__)" 2>/dev/null || true)
    if [[ "$last" =~ ^[0-9]+$ ]] && (( now - last < 300 )); then
        return 0
    fi
    printf '%s\n' "$now" >"$(gateway_web_client_state_file "$gateway" __repair__)" 2>/dev/null || true
    if [[ "$state" == active ]]; then
        warn "Gateway '$gateway' data plane is incomplete; restarting its service to rebuild it."
        systemctl restart "nns-gateway@${gateway}.service" ||
            warn "Could not restart the gateway service for '$gateway'."
    else
        gateway_up "$gateway"
    fi
    return 1
}

# Returns 0 when the web egress plumbing is incomplete: the policy rule is
# gone, the policy table has no route, or the upstream namespace lost its
# web forward chain. Each can vanish without the deep data-plane checks
# tripping (a stale bridge teardown, a manual rule deletion), leaving
# running bridges leaking through the host uplink.
gateway_web_egress_rules_missing() {
    local gateway=$1 upstream_ns web_fwd
    [[ -f "$(gateway_runtime_file "$gateway")" ]] || return 0
    ip route show table "$ROUTE_TABLE" 2>/dev/null | grep -Fq 'default via' || return 0
    ip rule show | grep -Fq "fwmark $(printf '0x%x' "$(gateway_web_mark)")" || return 0
    upstream_ns=$(runtime_read_value "$(gateway_runtime_file "$gateway")" \
        UPSTREAM_NS_RUNTIME 2>/dev/null || true)
    [[ -n "$upstream_ns" ]] || return 0
    web_fwd="NGN$(gateway_web_names_hex)FW"
    ip netns exec "$upstream_ns" iptables -w -t filter -S "$web_fwd" >/dev/null 2>&1 ||
        return 0
    return 1
}

# systemd timer entry point: reconcile an enabled gateway's web data plane.
web_check_exec() {
    require_root
    local gateway=$1 cdir client port listening web_client_seen=0
    validate_gateway_name "$gateway"
    [[ -f "$(gateway_cfg_file "$gateway")" ]] || return 0
    load_gateway_cfg "$gateway"
    shopt -s nullglob
    for cdir in "$(gateway_clients_dir "$gateway")"/*; do
        [[ -f "$cdir/client.cfg" ]] || continue
        client=$(basename "$cdir")
        gateway_client_load "$gateway" "$client" 2>/dev/null || continue
        [[ "${ACCESS:-openvpn}" == web && "${STATUS:-}" == active ]] || continue
        web_client_seen=1
        port=${WEB_PORT:-}
        [[ "$port" =~ ^[0-9]+$ ]] || continue
        gateway_web_firewall_up "$gateway" "$port"
        # Watchdog for the bridge PROCESS itself: the data-plane verify
        # below cannot see a dead or stopped bridge unit, so check the
        # listening port directly and restart the unit when it is gone.
        listening=$(python3 -c 'import socket,sys
s = socket.socket()
s.settimeout(1)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
    print("yes")
except OSError:
    print("no")
s.close()' "$port")
        if [[ "$listening" == no ]]; then
            warn "Web bridge for '$gateway/$client' is not listening on port $port; restarting its unit."
            systemctl restart "nns-web@${gateway}.${client}.service" ||
                warn "Could not restart the web bridge unit for '$gateway/$client'."
        fi
    done
    shopt -u nullglob
    if [[ "${VIA_APP:-host}" == host ]]; then
        return 0
    fi
    # Restore the web egress rule and upstream-ns chains without a full
    # gateway restart (which would drop connected VPN clients).
    if [[ "${web_client_seen:-0}" == 1 ]] &&
       gateway_web_egress_rules_missing "$gateway"; then
        warn "Gateway '$gateway' web egress rules are missing; restoring the web data plane."
        gateway_web_data_plane_down "$gateway" || true
        gateway_web_data_plane_up "$gateway" || true
    fi
    # Verify; re-apply the web rules only when a repair actually happened
    # (healthy ticks must not flush and rebuild the chains every minute).
    if gateway_web_data_plane_verify "$gateway"; then
        return 0
    fi
    gateway_web_data_plane_up "$gateway"
}

web_up_exec() {
    require_root
    local instance=$1 port
    web_parse_instance "$instance"
    load_gateway_cfg "$WEB_INSTANCE_GATEWAY"
    gateway_client_load "$WEB_INSTANCE_GATEWAY" "$WEB_INSTANCE_CLIENT"
    if [[ "${ACCESS:-openvpn}" != web ]]; then
        warn "Stale web bridge unit for '$WEB_INSTANCE_CLIENT' (not a web client); disabling it."
        systemctl disable --now \
            "nns-web@${WEB_INSTANCE_GATEWAY}.${WEB_INSTANCE_CLIENT}.service" \
            2>/dev/null || true
        die "Client '$WEB_INSTANCE_CLIENT' is not a web client."
    fi
    if [[ "${STATUS:-}" != active ]]; then
        warn "Stale web bridge unit for '$WEB_INSTANCE_CLIENT' (revoked client); disabling it."
        systemctl disable --now \
            "nns-web@${WEB_INSTANCE_GATEWAY}.${WEB_INSTANCE_CLIENT}.service" \
            2>/dev/null || true
        die "Client '$WEB_INSTANCE_CLIENT' is revoked; the web bridge cannot start."
    fi
    port=${WEB_PORT:-}
    [[ "$port" =~ ^[0-9]+$ ]] ||
        die "Client '$WEB_INSTANCE_CLIENT' has no web port; rotate or re-add it."
    gateway_web_cert_ensure "$WEB_INSTANCE_GATEWAY"
    gateway_web_firewall_up "$WEB_INSTANCE_GATEWAY" "$port"
    if [[ "${VIA_APP:-host}" != host ]]; then
        gateway_web_data_plane_up "$WEB_INSTANCE_GATEWAY"
    fi
    # Keep the data-plane checker armed, including for clients created before
    # the checker existed: unit reinstall alone never enables its timer.
    # Arm the checker timer for every bridge start; restart (not just
    # enable --now) so an upgraded timer unit file actually re-schedules.
    systemctl enable "nns-web-check@${WEB_INSTANCE_GATEWAY}.timer" \
        >/dev/null 2>&1 || true
    systemctl restart "nns-web-check@${WEB_INSTANCE_GATEWAY}.timer" \
        >/dev/null 2>&1 || true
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
    install -d -o root -g root -m 0755 \
        "$(gateway_runtime_dir "$WEB_INSTANCE_GATEWAY")" 2>/dev/null || true
    exec python3 - "$WEB_PORT" "$WEB_INSTANCE_CLIENT" "$WEB_TOKEN" \
        "$cert" "$key" "$mark" "${PUBLIC_HOST:-}" \
        "$(gateway_web_client_state_file "$WEB_INSTANCE_GATEWAY" "$WEB_INSTANCE_CLIENT")" \
        "${WEB_CANARY:-example.com:443}" "${WEB_STRICT_AUTH:-1}" \
        "${WEB_CANARY_INSECURE:-0}" "${WEB_CANARY_FALLBACKS}" \
        <<'PY_NNS_WEB_PROXY'
"""nns-app web client bridge: HTTPS CONNECT proxy with token auth.

The dialog-free browser flow registers a short-lived session (POST
/register with the bearer token) that authorizes tunnels from the
registering client IP; the classic Basic proxy credential remains accepted
for non-browser clients and as a fallback. Sessions are IP-scoped —
devices behind the same NAT/CGNAT share an active session — an accepted,
documented product tradeoff.

The bridge's own endpoints: POST /register (bearer) and GET /healthz.
The direct (origin-form) /healthz requires the bearer token so external
callers cannot trigger upstream connections; the tunneled form is already
credential-gated by the proxy auth above. /healthz is an end-to-end probe:
it answers 200 only after the bridge can open a marked egress connection
to the configured canary, complete a TLS handshake, and receive an HTTP
response.

Egress: when a mark is given (VPN-backed gateway), every upstream socket is
marked with SO_MARK before connect so the gateway's fwmark policy rule routes
it through the upstream VPN namespace. A mark of 0 leaves host routing.
"""
import base64
import hmac
import json
import select
import socket
import ssl
import struct
import sys
import threading
import time

port = int(sys.argv[1])
client = sys.argv[2]
token = sys.argv[3]
cert, key = sys.argv[4], sys.argv[5]
mark = int(sys.argv[6])
public_host = sys.argv[7].lower()
state_file = sys.argv[8] if len(sys.argv) > 8 else ""
canary = (sys.argv[9] if len(sys.argv) > 9 else "") or "example.com:443"
strict_auth = (sys.argv[10] if len(sys.argv) > 10 else "1") != "0"
canary_insecure = (sys.argv[11] if len(sys.argv) > 11 else "") == "1"
fallbacks = (
    sys.argv[12] if len(sys.argv) > 12 else
    "example.com:443 one.one.one.one:443 www.google.com:443"
).split()

SESSION_TTL = 12 * 3600
PROBE_ATTEMPT_TIMEOUT = 4
PROBE_BUDGET = 10.0
SESSIONS = {}
SESSIONS_LOCK = threading.Lock()
LAST_STATE_WRITE = 0.0


def touch_state():
    """Record bridge activity so the host can report web-client connectivity."""
    global LAST_STATE_WRITE
    if not state_file:
        return
    now = time.time()
    if now - LAST_STATE_WRITE < 30:
        return
    LAST_STATE_WRITE = now
    try:
        with open(state_file, "w", encoding="utf-8") as fh:
            fh.write("%d\n" % int(now))
    except OSError:
        pass


LAST_SUCCESS = 0.0
LAST_SUCCESS_LOCK = threading.Lock()


def note_success():
    """A tunnel reached its destination: real traffic proves the egress."""
    global LAST_SUCCESS
    with LAST_SUCCESS_LOCK:
        LAST_SUCCESS = time.time()


def recent_success(window=120):
    with LAST_SUCCESS_LOCK:
        return (time.time() - LAST_SUCCESS) < window

# The bridge's tiny HTTP endpoints (register/healthz) are called cross-origin
# from the extension service worker, so they must answer CORS preflights and
# carry Access-Control-Allow-Origin on their responses. Tunnel responses do
# not need CORS: proxy traffic bypasses it.
CORS_HEADERS = (
    b"Access-Control-Allow-Origin: *\r\n"
    b"Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
    b"Access-Control-Allow-Headers: authorization, content-type, cache-control\r\n"
    b"Access-Control-Max-Age: 86400\r\n"
)

# Shared across listener threads; also used for the inner TLS layer of
# self-target CONNECT handling.
SERVER_CONTEXT = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
SERVER_CONTEXT.minimum_version = ssl.TLSVersion.TLSv1_2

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
RESP_403 = (
    b"HTTP/1.1 403 Forbidden\r\n" + CORS_HEADERS
    + b"Content-Length: 0\r\nConnection: close\r\n\r\n"
)
RESP_404 = (
    b"HTTP/1.1 404 Not Found\r\n" + CORS_HEADERS
    + b"Content-Length: 0\r\nConnection: close\r\n\r\n"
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


def check_bearer(head):
    for raw in head.split(b"\r\n")[1:]:
        if b":" not in raw:
            continue
        name, _, value = raw.partition(b":")
        if name.strip().lower() != b"authorization":
            continue
        scheme, _, credentials = value.strip().partition(b" ")
        if scheme.lower() != b"bearer":
            return False
        return hmac.compare_digest(credentials, token.encode("utf-8"))
    return False


def session_valid(ip):
    with SESSIONS_LOCK:
        expiry = SESSIONS.get(ip, 0)
        if expiry and expiry > time.time():
            return True
        SESSIONS.pop(ip, None)
        return False


def session_register(ip):
    with SESSIONS_LOCK:
        SESSIONS[ip] = time.time() + SESSION_TTL
    touch_state()


def send_json_response(tls_conn, status, payload):
    body = json.dumps(payload).encode("utf-8")
    tls_conn.sendall(
        status + b"\r\n" + CORS_HEADERS + b"Content-Type: application/json\r\nContent-Length: "
        + str(len(body)).encode("utf-8") + b"\r\nConnection: close\r\n\r\n" + body
    )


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
                continue
            # Actual bytes flowed: only now does the tunnel count as a
            # proven egress (a bare TCP connect proves nothing).
            note_success()


def connect_target(target, timeout=15):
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
    upstream.settimeout(timeout)
    upstream.connect(infos[0][4])
    return upstream


def probe_once(canary_target, deadline):
    """One marked egress attempt: TCP connect + TLS handshake + HTTP
    exchange. Every blocking phase is bounded by the remaining probe
    budget, so the health answer always arrives on time. Any single
    success proves the full path end to end."""
    upstream = None
    try:
        remaining = max(1.0, deadline - time.time())
        upstream = connect_target(
            canary_target.encode("utf-8"),
            timeout=min(PROBE_ATTEMPT_TIMEOUT, remaining),
        )
        host = canary_target.split(":", 1)[0]
        context = ssl.create_default_context()
        if canary_insecure:
            # Custom canaries (tests, private exit checks) may present
            # self-signed certificates; built-in canaries are always
            # verified against the system CA store.
            context.check_hostname = False
            context.verify_mode = ssl.CERT_NONE
        with context.wrap_socket(upstream, server_hostname=host) as tls_sock:
            upstream = None  # owned by the TLS wrapper now
            tls_sock.settimeout(max(1.0, deadline - time.time()))
            tls_sock.sendall(
                b"GET / HTTP/1.0\r\nHost: " + host.encode("utf-8") + b"\r\n\r\n"
            )
            data = tls_sock.recv(64)
            if not data:
                raise OSError("no HTTP response from canary")
        return True
    except Exception:
        return False
    finally:
        if upstream is not None:
            try:
                upstream.close()
            except OSError:
                pass


def health_probe():
    """End-to-end probe against the configured canary, then a built-in
    fallback list: VPN exits block individual destinations, so any single
    success proves the path; only total failure reports egress broken.
    The whole probe is budgeted so the /healthz answer always arrives
    inside the extension's fetch timeout — a stalled canary must produce
    a verdict (egress-failed), never a hung request that the extension
    misclassifies as bridge unreachability."""
    deadline = time.time() + PROBE_BUDGET
    seen = set()
    for candidate in [canary] + fallbacks:
        if time.time() > deadline:
            break
        candidate = candidate.strip()
        if not candidate or candidate in seen:
            continue
        seen.add(candidate)
        if probe_once(candidate, deadline):
            return b"nns-web-ok", True
    log("health egress probe failed for all canaries: %s" % (", ".join(sorted(seen))))
    return b"nns-web-egress-failed", False


def send_health_response(tls_conn):
    # Fast path: confirmed tunnel traffic within the window is the health
    # proof itself — answer instantly and skip the probe. The (slow)
    # canary probe runs only when nothing has flowed recently.
    if not recent_success():
        _, probe_ok = health_probe()
        ok = probe_ok or recent_success()
    else:
        ok = True
    log("healthz: recent=%s -> %s" % (
        recent_success(), "ok" if ok else "egress-failed"))
    body = b"nns-web-ok" if ok else b"nns-web-egress-failed"
    status = b"HTTP/1.1 200 OK" if ok else b"HTTP/1.1 502 Bad Gateway"
    tls_conn.sendall(
        status + b"\r\n" + CORS_HEADERS + b"Content-Length: "
        + str(len(body)).encode("utf-8") + b"\r\nConnection: close\r\n\r\n" + body
    )


def is_self_target(target):
    try:
        host, _, port_s = target.rpartition(b":")
        return (
            host.lower() == public_host.encode("utf-8")
            and port_s.isdigit()
            and int(port_s) == port
        )
    except Exception:
        return False


def handle_self_target(tls_conn, peer_ip):
    """Serve the bridge's own tiny endpoints inside a self-CONNECT.

    Callers tunnel http:// requests to the bridge itself (Chrome sends
    CONNECT for everything through an HTTPS proxy), so the inner request
    is plaintext inside the already-TLS outer tunnel.
    """
    tls_conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
    inner = b""
    tls_conn.settimeout(10)
    while b"\r\n\r\n" not in inner:
        chunk = tls_conn.recv(4096)
        if not chunk:
            return
        inner += chunk
        if len(inner) > 16384:
            break
    line = inner.split(b"\r\n", 1)[0]
    parts = line.split()
    method = parts[0].upper() if parts else b""
    path = parts[1] if len(parts) > 1 else b""
    if method == b"GET" and path == b"/healthz":
        send_health_response(tls_conn)
    elif method == b"POST" and path == b"/register":
        if check_bearer(inner):
            session_register(peer_ip)
            send_json_response(tls_conn, b"HTTP/1.1 200 OK",
                               {"ok": True, "expires_in": SESSION_TTL})
        else:
            tls_conn.sendall(RESP_403)
    else:
        tls_conn.sendall(RESP_404)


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
        method = parts[0].upper() if parts else b""
        target = parts[1] if len(parts) > 1 else b""
        try:
            peer_ip = tls_conn.getpeername()[0]
        except OSError:
            peer_ip = ""

        # Absolute-form requests to the bridge's own endpoints (curl sends
        # these for http:// targets through an HTTPS proxy) normalize to
        # origin-form so the /healthz and /register branches below match.
        normalized_from_absolute = False
        if target.startswith(b"http://"):
            authority, _, inner_path = target[len(b"http://"):].partition(b"/")
            if authority == public_host.encode("utf-8") + b":" + str(port).encode("utf-8"):
                target = (b"/" + inner_path) if inner_path else b"/"
                normalized_from_absolute = True

        # CORS preflight for the extension's cross-origin endpoint calls.
        if method == b"OPTIONS":
            tls_conn.sendall(
                b"HTTP/1.1 204 No Content\r\n" + CORS_HEADERS
                + b"Content-Length: 0\r\nConnection: close\r\n\r\n"
            )
            return

        # Endpoint authorization: direct origin-form requests must carry
        # the bearer token (external callers must not trigger upstream
        # connections); tunneled absolute-form requests are covered by the
        # tunnel authorization. Strict mode removes the IP-session path
        # here too: only proof of credential possession authorizes.
        if normalized_from_absolute:
            endpoint_ok = check_auth(head) or (
                not strict_auth and session_valid(peer_ip))
        else:
            endpoint_ok = check_bearer(head)

        if method == b"GET" and target == b"/healthz":
            if endpoint_ok:
                send_health_response(tls_conn)
            else:
                # Proxy-form requests must challenge (407) so Chrome's
                # onAuthRequired handler can supply credentials; direct
                # management requests are simply forbidden (403).
                tls_conn.sendall(RESP_407 if normalized_from_absolute else RESP_403)
            return
        if method == b"POST" and target == b"/register":
            if endpoint_ok:
                session_register(peer_ip)
                send_json_response(tls_conn, b"HTTP/1.1 200 OK",
                                   {"ok": True, "expires_in": SESSION_TTL})
            else:
                tls_conn.sendall(RESP_407 if normalized_from_absolute else RESP_403)
            return

        if len(parts) < 3 or (method != b"CONNECT" and not target.startswith(b"http://")):
            tls_conn.sendall(RESP_400)
            return

        # Authorize by the client credential (Basic), or by a session
        # registered for this client IP when the strict mode is off.
        # Strict mode (WEB_STRICT_AUTH=1) requires proof of credential
        # possession on every connection: the browser's onAuthRequired
        # handler supplies it automatically, so the flow stays dialog-free
        # while NAT/CGNAT neighbors cannot ride an IP session.
        if not check_auth(head) and not (not strict_auth and session_valid(peer_ip)):
            tls_conn.sendall(RESP_407)
            return
        touch_state()

        if method == b"CONNECT":
            if is_self_target(target):
                handle_self_target(tls_conn, peer_ip)
                return
            try:
                upstream = connect_target(target)
            except (OSError, ValueError, ssl.SSLError) as exc:
                log("connect to %s failed: %s" % (target, exc))
                tls_conn.sendall(RESP_502)
                return
            tls_conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        else:
            # Absolute-form proxy request (e.g. curl for http:// URLs through
            # an HTTPS proxy): rewrite to origin-form, drop hop-by-hop proxy
            # headers and force connection close so the relay ends cleanly.
            try:
                upstream = connect_target(target)
            except (OSError, ValueError, ssl.SSLError) as exc:
                log("connect to %s failed: %s" % (target, exc))
                tls_conn.sendall(RESP_502)
                return
            decoded = target.decode("ascii", "replace")
            path = decoded.split("/", 3)[3] if decoded.count("/") >= 3 else ""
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
    SERVER_CONTEXT.load_cert_chain(cert, key)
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
            tls_conn = SERVER_CONTEXT.wrap_socket(conn, server_side=True)
        except (OSError, ssl.SSLError):
            conn.close()
            continue
        worker = threading.Thread(target=handle, args=(tls_conn,), daemon=True)
        worker.start()


if __name__ == "__main__":
    main()
PY_NNS_WEB_PROXY
}
