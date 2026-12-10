#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

dir=${1:?Usage: sign-bundle.sh BUNDLE_DIR SIGNING_FINGERPRINT}
key=${2:?Pass the full fingerprint of the private release signing key}
cd -- "$dir"
apt-ftparchive packages apt/pool | sed 's@^Filename: apt/@Filename: @' > apt/Packages
(
    cd apt
    apt-ftparchive -o APT::FTPArchive::Release::Origin=Dibuntu \
        -o APT::FTPArchive::Release::Label=Dibuntu -o APT::FTPArchive::Release::Suite=stonking \
        -o APT::FTPArchive::Release::Codename=stonking release . > Release.new
    mv Release.new Release
    gpg --batch --yes --local-user "$key" --clearsign --output InRelease Release
    gpg --batch --yes --local-user "$key" --armor --detach-sign --output Release.gpg Release
)
files=(Packages Release InRelease Release.gpg packages.pinned pool)
if [[ -f apt/ubuntu-logo.svg ]]; then files+=(ubuntu-logo.svg); fi
bsdtar --zstd -cf apt.tar.zst -C apt "${files[@]}"
gpg --batch --yes --export-options export-minimal --output release.gpg --export "$key"
sha256sum -- apt.tar.zst dinit.tar.zst elogind.tar.zst turnstile.tar.zst > SHA256SUMS
gpg --batch --yes --local-user "$key" --detach-sign --output SHA256SUMS.sig SHA256SUMS
