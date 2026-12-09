#!/usr/bin/env bash
# Regression tests for the Chrome extension state machine (headless, via Node
# with an in-memory chrome API mock). Skips gracefully when node is absent.
set -Eeuo pipefail
IFS=$'\n\t'
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

if ! command -v node >/dev/null 2>&1; then
    printf 'node not found; skipping Chrome extension state-machine tests.\n'
    exit 0
fi

node "$ROOT/tests/chrome-extension-test.js"
