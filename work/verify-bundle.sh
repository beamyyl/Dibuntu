#!/usr/bin/env bash
set -Eeuo pipefail

source_dir=${DIBUNTU_BUNDLE:?}
fingerprint=${DIBUNTU_SIGNER^^}
[[ $fingerprint =~ ^([0-9A-F]{40}|[0-9A-F]{64})$ ]] || {
    echo 'Use the full primary fingerprint of the trusted release key.' >&2; exit 1;
}
dest=${1:?Pass a new private staging directory}
mkdir -m 0700 -- "$dest"
files=(apt.tar.zst dinit.tar.zst elogind.tar.zst turnstile.tar.zst)
for file in release.gpg SHA256SUMS SHA256SUMS.sig "${files[@]}"; do
    [[ -f $source_dir/$file ]] || { echo "Bundle file missing: $file" >&2; exit 1; }
    cp -- "$source_dir/$file" "$dest/$file"
done
cd -- "$dest"
key_id=$(gpg --no-options --batch --homedir "$dest" --with-colons --show-keys release.gpg |
    awk -F: '$1=="pub"{primary=1} $1=="fpr" && primary {print $10; primary=0}')
[[ $key_id == "$fingerprint" ]] || { echo 'Bundle key does not match the trusted fingerprint.' >&2; exit 1; }
gpgv --homedir "$dest" --keyring "$dest/release.gpg" SHA256SUMS.sig SHA256SUMS
sha256sum -- "${files[@]}" | cmp - SHA256SUMS || {
    echo 'Bundle checksum verification failed.' >&2; exit 1;
}
mkdir apt
bsdtar -xf apt.tar.zst --no-same-owner -C apt
gpgv --homedir "$dest" --keyring "$dest/release.gpg" apt/InRelease
[[ -s apt/Packages && -s apt/packages.pinned ]]
grep -Fxq 'gdm' apt/packages.pinned
grep -Fxq 'gdm3' apt/packages.pinned
grep -Fxq 'libgdm1' apt/packages.pinned
for required in dinit/usr/bin/dinit dinit/usr/bin/shutdown elogind/usr/lib/elogind/elogind \
    elogind/usr/lib/dinit/loginctl turnstile/usr/bin/turnstiled turnstile/usr/lib/turnstile/dinit; do
    bsdtar -tf "${required%%/*}.tar.zst" | grep -Fx "${required#*/}" >/dev/null
done
