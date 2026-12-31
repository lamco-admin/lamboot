# LamBoot Quick Start

**Version:** 0.18.0

## From a release tarball (recommended)

```bash
# Download
curl -L -O https://github.com/lamco-admin/lamboot/releases/download/v0.18.0/lamboot-0.18.0-x86_64.tar.gz
curl -L -O https://github.com/lamco-admin/lamboot/releases/download/v0.18.0/lamboot-0.18.0-x86_64.tar.gz.sha256
sha256sum -c lamboot-0.18.0-x86_64.tar.gz.sha256

tar xzf lamboot-0.18.0-x86_64.tar.gz && cd lamboot-0.18.0

# Install (Secure Boot off — homelab / dev)
sudo ./lamboot-install

# Install with Secure Boot + MOK enrollment (Linux desktop)
sudo ./lamboot-install --signed
# → reboot → MokManager → Enroll MOK → passphrase → Yes → Reboot
```

## From a package

Each package carries the same signed binaries as the tarball, except the AUR's
`lamboot`, which is built on your machine. Installing the package puts the files
on the system; `sudo lamboot-install` then deploys LamBoot to the ESP, with the
signed loader where Secure Boot is on. From 0.18.0, upgrading the package
updates LamBoot on the ESP too.

**Debian, Ubuntu, Proxmox** (apt.lamco.ai):

```bash
sudo apt install curl gpg
curl -fsSL https://apt.lamco.ai/key.gpg | sudo gpg --dearmor -o /usr/share/keyrings/lamco.gpg
echo "deb [signed-by=/usr/share/keyrings/lamco.gpg] https://apt.lamco.ai stable main" | \
  sudo tee /etc/apt/sources.list.d/lamco.list
sudo apt update && sudo apt install lamboot
```

The companion toolkit installs beside it: `sudo apt install lamboot lamboot-tools`.

**Arch** (AUR): `lamboot-bin` with the release's signed binaries, `lamboot`
built from source, and `lamboot-archinstall` for the guided installer.
`lamboot-bin` and `lamboot-archinstall` are in Lamco's signed repository too:

```
# /etc/pacman.conf
[lamco]
SigLevel = Required
Server = https://pacman.lamco.ai/$arch
```

```bash
curl -fsSL https://pacman.lamco.ai/lamco.asc | sudo pacman-key --add -
sudo pacman-key --lsign-key 17B95B68A50CD3A7
sudo pacman -Sy lamboot-bin
```

**Fedora and Enterprise Linux** (Copr; Fedora 43 and later, and RHEL, AlmaLinux and
Rocky Linux 9 and 10):

```bash
sudo dnf copr enable @lamco/lamboot
sudo dnf install lamboot
```

**openSUSE** (openSUSE Build Service; on Leap replace `openSUSE_Tumbleweed` with
`openSUSE_Leap_16.0`):

```bash
sudo zypper addrepo https://download.opensuse.org/repositories/home:/lamco-development:/lamboot/openSUSE_Tumbleweed/home:lamco-development:lamboot.repo
sudo zypper install lamboot
```

The Build Service also has Fedora 42 to 44 and AlmaLinux 9 and 10.

## From source

```bash
# Stable Rust. rust-toolchain.toml selects the toolchain and both UEFI
# targets, so rustup installs what is needed on the first build.
./build.sh

# Output: dist/EFI/LamBoot/lambootx64.efi (~1.8 MB, x86_64)
#         dist/EFI/LamBoot/lambootaa64.efi (~1.5 MB, aarch64)
```

## Test in QEMU

Prerequisites: `qemu-system-x86_64`, OVMF firmware.

```bash
# Debian/Ubuntu
sudo apt install qemu-system-x86 ovmf

# Fedora
sudo dnf install qemu-system-x86 edk2-ovmf

# Run
./run-qemu.sh
```

You should see the graphical boot menu with a mouse cursor.

## Manual install on a real system

```bash
# Mount ESP
sudo mount /dev/sdXN /boot/efi

# Copy LamBoot
sudo mkdir -p /boot/efi/EFI/LamBoot/{drivers,modules,reports}
sudo cp -a dist/EFI/LamBoot/* /boot/efi/EFI/LamBoot/

# Write policy
sudo cp examples/policy.toml /boot/efi/EFI/LamBoot/

# Create UEFI boot entry
sudo efibootmgr -c -d /dev/sdX -p N \
    -l '\EFI\LamBoot\lambootx64.efi' -L 'LamBoot'
```

Prefer `sudo ./lamboot-install` — it handles distro detection, shim chain wiring, BLS entry generation, and kernel-install plugin deployment automatically.

## Create BLS entries

If you're not using `kernel-install`, create entries manually under `/boot/efi/loader/entries/`:

```ini
# /boot/efi/loader/entries/linux-6.12.0.conf
title      My Linux (6.12.0)
version    6.12.0
linux      /vmlinuz-6.12.0
initrd     /initramfs-6.12.0.img
options    root=UUID=your-uuid ro quiet
```

Or install the kernel-install plugin for automatic entry creation:

```bash
sudo cp dist/kernel-install/90-lamboot.install /usr/lib/kernel/install.d/
```

Debian/Ubuntu also get kernel hooks automatically via `lamboot-install`:
`/etc/kernel/postinst.d/zz-lamboot` regenerates BLS entries after `apt install linux-image-*`.

## Keyboard and mouse controls

| Input | Action |
|---|---|
| Arrow keys | Move in the list, and between entries and tools |
| Enter | Boot selected entry |
| Mouse click | Select and boot entry |
| F1 | Help screen |
| F2 | Reboot to firmware setup (UEFI BIOS menu) |
| F12 | Cold reboot |
| Esc | Stop the countdown; back from a sub-screen |
| e | Edit the entry's command line for one start |
| d | Make the entry the default; again to undo |
| s | Btrfs snapshots, where there are some |

## Next steps

- [**README.md**](README.md) — feature overview
- [**docs/USER-GUIDE.md**](docs/USER-GUIDE.md) — full user documentation
- [**docs/SECURE-BOOT-DEPLOYMENT.md**](docs/SECURE-BOOT-DEPLOYMENT.md) — four Secure Boot configurations
- [**docs/SECURITY-MODEL.md**](docs/SECURITY-MODEL.md): threat model
- [**docs/PROXMOX-GUIDE.md**](docs/PROXMOX-GUIDE.md) — VM fleet deployment
- [**docs/TROUBLESHOOTING-GUIDE.md**](docs/TROUBLESHOOTING-GUIDE.md) — common issues
