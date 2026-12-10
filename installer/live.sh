#!/usr/bin/env bash
set -Eeuo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
[[ $(uname -m) == x86_64 && -d /sys/firmware/efi/efivars ]] || {
    echo 'Start the x86-64 live ISO in UEFI mode.' >&2; exit 1;
}
source /etc/os-release
if [[ $ID == arch ]]; then
    [[ -r /run/archiso/bootmnt/arch/version || -d /run/archiso/cowspace ]] || {
        echo 'Boot an official Arch Linux ISO.' >&2; exit 1;
    }
elif [[ $ID != artix ]]; then
    echo 'Use an official Arch Linux ISO or an Artix live session.' >&2; exit 1
fi

for variable in /sys/firmware/efi/efivars/SecureBoot-*; do
    if [[ -f $variable && $(od -An -j4 -N1 -tu1 "$variable" | tr -d ' ') == 1 ]]; then
        echo 'Disable Secure Boot to use the Dibuntu EFI loader.' >&2; exit 1
    fi
done
work=$(mktemp -d /run/dibuntu-live.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
# Stock archiso starts with a 256 MiB overlay. Raise its limit without
# allocating RAM up front or touching a physical disk.
if [[ $ID == arch && $(df -B1 --output=avail / | tail -1) -lt $((3 * 1024**3)) ]]; then
    cow=/run/archiso/cowspace
    [[ $(findmnt -rn -o FSTYPE --mountpoint "$cow") == tmpfs ]] || {
        echo 'Could not find the Arch ISO writable overlay at /run/archiso/cowspace.' >&2
        exit 1
    }
    mount -o remount,size=4G "$cow"
fi
[[ $(df -B1 --output=avail / | tail -1) -ge $((3 * 1024**3)) ]] || {
    echo 'The live session needs 3 GiB of writable space for Pacman.' >&2; exit 1;
}
probe() { curl --fail --silent --show-error --location --retry 2 --max-time 25 -o /dev/null "$1"; }
probe https://archive.ubuntu.com/ubuntu/dists/stonking/InRelease
probe https://security.ubuntu.com/ubuntu/dists/stonking-security/InRelease

# Verify the release before changing the live session or opening the wizard.
"$here/../work/verify-bundle.sh" "$work/bundle"
export DIBUNTU_VERIFIED_BUNDLE="$work/bundle"
check_gtk() {
    python -c 'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk'
}
if [[ $ID == arch ]]; then
    live_packages=(
        xorg-server xorg-xinit xorg-xauth xorg-setxkbmap xkeyboard-config
        xf86-input-libinput openbox gparted debootstrap
        libarchive dosfstools e2fsprogs efibootmgr noto-fonts adwaita-icon-theme
    )
    missing=$(pacman -T "${live_packages[@]}") || [[ $? == 127 ]]
    if [[ -n $missing ]] || ! check_gtk >/dev/null 2>&1; then
        if [[ ! -e /etc/pacman.d/gnupg/pubring.gpg && ! -e /etc/pacman.d/gnupg/pubring.kbx ]]; then
            pacman-key --init
        fi
        pacman-key --populate archlinux
        # The GUI stack needs matching packages when the live ISO's libraries are older.
        packages=(glib2 python python-gobject gtk4)
        # Older ISOs still have libssl.so.3 in openssl. Update its owner when openssl-3 is installed.
        packages+=(openssl)
        if [[ -n $missing ]]; then mapfile -t -O "${#packages[@]}" packages <<< "$missing"; fi
        pacman -Sy --needed --noconfirm "${packages[@]}"
    fi
fi
for tool in python bsdtar xinit Xorg xauth mcookie fgconsole openbox dbus-run-session setxkbmap gparted \
    debootstrap sfdisk parted lsblk blkid unshare findmnt mount umount udevadm \
    mkfs.ext4 mkfs.fat mkswap efibootmgr chroot; do
    command -v "$tool" >/dev/null || { echo "Required tool missing: $tool" >&2; exit 1; }
done
efibootmgr >/dev/null
check_gtk
unset DISPLAY WAYLAND_DISPLAY
export XDG_SESSION_TYPE=x11 GDK_BACKEND=x11 GSK_RENDERER=cairo
export XAUTHORITY="$work/Xauthority"
touch "$XAUTHORITY"
chmod 0600 "$XAUTHORITY"
xauth -f "$XAUTHORITY" add :0 MIT-MAGIC-COOKIE-1 "$(mcookie)"
exec_session="$here/session.sh"
xinit "$exec_session" -- "$(command -v Xorg)" :0 -nolisten tcp -auth "$XAUTHORITY" "vt$(fgconsole)"
