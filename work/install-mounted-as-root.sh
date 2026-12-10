#!/usr/bin/env bash
set -Eeuo pipefail

DIBUNTU_NVRAM=yes
if [[ ${1:-} == --no-nvram ]]; then DIBUNTU_NVRAM=no; shift; fi
(( $# == 2 || $# == 3 )) || { echo 'See ./install.sh --help.' >&2; exit 2; }
assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DIBUNTU_TARGET=$(realpath -e -- "$1")
DIBUNTU_ESP=$(realpath -e -- "$2")
DIBUNTU_USER=${3:-${SUDO_USER:-}}
export DIBUNTU_TARGET DIBUNTU_ESP DIBUNTU_USER DIBUNTU_NVRAM
export DIBUNTU_DESKTOP=${DIBUNTU_DESKTOP:-gnome}

[[ $EUID == 0 && $(uname -m) == x86_64 ]] || {
    echo 'Run the installer as root on x86-64.' >&2; exit 1;
}
[[ $DIBUNTU_USER =~ ^[a-z][a-z0-9_-]{0,31}$ && $DIBUNTU_USER != root ]] || {
    echo 'Provide a valid non-root username.' >&2; exit 1;
}
target_device=$(findmnt -rn -o MAJ:MIN --mountpoint "$DIBUNTU_TARGET")
host_device=$(findmnt -rn -o MAJ:MIN --mountpoint /)
esp_device=$(findmnt -rn -o MAJ:MIN --mountpoint "$DIBUNTU_ESP")
[[ -n $target_device && $target_device != "$host_device" &&
   -n $esp_device && $esp_device != "$target_device" && $esp_device != "$host_device" &&
   $(findmnt -rn -o FSROOT,FSTYPE --mountpoint "$DIBUNTU_TARGET") == '/ ext4' &&
   $(findmnt -rn -o FSROOT,FSTYPE --mountpoint "$DIBUNTU_ESP") == '/ vfat' ]] || {
    echo 'Expected a separate mounted ext4 root and a mounted VFAT EFI partition.' >&2; exit 1;
}
esp_source=$(findmnt -rn -o SOURCE --mountpoint "$DIBUNTU_ESP")
[[ $(blkid -p -s VERSION -o value "$esp_source") == FAT32 ]] || {
    echo 'The mounted EFI System Partition must be FAT32.' >&2; exit 1;
}
[[ -z $(find "$DIBUNTU_TARGET" -mindepth 1 -maxdepth 1 ! -name lost+found -print -quit) &&
   ! -e "$DIBUNTU_ESP/EFI/Dibuntu" ]] || {
    echo 'Use an empty target and an ESP without an existing EFI/Dibuntu directory.' >&2; exit 1;
}
[[ -r "$assets/snapd-dinit-ubuntu.pkg.tar.zst" && -r "$assets/ubuntu-archive-keyring.gpg" ]]
for tool in debootstrap bsdtar hostname; do
    command -v "$tool" >/dev/null || { echo "Required tool missing: $tool" >&2; exit 1; }
done
if [[ $DIBUNTU_NVRAM == yes ]]; then
    efibootmgr >/dev/null
fi

if [[ -z ${DIBUNTU_VERIFIED_BUNDLE:-} ]]; then
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    "$assets/verify-bundle.sh" "$work/bundle"
    export DIBUNTU_VERIFIED_BUNDLE="$work/bundle"
fi
hostname "${DIBUNTU_HOSTNAME:-dibuntu}"
for step in bootstrap-minbase install-desktop finalize-dinit rebuild-dinit-initramfs install-target-bootloader; do
    bash "$assets/$step-as-root.sh"
done
printf 'Dibuntu is installed on %s.\n' "$DIBUNTU_TARGET"
