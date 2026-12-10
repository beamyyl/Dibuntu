#!/usr/bin/env bash
set -Eeuo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
openbox &
wm=$!
trap 'kill "$wm" 2>/dev/null || true' EXIT
dbus-run-session -- python "$here/wizard.py"
