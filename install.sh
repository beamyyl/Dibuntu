#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
    printf 'Usage: %s [--no-nvram] TARGET_MOUNT EFI_MOUNT [USERNAME]\n' "${0##*/}"
    printf 'TARGET_MOUNT must be an empty mounted ext4 filesystem. EFI_MOUNT must be a mounted EFI filesystem.\n'
}
if [[ ${1:-} == --help ]]; then usage; exit 0; fi
if [[ $EUID != 0 ]]; then exec sudo -- "$(realpath "$0")" "$@"; fi
DIBUNTU_NVRAM=yes
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
if [[ ${1:-} == --no-nvram ]]; then DIBUNTU_NVRAM=no; shift; fi
(( $# == 2 || $# == 3 )) || { usage >&2; exit 2; }
assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/work" && pwd)
DIBUNTU_TARGET=$(realpath -e -- "$1")
DIBUNTU_ESP=$(realpath -e -- "$2")
DIBUNTU_USER=${3:-${SUDO_USER:-}}
export DIBUNTU_TARGET DIBUNTU_ESP DIBUNTU_USER DIBUNTU_NVRAM

[[ $(uname -m) == x86_64 && -x /usr/bin/dinit && -x /usr/lib/elogind/elogind ]] || {
    echo 'Run this installer from x86-64 Artix with Dinit and elogind installed.' >&2; exit 1;
}
[[ $DIBUNTU_USER =~ ^[a-z][a-z0-9_-]*$ && $DIBUNTU_USER != root && ${#DIBUNTU_USER} -le 32 ]] || {
    echo 'Provide a valid non-root username.' >&2; exit 1;
}
target_device=$(findmnt -rn -o MAJ:MIN --mountpoint "$DIBUNTU_TARGET")
host_device=$(findmnt -rn -o MAJ:MIN --mountpoint /)
[[ -n $target_device && $target_device != "$host_device" &&
   $(findmnt -rn -o FSROOT,FSTYPE --mountpoint "$DIBUNTU_TARGET") == '/ ext4' &&
   $(findmnt -rn -o FSTYPE --mountpoint "$DIBUNTU_ESP") == vfat ]] || {
    echo 'Expected a separate mounted ext4 root and a mounted VFAT EFI partition.' >&2; exit 1;
}
if [[ -n $(find "$DIBUNTU_TARGET" -mindepth 1 -maxdepth 1 ! -name lost+found -print -quit) ]]; then
    echo 'The target filesystem is not empty.' >&2; exit 1;
fi
[[ ! -e "$DIBUNTU_ESP/EFI/Dibuntu" ]] || { echo 'EFI/Dibuntu already exists.' >&2; exit 1; }
[[ -r "$assets/snapd-dinit-ubuntu.pkg.tar.zst" && -r "$assets/ubuntu-archive-keyring.gpg" ]]
command -v debootstrap >/dev/null
command -v bsdtar >/dev/null
if [[ $DIBUNTU_NVRAM == yes ]]; then
    command -v efibootmgr >/dev/null
    efibootmgr >/dev/null
fi

for step in bootstrap-minbase install-gnome finalize-dinit rebuild-dinit-initramfs install-target-bootloader; do
    bash "$assets/$step-as-root.sh"
done
printf 'Dibuntu is installed on %s.\n' "$DIBUNTU_TARGET"
