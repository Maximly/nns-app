#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
INSTALLER="$ROOT/install_linux"
EXPECTED_VERSION=$(tr -d '[:space:]\r' < "$ROOT/VERSION")

bash -n "$INSTALLER"
python3 "$ROOT/tools/check_embedded_python.py" "$INSTALLER"
grep -Fq "_nns_version=\"$EXPECTED_VERSION\"" "$INSTALLER" || {
    echo "install_linux does not embed VERSION=$EXPECTED_VERSION; rebuild with ./build.sh" >&2
    exit 1
}
! grep -Fq '@@NNS_VERSION@@' "$INSTALLER" || {
    echo 'install_linux still contains @@NNS_VERSION@@ placeholder' >&2
    exit 1
}

# --version exercises the Linux installer entrypoint (blocked on Darwin).
if [[ "$(uname -s)" == Linux ]]; then
    version=$("$INSTALLER" --version)
    grep -Fxq "nns-app $EXPECTED_VERSION" <<<"$(head -n1 <<<"$version")"
fi

help=$("$INSTALLER" --help)
grep -Fq 'nns-app status' <<<"$help"
grep -Fq 'nns-app --install amnezia' <<<"$help"
grep -Fq 'nns-app --install openconnect|wireguard|amnezia' <<<"$help" || {
    echo 'help does not document the openconnect/wireguard add-on installers' >&2
    exit 1
}
grep -Fq 'install_wireguard_tools' "$INSTALLER" || {
    echo 'wireguard add-on installer missing from the installer' >&2
    exit 1
}
grep -Fq 'install_openconnect_tools' "$INSTALLER" || {
    echo 'openconnect add-on installer missing from the installer' >&2
    exit 1
}
grep -Fq 'install_backend_packages' "$INSTALLER" || {
    echo 'shared add-on package installer missing from the installer' >&2
    exit 1
}
# Only OpenVPN is a default dependency; other backends are explicit add-ons.
grep -Fq 'ip openvpn iptables curl ping setpriv sudo openssl' "$INSTALLER" || {
    echo 'base dependency list changed unexpectedly' >&2
    exit 1
}
if grep -Fq 'ip openvpn openconnect wg wg-quick' "$INSTALLER"; then
    echo 'add-on backends are still installed automatically' >&2
    exit 1
fi
grep -Fq 'nns-app --install openconnect' "$ROOT/README.md" || {
    echo 'README does not document the openconnect add-on installer' >&2
    exit 1
}
grep -Fq 'nns-app --install wireguard' "$ROOT/README.md" || {
    echo 'README does not document the wireguard add-on installer' >&2
    exit 1
}
grep -Fq 'nns-app myip [<app_or_gateway_name>]' <<<"$help"
grep -Fq 'nns-app gateway create' <<<"$help"
grep -Fq 'gateway create <name> --via <app> [--listen' <<<"$help"
grep -Fq 'nns-app gateway client export' <<<"$help"
grep -Fq 'nns-app client export <app_name> <client_name>' <<<"$help"
grep -Fq 'nns-app client remove <app_name> <client_name>' <<<"$help"
grep -Fq 'nns-app gateway web start' <<<"$help"
grep -Fq 'nns-app gateway web status' <<<"$help"
grep -Fq 'nns-app gateway web cert' <<<"$help" || {
    echo 'help does not document gateway web cert' >&2
    exit 1
}
grep -Fq 'gateway_web_cert_install' "$INSTALLER" || {
    echo 'web certificate install command missing from the installer' >&2
    exit 1
}
grep -Fq 'gateway_web_units_restart' "$INSTALLER" || {
    echo 'web bridge re-arm hook missing from the installer' >&2
    exit 1
}
grep -Fq 'nns-web-check@' "$INSTALLER" || {
    echo 'web data-plane checker units missing from the installer' >&2
    exit 1
}
grep -Fq 'OnActiveSec=30s' "$INSTALLER" || {
    echo 'web checker timer cannot fire its first run (OnActiveSec missing)' >&2
    exit 1
}
grep -Fq 'gateway_web_data_plane_verify' "$INSTALLER" || {
    echo 'web data-plane verify/repair hook missing from the installer' >&2
    exit 1
}
grep -Fq 'gateway_web_client_connected' "$INSTALLER" || {
    echo 'web-client connectivity reporting missing from the installer' >&2
    exit 1
}
grep -Fq 'nns-web-check@${WEB_INSTANCE_GATEWAY}.timer' "$INSTALLER" || {
    echo 'web bridge start does not arm the data-plane checker timer' >&2
    exit 1
}
grep -Fq 'gateway client add    <gateway_name> <client_name> [--access web|openvpn]' <<<"$help" || {
    echo 'help does not document web client access' >&2
    exit 1
}
grep -Fq -- '--format ovpn|nnslink|nnsweb' <<<"$help" || {
    echo 'help does not document the nnsweb export format' >&2
    exit 1
}
grep -Fq 'gateway_web_client_add' "$INSTALLER" || {
    echo 'web client implementation missing from the installer' >&2
    exit 1
}
grep -Fq '_web-proxy' "$INSTALLER" || {
    echo 'web bridge entry point missing from the installer' >&2
    exit 1
}
grep -Fq 'nns-web@' "$INSTALLER" || {
    echo 'web bridge unit template missing from the installer' >&2
    exit 1
}
# The companion Chrome extension must stay MV3, proxy-driven, and local-only.
python3 - "$ROOT/chrome/manifest.json" <<'PY_CHROME_MANIFEST'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["manifest_version"] == 3, data
assert "proxy" in data["permissions"], data
assert "privacy" in data["permissions"], data
assert "storage" in data["permissions"], data
assert "alarms" in data["permissions"], data
assert "nativeMessaging" not in data["permissions"], data
assert data["background"]["service_worker"] == "background.js", data
PY_CHROME_MANIFEST
grep -Fq 'chrome.proxy.settings.set' "$ROOT/chrome/background.js" || {
    echo 'extension does not steer the proxy' >&2
    exit 1
}
grep -Fq 'disable_non_proxied_udp' "$ROOT/chrome/background.js" || {
    echo 'extension lacks the WebRTC leak guard' >&2
    exit 1
}
grep -Fq 'nnsweb' "$ROOT/chrome/popup.js" || {
    echo 'extension popup does not handle nnsweb bundles' >&2
    exit 1
}
grep -Fq 'nns-web-ok' "$INSTALLER" || {
    echo 'bridge health endpoint missing from the installer' >&2
    exit 1
}
grep -Fq '"/register"' "$INSTALLER" || {
    echo 'bridge session registration endpoint missing from the installer' >&2
    exit 1
}
grep -Fq 'Access-Control-Allow-Origin' "$INSTALLER" || {
    echo 'bridge endpoints lack CORS support for extension fetches' >&2
    exit 1
}
if grep -Fq 'registerSession' "$ROOT/chrome/background.js"; then
    echo 'extension still performs legacy IP-session registration' >&2
    exit 1
fi
grep -Fq 'pendingAuthProfile' "$ROOT/chrome/background.js" || {
    echo 'pending profile must cover the initial-auth race' >&2
    exit 1
}
grep -Fq 'WEB_STRICT_AUTH:-1' "$INSTALLER" || {
    echo 'strict per-connection authentication must be the default' >&2
    exit 1
}
grep -Fq 'canary_insecure' "$INSTALLER" || {
    echo 'canary TLS verification must default to on (opt-out only)' >&2
    exit 1
}
grep -Fq 'RESP_407 if normalized_from_absolute' "$INSTALLER" || {
    echo 'proxy-form endpoint failures must challenge (407), not 403' >&2
    exit 1
}
grep -Fq 'UNPROTECTED' "$ROOT/chrome/background.js" || {
    echo 'honest unprotected state missing for lost proxy ownership' >&2
    exit 1
}
grep -Fq 'pendingAuth' "$ROOT/chrome/background.js" || {
    echo 'pending connection state must be persisted across worker restarts' >&2
    exit 1
}
grep -Fq 'chrome.webRequest.onCompleted' "$ROOT/chrome/background.js" || {
    echo 'auth retry state must be cleaned up when requests complete' >&2
    exit 1
}
grep -Fq 'must never disturb a running connection' "$ROOT/chrome/background.js" || {
    echo 'preload import must be idempotent (no disconnect on worker restart)' >&2
    exit 1
}
grep -Fq 'reconcileAfterRestart' "$ROOT/chrome/background.js" || {
    echo 'worker restart must reconcile the effective proxy' >&2
    exit 1
}
grep -Fq 'removedProfileIds' "$ROOT/chrome/background.js" || {
    echo 'removed profiles must be tombstoned against preload resurrection' >&2
    exit 1
}
grep -Fq 'settings.onChange' "$ROOT/chrome/background.js" || {
    echo 'proxy ownership changes must be monitored immediately' >&2
    exit 1
}
grep -Fq 'endpoint changed: disconnect first' "$ROOT/chrome/background.js" || {
    echo 'connected profile replacement must be transactional' >&2
    exit 1
}
grep -Fq 'Actual bytes flowed' "$INSTALLER" || {
    echo 'health ground truth must require real traffic, not bare TCP connects' >&2
    exit 1
}
grep -Fq 'PROBE_BUDGET' "$INSTALLER" || {
    echo 'health probe must be budgeted within the fetch timeout' >&2
    exit 1
}
grep -Fq 'healthz' "$ROOT/chrome/background.js" || {
    echo 'extension lacks the bridge health check' >&2
    exit 1
}
grep -Fq 'nns-web-egress-failed' "$INSTALLER" || {
    echo 'bridge egress probe marker missing from the installer' >&2
    exit 1
}
grep -Fq 'chrome.alarms' "$ROOT/chrome/background.js" || {
    echo 'extension lacks recovery alarms' >&2
    exit 1
}
# The recovery alarm must be armed on every connect (degraded first connects
# still retry), so the create call appears in connect() and onStartup() only.
[[ "$(grep -c 'chrome.alarms.create(RECOVER_ALARM' "$ROOT/chrome/background.js")" == 2 ]] || {
    echo 'recovery alarm is not created unconditionally on connect and startup' >&2
    exit 1
}
grep -Fq 'The proxy is cleared ONLY by an explicit disconnect' "$ROOT/chrome/background.js" || {
    echo 'fail-closed invariant missing (proxy cleared only on explicit disconnect)' >&2
    exit 1
}
grep -Fq 'runExclusive' "$ROOT/chrome/background.js" || {
    echo 'connection operations are not serialized' >&2
    exit 1
}
grep -Fq 'connectedId' "$ROOT/chrome/background.js" || {
    echo 'selected vs connected profile split missing' >&2
    exit 1
}
grep -Fq 'GUIDANCE.tunnel' "$ROOT/chrome/background.js" || {
    echo 'failure classification guidance missing' >&2
    exit 1
}
grep -Fq 'webRTCIPHandlingPolicy.clear' "$ROOT/chrome/background.js" || {
    echo 'webrtc policy release on disconnect missing' >&2
    exit 1
}
grep -Fq 'proxyIsOurs' "$ROOT/chrome/background.js" || {
    echo 'transactional proxy/state reconciliation missing' >&2
    exit 1
}
grep -Fq 'proxyMatches' "$ROOT/chrome/background.js" || {
    echo 'proxy endpoint verification missing' >&2
    exit 1
}
grep -Fq 'the current proxy merely carries the opaque TLS tunnel' "$ROOT/chrome/background.js" || {
    echo 'gateway-switch registration must stay TLS-protected to the target' >&2
    exit 1
}
grep -Fq 'webRTCIPHandlingPolicy.get' "$ROOT/chrome/background.js" || {
    echo 'webrtc leak guard verification missing' >&2
    exit 1
}
grep -Fq 'removeProfile' "$ROOT/chrome/background.js" || {
    echo 'profile removal is not serialized through the operation queue' >&2
    exit 1
}
grep -Fq 'importProfile' "$ROOT/chrome/background.js" || {
    echo 'profile import is not serialized through the operation queue' >&2
    exit 1
}
grep -Fq 'check_bearer(head)' "$INSTALLER" || {
    echo 'direct healthz is not credential-gated (external probe abuse)' >&2
    exit 1
}
grep -Fq 'webRequestAuthProvider' "$ROOT/chrome/manifest.json" || {
    echo 'extension cannot answer proxy auth challenges (webRequestAuthProvider missing)' >&2
    exit 1
}
grep -Fq '"minimum_chrome_version": "124"' "$ROOT/chrome/manifest.json" || {
    echo 'extension must require Chrome 124+ (proxy onAuthRequired fix)' >&2
    exit 1
}
grep -Fq 'onAuthRequired' "$ROOT/chrome/background.js" || {
    echo 'extension lacks the automatic proxy auth handler' >&2
    exit 1
}
grep -Fq 'WEB_STRICT_AUTH' "$INSTALLER" || {
    echo 'bridge lacks the strict per-connection auth toggle' >&2
    exit 1
}
grep -Fq 'recent_success' "$INSTALLER" || {
    echo 'bridge must treat real tunnel traffic as health ground truth' >&2
    exit 1
}
grep -Fq 'removedProfileIds: \[\]' "$ROOT/chrome/background.js" || {
    echo 'tombstones must be part of the storage defaults' >&2
    exit 1
}
grep -Fq 'proxyIsOurs()' "$ROOT/chrome/background.js" | grep -Fq '.then' || {
    echo 'ownership loss must be processed immediately on proxy changes' >&2
    exit 1
}
grep -Fq 'intent-held' "$ROOT/chrome/background.js" || {
    echo 'profile removal must be driven by connection intent, not connected flag' >&2
    exit 1
}
grep -Fq 'answering an auth challenge proves nothing' "$ROOT/chrome/background.js" || {
    echo 'bridge verdict must be the only connectivity evidence' >&2
    exit 1
}
if grep -Fq 'lastAuthChallengeAt' "$ROOT/chrome/background.js"; then
    echo 'auth challenges must not override bridge health verdicts' >&2
    exit 1
fi
grep -Fq 'recoveryQueued' "$ROOT/chrome/background.js" || {
    echo 'recovery requests must coalesce (one running, one pending)' >&2
    exit 1
}
grep -Fq 'never briefly displays ON' "$ROOT/chrome/background.js" || {
    echo 'restart reconciliation must verify before leaving the connecting state' >&2
    exit 1
}
grep -Fq 'Cold start: the persisted pending profile' "$ROOT/chrome/background.js" || {
    echo 'auth handler must read persisted pending state on cold start' >&2
    exit 1
}
grep -Fq 'ownership transitions must never be dropped' "$ROOT/chrome/background.js" || {
    echo 'all ownership transitions must be processed immediately' >&2
    exit 1
}
grep -Fq 'Atomic bootstrap' "$ROOT/chrome/background.js" || {
    echo 'preload import must persist profile and completion flag atomically' >&2
    exit 1
}
grep -Fq 'reclaimProxy' "$ROOT/chrome/background.js" || {
    echo 'explicit proxy reclaim after ownership loss missing' >&2
    exit 1
}
grep -Fq 'Reclaim proxy' "$ROOT/chrome/popup.js" || {
    echo 'popup must offer an explicit reclaim action' >&2
    exit 1
}
grep -Fq 'sole arbiter of the blocked state' "$ROOT/chrome/background.js" || {
    echo 'individual proxy errors must not flip the badge; health check arbitrates' >&2
    exit 1
}
grep -Fq 'requestId' "$ROOT/chrome/background.js" || {
    echo 'auth retry cap must count per request, not per challenge' >&2
    exit 1
}
grep -Fq 'wrap_socket(upstream' "$INSTALLER" || {
    echo 'health probe does not verify TLS/HTTP reachability' >&2
    exit 1
}
grep -Fq 'disconnect' "$ROOT/chrome/popup.js" || {
    echo 'popup does not disconnect before removing a connected profile' >&2
    exit 1
}
grep -Fq 'chrome/' "$ROOT/README.md" || {
    echo 'README does not reference the Chrome extension' >&2
    exit 1
}
# The sideload installer must exist from the build, embed the packaged
# extension with the release version, and trust certificates on both OSes.
[[ -x "$ROOT/install_chrome" ]] || {
    echo 'build.sh did not produce install_chrome' >&2
    exit 1
}
grep -Fq -- '--load-extension' "$ROOT/install_chrome" || {
    echo 'install_chrome does not attempt to load the extension' >&2
    exit 1
}
grep -Fq 'security add-trusted-cert' "$ROOT/install_chrome" || {
    echo 'install_chrome lacks macOS certificate trust' >&2
    exit 1
}
grep -Fq 'update-ca-certificates' "$ROOT/install_chrome" || {
    echo 'install_chrome lacks Linux certificate trust' >&2
    exit 1
}
grep -Fq 'Load unpacked' "$ROOT/install_chrome" || {
    echo 'install_chrome lacks the Load unpacked instructions' >&2
    exit 1
}
grep -Fq -- '--uninstall' "$ROOT/install_chrome" || {
    echo 'install_chrome lacks --uninstall' >&2
    exit 1
}
grep -Fq 'Darwin) EXT_DIR="$HOME/Library/Application Support/nns-app/chrome-extension" ;;' "$ROOT/install_chrome" || {
    echo 'install_chrome does not use the standard application support location on macOS' >&2
    exit 1
}
grep -Fq 'Cmd+Shift+G' "$ROOT/install_chrome" || {
    echo 'install_chrome lacks the macOS file-picker tip' >&2
    exit 1
}
grep -Fq 'preload.json' "$ROOT/install_chrome" || {
    echo 'install_chrome does not preload the bundle for the extension' >&2
    exit 1
}
grep -Fq 'preload.json' "$ROOT/chrome/background.js" || {
    echo 'extension does not auto-import the preloaded bundle' >&2
    exit 1
}
"$ROOT/install_chrome" --version |
    grep -Fxq "nns-app install_chrome $EXPECTED_VERSION" || {
    echo 'install_chrome --version mismatch' >&2
    exit 1
}
python3 - "$ROOT/install_chrome" "$EXPECTED_VERSION" <<'PY_CHROME_INSTALLER'
import base64
import io
import json
import pathlib
import sys
import zipfile


def chrome_version(raw):
    parts = []
    for segment in raw.split("."):
        if segment.isdigit():
            parts.append(str(int(segment)))
        else:
            break
    parts = parts[:4]
    return ".".join(parts) if parts else "0"


text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
marker = "__NNS_CHROME_PAYLOAD_BEGIN__\n"
payload = text.rsplit(marker, 1)[1]
with zipfile.ZipFile(io.BytesIO(base64.b64decode(payload))) as archive:
    names = set(archive.namelist())
    packaged = json.loads(archive.read("manifest.json").decode("utf-8"))
assert {"manifest.json", "background.js", "popup.html", "popup.js"} <= names, names
assert packaged["version"] == chrome_version(sys.argv[2]), packaged
assert packaged["version_name"] == sys.argv[2], packaged
PY_CHROME_INSTALLER
grep -Fq 'nns-app remote connect' <<<"$help"
grep -Fq 'nns-app link import' <<<"$help"
grep -Fq -- '--backend inherit' <<<"$help"
grep -Fq -- '--transport direct|stunnel|cloak' <<<"$help"
grep -Fq -- '--server-name <cloak-decoy-host>' <<<"$help"
grep -Fq -- 'via --remote <user@host>' <<<"$help"
grep -Fq 'nns-app purge [--local-only]' <<<"$help"
grep -Fq 'nns-app repair [--local-only]' <<<"$help"
grep -Fq 'nns-app remove  <app_name> [--local-only]' <<<"$help"
grep -Fq 'remote_auto_cleanup_internal' "$INSTALLER"
grep -Fq 'remote_auto_cleanup_app' "$INSTALLER"
grep -Fq 'remote_auto_command "$alias" cleanup "$owner"' "$INSTALLER"
grep -Fq 'cfg_set "$app" REMOTE_CLEANED on' "$INSTALLER"
grep -Fq 'remove_app "$exit_app" local-only' "$INSTALLER"
grep -Fq 'REMOTE_MANAGED_OWNER_ID' "$INSTALLER"
grep -Fq 'remote_auto_reconcile_owner_markers' "$INSTALLER"
grep -Fq 'remote_auto_install' "$INSTALLER"
grep -Fq 'remote_auto_deploy_internal' "$INSTALLER"
grep -Fq 'remote_auto_find_shared_pool' "$INSTALLER"
grep -Fq 'remote_auto_find_shared_profile' "$INSTALLER"
grep -Fq 'remote_auto_wait_provider_ipv4' "$INSTALLER"
grep -Fq 'remote_auto_snapshot_provider_ipv4s' "$INSTALLER"
grep -Fq 'start_app "$exit_app" probe __default__' "$INSTALLER"
grep -Fq 'PROVIDER_VPN_IPV4' "$INSTALLER"
grep -Fq 'POOL_ID' "$INSTALLER"
grep -Fq 'remote exit' "$ROOT/README.md"
autostart_sets=$(grep -Fc 'cfg_set "$app" AUTOSTART on' "$INSTALLER")
(( autostart_sets >= 2 )) || {
    echo 'automatic-remote install/deploy does not enable boot startup' >&2
    exit 1
}
grep -Fq 'log "Automatic remote '"'"'$app'"'"' is ready, started, and enabled for boot."' "$INSTALLER" || {
    echo 'automatic-remote deployment does not start the local environment' >&2
    exit 1
}
grep -Fq 'TRANSPORT_SSH_REMOTE_PORT' "$INSTALLER"
grep -Fq 'ServerAliveInterval=15' "$INSTALLER"
grep -Fq 'ControlMaster=yes' "$INSTALLER"
grep -Fq 'openvpn:ssh' "$INSTALLER"
grep -Fq "Transport 'ssh' is managed internally by install --via-remote." "$INSTALLER"
grep -Fq 'cfg_set "$app" VPN_TYPE inherit' "$INSTALLER"
grep -Fq 'TRANSPORT_TYPE' "$INSTALLER"
grep -Fq 'nnslink_manifest_read' "$INSTALLER"
grep -Fq 'StrictHostKeyChecking=yes' "$INSTALLER"
grep -Fq -- '-s "$TRANSPORT_REMOTE_HOST"' "$INSTALLER"
grep -Fq -- '-p "$TRANSPORT_REMOTE_PORT"' "$INSTALLER"
grep -Fq 'namespace_ref_id /proc/self/ns/net' "$INSTALLER"
if grep -Fq 'readlink "/run/netns/$NS_NAME"' "$INSTALLER"; then
    echo 'named namespace identity incorrectly uses readlink' >&2
    exit 1
fi

if grep -Eq 'install[[:space:]]+-d[^[:cntrl:]]*(/sys/fs/cgroup|/sys/kernel/security)' "$INSTALLER"; then
    echo 'run helper attempts to chmod a kernel-managed mount point' >&2
    exit 1
fi
grep -Fq 'mkdir -p -- "$mountpoint"' "$INSTALLER"
grep -Fq 'command_needs_namespaced_snap_mounts "$command_name"' "$INSTALLER"
grep -Fq 'desktop_session_can_launch_helpers' "$INSTALLER"
compat_call_count=$(grep -Fc 'if run_context_needs_snap_compat "$1"; then' "$INSTALLER")
(( compat_call_count >= 2 )) || {
    echo 'desktop descendant Snap compatibility is not applied to both mounts and DNS proxy' >&2
    exit 1
}
if grep -Fq 'prepare_namespaced_desktop_mounts' "$INSTALLER"; then
    echo 'obsolete unconditional desktop-mount helper found' >&2
    exit 1
fi

# Desktop applications must retain enough session identity for Chromium's
# oscrypt/safeStorage backend selection while the launcher still uses env -i.
for desktop_var in \
    DBUS_SESSION_BUS_ADDRESS \
    XDG_CURRENT_DESKTOP \
    XDG_SESSION_DESKTOP \
    XDG_SESSION_TYPE \
    DESKTOP_SESSION \
    GDMSESSION \
    GNOME_KEYRING_CONTROL \
    KDE_FULL_SESSION \
    KDE_SESSION_VERSION; do
    count=$(grep -o "$desktop_var" "$INSTALLER" | wc -l)
    (( count >= 2 )) || {
        echo "desktop session variable is not preserved through both launcher stages: $desktop_var" >&2
        exit 1
    }
done


grep -Fq '$ENGINE_PATH myloc $app' "$INSTALLER" || {
    echo 'per-app sudoers does not allow explicit myloc inspection' >&2
    exit 1
}
grep -Fq 'nns-app myloc [<app_or_gateway_name>] [--json]' <<<"$help" || {
    echo 'myloc help missing' >&2
    exit 1
}
grep -Fq 'nns-app restart [-i|--ignore-start-error]' <<<"$help" || {
    echo 'restart help missing' >&2
    exit 1
}
grep -Fq '$ENGINE_PATH myip $app' "$INSTALLER" || {
    echo 'per-app sudoers does not allow explicit myip inspection' >&2
    exit 1
}
grep -Fq 'if [[ ( "$cmd" == myip || "$cmd" == myloc ) && $# -eq 1 ]]' "$INSTALLER" || {
    echo 'context-only myip still requires sudo' >&2
    exit 1
}
grep -Fq '"NNS_APP_CONTEXT=$app"' "$INSTALLER" || {
    echo 'run does not export an explicit app context for context-aware myip' >&2
    exit 1
}
grep -Fq 'detected_app=$(current_nns_app' "$INSTALLER" || {
    echo 'myip does not auto-detect the current nns-app namespace' >&2
    exit 1
}
grep -Fq 'Remote host:' "$INSTALLER" || {
    echo 'myip does not report automatic-remote route information' >&2
    exit 1
}
grep -Fq 'write_sudoers_for_app "$app" "$APP_USER"' "$INSTALLER" || {
    echo 'engine upgrade does not refresh existing per-app sudoers rules' >&2
    exit 1
}

# The caller's command-search path must survive sudo secure_path under a
# dedicated variable, and it must be applied only in the final user process.
grep -Fq 'export NNS_APP_RUN_PATH=${PATH-}' "$INSTALLER" || {
    echo 'run wrapper does not capture the invoking user PATH' >&2
    exit 1
}
grep -Fq 'env_keep += "NNS_APP_RUN_PATH ' "$INSTALLER" || {
    echo 'sudoers does not preserve the dedicated run PATH variable' >&2
    exit 1
}
grep -Fq 'run_path=$(compose_user_run_path "${NNS_APP_RUN_PATH:-}")' "$INSTALLER" || {
    echo 'run helper does not restore the caller PATH after privilege dropping' >&2
    exit 1
}
if grep -Fq '"PATH=/usr/local/bin:/usr/bin:/bin:/snap/bin"' "$INSTALLER"; then
    echo 'run helper still replaces the user PATH with the old minimal path' >&2
    exit 1
fi

grep -Fq 'nns-online@.service' "$INSTALLER"
grep -Fq 'nns-dns@.service' "$INSTALLER"
grep -Fq '_dns-proxy %i' "$INSTALLER"
grep -Fq 'ensure_snap_dns_proxy "$app"' "$INSTALLER"
grep -Fq '127.0.0.53' "$INSTALLER"
grep -Fq 'os.setuid(nobody.pw_uid)' "$INSTALLER"
grep -Fq 'Namespace DNS:     proxy active on 127.0.0.53:53' "$INSTALLER"
grep -Fq 'nns-watchdog@.service' "$INSTALLER"
grep -Fq 'nns-watchdog@.timer' "$INSTALLER"
grep -Fq '_watchdog %i' "$INSTALLER"
grep -Fq 'WATCHDOG_MODE="auto"' "$INSTALLER"
grep -Fq 'nns-gateway-crl-refresh@.timer' "$INSTALLER"
grep -Fq '"$DNS_PROXY_UNIT"' "$INSTALLER"
grep -Fq 'systemctl enable --now "nns-gateway-crl-refresh@${gateway}.timer"' "$INSTALLER"
grep -Fq 'gateway_crl_valid_for "$pki/crl.pem" 1' "$INSTALLER"
grep -Fq 'gateway_crl_valid_for "$pki/crl.pem" 604800' "$INSTALLER"
if grep -Fq -- '-noout -checkend' "$INSTALLER"; then
    echo 'openssl crl incorrectly uses the x509-only -checkend option' >&2
    exit 1
fi
grep -Fq 'during $failed_stage; staged files were removed' "$INSTALLER"
grep -Fq 'delimiter="\t"' "$INSTALLER"
grep -Fq 'iif "$tunnel_dev"' "$INSTALLER"
grep -Fq 'NNS_APP_SOURCE_ONLY' "$INSTALLER"
grep -Fq 'NNS_APP_LOCK_DIR' "$INSTALLER"
grep -Fq 'iif "$GATEWAY_TUN"' "$INSTALLER"
grep -Fq "printf 'dev-type tun\\n'" "$INSTALLER" || {
    echo 'managed gateway server config does not declare custom device as TUN' >&2
    exit 1
}
grep -Fq 'systemctl stop "nns-gateway@${gateway}.service"' "$INSTALLER" || {
    echo 'failed gateway startup can leave a systemd restart loop running' >&2
    exit 1
}
grep -Fq '(( $# >= 2 )) || die "_gateway-tun-up requires gateway_name."' "$INSTALLER" || {
    echo 'OpenVPN up callback still rejects appended tunnel arguments' >&2
    exit 1
}
grep -Fq 'ip link del "$GATEWAY_TUN"' "$INSTALLER" || {
    echo 'gateway teardown does not remove a stale managed TUN interface' >&2
    exit 1
}
grep -Fq 'PartOf=nns-netns@%i.service' "$INSTALLER" || {
    echo 'VPN backend unit does not propagate namespace restarts' >&2
    exit 1
}
grep -Fq 'PartOf=nns-openvpn@%i.service' "$INSTALLER" || {
    echo 'online unit does not propagate VPN backend restarts' >&2
    exit 1
}
grep -Fq 'PartOf=nns-online@$via.service' "$INSTALLER" || {
    echo 'upstream drop-ins do not propagate online-path restarts' >&2
    exit 1
}
grep -Fq 'restart_gateways_via_app' "$INSTALLER" || {
    echo 'no explicit dependent-gateway recovery after app-chain rebuild' >&2
    exit 1
}
grep -Fq 'systemctl enable "nns-gateway@${gateway}.service" >/dev/null' "$INSTALLER" || {
    echo 'gateway creation does not enable the unit for boot' >&2
    exit 1
}
grep -Fq 'systemctl enable "nns-gateway@${gateway}.service" >/dev/null 2>&1 || true' "$INSTALLER" || {
    echo 'install metadata refresh does not reconcile gateway enablement' >&2
    exit 1
}
grep -Fq 'enabled gateway' "$INSTALLER" >/dev/null || {
    echo 'repair does not reconcile gateway enablement' >&2
    exit 1
}
grep -Fq 'A running app must survive a reboot' "$INSTALLER" || {
    echo 'start_app no longer keeps running app units enabled for boot' >&2
    exit 1
}
grep -Fq 'An explicitly stopped app with AUTOSTART=off must stay stopped' "$INSTALLER" || {
    echo 'explicit stop does not disable units for AUTOSTART=off apps' >&2
    exit 1
}
grep -Fq 'explicitly stopped environment stays stopped after a reboot' "$INSTALLER" || {
    echo 'AUTOSTART documentation comment not updated' >&2
    exit 1
}
grep -Fq 'Keep the boot restore contract' "$INSTALLER" || {
    echo 'repair does not re-enable units for running apps' >&2
    exit 1
}
grep -Fq 'CONTRIBUTING.md' "$ROOT/README.md"
test -s "$ROOT/CONTRIBUTING.md"
test ! -e "$ROOT/ARCHITECTURE.md"

if grep -Fq 'ip route flush table "$ROUTE_TABLE"' "$INSTALLER"; then
    echo 'unsafe route-table flush found' >&2
    exit 1
fi

if grep -Fq 'while ip rule del priority "$RULE_PRIORITY"' "$INSTALLER"; then
    echo 'unsafe priority-only rule deletion loop found' >&2
    exit 1
fi

if grep -Fq 'rm -f "$tmp" "$backup"' "$INSTALLER"; then
    echo 'directory cleanup uses rm -f instead of rm -rf' >&2
    exit 1
fi

grep -Fq "**Current release:** $EXPECTED_VERSION" "$ROOT/README.md"
grep -Fq '## Quick start' "$ROOT/README.md"
grep -Fq '## Quick start' "$ROOT/README.md"
grep -Fq 'nns-app install work-vpn' "$ROOT/README.md"
grep -Fq 'sudo ./install_linux --local-only' "$ROOT/README.md"
grep -Fq 'remote_auto_refresh_configured_nodes' "$INSTALLER"
grep -Fq "install --local-only; sudo /bin/bash '\$remote_tmp' _remote-auto-authorize" "$INSTALLER"
grep -Fq '### Remote VPN exit' "$ROOT/README.md"
grep -Fq 'nns-app install remote-work via --remote user@remote.example' "$ROOT/README.md"
grep -Fq 'nns-app run work-vpn ip route get 10.77.0.53' "$ROOT/README.md"
grep -Fq 'nns-app export ovpn office-server --client laptop' "$ROOT/README.md"
grep -Fq 're-export profiles when public endpoints' "$ROOT/README.md"
grep -Fq 'nns-app client revoke office-server laptop' "$ROOT/README.md"
grep -Fq 'remote_auto_public_export_internal' "$INSTALLER"
grep -Fq 'remote_auto_public_revoke_internal' "$INSTALLER"
grep -Fq 'remote_auto_public_gateway_name' "$INSTALLER"
grep -Fq -- '--embedded' "$INSTALLER"
grep -Fq 'OPENVPN_COMPAT="$openvpn_compat"' "$INSTALLER"
grep -Fq "printf 'tls-auth %s 0\\n'" "$INSTALLER"
grep -Fq 'public-export)' "$INSTALLER"
grep -Fq 'public-revoke)' "$INSTALLER"
grep -Fq 'nns-app add work-vpn any' "$ROOT/README.md"
grep -Fq 'nns-app add work-vpn any JP' "$ROOT/README.md"
grep -Fq 'relay selection and probing occur on the remote host' "$ROOT/README.md"
grep -Fq 'VPN Gate relay' "$ROOT/README.md"
grep -Fq 'add_selected_profile_for_app' "$INSTALLER"
grep -Fq 'remote_auto_add_any_profile "$app" "$country" "$force_refresh"' "$INSTALLER"
grep -Fq 'deploy-any)' "$INSTALLER"
grep -Fq 'Selection, CSV download, endpoint probing, and profile decoding' "$INSTALLER"
grep -Fq 'OpenVPN 2.6+' "$ROOT/README.md"
grep -Fq 'Ubuntu and Fedora tested' "$ROOT/README.md"
grep -Fq 'iptables-nft' "$ROOT/README.md"
grep -Fq 'nns-app-forward' "$ROOT/README.md"
grep -Fq "fedora:iptables) printf 'iptables-nft\\n'" "$INSTALLER"
grep -Fq "fedora:ip) printf 'iproute\\n'" "$INSTALLER"
grep -Fq "fedora:ping) printf 'iputils\\n'" "$INSTALLER"
grep -Fq "fedora:ssh|fedora:scp) printf 'openssh-clients\\n'" "$INSTALLER"
grep -Fq 'command -v dnf5' "$INSTALLER"
grep -Fq 'openvpn_supports_dns_updown' "$INSTALLER"
grep -Fq 'validate_anyconnect' "$INSTALLER"
grep -Fq 'openconnect_exec' "$INSTALLER"
grep -Fq 'openconnect_hook' "$INSTALLER"
grep -Fq 'openconnect_login' "$INSTALLER"
grep -Fq 'nns-app oc-login <app_name>' "$INSTALLER"
grep -Fq 'anyconnect) app_type=vpn-client/oc' "$INSTALLER"
grep -Fq 'anyconnect_auth_failure_detected "$app"' "$INSTALLER"
grep -Fq 'oc_stop_result=auth-required' "$INSTALLER"
grep -Fq 'oc_stop_result=config-required' "$INSTALLER"
grep -Fq 'anyconnect_cert_failure_detected' "$INSTALLER"
grep -Fq "*:openconnect) printf 'openconnect\\n'" "$INSTALLER"
grep -Fq 'openconnect_binary' "$INSTALLER"
grep -Fq 'nns-app add corporate ~/corp.oc' "$ROOT/README.md"
grep -Fq 'AnyConnect / OpenConnect client' "$ROOT/README.md"
grep -Fq 'sync_readme_version' "$ROOT/build.sh" || {
    echo 'build.sh does not keep the README release line in sync with VERSION' >&2
    exit 1
}
grep -Fq '**Current release:**' "$ROOT/README.md" || {
    echo 'README.md lost its **Current release:** marker line' >&2
    exit 1
}
grep -Fq 'nns_unprivileged_group' "$INSTALLER"
grep -Fq 'firewalld_ensure_integration' "$INSTALLER"
grep -Fq 'firewalld_interface_add "$VETH_HOST"' "$INSTALLER"
grep -Fq 'firewalld_interface_add "$tunnel_dev"' "$INSTALLER"
grep -Fq 'firewalld_remove_integration' "$INSTALLER"
grep -Fq 'gateway_public_firewall_up' "$INSTALLER"
grep -Fq 'gateway_public_firewall_down' "$INSTALLER"
grep -Fq 'ufw allow "$port/$proto" comment "$marker"' "$INSTALLER"
grep -Fq 'ufw delete allow "$port/$proto" comment "$marker"' "$INSTALLER"
grep -Fq -- '--add-port="$port/$proto"' "$INSTALLER"
grep -Fq -- '--remove-port="$port/$proto"' "$INSTALLER"
grep -Fq 'Network and firewall resources are owned by nns-app' "$ROOT/README.md"
grep -Fq 'cloud firewall policies or router port forwarding are' "$ROOT/README.md"
grep -Fq 'restore_selinux_contexts' "$INSTALLER"
if grep -Fq '/usr/sbin/openvpn' "$INSTALLER"; then
    echo 'hard-coded Ubuntu OpenVPN path remains in installer' >&2
    exit 1
fi

# Public documentation uses generic examples only.
for expected_name in \
    work-vpn \
    upstream-vpn \
    remote-work \
    relay-gateway \
    dev-sandbox \
    corp.example; do
    grep -Fq "$expected_name" "$ROOT/README.md"
done

if grep -Eqi 'experimental release|status:[[:space:]]*experimental' "$ROOT/README.md"; then
    echo 'stale experimental notice found in README' >&2
    exit 1
fi

if grep -Fq '/root/' \
    "$ROOT/README.md" \
    "$ROOT/src/00-preamble.sh" \
    "$INSTALLER"; then
    echo 'root-specific path found in public documentation or help' >&2
    exit 1
fi

if grep -Fq '~/Downloads/' \
    "$ROOT/README.md" \
    "$ROOT/src/00-preamble.sh" \
    "$INSTALLER"; then
    echo 'desktop-specific Downloads path found in public documentation or help' >&2
    exit 1
fi

private_pattern='ma''xim@|ml''cloud|ml''host|Sande''fjord|92c3''7155|193[.]200[.]221'
if grep -Eqi "$private_pattern" \
    "$ROOT/README.md" \
    "$ROOT/tests/test-functions.sh" \
    "$ROOT/src/00-preamble.sh"; then
    echo 'deployment-specific example data found in public material or tests' >&2
    exit 1
fi

before=$(sha256sum "$INSTALLER" | awk '{print $1}')
"$ROOT/build.sh" >/dev/null
after=$(sha256sum "$INSTALLER" | awk '{print $1}')
[[ "$before" == "$after" ]] || {
    echo 'build is not deterministic' >&2
    exit 1
}

# An expanded config heredoc must never contain shell command substitutions.
config_block=$(sed -n '/cat >"$file" <<CONFIG_EOF/,/^CONFIG_EOF$/p' "$ROOT/src/20-install.sh")
if grep -Fq '`' <<<"$config_block" || grep -Fq '$(' <<<"$config_block"; then
    echo 'generated app config heredoc contains shell command substitution' >&2
    exit 1
fi
if grep -Fq '"${quoted[*]}"' "$INSTALLER"; then
    echo 'remote command arguments are joined through global IFS' >&2
    exit 1
fi
grep -Fq 'temp="$temp_dir/$profile_name"' "$INSTALLER" || {
    echo 'automatic remote upload does not preserve the sanitized profile name' >&2
    exit 1
}



grep -Fq "assert_destructive_command_from_host \"stop '\$app'\"" "$INSTALLER" || {
    echo 'FAIL: stop does not guard against being invoked inside an nns-app namespace' >&2
    exit 1
}
grep -Fq "assert_destructive_command_from_host \"remove '\$app'\"" "$INSTALLER" || {
    echo 'FAIL: remove does not guard against being invoked inside an nns-app namespace' >&2
    exit 1
}
grep -Fq 'assert_destructive_command_from_host "purge nns-app"' "$INSTALLER" || {
    echo 'FAIL: purge does not guard against being invoked inside an nns-app namespace' >&2
    exit 1
}


grep -Fq 'readonly VPNGATE_PROBE_TIMEOUT=12' "$INSTALLER"
grep -Fq '<auth-user-pass>' "$INSTALLER"
grep -Fq 'OpenVPN tunnel initialization completed' "$INSTALLER"
grep -Fq 'if "Initialization Sequence Completed" in log_text' "$INSTALLER"
if grep -Fq '"Peer Connection Initiated" in log_text' "$INSTALLER"; then
    echo 'VPN Gate probe still accepts TLS-only peer connection' >&2
    exit 1
fi
grep -Fq 'Availability and trust of volunteer relays vary' "$ROOT/README.md"

grep -Fq 'nns-app list [apps|namespaces|gateways|clients|all]' "$INSTALLER" || {
    echo 'extended list usage is missing' >&2
    exit 1
}
grep -Fq 'list_managed_objects' "$INSTALLER" || {
    echo 'default combined local inventory is missing' >&2
    exit 1
}
grep -Fq 'list_all_objects' "$INSTALLER" || {
    echo 'list all implementation is missing' >&2
    exit 1
}
grep -Fq 'list_gateways_overview' "$INSTALLER" || {
    echo 'list gateway implementation is missing' >&2
    exit 1
}
grep -Fq 'list_external_clients_overview' "$INSTALLER" || {
    echo 'list clients implementation is missing' >&2
    exit 1
}
grep -Fq 'remote_auto_topology_internal' "$INSTALLER" || {
    echo 'automatic-remote status topology implementation is missing' >&2
    exit 1
}
grep -Fq 'inventory-gateways)' "$INSTALLER" || {
    echo 'automatic-remote gateway inventory operation is missing' >&2
    exit 1
}
grep -Fq 'inventory-clients)' "$INSTALLER" || {
    echo 'automatic-remote client inventory operation is missing' >&2
    exit 1
}
for list_form in 'list all' 'list gateway' 'list clients'; do
    grep -Fq '$ENGINE_PATH '"$list_form" "$INSTALLER" || {
        echo "per-app sudoers does not allow $list_form" >&2
        exit 1
    }
done
grep -Fq 'nns-app list all' "$ROOT/README.md" || {
    echo 'README does not document list all' >&2
    exit 1
}



grep -Fq 'nns-app repair [--local-only]' "$INSTALLER" || {
    echo 'repair usage is missing' >&2
    exit 1
}
grep -Fq 'remote_auto_repair_internal' "$INSTALLER" || {
    echo 'automatic-remote repair implementation is missing' >&2
    exit 1
}
grep -Fq 'repair_remote_state_record' "$INSTALLER" || {
    echo 'strict remote-state repair parser is missing' >&2
    exit 1
}
grep -Fq 'repair_ufw_orphan_rules' "$INSTALLER" || {
    echo 'UFW repair implementation is missing' >&2
    exit 1
}
grep -Fq 'repair_gateway_abandoned_certs' "$INSTALLER" || {
    echo 'gateway certificate repair implementation is missing' >&2
    exit 1
}

echo 'Static tests passed.'
