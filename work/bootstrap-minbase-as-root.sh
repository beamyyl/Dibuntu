#!/usr/bin/env bash
set -euo pipefail

assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
MOUNT=${DIBUNTU_TARGET:?Pass a target through install.sh}
TARGET="$MOUNT/minbase"
KEYRING="$assets/ubuntu-archive-keyring.gpg"

mountpoint -q "$MOUNT" || { echo "Expected mounted target at $MOUNT" >&2; exit 1; }
test -r "$KEYRING" || { echo "Ubuntu archive keyring is missing: $KEYRING" >&2; exit 1; }
mkdir -p "$TARGET"
if find "$TARGET" -mindepth 1 -maxdepth 1 -print -quit | grep -q .; then
    echo "Refusing to overwrite non-empty target: $TARGET" >&2
    exit 1
fi
# Older releases of debootstrap may not have the stonking alias yet.
scripts=${DEBOOTSTRAP_DIR:-/usr/share/debootstrap}/scripts
script="$scripts/stonking"
if [[ ! -r $script ]]; then script="$scripts/gutsy"; fi
exec debootstrap --variant=minbase --arch=amd64 --include=ca-certificates,ubuntu-keyring --keyring="$KEYRING" \
    stonking "$TARGET" https://archive.ubuntu.com/ubuntu/ "$script"
