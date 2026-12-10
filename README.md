# Dibuntu

Dibuntu installs Ubuntu 26.10 with Dinit, elogind, Turnstile, and Dinit-compatible Snap. Choose GNOME with GDM, KDE Plasma with SDDM, or Xfce with LightDM.

## Boot and install

Boot the official **Arch Linux 2026.08.01 x86-64 ISO** in UEFI mode with Secure Boot disabled. Use 6 GiB or more of RAM and connect the live session to the internet. The launcher expands the stock Arch ISO's temporary writable overlay as needed and installs signed live packages from the August 2 Arch Linux Archive snapshot. Artix is also supported as a live host with the required GTK, Xorg, and disk tools already installed. [Arch Linux Archive](https://wiki.archlinux.org/title/Arch_Linux_Archive)

The installer requires a signed release bundle. Build one using the steps below or obtain a prebuilt bundle from a trusted release builder. The checkout uses `./bundle` by default. To switch releases, point `DIBUNTU_BUNDLE` at another bundle directory and set `DIBUNTU_SIGNER` to that builder’s full primary key fingerprint from a trusted source.

```bash
export DIBUNTU_BUNDLE=/path/to/private/bundle
export DIBUNTU_SIGNER=FULL_PRIMARY_FINGERPRINT
./install.sh
```

The wizard collects a desktop, storage, keyboard layout, time zone, hostname, and account details. Select an empty ext4 root and a FAT32 EFI System Partition, erase a disk, select one contiguous unallocated GPT extent, or edit the available disks with GParted and assign the resulting partitions. GParted applies its own queued changes when you confirm them in GParted. The wizard shows the mount points and asks separately before it writes a partition table or formats a partition. Root needs at least 32 GiB.

The bootloader is written to `EFI/Dibuntu/grubx64.efi`. Select **Dibuntu** in the firmware boot menu for the first boot. The installer preserves existing loaders and the firmware boot order.

For the mounted-partition fallback, mount an empty ext4 root and the FAT32 ESP and run the same installer from a console. The fallback installs GNOME and prompts for the password.

```bash
./install.sh /mnt/dibuntu /boot/efi your_username
```

Pass `--no-nvram` before the mount paths to write the loader without registering a firmware entry.

## Enable GDM on KDE or Xfce

Install and switch from tty2 with **Ctrl+Alt+F2**. Enabling GDM replaces the greeter on VT1 and may end a graphical login session. The installed system uses the signed repository at `/var/lib/dibuntu/apt` for the compatibility packages and the Ubuntu archive for standard packages.

```bash
sudo apt update
sudo apt install gnome gdm
sudo dinitctl enable gdm
```

The local APT preference selects the compatible GDM packages and excludes the Ubuntu builds for those package names. To apply a newer signed compatibility build in a test VM, transfer the refreshed bundle and local checkout, set the bundle path and signer as above, and run `./install.sh --refresh-apt` followed by `sudo apt upgrade`. The installed system does not need GitHub credentials.

Use `dinitctl list` to check services, `sudo dinitctl restart snapd` to restart Snap, and `sudo systemctl convert example.service` to translate a supported systemd unit. See [the unit parser](work/dinit-systemctl.py) for supported directives. Snap commands and installed launchers use `/snap/bin`. Target service logs are in `/var/log/dinit/` and the live install log is `/run/dibuntu-install.log`.

## Build a private release bundle

Start with an empty private output directory. In a clean amd64 Ubuntu 26.10 build VM, use the same local checkout to compile the patched GDM source and all of its binary packages. Set `DIBUNTU_GDM_REVISION` to increase the local revision for rebuilds of the same upstream source. The build also produces the `gdm` alias and packages the GNOME session integration.

```bash
sudo bash work/build-gdm-for-dinit.sh /path/to/private/bundle
```

In an Artix release-build environment with its populated package signing keyring, supply downloaded x86-64 package files in this order. Place each detached `.sig` alongside its package. The script verifies each signature and stages the selected payload files.

```bash
packaging/build-runtime.sh /path/to/private/bundle \
    /path/to/dinit-base.pkg.tar.zst /path/to/dinit.pkg.tar.zst \
    /path/to/dinit-rc.pkg.tar.zst /path/to/elogind.pkg.tar.zst \
    /path/to/libelogind.pkg.tar.zst /path/to/turnstile.pkg.tar.zst
```

Sign the bundle on a release build machine with `apt-ftparchive`, `bsdtar`, and the private signing key. Keep the signing key on that machine. If you have Canonical's permission for the official Ubuntu logo, add the unchanged official SVG as `apt/ubuntu-logo.svg` before signing. The wizard otherwise uses text attribution. [Canonical intellectual property policy](https://canonical.com/legal/intellectual-property-policy) · [Ubuntu brand assets](https://design.ubuntu.com/brand)

```bash
packaging/sign-bundle.sh /path/to/private/bundle FULL_PRIMARY_FINGERPRINT
```

Transfer the checkout and the signed bundle privately before testing. The installer consumes `SHA256SUMS`, `SHA256SUMS.sig`, `release.gpg`, `apt.tar.zst`, and the three runtime archives. The repository ignores a local `bundle/` directory. The Ubuntu archive keyring and Snap port are supplied by the checkout. [Ubuntu keyring source](https://launchpad.net/ubuntu/+source/ubuntu-keyring) · [GNOME session helper source](https://github.com/fulalas/gnome-session-sysvinit)

## VM acceptance

Use fresh UEFI variables and disposable disks of at least 48 GiB. Keep a second disk mounted in the live session to verify that it cannot be selected. Boot the stock Arch ISO and run one install for each desktop. Check login, NetworkManager, working audio, a tty2 login, Snap installation and launch, and shutdown. Use a fourth run to exercise existing and manual assignments with `/home`, a data path, and swap.

On a GPT disk with an existing FAT32 ESP and neighboring data partitions, record the partition UUIDs, EFI loader hashes, and `efibootmgr` boot order before a free-space install. Compare them afterward. Cancel once at review and repeat with a changed disk identity before starting the install. Check that the installer writes nothing in those runs.

On a clean KDE or Xfce VM, use the signed bundle staged while the checkout was accessible. With the GitHub repository private again, install `gnome gdm` and enable GDM from tty2. After an APT upgrade and reboot, check `apt-cache policy gdm gdm3 libgdm1`, GDM on VT1, and recovery login on tty2.
