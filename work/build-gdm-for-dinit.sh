#!/usr/bin/env bash
set -Eeuo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

output=${1:?Pass the private bundle directory}
assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../packaging" && pwd)
source /etc/os-release
[[ $EUID == 0 && $ID == ubuntu && $VERSION_CODENAME == stonking &&
   $(dpkg --print-architecture) == amd64 ]] || {
    echo 'Build inside a clean amd64 Ubuntu 26.10 environment.' >&2; exit 1;
}
output=$(realpath -e -- "$output")
[[ -d $output && ! -e $output/apt ]] || {
    echo 'Use a fresh bundle directory for each compatibility build.' >&2; exit 1;
}
owner=$(stat -c '%u:%g' "$output")
export DEBIAN_FRONTEND=noninteractive
build_dir=$(mktemp -d /var/tmp/dinitbuntu-gdm.XXXXXXXX)
trap 'rm -rf -- "$build_dir"' EXIT
chown nobody:nogroup "$build_dir"
build_as=(setpriv --reuid=nobody --regid=nogroup --clear-groups -- env "HOME=$build_dir")
chmod 0755 "$build_dir"

# Use the same signed Ubuntu archive as the bootstrap. Keep deb-src in a
# temporary file and leave the installed APT source configuration alone.
source_list=$(mktemp /tmp/dinitbuntu-gdm-sources.XXXXXXXX)
trap 'rm -f -- "$source_list"; rm -rf -- "$build_dir"' EXIT
chmod 0644 "$source_list"
cat > "$source_list" <<'SOURCES'
deb https://archive.ubuntu.com/ubuntu stonking main restricted universe multiverse
deb https://archive.ubuntu.com/ubuntu stonking-updates main restricted universe multiverse
deb https://security.ubuntu.com/ubuntu stonking-security main restricted universe multiverse
deb-src https://archive.ubuntu.com/ubuntu stonking main
deb-src https://archive.ubuntu.com/ubuntu stonking-updates main
deb-src https://security.ubuntu.com/ubuntu stonking-security main
SOURCES
apt_options=(-o "Dir::Etc::sourcelist=$source_list" -o Dir::Etc::sourceparts=- -o Acquire::Retries=3)
for attempt in 1 2 3; do
    if apt-get "${apt_options[@]}" update --error-on=any --no-list-cleanup; then
        break
    fi
    if (( attempt == 3 )); then exit 1; fi
    sleep "$((attempt * 5))"
done
# Use the current archive build, including security updates. Old installed
# versions can disappear from the archive's signed source index.
binary_version=$(apt-cache "${apt_options[@]}" policy gdm3 | awk '/Candidate:/ {print $2}')
source_version=$(apt-cache "${apt_options[@]}" show "gdm3=$binary_version" | sed -nE 's/^Source: [^ ]+ \(([^)]+)\)$/\1/p')
source_version=${source_version:-$binary_version}
[[ $source_version == 51[.~]* ]] || {
    echo "Expected GDM 51, found $source_version." >&2; exit 1;
}
version="${source_version}+dibuntu${DIBUNTU_GDM_REVISION:-1}"
dpkg --validate-version "$version"
apt-get "${apt_options[@]}" --no-remove install -y build-essential dpkg-dev fakeroot
apt-get "${apt_options[@]}" --only-source --no-remove build-dep -y "gdm3=$source_version"

(
    cd "$build_dir"
    "${build_as[@]}" apt-get "${apt_options[@]}" source --only-source "gdm3=$source_version"
    cd gdm3-*/
    userdb_detection="have_userdb = libsystemd_dep.version().version_compare('>= 257')"
    grep -Fxq "$userdb_detection" < <(sed 's/^[[:space:]]*//' meson.build) || {
        echo 'GDM userdb detection changed. Review meson.build before building.' >&2; exit 1;
    }
    "${build_as[@]}" sed -i "s/$userdb_detection/have_userdb = false/" meson.build
    date=$(LC_ALL=C date -R)
    "${build_as[@]}" sed -i "1i gdm3 ($version) stonking; urgency=medium\\n\\n  * Use preallocated greeter accounts under elogind.\\n\\n -- Dibuntu Release Build <release@dibuntu.invalid>  $date\\n" debian/changelog
    "${build_as[@]}" env DEB_BUILD_OPTIONS=nocheck dpkg-buildpackage -b -us -uc
)

pool="$build_dir/apt/pool"
install -d "$pool"
for deb in "$build_dir"/*.deb; do
    name=$(dpkg-deb -f "$deb" Package)
    [[ $name == *-dbgsym ]] && continue
    install -m 0644 "$deb" "$pool/"
    printf '%s\n' "$name"
done > "$build_dir/apt/packages.pinned"

alias="$build_dir/alias"
install -d "$alias/DEBIAN"
cat > "$alias/DEBIAN/control" <<CONTROL
Package: gdm
Version: $version
Architecture: all
Maintainer: Dibuntu Release Build <release@dibuntu.invalid>
Depends: gdm3 (= $version), gnome-session
Description: GDM and GNOME session integration for Dibuntu
 Supplies the non-systemd GNOME session worker for Dibuntu.
CONTROL
cat > "$alias/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
    /usr/lib/dibuntu/configure-gnome
fi
POSTINST
chmod 0755 "$alias/DEBIAN/postinst"
install -Dm0755 "$assets/configure-gnome" "$alias/usr/lib/dibuntu/configure-gnome"
install -d "$alias/usr/share/dibuntu-gnome"
install -m 0755 "$assets/../work/artix-pkgs/gnome-session-sysvinit/usr/lib/"gnome-session-* \
    "$alias/usr/share/dibuntu-gnome/"
dpkg-deb --root-owner-group --build "$alias" "$pool/gdm_${version#*:}_all.deb"
printf 'gdm\n' >> "$build_dir/apt/packages.pinned"
sort -u -o "$build_dir/apt/packages.pinned" "$build_dir/apt/packages.pinned"
for required in gdm gdm3 libgdm1; do
    grep -Fxq "$required" "$build_dir/apt/packages.pinned"
done
chown -R -- "$owner" "$build_dir/apt"
mv -T -- "$build_dir/apt" "$output/apt"
