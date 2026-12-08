#!/usr/bin/env bash
set -Eeuo pipefail

target=${DIBUNTU_TARGET:?Pass a target through install.sh}
[[ $EUID == 0 && $(readlink "$target/sbin/init") == /usr/bin/dinit-init ]]
mountpoint -q "$target"
kernel=$(find "$target/usr/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -1)
[[ -n $kernel && -f "$target/boot/vmlinuz-$kernel" ]]

install -d "$target/etc/dracut.conf.d"
cat > "$target/usr/sbin/switch_root" <<'SCRIPT'
#!/bin/sh
exec /usr/bin/busybox switch_root "$@"
SCRIPT
chmod 0755 "$target/usr/sbin/switch_root"
cat > "$target/etc/dracut.conf.d/99-dinitbuntu.conf" <<'CONF'
hostonly="no"
omit_dracutmodules+=" systemd dracut-systemd systemd-initrd systemd-battery-check systemd-pcrextend "
CONF

unshare --mount --propagation private --pid --fork bash -Eeuo pipefail -s -- "$target" "$kernel" <<'BUILD'
target=$1
kernel=$2
image="/boot/initrd.img-$kernel"
temp="$image.dinit-new"
mount --rbind /dev "$target/dev"
mount -t proc proc "$target/proc"
mount -t sysfs sysfs "$target/sys" -o ro,nosuid,nodev,noexec
mount -t tmpfs tmpfs "$target/run" -o nosuid,nodev
chroot "$target" /usr/bin/dracut --force "$temp" "$kernel"
modules=$(chroot "$target" /usr/bin/lsinitrd --mod "$temp")
grep -Fxq rootfs-block <<<"$modules"
if grep -Eq '^(systemd|dracut-systemd|systemd-initrd)$' <<<"$modules"; then
    echo 'Dracut did not build a Dinit-compatible initramfs.' >&2
    exit 1
fi
grep -Fq 'busybox switch_root' <<<"$(chroot "$target" /usr/bin/lsinitrd --file /usr/sbin/switch_root "$temp")"
mv -- "$target$temp" "$target$image"
BUILD
