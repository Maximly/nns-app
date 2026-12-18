#!/usr/bin/env bash
# Boot-readiness guards: dependent gateways must trust a fresh nns-online@
# activation instead of repeating external connectivity probes, and the
# online unit's StartLimitIntervalSec must stay in [Unit] where systemd
# honors it.
set -Eeuo pipefail
IFS=$'\n\t'
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export NNS_APP_SOURCE_ONLY=1 NNS_APP_LOCK_DIR="$TMP/locks"
# shellcheck source=/dev/null
source "$ROOT/install_linux"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

mkdir -p "$TMP/bin"
cat >"$TMP/bin/systemctl" <<'EOF_SYSTEMCTL'
#!/bin/bash
case "$1 $2" in
    "is-active --quiet")
        [[ "${ACTIVE_STUB:-0}" == 1 ]] && exit 0 || exit 1 ;;
    "show nns-online@"*)
        # show <unit> -p ActiveEnterTimestamp --value
        if [[ "${TS_STUB+x}" == x ]]; then printf '%s\n' "$TS_STUB"; fi
        exit 0 ;;
esac
exit 1
EOF_SYSTEMCTL
cat >"$TMP/bin/date" <<'EOF_DATE'
#!/bin/bash
if [[ "$1" == -d ]]; then
    if [[ "${UNPARSEABLE_STUB:-0}" == 1 ]]; then exit 0; fi
    printf '%s\n' "${TS_EPOCH_STUB:-0}"
else
    printf '%s\n' "${NOW_STUB:-0}"
fi
EOF_DATE
chmod +x "$TMP/bin/systemctl" "$TMP/bin/date"

check() {
    local expect=$1 rc
    # A subshell returning non-zero kills the parent under `set -e` in
    # bash 3.2, so capture the status with errexit suspended.
    set +e
    (
        export PATH="$TMP/bin:$PATH"
        online_unit_fresh testapp 60
    )
    rc=$?
    set -e
    [[ $rc -eq "$expect" ]] || fail "online_unit_fresh returned $rc (want $expect)"
}

# Active unit, activation 50s ago -> fresh, skip the duplicate probe.
ACTIVE_STUB=1 TS_STUB='Fri 2026-12-18 07:12:31 UTC' NOW_STUB=1000 TS_EPOCH_STUB=950 check 0
# Same, but activation 100s ago -> stale, full probe required.
ACTIVE_STUB=1 TS_STUB='Fri 2026-12-18 07:12:31 UTC' NOW_STUB=1000 TS_EPOCH_STUB=900 check 1
# Clock skew (activation in the future) -> treat as not fresh.
ACTIVE_STUB=1 TS_STUB='Fri 2026-12-18 07:12:31 UTC' NOW_STUB=900 TS_EPOCH_STUB=950 check 1
# Unit inactive -> not fresh.
ACTIVE_STUB=0 TS_STUB='Fri 2026-12-18 07:12:31 UTC' NOW_STUB=1000 TS_EPOCH_STUB=950 check 1
# Active but the timestamp is unavailable -> not fresh.
ACTIVE_STUB=1 TS_STUB='' NOW_STUB=1000 TS_EPOCH_STUB=950 check 1
# Active but the timestamp does not parse -> not fresh.
ACTIVE_STUB=1 TS_STUB='garbage' UNPARSEABLE_STUB=1 NOW_STUB=1000 TS_EPOCH_STUB=950 check 1

# The online unit's start-limit override must live in [Unit]: systemd
# silently ignores it in [Service], which re-enables the default start
# burst limits and delays gateway recovery after upstream flaps.
python3 - "$ROOT/install_linux" <<'PY_GUARD'
import sys

src = open(sys.argv[1]).read()
marker = "<<'ONLINE_UNIT_EOF'"
start = src.index(marker) + len(marker)
end = src.index("ONLINE_UNIT_EOF", start)
unit = src[start:end]
unit_sec = unit.index("[Unit]")
svc = unit.index("[Service]")
if "StartLimitIntervalSec=0" not in unit[unit_sec:svc]:
    raise SystemExit("StartLimitIntervalSec=0 missing from [Unit] of nns-online@.service")
if "StartLimitIntervalSec=0" in unit[svc:]:
    raise SystemExit("StartLimitIntervalSec=0 still present in [Service] of nns-online@.service")
print("unit start-limit placement OK")
PY_GUARD

echo "boot-readiness tests passed"
