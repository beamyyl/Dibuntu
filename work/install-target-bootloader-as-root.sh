#!/usr/bin/env bash
set -Eeuo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

target=${DIBUNTU_TARGET:?Pass a target through install.sh}
esp=${DIBUNTU_ESP:?Pass an EFI mount through install.sh}
[[ $EUID == 0 && $(readlink "$target/sbin/init") == /usr/bin/dinit-init ]]
mountpoint -q "$target"
esp_dev=$(findmnt -rn -o SOURCE --mountpoint "$esp")
[[ -b $esp_dev && $(findmnt -rn -o FSTYPE --mountpoint "$esp") == vfat ]]
[[ ! -e "$esp/EFI/Dibuntu" ]] || { echo 'EFI/Dibuntu is already present.' >&2; exit 1; }
esp_uuid=$(blkid -s UUID -o value "$esp_dev")
[[ -n $esp_uuid ]]
if [[ ${DIBUNTU_NVRAM:-yes} == yes ]]; then
    disk_name=$(lsblk -dnro PKNAME "$esp_dev")
    part_number=$(lsblk -dnro PARTN "$esp_dev")
    [[ -n $disk_name && $part_number =~ ^[0-9]+$ ]]
    old_order=$(efibootmgr | awk -F': ' '/^BootOrder:/{print $2; exit}')
    [[ -n $old_order ]]
fi

# Isolate the target's /run so package scripts cannot see host services.
unshare --mount --propagation private --pid --fork bash -Eeuo pipefail -s -- \
    "$target" "$esp" "$esp_uuid" <<'BOOT'
target=$1
esp=$2
esp_uuid=$3
install -d "$target/boot/efi"
mount --bind "$esp" "$target/boot/efi"
mount --rbind /dev "$target/dev"
mount -t proc proc "$target/proc"
mount -t sysfs sysfs "$target/sys" -o ro,nosuid,nodev,noexec
mount -t tmpfs tmpfs "$target/run" -o nosuid,nodev
if ! grep -Eq '[[:space:]]/boot/efi[[:space:]]' "$target/etc/fstab"; then
    printf 'UUID=%s /boot/efi vfat umask=0077 0 1\n' "$esp_uuid" >> "$target/etc/fstab"
fi
chroot "$target" /usr/bin/env DEBIAN_FRONTEND=noninteractive \
    /usr/bin/apt-get install -y --no-install-recommends grub-efi-amd64-bin
if [[ -f $target/etc/default/grub ]] && grep -q '^GRUB_DISTRIBUTOR=' "$target/etc/default/grub"; then
    sed -i 's/^GRUB_DISTRIBUTOR=.*/GRUB_DISTRIBUTOR="Dibuntu"/' "$target/etc/default/grub"
else
    printf '\nGRUB_DISTRIBUTOR="Dibuntu"\n' >> "$target/etc/default/grub"
fi
chroot "$target" /usr/sbin/grub-install --target=x86_64-efi --efi-directory=/boot/efi \
    --bootloader-id=Dibuntu --no-nvram --recheck --modules="part_gpt part_msdos ext2 fat"
chroot "$target" /usr/sbin/grub-mkconfig -o /boot/grub/grub.cfg
BOOT

if [[ ${DIBUNTU_NVRAM:-yes} == yes ]]; then
    efibootmgr --create-only --disk "/dev/$disk_name" --part "$part_number" \
        --label Dibuntu --loader '\EFI\Dibuntu\grubx64.efi'
    new_order=$(efibootmgr | awk -F': ' '/^BootOrder:/{print $2; exit}')
    [[ $new_order == "$old_order" ]] || {
        echo 'Firmware BootOrder changed unexpectedly.' >&2
        exit 1
    }
fi
