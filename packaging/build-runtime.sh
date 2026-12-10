#!/usr/bin/env bash
set -Eeuo pipefail

if (( $# != 7 )); then
    echo 'Usage: build-runtime.sh OUTPUT DINIT_BASE DINIT DINIT_RC ELOGIND LIBELOGIND TURNSTILE' >&2
    exit 2
fi
output=$(realpath -e -- "$1")
shift
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
for expected in dinit-base dinit dinit-rc elogind libelogind turnstile; do
    package=$(realpath -e -- "$1")
    shift
    pacman-key --verify "$package.sig" "$package"
    metadata=$(bsdtar -xOf "$package" .PKGINFO)
    grep -Fxq "pkgname = $expected" <<<"$metadata"
    grep -Fxq 'arch = x86_64' <<<"$metadata"
    mkdir "$work/$expected"
    bsdtar -xf "$package" --no-same-owner -C "$work/$expected"
done

copy() {
    local group=$1 package=$2 source=$3 target=${4:-$3}
    install -D -m "$(stat -Lc '%a' "$work/$package/$source")" \
        "$work/$package/$source" "$work/stage/$group/$target"
}
for binary in dinit dinitctl dinit-check dinit-monitor; do
    copy dinit dinit-base "usr/bin/$binary"
done
copy dinit dinit usr/bin/shutdown
copy dinit dinit-rc usr/lib/dinit/dbus-wait-for
copy elogind elogind usr/bin/loginctl usr/lib/dinit/loginctl
copy elogind elogind usr/lib/elogind/elogind
for library in "$work"/elogind/usr/lib/elogind/libelogind-shared-*.so; do
    copy elogind elogind "${library#"$work/elogind/"}"
done
for library in "$work"/libelogind/usr/lib/libelogind.so.*; do
    if [[ -L $library ]]; then
        cp -P -- "$library" "$work/stage/elogind/usr/lib/"
    else
        copy elogind libelogind "${library#"$work/libelogind/"}"
    fi
done
copy elogind elogind usr/lib/security/pam_elogind.so usr/lib/x86_64-linux-gnu/security/pam_elogind.so
for file in usr/share/dbus-1/system.d/org.freedesktop.login1.conf usr/share/polkit-1/actions/org.freedesktop.login1.policy; do
    copy elogind elogind "$file"
done
copy turnstile turnstile usr/bin/turnstiled
copy turnstile turnstile usr/lib/turnstile/dinit
copy turnstile turnstile etc/turnstile/backend/dinit.conf
copy turnstile turnstile usr/lib/security/pam_turnstile.so usr/lib/dinit/pam_turnstile.so

for group in dinit elogind turnstile; do
    paths=(usr)
    if [[ $group == turnstile ]]; then paths+=(etc); fi
    bsdtar --zstd -cf "$output/$group.tar.zst" -C "$work/stage/$group" "${paths[@]}"
done
