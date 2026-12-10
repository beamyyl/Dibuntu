#!/usr/bin/env bash
set -Eeuo pipefail

assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
MOUNT=${DIBUNTU_TARGET:?Pass a target through install.sh}
ROOT="$MOUNT/minbase"
POLICY="$ROOT/usr/sbin/policy-rc.d"
POLICY_BACKUP="$ROOT/usr/sbin/policy-rc.d.dinitbuntu-backup"
policy_created=0
policy_backed_up=0

mountpoint -q "$MOUNT" || { echo "Expected mounted target at $MOUNT" >&2; exit 1; }
test -x "$ROOT/bin/bash" || { echo "Ubuntu minbase not found at $ROOT" >&2; exit 1; }
test ! -e "$POLICY_BACKUP" || { echo "Policy backup already exists: $POLICY_BACKUP" >&2; exit 1; }

cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    set +e
    for path in "$ROOT/etc/resolv.conf" "$ROOT/run" "$ROOT/sys" "$ROOT/proc" "$ROOT/dev"; do
        mountpoint -q "$path" && umount -R "$path"
    done
    if ((policy_created)); then
        rm -f "$POLICY"
    fi
    if ((policy_backed_up)); then
        mv -f "$POLICY_BACKUP" "$POLICY"
    fi
    exit "$rc"
}
trap cleanup EXIT INT TERM

cat > "$ROOT/etc/apt/sources.list" <<'SOURCES'
deb https://archive.ubuntu.com/ubuntu stonking main restricted universe multiverse
deb https://archive.ubuntu.com/ubuntu stonking-updates main restricted universe multiverse
deb https://archive.ubuntu.com/ubuntu stonking-backports main restricted universe multiverse
deb https://security.ubuntu.com/ubuntu stonking-security main restricted universe multiverse
SOURCES

if [[ -e "$POLICY" ]]; then
    mv "$POLICY" "$POLICY_BACKUP"
    policy_backed_up=1
fi
cat > "$POLICY" <<'POLICY_EOF'
#!/bin/sh
# Keep package maintainer scripts from trying to start services in the chroot.
exit 101
POLICY_EOF
chmod 0755 "$POLICY"
policy_created=1

mount --rbind /dev "$ROOT/dev"
mount --make-rslave "$ROOT/dev"
mount --rbind /proc "$ROOT/proc"
mount --make-rslave "$ROOT/proc"
mount --rbind /sys "$ROOT/sys"
mount --make-rslave "$ROOT/sys"
mount -t tmpfs -o nosuid,nodev tmpfs "$ROOT/run"
mount --bind /etc/resolv.conf "$ROOT/etc/resolv.conf"

bash "$assets/install-local-apt.sh" "$ROOT"
case ${DIBUNTU_DESKTOP:-gnome} in
    gnome) desktop=(ubuntu-desktop-minimal gdm wl-clipboard) ;;
    kde) desktop=(kde-plasma-desktop sddm plasma-nm plasma-pa) ;;
    xfce) desktop=(xfce4 lightdm lightdm-gtk-greeter network-manager-applet nm-connection-editor xfce-polkit) ;;
    *) echo 'Unknown desktop selection.' >&2; exit 2 ;;
esac
chroot "$ROOT" apt-get -o Acquire::Retries=3 update --error-on=any
manager=${desktop[1]}
[[ $manager != gdm ]] || manager=gdm3
printf '%s shared/default-x-display-manager select %s\n' "$manager" "$manager" | chroot "$ROOT" debconf-set-selections
chroot "$ROOT" /usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get install -y \
    xserver-xorg pipewire pipewire-pulse wireplumber polkitd apparmor snapd \
    tzdata keyboard-configuration console-setup "${desktop[@]}"
