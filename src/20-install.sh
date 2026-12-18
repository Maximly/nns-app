# nns-app source module: dependency checks, installation, upgrades and removal.
os_release_value() {
    local key=$1 file=${NNS_APP_OS_RELEASE_FILE:-/etc/os-release}
    local line value
    [[ -r "$file" ]] || return 1
    line=$(grep -m1 -E "^${key}=" "$file" 2>/dev/null || true)
    [[ -n "$line" ]] || return 1
    value=${line#*=}
    if [[ "$value" == \"*\" && ${#value} -ge 2 ]]; then
        value=${value:1:${#value}-2}
    elif [[ "$value" == \'*\' && ${#value} -ge 2 ]]; then
        value=${value:1:${#value}-2}
    fi
    printf '%s\n' "$value"
}

detect_platform_family() {
    local id id_like
    id=$(os_release_value ID 2>/dev/null || true)
    id_like=$(os_release_value ID_LIKE 2>/dev/null || true)
    case "$id" in
        ubuntu|debian) printf 'debian\n' ;;
        fedora) printf 'fedora\n' ;;
        *)
            case " $id_like " in
                *' debian '*) printf 'debian\n' ;;
                *) return 1 ;;
            esac
            ;;
    esac
}

dependency_package_for() {
    local family=$1 command_name=$2
    case "$family:$command_name" in
        debian:ip) printf 'iproute2\n' ;;
        fedora:ip) printf 'iproute\n' ;;
        debian:iptables) printf 'iptables\n' ;;
        fedora:iptables) printf 'iptables-nft\n' ;;
        debian:ping) printf 'iputils-ping\n' ;;
        fedora:ping) printf 'iputils\n' ;;
        debian:ssh|debian:scp) printf 'openssh-client\n' ;;
        fedora:ssh|fedora:scp) printf 'openssh-clients\n' ;;
        *:openvpn) printf 'openvpn\n' ;;
        *:openconnect) printf 'openconnect\n' ;;
        *:wg|*:wg-quick) printf 'wireguard-tools\n' ;;
        *:curl) printf 'curl\n' ;;
        *:setpriv) printf 'util-linux\n' ;;
        *:sudo) printf 'sudo\n' ;;
        *:openssl) printf 'openssl\n' ;;
        *:python3) printf 'python3\n' ;;
        *) return 1 ;;
    esac
}

install_dependency_packages() {
    local family=$1
    shift
    (( $# > 0 )) || return 0
    case "$family" in
        debian)
            command -v apt-get >/dev/null 2>&1 ||
                die "apt-get is unavailable on this Debian-family host."
            DEBIAN_FRONTEND=noninteractive apt-get update
            DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
            ;;
        fedora)
            local dnf_binary
            dnf_binary=$(command -v dnf5 2>/dev/null || command -v dnf 2>/dev/null || true)
            [[ -n "$dnf_binary" ]] || die "dnf is unavailable on this Fedora host."
            "$dnf_binary" -y install "$@"
            ;;
        *) die "Unsupported package-manager family '$family'." ;;
    esac
}

# On-demand backend add-on installer shared by `nns-app --install wireguard`
# and `nns-app --install openconnect`: resolves the missing commands to their
# distribution packages and installs only those. Never invoked automatically
# by engine/app installation.
install_backend_packages() {
    local backend=$1
    shift
    local family command_name package
    local -a commands=("$@")
    local -a missing=()
    local -A selected=()

    family=$(detect_platform_family 2>/dev/null || true)
    [[ -n "$family" ]] ||
        die "Unsupported Linux distribution. Install the required commands manually; supported automatic installers are Ubuntu/Debian and Fedora."

    for command_name in "${commands[@]}"; do
        command -v "$command_name" >/dev/null 2>&1 && continue
        package=$(dependency_package_for "$family" "$command_name" 2>/dev/null || true)
        [[ -n "$package" ]] ||
            die "No package mapping for missing command '$command_name' on '$family'."
        if [[ -z "${selected[$package]:-}" ]]; then
            selected[$package]=1
            missing+=("$package")
        fi
    done

    if (( ${#missing[@]} )); then
        log "Installing $backend packages: ${missing[*]}"
        install_dependency_packages "$family" "${missing[@]}"
    fi

    for command_name in "${commands[@]}"; do
        command -v "$command_name" >/dev/null 2>&1 ||
            die "Required command '$command_name' is still unavailable after dependency installation."
    done
}

install_wireguard_tools() {
    require_root
    install_backend_packages wireguard wg wg-quick
    log "Installed WireGuard tools. Start an existing WireGuard app with: nns-app start <app_name>"
}

install_openconnect_tools() {
    require_root
    install_backend_packages openconnect openconnect
    log "Installed OpenConnect. Start an existing AnyConnect app with: nns-app start <app_name>"
}

check_openvpn_version() {
    local raw version binary
    binary=$(openvpn_binary)
    raw=$("$binary" --version 2>/dev/null | head -n1 || true)
    version=$(sed -nE \
        's/^OpenVPN[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' <<<"$raw")
    [[ -n "$version" ]] ||
        die "Cannot determine the installed OpenVPN version."

    if [[ "$(printf '%s\n%s\n' '2.6.0' "$version" | sort -V | head -n1)" != 2.6.0 ]]; then
        die "OpenVPN 2.6.0 or newer is required; found $version."
    fi
}

ensure_dependencies() {
    local family command_name package
    # Only OpenVPN is a base dependency. WireGuard, OpenConnect and AmneziaWG
    # tools are protocol add-ons installed on demand via `nns-app --install`,
    # never pulled in automatically by an engine or app install.
    local -a commands=(
        ip openvpn iptables curl ping setpriv sudo openssl
        python3 ssh scp
    )
    local -a missing=()
    local -A selected=()

    for command_name in "${commands[@]}"; do
        command -v "$command_name" >/dev/null 2>&1 && continue
        if [[ -z "${family:-}" ]]; then
            family=$(detect_platform_family 2>/dev/null || true)
            [[ -n "$family" ]] ||
                die "Unsupported Linux distribution. Install the required commands manually; supported automatic installers are Ubuntu/Debian and Fedora."
        fi
        package=$(dependency_package_for "$family" "$command_name" 2>/dev/null || true)
        [[ -n "$package" ]] ||
            die "No package mapping for missing command '$command_name' on '$family'."
        if [[ -z "${selected[$package]:-}" ]]; then
            selected[$package]=1
            missing+=("$package")
        fi
    done

    if (( ${#missing[@]} )); then
        log "Installing required packages: ${missing[*]}"
        install_dependency_packages "$family" "${missing[@]}"
    fi

    for command_name in "${commands[@]}"; do
        command -v "$command_name" >/dev/null 2>&1 ||
            die "Required command '$command_name' is still unavailable after dependency installation."
    done
    check_openvpn_version
}

restore_selinux_contexts() {
    [[ -e /sys/fs/selinux/enforce ]] || return 0
    command -v restorecon >/dev/null 2>&1 || {
        warn "SELinux is enabled but restorecon is unavailable; install policycoreutils and reinstall nns-app."
        return 0
    }
    restorecon -F "$@" >/dev/null 2>&1 ||
        warn "Could not restore one or more SELinux file contexts."
}

# Do not allow a remote automatic-bootstrap installer to replace a newer
# nns-app engine. The engine is shared by *all* managed services on this host,
# including unrelated OpenVPN / AmneziaWG servers. Downgrading it can remove
# CLI capabilities and break their generated systemd configurations.
nns_version_is_newer() {
    local candidate=$1 baseline=$2
    [[ "$candidate" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ &&
       "$baseline" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || return 2
    [[ "$candidate" != "$baseline" &&
       "$(printf '%s\n%s\n' "$baseline" "$candidate" | LC_ALL=C sort -V | tail -n1)" == "$candidate" ]]
}

nns_engine_version_from_output() {
    local output=$1
    if [[ "$output" =~ (^|$'\n')nns-app[[:space:]]+([0-9]+\.[0-9]+(\.[0-9]+)?)($|[[:space:]]) ]]; then
        printf '%s\n' "${BASH_REMATCH[2]}"
    else
        return 1
    fi
}

nns_guard_engine_downgrade() {
    local installed_output installed_version
    [[ -f "$ENGINE_PATH" ]] || return 0
    # Existing managed engine should expose a parseable version. Reject an
    # unknown binary rather than silently overwrite an unrelated installation.
    installed_output=$("$ENGINE_PATH" --version 2>/dev/null) ||
        die "Cannot determine installed nns-app version at '$ENGINE_PATH'; refusing to overwrite it."
    installed_version=$(nns_engine_version_from_output "$installed_output") ||
        die "Cannot parse installed nns-app version at '$ENGINE_PATH'; refusing to overwrite it."
    if nns_version_is_newer "$installed_version" "$VERSION"; then
        die "Refusing nns-app downgrade $installed_version -> $VERSION. Update the initiating remote host to nns-app $installed_version or newer; existing servers and clients were not modified."
    fi
}

install_engine_files() {
    require_root

    local self
    self=$(readlink -f "$0")

    # Preflight before replacing the engine: never clobber an unrelated
    # executable in the new helper's path, or leave a partial upgrade.
    if [[ -e "$GIT_VIA_PATH" || -L "$GIT_VIA_PATH" ]]; then
        [[ -L "$GIT_VIA_PATH" && "$(readlink -f -- "$GIT_VIA_PATH")" == "$ENGINE_PATH" ]] ||
            die "Refusing to overwrite unrelated $GIT_VIA_PATH."
    fi
    install -d -o root -g root -m 0755 /usr/local/sbin /usr/local/bin

    if [[ "$self" != "$ENGINE_PATH" ]]; then
        install -o root -g root -m 0755 "$self" "$ENGINE_PATH"
    else
        chown root:root "$ENGINE_PATH"
        chmod 0755 "$ENGINE_PATH"
    fi
    ln -sfn "$ENGINE_PATH" "$USER_PATH"

    # git-via is an entry point to the same installed engine, not another
    # independent script that would drift from nns-app across upgrades.
    ln -sfn "$ENGINE_PATH" "$GIT_VIA_PATH"

    cat >"$NETNS_UNIT" <<'NETNS_UNIT_EOF'
[Unit]
Description=NNS network namespace for %i
Wants=network-online.target
After=network-online.target
Before=nns-openvpn@%i.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/nns_app.sh _netns-up %i
ExecStop=/usr/local/sbin/nns_app.sh _netns-down %i
TimeoutStartSec=30s
TimeoutStopSec=15s

[Install]
WantedBy=multi-user.target
NETNS_UNIT_EOF

    cat >"$VPN_UNIT" <<'VPN_UNIT_EOF'
[Unit]
Description=VPN transport for NNS app %i
Requires=nns-netns@%i.service
After=nns-netns@%i.service
BindsTo=nns-netns@%i.service
PartOf=nns-netns@%i.service
# Symmetric recovery: while the transport runs, systemd keeps the online
# unit started. A BindsTo cascade stops nns-online@ CLEANLY (result=success)
# when the transport restarts, so Restart=on-failure cannot cover it;
# Upholds= re-starts the online unit after every transport (re)start, which
# re-runs ExecStartPost and brings the dependent gateways back.
Upholds=nns-online@%i.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/nns_app.sh _vpn %i
Restart=on-failure
RestartSec=5s
KillSignal=SIGTERM
TimeoutStopSec=25s

[Install]
WantedBy=multi-user.target
VPN_UNIT_EOF

    cat >"$ONLINE_UNIT" <<'ONLINE_UNIT_EOF'
[Unit]
Description=Online data path for NNS app %i
Requires=nns-openvpn@%i.service
After=nns-openvpn@%i.service
BindsTo=nns-openvpn@%i.service
PartOf=nns-openvpn@%i.service
StartLimitIntervalSec=0

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/nns_app.sh _wait-online %i 60
# systemd propagates a PartOf/BindsTo stop to dependent gateways but never
# restarts them when the upstream unit comes back. Hook the online unit's
# own start transaction so EVERY recovery path (systemd auto-restart,
# watchdog, manual restart) brings the gateways back with the app.
ExecStartPost=/usr/local/sbin/nns_app.sh _restart-gateways %i
# Self-heal: when the data path does not come up within the 60s window
# (upstream still down), retry until it does. A successful retry re-runs
# ExecStartPost, so gateways orphaned by a failed recovery come back with
# the app even when openvpn recovers on its own later.
Restart=on-failure
RestartSec=30s
TimeoutStartSec=120s

[Install]
WantedBy=multi-user.target
ONLINE_UNIT_EOF

    cat >"$DNS_PROXY_UNIT" <<'DNS_PROXY_UNIT_EOF'
[Unit]
Description=Namespace DNS compatibility proxy for NNS app %i
Requires=nns-netns@%i.service
After=nns-netns@%i.service nns-openvpn@%i.service
BindsTo=nns-netns@%i.service
PartOf=nns-netns@%i.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/nns_app.sh _dns-proxy %i
Restart=on-failure
RestartSec=2s
TimeoutStopSec=5s
DNS_PROXY_UNIT_EOF

    cat >"$WATCHDOG_SERVICE" <<'WATCHDOG_SERVICE_EOF'
[Unit]
Description=Data-path watchdog for NNS app %i
ConditionPathExists=/etc/nns-app/%i/%i.cfg
After=nns-openvpn@%i.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nns_app.sh _watchdog %i
TimeoutStartSec=150s
WATCHDOG_SERVICE_EOF

    cat >"$WATCHDOG_TIMER" <<'WATCHDOG_TIMER_EOF'
[Unit]
Description=Periodic data-path watchdog for NNS app %i

[Timer]
OnActiveSec=30s
OnUnitActiveSec=30s
AccuracySec=5s
RandomizedDelaySec=5s
Unit=nns-watchdog@%i.service

[Install]
WantedBy=timers.target
WATCHDOG_TIMER_EOF

    cat >"$MTU_SERVICE" <<'MTU_SERVICE_EOF'
[Unit]
Description=Local-only MTU reconciliation for NNS app %i
ConditionPathExists=/etc/nns-app/%i/%i.cfg
After=nns-openvpn@%i.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nns_app.sh _mtu-reconcile %i
TimeoutStartSec=8s
MTU_SERVICE_EOF

    cat >"$MTU_TIMER" <<'MTU_TIMER_EOF'
[Unit]
Description=Fast local-only MTU reconciliation for NNS app %i

[Timer]
OnActiveSec=10s
OnUnitActiveSec=10s
AccuracySec=1s
Unit=nns-mtu@%i.service

[Install]
WantedBy=timers.target
MTU_TIMER_EOF

    cat >"$GATEWAY_UNIT" <<'GATEWAY_UNIT_EOF'
[Unit]
Description=NNS managed OpenVPN gateway %i
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
ExecStartPre=/usr/local/sbin/nns_app.sh _gateway-up %i
ExecStart=/usr/local/sbin/nns_app.sh _gateway-server %i
ExecStopPost=/usr/local/sbin/nns_app.sh _gateway-down %i
Restart=on-failure
RestartSec=5s
KillSignal=SIGTERM
TimeoutStartSec=30s
TimeoutStopSec=30s

[Install]
WantedBy=multi-user.target
GATEWAY_UNIT_EOF

    cat >"$GATEWAY_CRL_SERVICE" <<'CRL_SERVICE_EOF'
[Unit]
Description=Refresh CRL for NNS gateway %i
ConditionPathExists=/etc/nns-app/gateways/%i/gateway.cfg

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nns_app.sh _gateway-crl-refresh %i
CRL_SERVICE_EOF

    cat >"$GATEWAY_CRL_TIMER" <<'CRL_TIMER_EOF'
[Unit]
Description=Weekly CRL refresh for NNS gateway %i

[Timer]
OnCalendar=weekly
Persistent=true
RandomizedDelaySec=1h
Unit=nns-gateway-crl-refresh@%i.service

[Install]
WantedBy=timers.target
CRL_TIMER_EOF

    cat >"$WEB_UNIT" <<'WEB_UNIT_EOF'
[Unit]
Description=NNS web (browser) client bridge %i
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStartPre=/usr/local/sbin/nns_app.sh _web-up %i
ExecStart=/usr/local/sbin/nns_app.sh _web-proxy %i
ExecStopPost=/usr/local/sbin/nns_app.sh _web-down %i
Restart=on-failure
RestartSec=5s
KillSignal=SIGTERM
TimeoutStartSec=30s
TimeoutStopSec=10s

[Install]
WantedBy=multi-user.target
WEB_UNIT_EOF

    cat >"$WEB_CHECK_SERVICE" <<'WEB_CHECK_SERVICE_EOF'
[Unit]
Description=Reconcile NNS web bridge data plane for gateway %i
ConditionPathExists=/etc/nns-app/gateways/%i/gateway.cfg

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nns_app.sh _web-check %i
WEB_CHECK_SERVICE_EOF

    cat >"$WEB_CHECK_TIMER" <<'WEB_CHECK_TIMER_EOF'
[Unit]
Description=Periodic NNS web bridge data-plane check for gateway %i

[Timer]
# OnActiveSec schedules the first run; OnUnitActiveSec alone would never
# fire because it is relative to the previous activation.
OnActiveSec=30s
OnUnitActiveSec=60s
AccuracySec=30s
Unit=nns-web-check@%i.service

[Install]
WantedBy=timers.target
WEB_CHECK_TIMER_EOF

    chmod 0644 "$NETNS_UNIT" "$VPN_UNIT" "$ONLINE_UNIT" "$DNS_PROXY_UNIT" \
        "$WATCHDOG_SERVICE" "$WATCHDOG_TIMER" "$MTU_SERVICE" "$MTU_TIMER" "$GATEWAY_UNIT" \
        "$GATEWAY_CRL_SERVICE" "$GATEWAY_CRL_TIMER" "$WEB_UNIT" \
        "$WEB_CHECK_SERVICE" "$WEB_CHECK_TIMER"
    restore_selinux_contexts \
        "$ENGINE_PATH" "$USER_PATH" "$GIT_VIA_PATH" \
        "$NETNS_UNIT" "$VPN_UNIT" "$ONLINE_UNIT" "$DNS_PROXY_UNIT" \
        "$WATCHDOG_SERVICE" "$WATCHDOG_TIMER" "$MTU_SERVICE" "$MTU_TIMER" "$GATEWAY_UNIT" \
        "$GATEWAY_CRL_SERVICE" "$GATEWAY_CRL_TIMER" "$WEB_UNIT" \
        "$WEB_CHECK_SERVICE" "$WEB_CHECK_TIMER"
    systemctl daemon-reload
}

refresh_managed_unit_metadata() {
    local dir app gateway
    shopt -s nullglob

    for dir in "$BASE_DIR"/*; do
        [[ -d "$dir" ]] || continue
        app=$(basename "$dir")
        [[ -f "$(cfg_file "$app")" ]] || continue
        load_cfg "$app"
        write_app_unit_dropin "$app"
        # Sudo filters the caller environment before the root engine starts.
        # Rebuild existing per-app rules on every engine upgrade so additions
        # to the run-time environment allow-list take effect immediately.
        write_sudoers_for_app "$app" "$APP_USER"
        sync_watchdog_timer "$app"
    done

    for dir in "$GATEWAY_BASE_DIR"/*; do
        [[ -f "$dir/gateway.cfg" ]] || continue
        gateway=$(basename "$dir")
        acquire_lock "gateway-$gateway"
        write_gateway_unit_dropin "$gateway"
        # A configured gateway must survive reboots: keep its unit enabled.
        # Removal is the only supported way to take a gateway permanently off.
        systemctl enable "nns-gateway@${gateway}.service" >/dev/null 2>&1 || true
        if [[ "$(gateway_cfg_value "$gateway" GATEWAY_BACKEND)" == amneziawg ]]; then
            awg_server_write_config "$gateway"
        else
            gateway_write_openssl_config "$gateway" "$(gateway_dir "$gateway")"
            gateway_write_server_config "$gateway"
            gateway_write_transport_config "$gateway"
        fi
        if [[ "$(gateway_cfg_value "$gateway" GATEWAY_BACKEND)" != amneziawg &&
              "${NNS_RESTORE_IN_PROGRESS:-off}" != on ]]; then
            systemctl enable --now "nns-gateway-crl-refresh@${gateway}.timer" \
                >/dev/null 2>&1 || true
        fi
        if systemctl is-active --quiet "nns-gateway@${gateway}.service"; then
            warn "Gateway '$gateway' is running; restart it to activate refreshed gateway and transport settings."
        fi
        release_lock "gateway-$gateway"
    done
    systemctl daemon-reload
}

# Re-assert enablement and liveness for every active web client's bridge
# unit: an install/upgrade is the natural moment to heal a lost enable or
# a dead unit, instead of leaving it to manual systemctl calls.
ensure_web_units_running() {
    local cdir client gateway unit
    for cdir in "$GATEWAY_BASE_DIR"/*/clients/*; do
        [[ -f "$cdir/client.cfg" ]] || continue
        client=${cdir##*/}
        gateway=$(basename "$(dirname "$(dirname "$cdir")")")
        if ! grep -Fq 'ACCESS="web"' "$cdir/client.cfg" 2>/dev/null; then
            continue
        fi
        if grep -Fq 'STATUS="revoked"' "$cdir/client.cfg" 2>/dev/null; then
            continue
        fi
        unit="nns-web@${gateway}.${client}.service"
        systemctl enable "$unit" >/dev/null 2>&1 ||
            warn "Could not enable $unit."
        systemctl start "$unit" >/dev/null 2>&1 || true
        # Enable AND restart the checker timer: an upgraded timer unit file
        # never activates on its own (enable of an already-enabled timer is
        # a no-op and daemon-reload does not re-schedule), which left the
        # checker silently dead after upgrades. restart re-reads the file
        # and schedules the first run.
        systemctl enable "nns-web-check@${gateway}.timer" >/dev/null 2>&1 ||
            warn "Could not enable the web checker for gateway '$gateway'."
        systemctl restart "nns-web-check@${gateway}.timer" >/dev/null 2>&1 || true
    done
}

install_engine() {
    require_root
    local refresh_remotes=${1:-on}
    [[ "$refresh_remotes" == on || "$refresh_remotes" == off ]] ||
        die "Internal install mode must be 'on' or 'off'."

    acquire_lock global
    nns_guard_engine_downgrade
    ensure_dependencies
    install_engine_files
    install -d -o root -g root -m 0755 \
        "$BASE_DIR" "$RUN_DIR" "$CACHE_DIR" "$STATE_DIR" \
        "$GATEWAY_BASE_DIR" "$GATEWAY_RUN_BASE" "$REMOTE_BASE_DIR" "$LOCK_DIR"
    refresh_managed_unit_metadata
    # Re-assert every active web client's bridge: installs/upgrades must
    # heal a lost enablement or a dead unit, never leave it to the user.
    ensure_web_units_running
    release_lock global

    log "Installed nns-app $VERSION."
    log "Command: $USER_PATH"
    log "Git SSH: $GIT_VIA_PATH"
    log "Engine:  $ENGINE_PATH"

    # Keep direct automatic-remote nodes at the same engine version as the
    # client that owns them.  Inventory/status RPCs evolve with the engine,
    # so silently leaving an older helper behind makes a healthy remote look
    # offline to a newly upgraded client.  Remote bootstrap itself installs
    # with refresh_remotes=off to avoid recursive propagation.
    if [[ "$refresh_remotes" == on ]]; then
        remote_auto_refresh_configured_nodes
    fi
}

collect_live_ipv4_networks() {
    local ns
    ip -o -4 addr show 2>/dev/null | awk '{print $4}'
    ip -4 route show table all 2>/dev/null |
        awk '$1 ~ /^[0-9]+\./ && $1 ~ /\// {print $1}'

    while read -r ns _; do
        [[ -n "$ns" ]] || continue
        ip -n "$ns" -o -4 addr show 2>/dev/null | awk '{print $4}'
        ip -n "$ns" -4 route show table all 2>/dev/null |
            awk '$1 ~ /^[0-9]+\./ && $1 ~ /\// {print $1}'
    done < <(ip netns list 2>/dev/null || true)
}

collect_configured_ipv4_networks() {
    grep -RhsE '^(NS_CIDR|CLIENT_POOL|TRANSIT_CIDR)=' \
        "$BASE_DIR"/*/*.cfg "$GATEWAY_BASE_DIR"/*/gateway.cfg 2>/dev/null |
        sed -E 's/^[A-Z_]+="?([^" ]+)"?.*/\1/' || true
}

all_known_ipv4_networks() {
    {
        collect_configured_ipv4_networks
        collect_live_ipv4_networks
    } | awk 'NF && !seen[$0]++'
}

allocate_network() {
    python3 - 3< <(all_known_ipv4_networks) <<'PY_ALLOCATE_APP'
import ipaddress
import os

used = []
for raw in os.fdopen(3):
    raw = raw.strip()
    if not raw:
        continue
    try:
        used.append(ipaddress.ip_network(raw, strict=False))
    except ValueError:
        pass

for net in ipaddress.ip_network("10.240.0.0/16").subnets(new_prefix=30):
    if all(not net.overlaps(other) for other in used):
        hosts = list(net.hosts())
        print(f"{net}|{hosts[0]}/{net.prefixlen}|{hosts[1]}/{net.prefixlen}")
        raise SystemExit(0)

raise SystemExit("No free /30 subnet remains in 10.240.0.0/16")
PY_ALLOCATE_APP
}

make_veth_names() {
    local app=$1 crc hex
    crc=$(printf '%s' "$app" | cksum | awk '{print $1}')
    printf -v hex '%08x' "$crc"
    printf 'nh%s|nn%s\n' "$hex" "$hex"
}

app_dropin_dir() {
    printf '%s/nns-netns@%s.service.d\n' "$SYSTEMD_UNIT_DIR" "$1"
}

gateway_dropin_dir() {
    printf '%s/nns-gateway@%s.service.d\n' "$SYSTEMD_UNIT_DIR" "$1"
}

write_app_unit_dropin() {
    local app=$1 via dir
    via=$(effective_via_for_app "$app" __default__)
    dir=$(app_dropin_dir "$app")
    rm -rf "$dir"

    if [[ "$via" != host ]]; then
        install -d -o root -g root -m 0755 "$dir"
        cat >"$dir/10-upstream.conf" <<APP_DROPIN_EOF
[Unit]
Requires=nns-online@$via.service
After=nns-online@$via.service
BindsTo=nns-online@$via.service
PartOf=nns-online@$via.service
APP_DROPIN_EOF
        chmod 0644 "$dir/10-upstream.conf"
    fi
}

write_gateway_unit_dropin() {
    local gateway=$1 via dir
    load_gateway_cfg "$gateway"
    via=$VIA_APP
    dir=$(gateway_dropin_dir "$gateway")
    rm -rf "$dir"
    if [[ "${GATEWAY_BACKEND:-openvpn}" == amneziawg ]]; then
        awg_server_enable_dropin "$gateway"
        return 0
    fi
    # Host-egress OpenVPN servers have no nns-online@ upstream dependency.
    [[ "$via" != host ]] || return 0
    install -d -o root -g root -m 0755 "$dir"
    cat >"$dir/10-upstream.conf" <<GATEWAY_DROPIN_EOF
[Unit]
Requires=nns-online@$via.service
After=nns-online@$via.service
BindsTo=nns-online@$via.service
PartOf=nns-online@$via.service
GATEWAY_DROPIN_EOF
    chmod 0644 "$dir/10-upstream.conf"
}

write_sudoers_for_app() {
    local app=$1 user=$2 hash alias file tmp
    hash=$(printf '%s' "$app" | cksum | awk '{print $1}')
    alias="NNS_APP_${hash}"
    file="/etc/sudoers.d/nns-app-${app}"
    tmp=$(mktemp)

    cat >"$tmp" <<SUDOERS_EOF
Defaults!$ENGINE_PATH !use_pty
Defaults!$ENGINE_PATH env_keep += "NNS_APP_RUN_PATH DISPLAY WAYLAND_DISPLAY XAUTHORITY DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP XDG_SESSION_TYPE DESKTOP_SESSION GDMSESSION GNOME_DESKTOP_SESSION_ID GNOME_KEYRING_CONTROL KDE_FULL_SESSION KDE_SESSION_VERSION XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME XDG_CONFIG_DIRS XDG_DATA_DIRS LANG LANGUAGE LC_ALL TERM COLORTERM SSH_AUTH_SOCK"
Cmnd_Alias $alias = \\
    $ENGINE_PATH list, \\
    $ENGINE_PATH list apps, \\
    $ENGINE_PATH list all, \\
    $ENGINE_PATH list gateway, \\
    $ENGINE_PATH list gateways, \\
    $ENGINE_PATH list client, \\
    $ENGINE_PATH list clients, \\
    $ENGINE_PATH status $app, \\
    $ENGINE_PATH myip $app, \
    $ENGINE_PATH myloc $app, \
    $ENGINE_PATH myloc $app --json, \\
    $ENGINE_PATH start $app, \\
    $ENGINE_PATH start -i $app, \\
    $ENGINE_PATH start --ignore-start-error $app, \\
    $ENGINE_PATH start $app --via *, \\
    $ENGINE_PATH start -i $app --via *, \\
    $ENGINE_PATH start --ignore-start-error $app --via *, \\
    $ENGINE_PATH restart, \\
    $ENGINE_PATH restart $app, \\
    $ENGINE_PATH restart -i $app, \\
    $ENGINE_PATH restart --ignore-start-error $app, \\
    $ENGINE_PATH restart $app --via *, \\
    $ENGINE_PATH restart -i $app --via *, \\
    $ENGINE_PATH restart --ignore-start-error $app --via *, \\
    $ENGINE_PATH stop $app, \\
    $ENGINE_PATH run $app *
$user ALL=(root) NOPASSWD: $alias
SUDOERS_EOF

    visudo -cf "$tmp" >/dev/null || {
        rm -f "$tmp"
        die "Generated sudoers rule failed validation."
    }
    install -o root -g root -m 0440 "$tmp" "$file"
    restore_selinux_contexts "$file"
    rm -f "$tmp"
}

install_app() {
    require_root
    local app=$1 via_setting=${2:-__default__} normalized_via=""
    validate_app_name "$app"
    [[ ! -f "$(gateway_cfg_file "$app")" ]] ||
        die "A managed gateway named '$app' already exists; choose another app name."
    acquire_lock global

    if [[ "$via_setting" != __default__ ]]; then
        normalized_via=$(normalize_via "$app" "$via_setting")
    fi

    ensure_dependencies
    install_engine_files
    install -d -o root -g root -m 0755 \
        "$BASE_DIR" "$RUN_DIR" "$CACHE_DIR" "$STATE_DIR" \
        "$GATEWAY_BASE_DIR" "$GATEWAY_RUN_BASE" "$REMOTE_BASE_DIR" "$LOCK_DIR"

    local dir file user net_data cidr host_addr ns_addr veth_data veth_host veth_ns
    dir=$(cfg_dir "$app")
    file=$(cfg_file "$app")

    if [[ -f "$file" ]]; then
        load_cfg "$app"
        if [[ "$via_setting" != __default__ ]]; then
            if [[ "$normalized_via" == host ]]; then
                cfg_set "$app" UPSTREAM_APP ""
            else
                cfg_set "$app" UPSTREAM_APP "$normalized_via"
            fi
            load_cfg "$app"
        fi
        write_sudoers_for_app "$app" "$APP_USER"
        write_app_unit_dropin "$app"
        systemctl daemon-reload
        release_lock global
        log "NNS app '$app' is already installed; engine files were refreshed."
        log "Config: $file"
        log "Upstream: ${UPSTREAM_APP:-host}"
        return 0
    fi

    user=${NNS_APP_USER:-${SUDO_USER:-}}
    if [[ -z "$user" || "$user" == root ]]; then
        user=$(logname 2>/dev/null || true)
    fi
    [[ -n "$user" && "$user" != root ]] ||
        die "Cannot determine the application user. Run with sudo from that user, or set NNS_APP_USER."
    id "$user" >/dev/null 2>&1 || die "User '$user' does not exist."

    net_data=$(allocate_network)
    IFS='|' read -r cidr host_addr ns_addr <<<"$net_data"
    veth_data=$(make_veth_names "$app")
    IFS='|' read -r veth_host veth_ns <<<"$veth_data"

    install -d -o root -g root -m 0755 "$dir"
    install -d -o root -g root -m 0700 "$(profiles_dir "$app")"

    cat >"$file" <<CONFIG_EOF
# nns-app application-environment settings. Edit with: sudoedit $file
APP_NAME="$app"
APP_USER="$user"
DEFAULT_PROFILE=""
# Empty until a profile is added; the add command sets this to openvpn,
# wireguard, amneziawg or anyconnect.
VPN_TYPE=""

# on: application traffic cannot fall back to the host uplink.
# off: direct fallback through the host uplink is allowed.
KILLSWITCH="on"

# on: start this application environment at every boot, even if it was stopped.
# off: start at boot only if it was running when the system shut down; an
#      explicitly stopped environment stays stopped after a reboot.
AUTOSTART="off"

# Empty/host uses the host uplink. An app name routes this environment
# through that application environment's verified VPN tunnel.
UPSTREAM_APP="${normalized_via#host}"

# Used only with a direct host uplink. auto follows the host IPv4 default route.
WAN_IFACE="auto"
DNS_SERVERS="1.1.1.1 9.9.9.9"
DISABLE_IPV6="on"
DISABLE_DCO="off"

# on: normalize the managed copy of every added profile for this NNS engine:
#     disable DCO, permit detected legacy SHA-1/MD5 certificate chains, and
#     add a data-ciphers fallback for legacy CBC-only profiles.
# off: store the profile byte-for-byte without compatibility changes.
PROFILE_FIXUPS="on"
# Seconds `start` waits for the tunnel data path. AnyConnect authentication
# is multi-stage, so AnyConnect apps wait at least 30 seconds regardless of
# this value; set it higher for unusually slow gateways.
READY_TIMEOUT="5"
EXTERNAL_IP_URL="https://api.ipify.org"
# Check HTTPS on start; tune OpenVPN MTU only when basic IP connectivity is
# healthy but both independent TLS probes stall. off disables this behavior.
AUTO_MTU="on"
# Last tested working OpenVPN tunnel MTU; empty means provider default.
TUN_MTU=""

# auto: monitor OpenVPN/WireGuard only while this environment is running.
# on:   same monitoring policy, explicitly enabled.
# off:  never start the data-path watchdog for this environment.
WATCHDOG_MODE="auto"
# Restart the VPN backend after this many consecutive failed probes.
WATCHDOG_FAILURES="3"
# Minimum seconds between watchdog-triggered backend restarts.
WATCHDOG_COOLDOWN="300"

# Optional local transport for .nnslink profiles. These values are managed by
# nns-app link import / nns-app remote sync.
TRANSPORT_TYPE="direct"
TRANSPORT_REMOTE_HOST=""
TRANSPORT_REMOTE_PORT=""
TRANSPORT_LOCAL_PORT=""
TRANSPORT_CONFIG=""
# Used only by the automatic SSH-forward transport. The dedicated private key
# and pinned host-key file remain root-owned on the local machine.
TRANSPORT_SSH_TARGET=""
TRANSPORT_SSH_IDENTITY=""
TRANSPORT_SSH_KNOWN_HOSTS=""
TRANSPORT_SSH_REMOTE_PORT=""

# SSH management-plane metadata. In manual remote mode the VPN data path does
# not depend on SSH; automatic remote mode intentionally uses a supervised SSH
# local forward so no additional inbound cloud port is required.
REMOTE_MODE=""
REMOTE_ALIAS=""
REMOTE_GATEWAY=""
REMOTE_CLIENT=""
REMOTE_OWNER_ID=""
REMOTE_EXIT_APP=""
REMOTE_PROFILE_GENERATION=""
REMOTE_SERVER_FINGERPRINT=""
# Set after remote cleanup succeeds so a multi-app purge can be retried safely.
REMOTE_CLEANED="off"
# Ownership marker used only on hidden remote exits created by automatic mode.
REMOTE_MANAGED_OWNER_ID=""

# Engine-owned namespace network. Never copy these values to another environment.
NS_NAME="nns-$app"
NS_CIDR="$cidr"
HOST_ADDR="$host_addr"
NS_ADDR="$ns_addr"
VETH_HOST="$veth_host"
VETH_NS="$veth_ns"
CONFIG_EOF

    chown root:root "$file"
    chmod 0644 "$file"
    write_sudoers_for_app "$app" "$user"
    write_app_unit_dropin "$app"
    systemctl daemon-reload
    release_lock global

    log "Installed NNS app '$app'."
    log "Config:   $file"
    log "Profiles: $(profiles_dir "$app")"
    log "Upstream: ${normalized_via:-host}"
    log "Next:     sudo $USER_PATH add $app /path/to/profile.ovpn"
    log "          or: sudo $USER_PATH add $app /path/to/wireguard.conf"
    log "          or: sudo $USER_PATH add $app /path/to/anyconnect.oc"
    log "          or: sudo $USER_PATH add $app any [country]${normalized_via:+ --via $normalized_via}"
}

