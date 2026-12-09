#!/usr/bin/env python3
"""Build the self-contained install_chrome sideload installer.

Usage: package-chrome-installer.py <repo_root> <installer_out>

Embeds the packaged extension zip (built in memory by package-chrome.py) into
a bash script that unpacks it to ~/.nns-app/chrome-extension and, when given
a .nnsweb bundle or PEM file, trusts the bridge certificate on macOS/Linux.
"""
import base64
import importlib.util
import os
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("package_chrome", HERE / "package-chrome.py")
package_chrome = importlib.util.module_from_spec(spec)
spec.loader.exec_module(package_chrome)

TEMPLATE = r'''#!/bin/bash
# nns-app install_chrome: sideload the packaged Chrome extension and, when a
# .nnsweb bundle or PEM certificate is given, add the bridge certificate to
# the OS trust store (macOS/Linux). Run as your regular user; the certificate
# step elevates itself with sudo.
set -euo pipefail

VERSION="@@NNS_VERSION@@"

usage() {
    printf 'Usage: %s [--version|--uninstall] [<bundle.nnsweb>|<bridge-certificate.pem>]\n' "$0"
    printf 'Sideloads the nns-app Chrome extension and optionally trusts a bridge certificate.\n'
}

# Chrome loads unpacked extensions from their directory, so the extension
# files must live in a stable location the user keeps. Application Support
# is the conventional home; macOS users reach it in the picker with the
# Cmd+Shift+G tip printed below.
case "$(uname -s)" in
    Darwin) EXT_DIR="$HOME/Library/Application Support/nns-app/chrome-extension" ;;
    Linux) EXT_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/nns-app/chrome-extension" ;;
    *) EXT_DIR="$HOME/.nns-app/chrome-extension" ;;
esac

case "${1:-}" in
    --version|-V) printf 'nns-app install_chrome %s\n' "$VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    --uninstall)
        if [[ -d "$EXT_DIR" ]]; then
            rm -rf "$EXT_DIR"
            printf 'Removed %s\n' "$EXT_DIR"
        else
            printf 'Not installed (%s does not exist).\n' "$EXT_DIR"
        fi
        printf 'If the extension was loaded, remove it in chrome://extensions too.\n'
        printf 'Trusted bridge certificates are left in place; the gateway may share them with other tools.\n'
        exit 0
        ;;
esac
[[ $# -le 1 ]] || { usage; exit 1; }

if [[ "$(id -u)" == 0 ]]; then
    printf 'ERROR: run as your regular user, not root; the certificate step elevates itself with sudo.\n' >&2
    exit 1
fi
command -v python3 >/dev/null 2>&1 || { printf 'ERROR: python3 is required.\n' >&2; exit 1; }

printf 'Installing the extension to %s ...\n' "$EXT_DIR"
python3 - "$EXT_DIR" "$0" <<'PY_INSTALL_CHROME'
import base64
import io
import pathlib
import shutil
import sys
import zipfile

target = pathlib.Path(sys.argv[1])
installer = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
marker = "__NNS_CHROME_PAYLOAD_BEGIN__\n"
payload = installer.rsplit(marker, 1)[1]
stage = target.with_suffix(target.suffix + ".tmp")
shutil.rmtree(stage, ignore_errors=True)
with zipfile.ZipFile(io.BytesIO(base64.b64decode(payload))) as archive:
    archive.extractall(stage)
shutil.rmtree(target, ignore_errors=True)
stage.replace(target)
print(f"extension unpacked: {target}")
PY_INSTALL_CHROME

# Preload the profile so the extension imports it automatically on first
# run: with a bundle given, no manual .nnsweb import remains in the popup.
if [[ $# -eq 1 && -f "$1" && ( "$1" == *.nnsweb || "$1" == *.json ) ]]; then
    cp "$1" "$EXT_DIR/preload.json"
    chmod 600 "$EXT_DIR/preload.json"
    printf 'Profile preloaded for automatic import by the extension.\n'
fi

# Optional: trust the bridge certificate from a .nnsweb bundle or a PEM file.
CERT_FILE=""
if [[ $# -eq 1 && -f "$1" ]]; then
    case "$1" in
        *.nnsweb|*.json)
            CERT_FILE=$(mktemp -t nns-web-cert)
            python3 - "$1" "$CERT_FILE" <<'PY_INSTALL_CHROME_CERT'
import json
import pathlib
import sys
bundle = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
ca = (bundle.get("ca") or "").strip()
if not ca.startswith("-----BEGIN CERTIFICATE-----"):
    raise SystemExit("no certificate found in the bundle")
pathlib.Path(sys.argv[2]).write_text(ca + "\n", encoding="utf-8")
print("certificate extracted from the .nnsweb bundle")
PY_INSTALL_CHROME_CERT
            ;;
        *)
            CERT_FILE=$1
            ;;
    esac
    openssl x509 -in "$CERT_FILE" -noout >/dev/null 2>&1 ||
        { printf 'ERROR: %s is not a valid X.509 certificate.\n' "$1" >&2; exit 1; }
fi

if [[ -n "$CERT_FILE" ]]; then
    printf 'Trusting the bridge certificate ...\n'
    if [[ "$(uname -s)" == Darwin ]]; then
        sudo security add-trusted-cert -d -r trustRoot \
            -k /Library/Keychains/System.keychain "$CERT_FILE"
        printf 'Certificate added to the macOS system keychain.\n'
    elif [[ "$(uname -s)" == Linux ]]; then
        if [[ -d /usr/local/share/ca-certificates ]]; then
            sudo cp "$CERT_FILE" /usr/local/share/ca-certificates/nns-web.crt
            sudo update-ca-certificates
        elif [[ -d /etc/pki/ca-trust/source/anchors ]]; then
            sudo cp "$CERT_FILE" /etc/pki/ca-trust/source/anchors/nns-web.crt
            sudo update-ca-trust extract
        else
            printf 'WARNING: unrecognized CA trust layout; the certificate was not installed system-wide.\n' >&2
        fi
        if command -v certutil >/dev/null 2>&1; then
            NSS_DB="$HOME/.pki/nssdb"
            mkdir -p "$NSS_DB"
            if ! certutil -d "sql:$NSS_DB" -L >/dev/null 2>&1; then
                certutil -d "sql:$NSS_DB" -N --empty-password >/dev/null 2>&1 || true
            fi
            certutil -d "sql:$NSS_DB" -A -n nns-web -t "C,," -i "$CERT_FILE" ||
                printf 'WARNING: could not add the certificate to the NSS database.\n' >&2
        else
            printf 'NOTE: certutil not found; Chrome may not see the system store. Install libnss3-tools and re-run.\n'
        fi
    else
        printf 'WARNING: certificate trust is only supported on macOS and Linux.\n' >&2
    fi
    [[ "$CERT_FILE" == "$1" ]] || rm -f "$CERT_FILE"
fi

# Best-effort automatic load: works on Chromium and Chrome for Testing;
# Chrome 137+ ignores --load-extension, so also open the extensions page.
if [[ "$(uname -s)" == Darwin ]]; then
    open -a "Google Chrome" --args --load-extension="$EXT_DIR" >/dev/null 2>&1 || true
else
    chrome_bin=""
    for candidate in google-chrome chromium chromium-browser; do
        if command -v "$candidate" >/dev/null 2>&1; then chrome_bin=$candidate; break; fi
    done
    if [[ -n "$chrome_bin" ]]; then
        ( "$chrome_bin" --load-extension="$EXT_DIR" >/dev/null 2>&1 & ) || true
    fi
fi

printf '\nEnable the extension:\n'
printf '  1. open chrome://extensions\n'
printf '  2. enable Developer mode (top right)\n'
printf '  3. click "Load unpacked" and select:\n'
printf '     %s\n' "$EXT_DIR"
if [[ "$(uname -s)" == Darwin ]]; then
    printf '     macOS: ~/Library is hidden from the file picker — press\n'
    printf '     Cmd+Shift+G and paste the path above, then click Open.\n'
fi
if [[ "$(uname -s)" == Darwin ]]; then
    open -a "Google Chrome" "chrome://extensions" >/dev/null 2>&1 || true
else
    xdg-open "chrome://extensions" >/dev/null 2>&1 || true
fi
printf '\nFully quit and restart Chrome after the certificate is trusted.\n'
printf 'Keep %s in place: Chrome loads the extension from there.\n' "$EXT_DIR"
if [[ $# -eq 1 && -f "$1" && ( "$1" == *.nnsweb || "$1" == *.json ) ]]; then
    printf 'The bundle was preloaded: open the extension and press Connect (no manual import).\n'
fi
exit 0
'''


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    root = pathlib.Path(sys.argv[1])
    out = pathlib.Path(sys.argv[2])

    version = package_chrome.read_version(root)
    extension_version = package_chrome.chrome_version(version)
    zip_bytes = package_chrome.package_extension(root)
    payload = base64.b64encode(zip_bytes).decode("ascii") + "\n"

    body = TEMPLATE.replace("@@NNS_VERSION@@", version)
    script = body + "__NNS_CHROME_PAYLOAD_BEGIN__\n" + payload
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(script, encoding="utf-8")
    os.chmod(out, 0o755)
    print(
        f"packaged {out} (extension version {extension_version}, "
        f"nns-app version {version})"
    )


if __name__ == "__main__":
    main()
