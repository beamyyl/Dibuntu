#!/usr/bin/env bash
set -Eeuo pipefail

root=${1:?Pass the mounted Dibuntu root}
assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
bash "$assets/configure-desktop.sh" "$root"
bash "$assets/configure-runtime.sh" "$root"
install -m 0755 "$assets/display-manager" "$root/usr/lib/dinit/display-manager"
install -m 0755 "$assets/tty1-fallback" "$root/usr/lib/dinit/tty1-fallback"

for manager in gdm sddm lightdm; do
    cat > "$root/etc/dinit.d/$manager" <<SERVICE
type = process
command = /usr/lib/dinit/display-manager $manager
depends-on = logind
depends-on = polkitd
depends-on = syslog
depends-on = turnstiled
depends-on = udev-trigger
depends-on = user-sessions
logfile = /var/log/dinit/$manager.log
SERVICE
done

cat > "$root/etc/dinit.d/tty1-fallback" <<'SERVICE'
type = scripted
command = /usr/lib/dinit/tty1-fallback
depends-on = system-services
after = gdm
after = sddm
after = lightdm
SERVICE
cat > "$root/etc/dinit.d/boot" <<'SERVICE'
type = internal
depends-on = system-services
waits-for.d = boot.d
waits-for = tty1-fallback
SERVICE
if [[ ! -L "$root/etc/dinit.d/boot.d/gdm" && ! -L "$root/etc/dinit.d/boot.d/sddm" &&
      ! -L "$root/etc/dinit.d/boot.d/lightdm" ]]; then
    case ${DIBUNTU_DESKTOP:-gnome} in
        gnome) manager=gdm ;;
        kde) manager=sddm ;;
        xfce) manager=lightdm ;;
    esac
    ln -sfn "../$manager" "$root/etc/dinit.d/boot.d/$manager"
fi
install -Dm0644 "$assets/lightdm-vt.conf" "$root/etc/lightdm/lightdm.conf.d/90-dibuntu.conf"
chroot "$root" /usr/bin/dinit-check -s -d /etc/dinit.d boot
