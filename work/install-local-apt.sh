#!/usr/bin/env bash
set -Eeuo pipefail
root=${1:?Pass the Ubuntu chroot}
bundle=${DIBUNTU_VERIFIED_BUNDLE:?Verify the bundle before running the backend}
install -d "$root/usr/share/keyrings" "$root/etc/apt/sources.list.d" "$root/etc/apt/preferences.d"
parent="$root/var/lib/dibuntu"
install -d "$parent"
repo=$(mktemp -d "$parent/apt.XXXXXXXX")
trap 'rm -rf -- "$repo"' EXIT
cp -R -- "$bundle/apt/"{Packages,Release,Release.gpg,InRelease,packages.pinned,pool} "$repo/"
find "$repo" -type d -exec chmod 0755 {} +
find "$repo" -type f -exec chmod 0644 {} +
pins=()
while IFS= read -r name; do
    [[ $name =~ ^[a-z0-9][a-z0-9+.-]*$ ]] || exit 1
    pins+=("$name")
done < "$repo/packages.pinned"
cat > "$root/etc/apt/preferences.d/dibuntu-gdm" <<EOF_PIN
Package: ${pins[*]}
Pin: release o=Dibuntu
Pin-Priority: 1001

Package: ${pins[*]}
Pin: version *
Pin-Priority: -1
EOF_PIN
# Publish the complete repository in one rename. Keep the previous
# generation available for private testing.
link="$parent/.${repo##*/}.link"
ln -s -- "${repo##*/}" "$link"
mv -Tf -- "$link" "$parent/apt"
trap - EXIT
install -m 0644 "$bundle/release.gpg" "$root/usr/share/keyrings/dibuntu-release.gpg"
printf '%s\n' 'deb [signed-by=/usr/share/keyrings/dibuntu-release.gpg] file:/var/lib/dibuntu/apt ./' \
    > "$root/etc/apt/sources.list.d/dibuntu.list"
