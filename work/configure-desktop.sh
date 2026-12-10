#!/usr/bin/env bash
set -Eeuo pipefail

root=${1:?Pass the mounted dinitbuntu root}
assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

[[ $EUID == 0 && $(readlink "$root/sbin/init") == /usr/bin/dinit-init &&
   -f "$root/etc/dinit.d/system-services" ]] || {
    echo 'Expected a dinitbuntu root.' >&2; exit 1;
}

install -Dm0755 "$assets/desktop-session-audio" "$root/usr/lib/dinit/desktop-session-audio"
install -Dm0644 "$assets/desktop-session-audio.desktop" "$root/etc/xdg/autostart/dibuntu-audio.desktop"

install -d "$root/etc/dinit.d/user" "$root/usr/lib/dinit.d/user/boot.d" \
    "$root/etc/NetworkManager/conf.d" "$root/var/log/dinit"
cat > "$root/etc/dinit.d/user/dbus" <<'EOF'
type = process
command = /usr/bin/dbus-daemon --session --nofork --nopidfile --address=${DBUS_SESSION_BUS_ADDRESS} --print-address=4
ready-notification = pipefd:4
EOF
ln -sfn ../../../../../etc/dinit.d/user/dbus "$root/usr/lib/dinit.d/user/boot.d/dbus"

# User audio services normally started by Ubuntu's systemd session.
cat > "$root/etc/dinit.d/user/pipewire" <<'EOF'
type = process
command = /usr/bin/pipewire
depends-on = dbus
EOF
cat > "$root/etc/dinit.d/user/pipewire-pulse" <<'EOF'
type = process
command = /usr/bin/pipewire-pulse
depends-on = pipewire
EOF
cat > "$root/etc/dinit.d/user/wireplumber" <<'EOF'
type = process
command = /usr/bin/wireplumber
depends-on = pipewire
EOF

# Turnstile waits on login.target before returning from PAM. Make the
# session bus a hard dependency of that target, including for the greeter.
awk '
    /^cat << EOF > "\$\{DINIT_DIR\}\/login.target"$/ { target = found = 1 }
    target && /^depends-on = dbus$/ { has_dbus = 1 }
    target && /^EOF$/ {
        if (!has_dbus) print "depends-on = dbus"
        target = 0
    }
    { print }
    END { if (!found || target) exit 1 }
' "$root/usr/lib/turnstile/dinit" > "$root/usr/lib/turnstile/dinit.new"
mv -- "$root/usr/lib/turnstile/dinit.new" "$root/usr/lib/turnstile/dinit"
chmod 0755 "$root/usr/lib/turnstile/dinit"

# The same Artix package supplies both the PAM client and the Dinit backend.
if [[ -r "$root/usr/lib/dinit/pam_turnstile.so" ]]; then
    chroot "$root" /usr/bin/dpkg-divert --quiet --local --rename --add \
        /usr/lib/x86_64-linux-gnu/security/pam_turnstile.so
    install -m 0644 "$root/usr/lib/dinit/pam_turnstile.so" \
        "$root/usr/lib/x86_64-linux-gnu/security/pam_turnstile.so"
fi

# elogind creates /run/user/<uid> before Turnstile launches the session bus.
pam="$root/etc/pam.d/common-session"
if grep -Eq '^[[:space:]]*session[[:space:]].*pam_turnstile\.so' "$pam"; then
    sed -i -E '/^[[:space:]]*session[[:space:]].*pam_elogind\.so/d;
        /^[[:space:]]*session[[:space:]].*pam_turnstile\.so/i session optional pam_elogind.so' "$pam"
fi

# Ptyxis falls back to launching a regular shell when systemd-run is absent.
# Keep the package's binary under a separate name on this Dinit installation.
chroot "$root" /usr/bin/dpkg-divert --quiet --local --rename --add \
    /usr/bin/systemd-run

# Systemd's shutdown links point at systemctl on Ubuntu. Provide Dinit's
# equivalents so reboot works and dracut has the tools it expects.
for action in halt poweroff reboot; do
    chroot "$root" /usr/bin/dpkg-divert --quiet --local --rename --add "/usr/sbin/$action"
    ln -sfn ../bin/shutdown "$root/usr/sbin/$action"
done

cat > "$root/etc/dinit.d/hostname" <<'EOF'
type = scripted
command = /usr/bin/hostname -F /etc/hostname
EOF
if ! grep -Fqx 'depends-on = hostname' "$root/etc/dinit.d/local.target"; then
    printf '\ndepends-on = hostname\n' >> "$root/etc/dinit.d/local.target"
fi
cat > "$root/etc/dinit.d/syslog" <<'EOF'
type = process
command = /usr/bin/busybox syslogd -n -O /var/log/dinit/syslog.log
depends-on = local.target
EOF
cat > "$root/etc/dinit.d/turnstiled" <<'EOF'
type = process
command = /usr/bin/turnstiled
depends-on = elogind
logfile = /var/log/dinit/turnstiled.log
EOF
# Ubuntu's default filter leaves Ethernet to systemd-networkd. On this
# installation NetworkManager owns DHCP and writes resolv.conf itself.
cat > "$root/etc/NetworkManager/conf.d/90-dinitbuntu.conf" <<'EOF'
[main]
dns=default
rc-manager=file

[keyfile]
unmanaged-devices=none
EOF
hostname=$(<"$root/etc/hostname")
[[ $hostname =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]]
if grep -q '^127\.0\.1\.1[[:space:]]' "$root/etc/hosts"; then
    sed -i -E "/^127\.0\.1\.1[[:space:]]/ s/^(127\.0\.1\.1[[:space:]]+)[^[:space:]]+/\1$hostname/" "$root/etc/hosts"
else
    printf '127.0.1.1 %s\n' "$hostname" >> "$root/etc/hosts"
fi
