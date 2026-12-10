#!/usr/bin/env bash
set -Eeuo pipefail
ulimit -c 0

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
if [[ ${1:-} == --help ]]; then
    cat <<'HELP'
Usage: ./install.sh
       ./install.sh [--no-nvram] TARGET_MOUNT EFI_MOUNT [USERNAME]
       ./install.sh --refresh-apt

Set DIBUNTU_BUNDLE to select another signed bundle directory (defaults to ./bundle).
Set DIBUNTU_SIGNER to trust a different signer by full primary fingerprint.
The console command expects an empty mounted ext4 root and a mounted FAT32 ESP.
HELP
    exit 0
fi
if (( EUID != 0 )); then
    exec sudo --preserve-env=DIBUNTU_BUNDLE,DIBUNTU_SIGNER -- "$repo/install.sh" "$@"
fi
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
bundle=${DIBUNTU_BUNDLE:-$repo/bundle}
if [[ ! -d $bundle ]]; then
    printf 'Release bundle directory missing at %s. Build or obtain a signed bundle as described in README.md, then extract it beside install.sh or set DIBUNTU_BUNDLE.\n' "$bundle" >&2
    exit 1
fi
DIBUNTU_BUNDLE=$(realpath -e -- "$bundle")
export DIBUNTU_BUNDLE
if [[ -z ${DIBUNTU_SIGNER:-} && -r $repo/packaging/release-fingerprint ]]; then
    DIBUNTU_SIGNER=$(<"$repo/packaging/release-fingerprint")
fi
export DIBUNTU_SIGNER=${DIBUNTU_SIGNER:?Set DIBUNTU_SIGNER to the full primary fingerprint of the selected bundle signer}
install -d /run/lock
exec 9>/run/lock/dibuntu-installer.lock
flock -n 9 || { echo 'Another Dibuntu installer is running.' >&2; exit 1; }
if [[ ${1:-} == --refresh-apt ]]; then
    [[ $# == 1 && $(readlink /sbin/init) == /usr/bin/dinit-init &&
       -L /var/lib/dibuntu/apt ]] || {
        echo 'Run --refresh-apt on an installed Dibuntu system with a local repository.' >&2; exit 1;
    }
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    "$repo/work/verify-bundle.sh" "$work/bundle"
    DIBUNTU_VERIFIED_BUNDLE="$work/bundle" "$repo/work/install-local-apt.sh" /
    apt-get update --error-on=any
    exit
fi
if (( $# == 0 )); then
    exec "$repo/installer/live.sh"
fi
exec unshare --mount --propagation private --uts --pid --fork "$repo/work/install-mounted-as-root.sh" "$@"
