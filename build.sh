#!/usr/bin/env bash
# Build the prepackaged installer for the current operating system.
# Linux:  install_linux (single Bash file, no external source modules required)
# macOS:  install_macos (single Bash file, embeds compiled Darwin executable/dylib)
set -Eeuo pipefail
IFS=$'\n\t'

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

checksum() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1"
    else
        shasum -a 256 "$1"
    fi
}

# Read the sole release version from the repo-root VERSION file.
read_version() {
    local version
    [ -f "$ROOT/VERSION" ] || {
        printf 'ERROR: VERSION file missing at %s/VERSION\n' "$ROOT" >&2
        exit 1
    }
    version=$(tr -d '[:space:]\r' < "$ROOT/VERSION")
    [[ "$version" =~ ^[0-9]+([.][0-9]+)+([.-][A-Za-z0-9]+)*$ ]] || {
        printf 'ERROR: invalid VERSION contents: %q\n' "$version" >&2
        exit 1
    }
    printf '%s' "$version"
}

# Replace @@NNS_VERSION@@ placeholders in a file (overwrite in place; keep mode).
embed_version() {
    local file=$1 version=$2 temp
    temp=$(mktemp "${TMPDIR:-/tmp}/nns-ver.XXXXXX")
    sed "s/@@NNS_VERSION@@/${version}/g" "$file" > "$temp"
    if grep -Fq '@@NNS_VERSION@@' "$temp"; then
        rm -f "$temp"
        printf 'ERROR: VERSION placeholder remains in %s\n' "$file" >&2
        exit 1
    fi
    cat "$temp" > "$file"
    rm -f "$temp"
}

# Keep the README's "**Current release:**" line in sync with the VERSION file.
# The release version lives in VERSION alone; documentation must never drift,
# so the build rewrites the README line instead of asking for a manual edit.
sync_readme_version() {
    local version=$1 readme="$ROOT/README.md" temp
    [ -f "$readme" ] || {
        printf 'ERROR: README.md missing at %s\n' "$readme" >&2
        exit 1
    }
    grep -Fq '**Current release:**' "$readme" || {
        printf 'ERROR: README.md has no **Current release:** marker line.\n' >&2
        exit 1
    }
    temp=$(mktemp "${TMPDIR:-/tmp}/nns-readme.XXXXXX")
    LC_ALL=C sed -E "s|^(\*\*Current release:\*\* )[0-9][0-9A-Za-z.-]*|\1$version|" \
        "$readme" > "$temp"
    if ! grep -Fq "**Current release:** $version ·" "$temp"; then
        rm -f "$temp"
        printf 'ERROR: could not update the release line in %s\n' "$readme" >&2
        exit 1
    fi
    if cmp -s "$temp" "$readme"; then
        rm -f "$temp"
    else
        cat "$temp" > "$readme"
        rm -f "$temp"
        printf 'README.md release line synced to %s\n' "$version"
    fi
}

build_linux() {
    local output="$ROOT/install_linux" temp module version
    local -a modules=()
    version=$(read_version)
    temp=$(mktemp "$ROOT/.install_linux.XXXXXX")
    # Remove immediately after publish: an EXIT trap alone is overwritten when
    # build_macos() later installs its own trap on Darwin.
    # shellcheck disable=SC2064
    trap "rm -f -- '$temp'" RETURN

    mapfile -t modules < <(find "$ROOT/src" -maxdepth 1 -type f -name '[0-9][0-9]-*.sh' | sort)
    (( ${#modules[@]} > 0 )) || {
        printf 'ERROR: no source modules found under %s/src\n' "$ROOT" >&2
        exit 1
    }
    for module in "${modules[@]}"; do
        bash -n "$module"
        cat "$module" >> "$temp"
        printf '\n' >> "$temp"
    done
    embed_version "$temp" "$version"
    bash -n "$temp"
    python3 "$ROOT/tools/check_embedded_python.py" "$temp"
    install -m 0755 "$temp" "$output"
    rm -f -- "$temp"
    trap - RETURN
    printf 'Built %s (version %s)\n' "$output" "$version"
    checksum "$output"
}

build_macos() {
    local output="$ROOT/install_macos" stage payload script version
    version=$(read_version)
    [ "$(id -u)" -ne 0 ] || {
        printf 'ERROR: build.sh must be run as a regular user; use sudo only to run install_macos.\n' >&2
        exit 1
    }
    command -v clang >/dev/null 2>&1 || {
        printf 'ERROR: Apple clang is required (xcode-select --install).\n' >&2
        exit 1
    }
    command -v make >/dev/null 2>&1 || {
        printf 'ERROR: make is required (Xcode Command Line Tools).\n' >&2
        exit 1
    }
    # The bundled launcher and DYLD interposer are compiled on the target Mac.
    # Tests are not part of the build; run them separately with
    # `make test` (Linux) or `make test-macos` (Darwin).
    make -C "$ROOT/macos" all
    local binary
    for binary in "$ROOT/macos/bin/nns-run" "$ROOT/macos/bin/libnnsbind.dylib"; do
        if ! file -b "$binary" | grep -q 'Mach-O'; then
            printf 'ERROR: expected a native Mach-O binary: %s\n' "$binary" >&2
            exit 1
        fi
    done

    stage=$(mktemp -d "$ROOT/.install_macos.XXXXXX")
    # shellcheck disable=SC2064
    trap "rm -rf -- '$stage'" RETURN
    mkdir -p "$stage/macos/bin"
    install -m 0755 "$ROOT/macos/install.sh" "$stage/macos/install.sh"
    install -m 0755 "$ROOT/macos/nns-app-darwin.sh" "$stage/macos/nns-app-darwin.sh"
    install -m 0755 "$ROOT/macos/bin/nns-run" "$stage/macos/bin/nns-run"
    install -m 0755 "$ROOT/macos/bin/libnnsbind.dylib" "$stage/macos/bin/libnnsbind.dylib"
    embed_version "$stage/macos/install.sh" "$version"
    embed_version "$stage/macos/nns-app-darwin.sh" "$version"

    payload="$stage/payload.tar.gz"
    # A fixed locale keeps the archive bytes (and thus the installer) identical
    # across machines whose environment advertises unavailable locales; the
    # generated installer uses the same guard for its extraction step.
    LC_ALL=C LANG=C tar -czf "$payload" -C "$stage" \
        macos/install.sh macos/nns-app-darwin.sh \
        macos/bin/nns-run macos/bin/libnnsbind.dylib

    script="$stage/installer"
    {
        printf '%s\n' '#!/bin/bash'
        printf '%s\n' "# nns-app ${version}: self-contained macOS installer with precompiled C binaries."
        cat <<'INSTALLER'
# Generated by build.sh on macOS. Source files and clang are not needed to install.
set -euo pipefail
[ "$(uname -s)" = Darwin ] || { echo 'ERROR: install_macos is macOS only.' >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo 'ERROR: run sudo ./install_macos.' >&2; exit 1; }

TMP_NNS_INSTALL=$(mktemp -d "${TMPDIR:-/tmp}/nns-app-install.XXXXXX")
trap 'rm -rf "$TMP_NNS_INSTALL"' EXIT

# No network or repository access is needed to unpack the prebuilt application.
# Runtime WireGuard and developer-tool dependencies are handled by macos/install.sh.
# LC_ALL=C avoids "tar: Failed to set default locale" under sudo (stripped LANG).
awk '/^__NNS_APP_MACOS_PAYLOAD_BEGIN__$/ { data=1; next } data { print }' "$0" \
    | /usr/bin/base64 -D \
    | LC_ALL=C LANG=C /usr/bin/tar -xz -C "$TMP_NNS_INSTALL"
"$TMP_NNS_INSTALL/macos/install.sh" "$@"
exit 0
__NNS_APP_MACOS_PAYLOAD_BEGIN__
INSTALLER
    } > "$script"
    # macOS BSD base64 wraps lines by default; the decoder accepts the same format.
    base64 < "$payload" >> "$script"
    install -m 0755 "$script" "$output"
    rm -rf -- "$stage"
    trap - RETURN
    printf 'Built %s (version %s, precompiled macOS payload included)\n' "$output" "$version"
    checksum "$output"
}

VERSION=$(read_version)
sync_readme_version "$VERSION"

build_chrome() {
    local output="$ROOT/install_chrome" version
    version=$(read_version)
    python3 "$ROOT/tools/package-chrome-installer.py" "$ROOT" "$output" || {
        printf 'ERROR: Chrome sideload installer packaging failed.\n' >&2
        exit 1
    }
    bash -n "$output" || {
        printf 'ERROR: generated install_chrome failed its syntax check.\n' >&2
        exit 1
    }
    printf 'Built %s (nns-app version %s)\n' "$output" "$version"
    checksum "$output"
}

case "$(uname -s)" in
    Linux) build_linux; build_chrome ;;
    Darwin) build_linux; build_macos; build_chrome ;;
    *) printf 'ERROR: unsupported build host: %s\n' "$(uname -s)" >&2; exit 1 ;;
esac
