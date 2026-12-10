#!/usr/bin/env bash
set -Eeuo pipefail

ASSETS=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BASE=${DIBUNTU_TARGET:?Pass a target through install.sh}
ROOT="$BASE/minbase"
account=${DIBUNTU_USER:?Pass a username through install.sh}
TARGET_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
in_target() {
    local root=$1
    shift
    chroot "$root" /usr/bin/env "PATH=$TARGET_PATH" "$@"
}
[[ $EUID -eq 0 ]] || { echo 'Run this script with sudo.' >&2; exit 1; }
mountpoint -q "$BASE" || { echo "Target partition is not mounted at $BASE" >&2; exit 1; }
[[ -x "$ROOT/usr/bin/apt-get" && -x "$ROOT/usr/bin/dpkg" ]] || { echo "Ubuntu root not found at $ROOT" >&2; exit 1; }
SNAP_PKG="$ASSETS/snapd-dinit-ubuntu.pkg.tar.zst"
[[ -r "$SNAP_PKG" ]] || { echo "Snap Dinit package is missing: $SNAP_PKG" >&2; exit 1; }
command -v bsdtar >/dev/null || { echo 'bsdtar is needed to extract the prepared Snap Dinit package.' >&2; exit 1; }

had_policy=0
if [[ -e "$ROOT/usr/sbin/policy-rc.d" ]]; then
    cp -a "$ROOT/usr/sbin/policy-rc.d" "$ROOT/usr/sbin/policy-rc.d.codex-backup"
    had_policy=1
fi
cleanup() {
    set +e
    for p in run sys proc dev; do
        mountpoint -q "$ROOT/$p" && umount -R "$ROOT/$p"
    done
    if (( had_policy )); then
        mv -f "$ROOT/usr/sbin/policy-rc.d.codex-backup" "$ROOT/usr/sbin/policy-rc.d"
    else
        rm -f "$ROOT/usr/sbin/policy-rc.d"
    fi
}
trap cleanup EXIT

cat >"$ROOT/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod 0755 "$ROOT/usr/sbin/policy-rc.d"
for p in dev proc sys; do
    mkdir -p "$ROOT/$p"
    mount --rbind "/$p" "$ROOT/$p"
    mount --make-rslave "$ROOT/$p"
done
mount -t tmpfs -o nosuid,nodev tmpfs "$ROOT/run"

echo '[1/7] Installing the kernel and supporting packages in Ubuntu...'
in_target "$ROOT" /usr/bin/env DEBIAN_FRONTEND=noninteractive /usr/bin/apt-get update
in_target "$ROOT" /usr/bin/env DEBIAN_FRONTEND=noninteractive /usr/bin/apt-get install -y --no-install-recommends \
    linux-image-generic dracut network-manager dbus turnstile busybox locales sudo libcap2-bin python3-dbus

echo '[2/7] Applying the prepared snapdinit 2.78 port over Ubuntu snapd 2.78...'
# This project has already built the exact upstream release with its Dinit
# compatibility changes. The executable ABI is compatible with this target's
# newer glibc; keep Ubuntu's dependency database and replace only package files.
bsdtar -xpf "$SNAP_PKG" -C "$ROOT" --no-same-owner etc/dinit.d
in_target "$ROOT" /usr/bin/apt-mark hold snapd
bash "$ASSETS/install-snapd-runtime.sh" "$ROOT"

echo '[3/7] Installing the verified Dinit, elogind, and Turnstile payloads...'
for component in dinit elogind turnstile; do
    bsdtar -xpf "${DIBUNTU_VERIFIED_BUNDLE:?}/$component.tar.zst" --no-same-owner -C "$ROOT"
done
install -d "$ROOT/usr/lib/dinit/pre" "$ROOT/etc/dinit.d" "$ROOT/etc/sysusers.d" \
    "$ROOT/etc/tmpfiles.d" "$ROOT/usr/lib/dinit.d/user/boot.d" "$ROOT/var/log/dinit"
in_target "$ROOT" /sbin/ldconfig
for binary in /usr/bin/dinit /usr/lib/elogind/elogind /usr/bin/turnstiled; do
    dependencies=$(in_target "$ROOT" /usr/bin/ldd "$binary")
    if grep -Fq 'not found' <<<"$dependencies"; then
        printf '%s\n' "$dependencies" >&2
        echo "The target runtime dependencies for $binary are incomplete." >&2
        exit 1
    fi
done

echo '[4/7] Applying Dinit service configuration...'
install -d "$ROOT/usr/lib/x86_64-linux-gnu/security"
cat >"$ROOT/usr/bin/dinit-init" <<'EOF'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
exec /usr/bin/dinit "$@"
EOF
chmod 0755 "$ROOT/usr/bin/dinit-init"
cat >"$ROOT/usr/lib/dinit/pseudofs" <<'EOF'
#!/bin/sh
set -e
mountpoint -q /proc || mount -t proc proc /proc -o nosuid,noexec,nodev
mountpoint -q /sys || mount -t sysfs sys /sys -o nosuid,noexec,nodev
mkdir -p /sys/fs/cgroup /sys/kernel/security
mountpoint -q /sys/fs/cgroup || mount -t cgroup2 cgroup2 /sys/fs/cgroup -o nsdelegate
mountpoint -q /sys/kernel/security || mount -t securityfs securityfs /sys/kernel/security
mountpoint -q /dev || mount -t devtmpfs dev /dev -o mode=0755,nosuid
mkdir -p /dev/pts /dev/shm /run /run/dinit /run/lock
mountpoint -q /dev/pts || mount -t devpts devpts /dev/pts -o mode=0620,gid=5,nosuid,noexec
mountpoint -q /dev/shm || mount -t tmpfs shm /dev/shm -o mode=1777,nosuid,nodev
mountpoint -q /run || mount -t tmpfs run /run -o mode=0755,nosuid,nodev
EOF
chmod 0755 "$ROOT/usr/lib/dinit/pseudofs"
cat >"$ROOT/usr/lib/dinit/remount-root-rw" <<'EOF'
#!/bin/sh
set -eu
if /usr/bin/mount -o remount,rw / >/dev/console 2>&1; then
    exit 0
fi
if /usr/bin/mount -o remount,rw /dev/root / >/dev/console 2>&1; then
    exit 0
fi
echo 'Dinitbuntu: root remount failed; current mount state follows:' >/dev/console
/usr/bin/mount >/dev/console 2>&1 || true
exit 1
EOF
chmod 0755 "$ROOT/usr/lib/dinit/remount-root-rw"
cat >"$ROOT/usr/lib/dinit/tmpfiles" <<'EOF'
#!/bin/sh
exec /usr/bin/systemd-tmpfiles --create --boot >/dev/console 2>&1
EOF
chmod 0755 "$ROOT/usr/lib/dinit/tmpfiles"
cat >"$ROOT/usr/lib/dinit/udev-trigger" <<'EOF'
#!/bin/sh
set -eu
/usr/bin/udevadm trigger --action=add
/usr/bin/udevadm settle --timeout=60
EOF
chmod 0755 "$ROOT/usr/lib/dinit/udev-trigger"
cat >"$ROOT/usr/lib/dinit/enable-user-sessions" <<'EOF'
#!/bin/sh
rm -f /run/nologin
EOF
chmod 0755 "$ROOT/usr/lib/dinit/enable-user-sessions"
cat >"$ROOT/usr/lib/dinit/dbus-pre" <<'EOF'
#!/bin/sh
dbus-uuidgen --ensure=/etc/machine-id
install -d -m 0755 -o messagebus -g messagebus /run/dbus
EOF
chmod 0755 "$ROOT/usr/lib/dinit/dbus-pre"
cat >"$ROOT/etc/dinit.d/local.target" <<'EOF'
type = internal
depends-on = remount-root-rw
depends-on = pseudofs
depends-on = udevd
EOF
cat >"$ROOT/etc/dinit.d/remount-root-rw" <<'EOF'
type = scripted
command = /usr/lib/dinit/remount-root-rw
EOF
cat >"$ROOT/etc/dinit.d/pseudofs" <<'EOF'
type = scripted
command = /usr/lib/dinit/pseudofs
EOF
cat >"$ROOT/etc/dinit.d/udevd" <<'EOF'
type = process
command = /usr/lib/systemd/systemd-udevd
depends-on = pseudofs
EOF
cat >"$ROOT/etc/dinit.d/udev-trigger" <<'EOF'
type = scripted
command = /usr/lib/dinit/udev-trigger
depends-on = udevd
EOF
cat >"$ROOT/etc/dinit.d/dbus-pre" <<'EOF'
type = scripted
command = /usr/lib/dinit/dbus-pre
depends-on = tmpfiles
EOF
cat >"$ROOT/etc/dinit.d/tmpfiles" <<'EOF'
type = scripted
command = /usr/lib/dinit/tmpfiles
depends-on = local.target
EOF
cat >"$ROOT/etc/dinit.d/dbus" <<'EOF'
type = process
command = /usr/bin/dbus-daemon --system --nofork --nopidfile --print-address=4
depends-on = dbus-pre
ready-notification = pipefd:4
EOF
cat >"$ROOT/etc/dinit.d/elogind" <<'EOF'
type = process
command = /usr/lib/dinit/dbus-wait-for -s -f 4 -n org.freedesktop.login1 /usr/lib/elogind/elogind
depends-on = dbus
depends-on = local.target
ready-notification = pipefd:4
EOF
cat >"$ROOT/etc/dinit.d/logind" <<'EOF'
type = internal
depends-on = elogind
EOF
cat >"$ROOT/etc/dinit.d/polkitd" <<'EOF'
type = process
command = /usr/lib/polkit-1/polkitd --no-debug
depends-on = dbus
EOF
cat >"$ROOT/etc/dinit.d/apparmor" <<'EOF'
type = scripted
command = /usr/sbin/apparmor_parser -r -T /etc/apparmor.d
depends-on = local.target
EOF
cat >"$ROOT/etc/dinit.d/NetworkManager" <<'EOF'
type = process
command = /usr/sbin/NetworkManager --no-daemon
depends-on = dbus
depends-on = udev-trigger
EOF
cat >"$ROOT/etc/dinit.d/boot" <<'EOF'
type = internal
depends-on = local.target
depends-on = tty2
depends-on = dbus
depends-on = elogind
depends-on = polkitd
depends-on = NetworkManager
depends-on = turnstiled
depends-on = tmpfiles
depends-on = apparmor
depends-on = snapd
depends-on = snapd-services
depends-on = snapd-themes
EOF
cat >"$ROOT/etc/dinit.d/tty2" <<'EOF'
type = process
command = /sbin/agetty --noclear tty2 linux
depends-on = local.target
EOF
cat >"$ROOT/etc/dinit.d/user-sessions" <<'EOF'
type = scripted
command = /usr/lib/dinit/enable-user-sessions
depends-on = filesystems
depends-on = tmpfiles
depends-on = local.target
EOF
sed -i '/^depends-on = tty2$/a depends-on = user-sessions' "$ROOT/etc/dinit.d/boot"
# waits-for provides ordering only. Add explicit dependencies so Dinit starts
# the daemon's prerequisites before the Snap services are considered.
sed -i '/^waits-for *= *dbus$/a depends-on = dbus\ndepends-on = network.target\ndepends-on = apparmor' "$ROOT/etc/dinit.d/snapd"
cat >"$ROOT/etc/dinit.d/early-modules.target" <<'EOF'
type = internal
depends-on = local.target
EOF
cat >"$ROOT/etc/dinit.d/network.target" <<'EOF'
type = internal
depends-on = NetworkManager
EOF
cat >"$ROOT/usr/lib/dinit/mount-filesystems" <<'EOF'
#!/bin/sh
set -e
mount -a
swapon -a
EOF
chmod 0755 "$ROOT/usr/lib/dinit/mount-filesystems"
cat >"$ROOT/etc/dinit.d/filesystems" <<'EOF'
type = scripted
command = /usr/lib/dinit/mount-filesystems
depends-on = remount-root-rw
depends-on = udev-trigger
EOF
cat >"$ROOT/etc/dinit.d/login.target" <<'EOF'
type = internal
depends-on = user-sessions
EOF
cat >"$ROOT/etc/turnstile/turnstiled.conf" <<'EOF'
backend=dinit
manage_rundir=no
export_dbus_address=yes
EOF

# Keep Ubuntu's package upgrades from replacing the elogind activation file.
in_target "$ROOT" /usr/bin/dpkg-divert --quiet --local --rename --add \
    /usr/share/dbus-1/system-services/org.freedesktop.login1.service
cat >"$ROOT/usr/share/dbus-1/system-services/org.freedesktop.login1.service" <<'EOF'
[D-BUS Service]
Name=org.freedesktop.login1
Exec=/usr/lib/elogind/elogind
User=root
EOF
# Replace systemd session hooks with elogind and Turnstile on the Ubuntu PAM stack.
for pam in "$ROOT"/etc/pam.d/*; do
    [[ -f $pam ]] || continue
    sed -i '/pam_systemd\.so/d' "$pam"
done
grep -q pam_elogind.so "$ROOT/etc/pam.d/common-session" || \
    printf '\nsession optional pam_elogind.so\n' >>"$ROOT/etc/pam.d/common-session"
grep -q pam_turnstile.so "$ROOT/etc/pam.d/common-session" || \
    printf 'session optional pam_turnstile.so\n' >>"$ROOT/etc/pam.d/common-session"
sed -i 's/^backend=.*/backend=dinit/' "$ROOT/etc/turnstile/turnstiled.conf"

echo '[5/7] Setting up locale, host identity, root filesystem entry, and user...'
printf 'en_US.UTF-8 UTF-8\n' >"$ROOT/etc/locale.gen"
in_target "$ROOT" /usr/sbin/locale-gen
printf 'LANG=en_US.UTF-8\n' >"$ROOT/etc/default/locale"
hostname=${DIBUNTU_HOSTNAME:-dibuntu}
printf '%s\n' "$hostname" >"$ROOT/etc/hostname"
timezone=${DIBUNTU_TIMEZONE:-Etc/UTC}
ln -snf "/usr/share/zoneinfo/$timezone" "$ROOT/etc/localtime"
printf '%s\n' "$timezone" >"$ROOT/etc/timezone"
printf 'XKBMODEL="pc105"\nXKBLAYOUT="%s"\nXKBVARIANT=""\nXKBOPTIONS=""\n' \
    "${DIBUNTU_KEYBOARD:-us}" >"$ROOT/etc/default/keyboard"
install -d "$ROOT/etc/X11/xorg.conf.d"
cat > "$ROOT/etc/X11/xorg.conf.d/90-dibuntu-keyboard.conf" <<EOF
Section "InputClass"
    Identifier "Dibuntu keyboard"
    MatchIsKeyboard "on"
    Option "XkbLayout" "${DIBUNTU_KEYBOARD:-us}"
EndSection
EOF
cat >"$ROOT/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 $hostname
::1 localhost ip6-localhost ip6-loopback
EOF
source_dev=$(findmnt -rn -o SOURCE --mountpoint "$BASE")
root_uuid=$(blkid -s UUID -o value "$source_dev")
[[ -n $root_uuid ]] || { echo 'Could not read the target partition UUID.' >&2; exit 1; }
cat >"$ROOT/etc/fstab" <<EOF
UUID=$root_uuid / ext4 defaults,noatime 0 1
EOF
if in_target "$ROOT" /usr/bin/id "$account" >/dev/null 2>&1; then
    echo "The target already has an account named $account." >&2
    exit 1
fi
in_target "$ROOT" /usr/sbin/useradd -m -U -s /bin/bash -G sudo,adm,cdrom,dip,plugdev "$account"

# Finish package configuration while the chroot's device and proc filesystems
# are available. No package manager work is needed after the root is moved.
in_target "$ROOT" /usr/bin/env DEBIAN_FRONTEND=noninteractive /usr/bin/dpkg --configure -a
in_target "$ROOT" /usr/bin/env DEBIAN_FRONTEND=noninteractive /usr/bin/apt-get -f install -y
cleanup
set -e
trap - EXIT

echo '[6/7] Moving the Ubuntu root to the mounted partition root (preserving bootstrap leftovers)...'
left="$BASE/.bootstrap-leftovers"
mkdir -p "$left"
for entry in "$BASE"/* "$BASE"/.[!.]* "$BASE"/..?*; do
    [[ -e $entry || -L $entry ]] || continue
    name=${entry##*/}
    [[ $name == minbase || $name == lost+found || $name == .bootstrap-leftovers ]] && continue
    mv -- "$entry" "$left/"
done
for entry in "$ROOT"/* "$ROOT"/.[!.]* "$ROOT"/..?*; do
    [[ -e $entry || -L $entry ]] || continue
    mv -- "$entry" "$BASE/"
done
rmdir "$ROOT"
chown root:root "$BASE"
chmod 0755 "$BASE"

echo '[7/7] Switching the target init to Dinit and checking installed packages...'
ln -sfn /usr/bin/dinit-init "$BASE/sbin/init"
mkdir -p "$BASE/etc/dinit.d/boot.d"
in_target "$BASE" /usr/bin/systemd-sysusers
mv -- "$BASE/etc/dinit.d/boot" "$BASE/etc/dinit.d/system-services"
bash "$ASSETS/prepare-desktop-as-root.sh" "$BASE"
in_target "$BASE" /usr/bin/snap help >/dev/null
in_target "$BASE" /usr/bin/dinit-check -d /etc/dinit.d -s boot
audit=$(in_target "$BASE" /usr/bin/dpkg --audit)
if [[ -n $audit ]]; then
    printf '%s\n' "$audit" >&2
    echo 'dpkg reports unfinished package configuration.' >&2
    exit 1
fi
if [[ ${DIBUNTU_PASSWORD_STDIN:-no} == yes ]]; then
    set +x
    IFS= read -r password
    printf '%s:%s\n' "$account" "$password" | in_target "$BASE" /usr/sbin/chpasswd
    unset password
else
    printf '\nSet the login password for %s.\n' "$account"
    in_target "$BASE" /usr/bin/passwd "$account"
fi
