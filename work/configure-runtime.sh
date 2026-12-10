#!/usr/bin/env bash
set -Eeuo pipefail

root=${1:?Pass the mounted dinitbuntu root}
assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
[[ $EUID == 0 && $(readlink "$root/sbin/init") == /usr/bin/dinit-init ]]
install -d "$root/etc/dinit" "$root/etc/dinit.d/boot.d" "$root/usr/local/lib/dinitbuntu" \
    "$root/etc/dpkg/dpkg.cfg.d"
install -m 0755 "$assets/dinit-systemctl.py" "$root/usr/local/lib/dinitbuntu/systemctl"
if [[ $(chroot "$root" dpkg-divert --truename /usr/bin/systemctl) == /usr/bin/systemctl ]]; then
    chroot "$root" dpkg-divert --quiet --local --rename --add /usr/bin/systemctl
fi
original=$(chroot "$root" dpkg-divert --truename /usr/bin/systemctl)
ln -sfn "$original" "$root/usr/local/lib/dinitbuntu/systemctl-offline"
ln -sfn ../local/lib/dinitbuntu/systemctl "$root/usr/bin/systemctl"
printf 'post-invoke=/usr/local/lib/dinitbuntu/systemctl dpkg-sync\n' > "$root/etc/dpkg/dpkg.cfg.d/90-dinitbuntu-services"
chroot "$root" /usr/local/lib/dinitbuntu/systemctl dpkg-baseline
# The aggregate starts and orders services. Its members can be stopped or
# restarted independently without taking down the boot target.
sed -i -E '/^waits-for\.d = boot\.d$/d; s/^([[:space:]]*)depends-on[[:space:]]*[:=]/\1waits-for =/;
    /^waits-for = (gdm|sddm|lightdm)$/d' "$root/etc/dinit.d/system-services"

# Agetty owns a real VT and remains callable under Ubuntu's getty@ names.
cat > "$root/etc/dinit.d/getty" <<'SERVICE'
type = process
command = /usr/sbin/agetty --noreset --noclear $1 linux
restart = true
depends-on = local.target
SERVICE
for group in boot system-services; do
    [[ -f "$root/etc/dinit.d/$group" ]] || continue
    sed -i -E 's/^(depends-on|waits-for) = tty2$/\1 = getty@tty2/' "$root/etc/dinit.d/$group"
done
for old in tty1 tty2 getty@tty1 getty@tty2; do
    if [[ -f "$root/etc/dinit.d/$old" ]]; then
        unlink "$root/etc/dinit.d/$old"
    fi
done

# Ubuntu's polkit session tracker can miss elogind sessions. Check the
# active local session through elogind for VT changes only.
install -m 0755 "$assets/active-elogind-session.py" \
    "$root/usr/local/lib/dinitbuntu/active-elogind-session"
install -Dm0644 "$assets/49-dinitbuntu-vt.rules" \
    "$root/etc/polkit-1/rules.d/49-dinitbuntu-vt.rules"

# Use the actual shutdown entry points for the real root and for dracut.
chroot "$root" dpkg-divert --quiet --local --rename --add /usr/sbin/shutdown
ln -sfn ../bin/shutdown "$root/usr/sbin/shutdown"
# The elogind binary uses the Artix /usr/bin paths for desktop power actions.
for action in halt poweroff reboot; do
    ln -sfn shutdown "$root/usr/bin/$action"
done
if [[ -x "$root/usr/lib/dinit/loginctl" ]]; then
    chroot "$root" dpkg-divert --quiet --local --rename --add /usr/bin/loginctl
    ln -sfn ../lib/dinit/loginctl "$root/usr/bin/loginctl"
fi
install -m 0755 "$assets/dinit-shutdown-hook" "$root/etc/dinit/shutdown-hook"
