#!/usr/bin/env bash
set -Eeuo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

[[ $EUID == 0 && $(readlink /sbin/init) == /usr/bin/dinit-init &&
   -f /etc/dinit.d/gdm ]] || {
    echo 'Expected a dinitbuntu installation.' >&2; exit 1;
}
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
awk '$1 == "deb" {print; if ($4 == "main") print "deb-src", $2, $3, "main"}' \
    /etc/apt/sources.list > "$source_list"
apt_options=(-o "Dir::Etc::sourcelist=$source_list" -o Acquire::Retries=3)
for attempt in 1 2 3; do
    if apt-get "${apt_options[@]}" update --error-on=any --no-list-cleanup; then
        break
    fi
    if (( attempt == 3 )); then exit 1; fi
    sleep "$((attempt * 5))"
done
# Use the current archive build, including security updates. Old installed
# versions can disappear from the archive's signed source index.
binary_version=$(apt-cache policy gdm3 | awk '/Candidate:/ {print $2}')
source_version=$(apt-cache show "gdm3=$binary_version" | sed -nE 's/^Source: [^ ]+ \(([^)]+)\)$/\1/p')
source_version=${source_version:-$binary_version}
[[ $source_version == 51.* ]] || {
    echo "Expected GDM 51, found $source_version." >&2; exit 1;
}
apt-get "${apt_options[@]}" --no-remove install -y dbus
build_record=/var/lib/dinitbuntu/gdm-vt1.sha256
if [[ $(dpkg-query -W -f='${Version}' gdm3) != "$binary_version" ||
      ! -f $build_record ]] || ! sha256sum --status -c "$build_record"; then
    apt-get "${apt_options[@]}" --no-remove install -y build-essential dpkg-dev fakeroot
    apt-get "${apt_options[@]}" --only-source --no-remove build-dep -y "gdm3=$source_version"

    (
        cd "$build_dir"
        "${build_as[@]}" apt-get "${apt_options[@]}" source --only-source "gdm3=$source_version"
        cd gdm3-*
        # Keep Ubuntu's libsystemd client ABI and package layout. Enable GDM's
        # upstream preallocated-account path for elogind without systemd-userdbd.
        userdb_detection="have_userdb = libsystemd_dep.version().version_compare('>= 257')"
        grep -Fq "$userdb_detection" meson.build || {
            echo 'GDM userdb detection changed. Review meson.build before building.' >&2; exit 1;
        }
        "${build_as[@]}" sed -i "s/$userdb_detection/have_userdb = false/" meson.build
        "${build_as[@]}" env DEB_BUILD_OPTIONS=nocheck dpkg-buildpackage -b -us -uc
    )

    gdm_deb="$build_dir/gdm3_${binary_version#*:}_$(dpkg --print-architecture).deb"
    [[ -f $gdm_deb ]] || { echo "Expected built package at $gdm_deb." >&2; exit 1; }
    if [[ $(dpkg-query -W -f='${Version}' gdm3) == "$binary_version" ]]; then
        # APT can classify a local replacement of the same version as a
        # downgrade. Its version-matched dependencies are already installed.
        dpkg -i "$gdm_deb"
    else
        apt-get "${apt_options[@]}" --no-remove install -y "$gdm_deb"
    fi
    install -d /var/lib/dinitbuntu
    sha256sum /usr/sbin/gdm3 /usr/libexec/gdm-session-worker > "$build_record"
fi
systemd-sysusers /etc/sysusers.d/gdm-greeter.conf

# GDM owns VT1 while running. If it is down at the end of boot, open
# the console there. Keep tty2 available independently for recovery.
if [[ ! -e /etc/dinit.d/system-services ]]; then
    install -m 0644 /etc/dinit.d/boot /etc/dinit.d/system-services
fi
cat > /etc/dinit.d/tty1 <<'EOF'
type = process
command = /sbin/agetty --noclear tty1 linux
depends-on = user-sessions
EOF
cat > /usr/lib/dinit/tty1-fallback <<'EOF'
#!/bin/sh
if ! /usr/bin/dinitctl --quiet --system is-started gdm; then
    exec /usr/bin/dinitctl --system start --no-wait tty1
fi
EOF
chmod 0755 /usr/lib/dinit/tty1-fallback
cat > /etc/dinit.d/tty1-fallback <<'EOF'
type = scripted
command = /usr/lib/dinit/tty1-fallback
depends-on = system-services
EOF
cat > /etc/dinit.d/boot <<'EOF'
type = internal
depends-on = system-services
waits-for = tty1-fallback
EOF

# Keep tty2 available even if the graphical login fails.
if ! grep -Eq '^[[:space:]]*(depends-on|waits-for)[[:space:]]*[:=][[:space:]]*gdm[[:space:]]*$' /etc/dinit.d/system-services; then
    printf '\nwaits-for = gdm\n' >> /etc/dinit.d/system-services
fi
dinit-check -s -d /etc/dinit.d boot
echo 'GDM is enabled for the next boot.'
