#!/usr/bin/env bash
set -Eeuo pipefail

assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source_dir="$assets/../vendor/snapd"
output="$assets/snapd-dinit-ubuntu.pkg.tar.zst"
build=$(mktemp -d)
trap 'rm -rf -- "$build"' EXIT
cd "$build"
cp "$source_dir"/{PKGBUILD,*.patch,snapd-2.78.tar.xz,snapd.install,snapd-compat,snapd-run,*.dinit,snapd-theme-sync,snap-cursor-path,snapd-polkit-agent,snapd-polkit-agent-login,snapd-polkit-agent.desktop} .
sed -i \
    -e 's/with_alt_snap_mount_dir = 1/with_alt_snap_mount_dir = 0/' \
    -e 's/USE_CANONICAL_SNAP_MOUNT_DIR=false/USE_CANONICAL_SNAP_MOUNT_DIR=true/g' \
    -e 's/USE_ALT_SNAP_MOUNT_DIR=true/USE_ALT_SNAP_MOUNT_DIR=false/g' \
    -e 's@--with-snap-mount-dir=/var/lib/snapd/snap@--with-snap-mount-dir=/snap@' \
    -e 's@ln -s /var/lib/snapd/snap "\$pkgdir/snap"@install -d "$pkgdir/snap"@' PKGBUILD
# Dinit owns its native daemons. Calling dinitctl stop from a stop hook
# that Dinit is already waiting on can deadlock the shutdown transaction.
sed -i '/^    def shutdown(self, args):/,/^# snapd.s own daemon/ {
    s/if n.endswith((".service", ".timer")) and active_state/if not host_unit(n) and n.endswith((".service", ".timer")) and active_state/
}' snapd-compat
MAKEFLAGS=-j8 makepkg --nodeps --nocheck --noconfirm
install -m 0644 snapd-dinit-*.pkg.tar.zst "$output"
