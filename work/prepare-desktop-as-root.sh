#!/usr/bin/env bash
set -Eeuo pipefail

root=${1:?Pass the mounted dinitbuntu root}
assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
bash "$assets/configure-desktop.sh" "$root"

# Build inside Ubuntu with the host's network and a private mount namespace.
# Package scripts should configure the target without launching any services.
unshare --mount --propagation private --uts --pid --fork bash -Eeuo pipefail -s -- \
    "$root" "$assets/build-gdm-for-dinit.sh" <<'CHROOT'
root=$1
builder=$2
policy="$root/usr/sbin/policy-rc.d"
backup=$(mktemp -d "$root/var/tmp/dinitbuntu-policy.XXXXXXXX")
cleanup() {
    rm -f -- "$policy"
    if [[ -e "$backup/policy-rc.d" || -L "$backup/policy-rc.d" ]]; then
        mv -- "$backup/policy-rc.d" "$policy"
    fi
    rmdir "$backup"
}
if [[ -e $policy || -L $policy ]]; then
    mv -- "$policy" "$backup/policy-rc.d"
fi
trap cleanup EXIT
printf '#!/bin/sh\nexit 101\n' > "$policy"
chmod 0755 "$policy"

hostname "$(cat "$root/etc/hostname")"
mount --rbind /dev "$root/dev"
mount -t proc proc "$root/proc"
mount -t sysfs sysfs "$root/sys" -o ro,nosuid,nodev,noexec
mount -t tmpfs tmpfs "$root/run" -o nosuid,nodev
install -m 0755 "$builder" "$root/run/build-gdm"
env -u SUDO_USER chroot "$root" /bin/bash /run/build-gdm
CHROOT
bash "$assets/configure-runtime.sh" "$root"
chroot "$root" /usr/bin/dinit-check -s -d /etc/dinit.d boot
