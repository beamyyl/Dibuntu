#!/usr/bin/env bash
set -Eeuo pipefail

root=${1:?Pass the mounted dinitbuntu root}
assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
helpers="$assets/artix-pkgs/gnome-session-sysvinit/usr/lib"

[[ $EUID == 0 && $(readlink "$root/sbin/init") == /usr/bin/dinit-init &&
   -f "$root/etc/dinit.d/boot" && -x "$root/usr/libexec/gnome-session-service" ]] || {
    echo 'Expected a dinitbuntu root with GNOME installed.' >&2; exit 1;
}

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
sed '/^cat << EOF > "\${DINIT_DIR}\/login.target"$/,+1 {
    /^type = internal$/a depends-on = dbus
}' /usr/lib/turnstile/dinit > "$root/usr/lib/turnstile/dinit"
chmod 0755 "$root/usr/lib/turnstile/dinit"

# The same Artix package supplies both the PAM client and the Dinit backend.
chroot "$root" /usr/bin/dpkg-divert --quiet --local --rename --add \
    /usr/lib/x86_64-linux-gnu/security/pam_turnstile.so
install -m 0644 /usr/lib/security/pam_turnstile.so \
    "$root/usr/lib/x86_64-linux-gnu/security/pam_turnstile.so"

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
install -m 0755 /usr/bin/shutdown "$root/usr/bin/shutdown"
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
cat > "$root/etc/dinit.d/gdm" <<'EOF'
type = process
command = /usr/lib/dinit/gdm
depends-on = logind
depends-on = polkitd
depends-on = syslog
depends-on = turnstiled
depends-on = udev-trigger
depends-on = user-sessions
logfile = /var/log/dinit/gdm.log
EOF
cat > "$root/etc/sysusers.d/gdm-greeter.conf" <<'EOF'
u gdm-greeter - "GDM Greeter" /run/gdm3/home/gdm-greeter /usr/sbin/nologin
m gdm-greeter gdm
u gnome-initial-setup - "GNOME Initial Setup" /run/gdm3/home/gnome-initial-setup /usr/sbin/nologin
EOF
cat > "$root/etc/tmpfiles.d/gdm-greeter.conf" <<'EOF'
d /run/gdm3 0711 root gdm -
d /run/gdm3/home 0711 root root -
d /run/gdm3/home/gdm-greeter 0700 gdm-greeter gdm-greeter -
d /run/gdm3/home/gnome-initial-setup 0700 gnome-initial-setup gnome-initial-setup -
EOF
chroot "$root" /usr/bin/systemd-sysusers /etc/sysusers.d/gdm-greeter.conf
for account in gdm-greeter gnome-initial-setup; do
    # PAM account checks must accept these locked, passwordless service users.
    # Older installs created them with sysusers "u!", which also expired them.
    chroot "$root" /usr/sbin/usermod --expiredate '' "$account"
    home=$(chroot "$root" /usr/bin/getent passwd "$account" | cut -d: -f6)
    if [[ $home != "/run/gdm3/home/$account" ]]; then
        chroot "$root" /usr/sbin/usermod -d "/run/gdm3/home/$account" "$account"
    fi
done
cat > "$root/usr/lib/dinit/gdm" <<'EOF'
#!/bin/sh
set -eu
if /usr/bin/dinitctl --quiet --system is-started tty1; then
    echo 'Stop tty1 before starting GDM on VT1. Use tty2 for that operation.' >&2
    exit 1
fi
/usr/share/gdm/generate-config
exec /usr/sbin/gdm3
EOF
chmod 0755 "$root/usr/lib/dinit/gdm"

# A GNOME session package upgrade must not undo the GNOME worker substitution.
chroot "$root" /usr/bin/dpkg-divert --quiet --local --rename --add \
    --divert /usr/libexec/gnome-session-init-worker.distrib /usr/libexec/gnome-session-init-worker
for helper in gnome-session-ctl gnome-session-start gnome-session-stop; do
    install -m 0755 "$helpers/$helper" "$root/usr/lib/$helper"
done
install -m 0755 "$helpers/gnome-session-init-worker" "$root/usr/libexec/gnome-session-init-worker"
ln -sfn ../libexec/gnome-session-service "$root/usr/lib/gnome-session-service"

# Ubuntu puts GSD in libexec. Preserve the desktop/mode chosen by the GDM
# session entry and give failed Shell/D-Bus startup a finite timeout.
sed -i \
    -e 's/^export XDG_CURRENT_DESKTOP=GNOME$/export XDG_CURRENT_DESKTOP="${XDG_CURRENT_DESKTOP:-GNOME}"/' \
    -e 's/if \[ "$SESSION_NAME" = "gnome-login" \]; then/if [ "${XDG_SESSION_CLASS:-}" = greeter ] || [ "$SESSION_NAME" = "gnome-login" ]; then/' \
    -e '/^[[:space:]]*SHELL_ARGS="--wayland --mode=gdm"$/a elif [ "$SESSION_NAME" = ubuntu ]; then\n    SHELL_ARGS="--wayland --mode=ubuntu"\n    export XDG_CURRENT_DESKTOP=ubuntu:GNOME' \
    -e '/^dbus-update-activation-environment --all$/a \
if [ "${XDG_SESSION_CLASS:-}" != greeter ]; then\n    dinitctl --user setenv WAYLAND_DISPLAY DISPLAY XAUTHORITY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE\n    dinitctl --user start --no-wait pipewire-pulse\n    dinitctl --user start --no-wait wireplumber\nfi' \
    -e 's/^gdbus wait --session /gdbus wait --session --timeout=20 /; /^gdbus wait /s/$/ || exit 1/' \
    -e 's@for _gsd in "/usr/lib"/gsd-\*; do@for _gsd in /usr/libexec/gsd-*; do@' \
    "$root/usr/lib/gnome-session-start"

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
rm -f -- "$root/usr/local/sbin/dinitbuntu-build-gdm"
chroot "$root" /usr/bin/dinit-check -d /etc/dinit.d -s boot gdm
