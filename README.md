# Dibuntu

Dibuntu installs Ubuntu 26.10 with Dinit, elogind, GDM, GNOME, and a Dinit-compatible Snap build.

## Install from Artix

Use an x86-64 Artix system with Dinit, elogind, the Dinit backend for Turnstile, `debootstrap`, `bsdtar`, and `efibootmgr`. The loader requires UEFI with Secure Boot disabled. Mount an empty ext4 filesystem for Dibuntu and the VFAT EFI system partition before running the installer.

```bash
./install.sh /mnt/dibuntu /boot/efi your_username
```

The installer builds GDM against Ubuntu's current source package, configures the Dinit system and user services, prepares the initramfs, and installs an EFI loader at `EFI/Dibuntu/grubx64.efi`. It prompts for the new account's password. The installer uses the firmware's boot menu and preserves its current boot order. Pass `--no-nvram` before the mount paths to write the EFI files without registering a firmware entry.

## Services

GDM owns VT1 during a graphical boot. `getty@tty2` provides the recovery login with **Ctrl+Alt+F2**. A boot without GDM also opens a login on tty1 after the boot services have started.

```bash
dinitctl list
sudo dinitctl restart snapd
sudo systemctl convert example.service
sudo systemctl enable --now example.service
systemctl --user start example.service
```

The installer registers the Dinit service bridge with dpkg. It converts supported package-enabled services and keeps native Dinit definitions in use where present. It reports units that require unsupported features such as socket activation, timers, or systemd-specific sandboxing. See the unit parser in [dinit-systemctl.py](work/dinit-systemctl.py) for the supported directives.

Snap commands and installed launchers use `/snap/bin` in the login environment. For troubleshooting, Snap and system logs are under `/var/log/dinit/`.

## Bundled components

The Ubuntu archive keyring comes from `ubuntu-keyring`. The GNOME session helpers are from Artix's `gnome-session-sysvinit` package. The sources and build recipe for the bundled Snap package are in [vendor/snapd](vendor/snapd). Rebuild it on Artix with `bash work/build-snapd-for-dinit.sh`. [Ubuntu keyring source](https://launchpad.net/ubuntu/+source/ubuntu-keyring) · [GNOME session helper source](https://github.com/fulalas/gnome-session-sysvinit) · [Snap Dinit port](https://github.com/beamyyl/snapdinit)
