# LamBoot User Guide

**Version:** 0.18.0
**Updated:** 2026-12-30

---

## What is LamBoot?

LamBoot is a memory-safe UEFI bootloader written in Rust. It discovers and boots Linux kernels, Unified Kernel Images (UKIs), and other boot loaders, from BLS (Boot Loader Specification) entries on the ESP or `/boot` and from every disk's EFI partition. It provides a graphical boot menu, crash loop recovery, TPM measured boot, and built-in diagnostic tools — all in a single compact binary.

LamBoot is designed for both bare-metal Linux systems and Proxmox/QEMU/KVM virtual machine fleets.

### Key Features

- **Graphical two-column boot menu** with mouse and keyboard support
- **Boots BIOS-installed (legacy-MBR) disks** — partition discovery covers MBR and BlockIO-only partitions as well as GPT, so a BIOS-installed RHEL/Rocky/Alma/CentOS layout (an `msdos` table with `/boot` as a primary partition) is discovered and booted (v0.16.3)
- **Self-installs its UEFI boot entry** — LamBoot ensures its own labeled `Boot####` NVRAM entry exists directly from the firmware environment (no `efibootmgr`, no OS, no Secure Boot keys), an OS-independent fallback alongside the installer's entry; opt out with `[boot-entry] self_install = false` (v0.16.3)
- **BLS Type 1 entry discovery** with UAPI.10 version sorting and boot counting
- **Unified Kernel Image (UKI) support** with PE section metadata extraction
- **Preflight validation** — advisory checks on every entry before you boot (see [Preflight Validation](#preflight-validation))
- **Crash loop detection** with automatic fallback and VM snapshot awareness
- **Btrfs snapshots, a command line editor and other disks' boot loaders** in the menu
- **TPM 2.0 measured boot** — kernel, config, and command line measured into PCRs
- **Persistent boot logging** — write-through during early boot, readable after the OS starts
- **Loadable diagnostic modules** — PCI inventory, memory test, NVMe health, interactive diagnostic shell
- **Native filesystem readers** — built-in read-only readers for ext4, btrfs, XFS, exFAT, and ZFS boot pools, plus a media stack (EROFS, ISO 9660, SquashFS, cramfs, romfs, UDF), on LVM and software RAID1 too. No firmware filesystem driver needed for any of these; legacy UEFI drivers are only loaded for the few filesystems still without a native reader
- **Boot from ISO (opt-in)** — boot a Linux distribution directly from an `.iso` on a mounted volume or from a physical optical disc (off by default; see [Configuration Guide](CONFIGURATION-GUIDE.md))
- **Proxmox integration** — VMID display, hookscript monitoring, fleet operations
- **Secure Boot compatible** — ShimLock verification, SBAT, signing pipeline

### Boot Architecture (10 Phases)

LamBoot executes a structured 10-phase boot sequence. For the full technical description, see the [Architecture Guide](ARCHITECTURE.md). In summary:

1. **Health assessment** — check crash counter, detect VM snapshot restore
2. **Security & hardware detection** — Secure Boot, TPM, SMBIOS, hypervisor, IOMMU
3. **Mount ESP** — locate and mount the EFI System Partition
4. **Load policy** — read `policy.toml` configuration
5. **Load drivers** — load a legacy UEFI filesystem driver only for a `/boot` filesystem without a native reader; ext4, btrfs, XFS, exFAT, ZFS, and the media filesystems are read natively in-binary
6. **Enumerate volumes** — discover additional partitions (XBOOTLDR, etc.)
7. **Discover boot entries** — BLS entries, UKIs, Windows, other loaders, diagnostic tools
8. **Preflight validation** — check each entry for potential issues
9. **Interactive menu** — display the graphical boot menu, wait for selection
10. **Boot** — record selection, measure into TPM, load kernel and initrd, hand off

---

## Requirements

- **Firmware**: UEFI 2.0+ (OVMF for VMs, any UEFI firmware for bare metal)
- **Architecture**: x86_64 (primary), aarch64 (secondary)
- **ESP**: EFI System Partition (FAT32), typically mounted at `/boot/efi`
- **Guest OS**: Any Linux distribution with UEFI boot support. LamBoot uses the Boot Loader Specification (BLS) for entry discovery, which is supported by systemd-based distributions natively and can be set up on any Linux system.
- **Installer requirements**: bash 4.0+, GNU coreutils or uutils, util-linux, efibootmgr

LamBoot 0.18 is tested on Fedora 43 and 44, Debian 13, Ubuntu 26.04, Linux Mint 22, KDE neon, openSUSE Leap 16 and Tumbleweed, Arch Linux, CachyOS, Omarchy, and Proxmox VE. Any UEFI-capable Linux distribution should work — the installer auto-detects the distro and adapts its behavior (BLS entry generation, driver selection, initrd paths).

---

## Quick Start

### Install from Release

With a package (see the [Quick Start](../QUICKSTART.md#from-a-package)), run `sudo lamboot-install`. Otherwise, download the latest release archive and run the installer from it:

```bash
tar xf lamboot-0.18.0-x86_64.tar.gz
cd lamboot-0.18.0

# Install to the local system (requires root)
sudo ./lamboot-install

# Verify
sudo efibootmgr | grep LamBoot
```

### Build from Source

If building from source:

```bash
# Stable Rust. rust-toolchain.toml selects the toolchain and the UEFI
# targets, so rustup installs what is needed on the first build.

# Build all components
./build.sh

# Install from the build output
sudo tools/lamboot-install

# Or update an existing installation
sudo tools/lamboot-install --update
```

### First Boot

1. Reboot the system
2. LamBoot's menu comes up: The installer puts it first in the UEFI boot order, unless you gave `--no-make-default`. Under Secure Boot, the blue MokManager screen comes first, once
3. The boot menu shows discovered kernels on the left, tools on the right
4. After the auto-boot timeout (default: 5 seconds), the newest kernel boots automatically

---

## The Boot Menu

LamBoot uses a two-column graphical menu, in the screen mode the firmware set (see [Screen resolution](CONFIGURATION-GUIDE.md#screen-resolution)):

### Header

- **Left**: Lamco sheep logo, "LamBoot" title, version (e.g., `v0.18.0 (x86_64)`)
- **Right**: System identity information (when available):
  - **VM ID**: Shown as `VM 201` when configured via SMBIOS OEM strings (see [Configuration Guide](CONFIGURATION-GUIDE.md)). On Proxmox, this is auto-injected by the hookscript. On other hypervisors, set via QEMU `-smbios type=11,value=lamboot.vmid=201` or equivalent.
  - **Hypervisor**: Auto-detected, on x86_64 via CPUID (KVM, Hyper-V, VMware, Xen, etc.). On aarch64 it comes from SMBIOS and ACPI, which name the machine model: A QEMU guest, with KVM or on Proxmox, shows as QEMU. On bare metal, this line is absent.
  - **Build info**: Secure Boot state, loaded filesystem driver count

### Left Column — Boot Entries

Linux kernels, UKIs and other boot loaders. Each entry shows:

- **Type badge**: `Linux`, `EFI`, `Win`
- **Name**: Entry title from BLS `title` field (e.g., "Fedora Linux 43 (6.19.9)")
- **Subtitle**: Entry type ("Linux kernel + initrd", "Unified Kernel Image", "EFI bootloader")
- **Preflight indicator**: `!` (warning) or `X` (error) if validation found issues

Other boot loaders are listed too, from LamBoot's ESP and from every other EFI
System Partition, on any disk: Windows, systemd-boot, GRUB, rEFInd, Limine and,
where a partition has nothing else, its removable fallback. Each starts from the
partition it was found on. A partition counts as an ESP by its GPT type, or,
on a disk without GPT, by its `\EFI` directory. A mirrored ESP's loaders are
listed once, and another LamBoot isn't offered. When two entries would have the
same name, each carries its partition's or filesystem's label, or its disk
number. LamBoot's own ESP lists systemd-boot only while no kernel from that ESP
is listed, since it reads the same entries. No loader from another disk starts
by itself: With nothing else to start, the menu waits. An entry from another
disk has the plain id (`windows`, `systemd-boot`, `grub`, `refind`, `limine`,
`fallback`) while only one entry wants it, and otherwise ends in the start of
its partition's GUID, as in `windows-5f1d2c3b`. LamBoot sees the disks the
firmware connects; with fast boot on, some firmware leaves others out. To search
only LamBoot's own ESP, set `[discovery] other_disks = false`.

A distribution's own GRUB in
`\EFI\<vendor>\` appears as, for example, `Ubuntu GRUB` (entry id
`grub-ubuntu`). Under Secure Boot the entry starts the shim beside it. These
entries come last and don't start by themselves while there's anything else to
start; name one in `default_entry` if you want that. To hide one, deny its path
in [the policy](CONFIGURATION-GUIDE.md).

### Right Column — Tools & Actions

- **Diagnostic modules**: Modules deployed to `\EFI\LamBoot\modules\` (diag-shell, pci-inventory, etc.)
- **System actions**: "Firmware Setup [F2]" and "Reboot [F12]"

### Footer

- **Left**: Status message (auto-boot countdown, preflight warnings, navigation hints)
- **Right**: Keyboard shortcut reference

---

## Keyboard Shortcuts

| Key | Action |
|-----|--------|
| Up / Down | Navigate entries within a column |
| Left / Right | Switch between boot entries and tools columns |
| Enter | Boot the selected entry |
| Escape | Cancel auto-boot countdown |
| e | Edit the selected Linux entry's command line for one start |
| d | Make the selected entry the default; again to undo |
| s | Open the btrfs snapshots, where there are some |
| F1 | Help screen |
| F2 | Reboot to firmware setup (UEFI menu) |
| F12 | Cold reboot |

Mouse is also supported: hover to highlight, click to boot. Mouse movement does **not** cancel the auto-boot timer — only keystrokes and clicks do.

---

## Editing the Kernel Command Line

Select an entry and press **e**. The countdown stops and the entry's command line opens. **Enter** starts the entry once with the line as you left it; **Escape** goes back without a change. Nothing is written to the entry, so the next start has its own line again. The menu shows `e: Edit` only for an entry you can edit.

| Key | Action |
|-----|--------|
| Left / Right | Move the cursor |
| Up / Down | Jump a word back or forward |
| Home / End (or Ctrl+A / Ctrl+E) | Start or end of the line |
| Backspace / Delete | Remove the character before or under the cursor |
| Ctrl+K | Cut from the cursor to the end |

Only printable ASCII can be typed, up to 4096 characters. LamBoot takes the characters as the firmware delivers them, and most firmware uses a US layout whatever the keyboard's labels say, so `=`, `-` or `/` may sit on other keys.

On a serial console, Ctrl+Left and Ctrl+Right jump words too. In the text menu, many terminals send the same code for Backspace as the firmware calls Delete, so there Delete removes the character before the cursor; a terminal's own Delete key still removes the one under it. Ctrl+H is always Backspace.

The editor is for Linux entries. Other loaders, tools and ISOs have none. A UKI can be edited with Secure Boot off; the line replaces the one in the image, and an empty line leaves the image's own. Under Secure Boot there's no editor unless `policy.toml` allows it (see [`[menu]`](CONFIGURATION-GUIDE.md#menu-section)), and never for a UKI.

A disk that the TPM unlocks against PCR 12 asks for its passphrase after an edited start, because the line measured is the edited one.

## Choosing the Default

A choice in the menu lasts for one start. To make it stick, select the entry and press **d**: the menu marks it `default`, and it starts on later boots. Press **d** on it again to take that back. This is the same setting as `bootctl set-default` (`LoaderEntryDefault`), so it wins over `policy.toml`. It names one entry, so it stays on that kernel version after an update.

---

## Btrfs Snapshots

Where the installed system is on btrfs and has Snapper or Timeshift snapshots, the menu has a **Snapshots** line (press **s**, or select it). It lists up to 20 snapshots, newest first, with date and description. **Enter** or a click starts one, once; **Escape** goes back. A snapshot is never the default: not by itself, not with **d**, not with `bootctl set-default`, `@saved` or crash recovery. `LoaderEntries` doesn't list snapshots, so tools that count entries see what they saw before.

A snapshot is offered only when its kernel and initrd are inside it, and LamBoot takes both from it. It uses the newest entry in the snapshot's `/boot/loader/entries`, or else the newest kernel with an initrd in its `/boot`, with the command line of the installed system. In that line `rootflags=subvol=` names the snapshot, `subvolid=` and `resume=` are taken out and `noresume` is added. Under Secure Boot the kernel is verified as any other, so an old, revoked one is refused.

| System | Snapshots start? |
|---|---|
| openSUSE Leap (Snapper, `/boot` in the root) | Yes |
| Debian installer on btrfs (`@rootfs`), with Snapper | Yes, unless you made a separate `/boot`. Timeshift doesn't accept this layout |
| Ubuntu up to 26.04 and Linux Mint (`@`), with Timeshift or Snapper | Yes, unless you made a separate `/boot` |
| Ubuntu 26.10 and later installs | No: The installer requires `/boot` on ext4 |
| openSUSE Tumbleweed, Slowroll, MicroOS | No: The initrd is only on the ESP. The snapshot entries `sdbootutil` writes are in the main menu |
| Fedora (ext4 `/boot`), Arch and CachyOS with the ESP at `/boot` | No: The kernel is outside the snapshot |
| Omarchy | No: Its boot images are outside the snapshot; its own entries are unchanged |
| Any root on disk encryption with `/boot` inside it | No: LamBoot can't read the volume |

The table follows from where each system keeps its kernel. Starting a snapshot was tested on installed systems: openSUSE Leap 16 and Debian 13 with Snapper, and Linux Mint 22.3 with Timeshift.

**Read-only snapshots.** Snapper's snapshots are normally read-only, and LamBoot can't make one writable. It adds no option to the command line for it, because none works everywhere:

- **openSUSE:** Made for it. `/var` and the other changing directories are subvolumes of their own.
- **Debian and Ubuntu:** `/var` is usually inside the snapshot, so services fail and a desktop may not come up. A console login is the thing to expect. `systemd.volatile=overlay` has no effect with their initramfs-tools; the `overlayroot` package, if the snapshot already had it, takes `overlayroot=tmpfs` (press **e** on an ordinary entry to try options; the snapshot list has no editor).
- **Arch-based:** grub-btrfs' `grub-btrfs-overlayfs` mkinitcpio hook, if it was in the snapshot's initramfs, acts on its own and needs no option.

**Timeshift's** snapshots are writable: What you change while running one stays in that snapshot.

Starting a snapshot changes what's measured into the TPM, so a disk sealed to those values asks for its passphrase. Going back for good is the snapshot tool's job (`snapper rollback`, Timeshift's restore), not LamBoot's. On openSUSE the entries go back with a rollback ([details](INSTALL-REFERENCE.md#opensuse-with-grub)).

**After a restore** on Debian, Ubuntu, Mint and Arch, the entries are still those of the state that was replaced. LamBoot brings them in line:

- **Timeshift:** Right after the restore, before the restart, where Timeshift was installed when LamBoot was installed or last updated.
- **Any tool** (`snapper-rollback`, btrfs-assistant, Timeshift run from a live system): Once at the next start of the restored system, when the running kernel has no entry or an entry names a kernel that's gone. Where LamBoot finds no kernel for an entry, it starts your distribution's GRUB; the start after that goes through LamBoot again.

A restore to a state from before LamBoot was installed leaves LamBoot on the ESP, where it still starts the restored system, but nothing in that system keeps its entries up to date. Timeshift's restore removes the entries whose kernel is gone. Nothing there reports a good start either, so from the third start on LamBoot takes it for a [crash loop](#crash-loop-recovery) and passes over the entry it started last: The starts then alternate between the two newest kernels.

To end that, set LamBoot up in the restored system: Install the package if it's gone too, then run `sudo lamboot-install`. The next start is reported good again, and the one after it takes the newest kernel. To take LamBoot off instead, run `sudo lamboot-install --remove`.

On openSUSE, a rollback to an older shim or systemd-boot also puts openSUSE's boot loader first again. If LamBoot was installed in that state, it's first again one start later. Otherwise run `lamboot-install`.

Nothing is changed on a start from a snapshot, and nothing where another tool keeps the entries (kernel-install, `sdbootutil`, Limine, Proxmox). Where the kernel isn't inside the restored state (`/boot` on a partition of its own, or Arch with the kernels on the ESP), a restore doesn't change which kernels there are. To do it by hand, run `sudo lamboot-kernel-hook sync`.

---

## Auto-Boot

By default, LamBoot waits 5 seconds, then boots the [newest kernel of the default installation](CONFIGURATION-GUIDE.md#which-entry-starts-by-itself). This behavior is controlled by `policy.toml`:

- **`default_timeout_ms`**: Delay in milliseconds (0 = wait forever, no auto-boot)
- **`default_entry`**: Entry ID to auto-boot (e.g., `bls-fedora-6.19.9`)

Press **Escape** or any key to cancel the auto-boot countdown and select manually.

If crash loop detection triggers (see [Crash Loop Recovery](#crash-loop-recovery)), auto-boot may be overridden to select a fallback entry.

---

## Booting a Kernel

When you select a boot entry, LamBoot:

1. **Records the selection** in NVRAM (`LamBootLastEntry`)
2. **Sets the boot state** to `Booting`
3. **Writes the boot report** to `\EFI\LamBoot\reports\boot.json`
4. **Appends to the audit log** at `\EFI\LamBoot\reports\audit.log`
5. **Flushes the boot log** to `\EFI\LamBoot\reports\boot.log`
6. **Measures into TPM** (if present): kernel image → PCR 4, the entry's file → PCR 5, cmdline → PCR 12. The policy, `loader.conf` (PCR 5) and SMBIOS (PCR 1) were measured before the menu
7. **Decrements the boot counter** (if using BLS boot counting)
8. **Verifies, loads and starts the kernel**, with LamBoot's own PE loader or, where the firmware has to do the check, with its LoadImage (see [`[loader]`](CONFIGURATION-GUIDE.md))

For Linux kernels with initrd, LamBoot registers the initrd via the LoadFile2 protocol (`LINUX_EFI_INITRD_MEDIA_GUID`), which is the standard mechanism since Linux kernel 5.7. Multiple initrds (e.g., microcode + main initramfs) are concatenated automatically.

---

## Using Diagnostic Tools

LamBoot can load diagnostic modules from `\EFI\LamBoot\modules\` on the ESP. These appear in the right column of the boot menu.

### Available Modules

| Module | Description |
|--------|-------------|
| **Diagnostic Shell** | Interactive 5-screen diagnostic tool (boot vars, PCI, memory, SMBIOS, firmware) |
| **PCI Device Inventory** | Scans PCI bus, detects VirtIO/passthrough devices, writes JSON report |
| **Quick Memory Test** | Reports memory stats and runs walking-ones + address pattern tests |
| **NVMe Health Check** | S.M.A.R.T. and health data for every NVMe controller: Verdict, temperature, wear, spare, power-on hours, media errors |

### Using Modules

1. Navigate to the right column (press **Right** arrow)
2. Select a module and press **Enter**
3. The module runs in text mode
4. When done, press **Q** or the indicated key to return to the LamBoot menu

Modules return to the LamBoot menu without rebooting — you can run multiple tools in succession.

---

## Boot Reports

LamBoot writes diagnostic information to the ESP after every boot:

A power cut or reset during a boot doesn't cost these files. `boot.json` and
the start of `boot.log` are written beside the old file and renamed into place,
and the logs are only appended to. A `.tmp` or `.new` file beside a report is
the remains of a cut; the next boot removes it or puts it back.

### `boot.json`

JSON file with the complete boot context:

```json
{
  "schema_version": 1,
  "lamboot_version": "0.18.0",
  "lamboot_arch": "x86_64-unknown-uefi",
  "timestamp": "2026-07-06T14:03:11Z",
  "entry_id": "debian-6.12.0-amd64",
  "entry_name": "Debian GNU/Linux",
  "entry_type": "linux_legacy",
  "path": "/boot/vmlinuz-6.12.0-amd64",
  "verified_via": "shim_mok",
  "loader": "native_pe_loader",
  "cmdline": "root=UUID=0b7e5c1a-5d0f-4c57-9a55-3f0e9d6f2b11 ro quiet",
  "cmdline_edited": false,
  "cmdline_source": "entry",
  "system_manufacturer": "QEMU",
  "system_product": "Standard PC (Q35 + ICH9, 2009)",
  "fleet_id": "",
  "vmid": "201",
  "role": "",
  "host_node": "pve-node1",
  "os_name": "debian",
  "hypervisor": "kvm",
  "iommu": "",
  "iommu_units": 0,
  "boot_timing": { "health": 2, "discovery": 41, "menu": 118, "total": 161 }
}
```

`cmdline_source` is `entry`, `edited` (changed with **e** in the menu), `uki_image`, or `uki_stub_decides`. `schema_version` goes up only when a field is renamed, removed or changes type; new fields leave it alone.

### `boot.log`

Full boot trace with timestamps. Each line is appended as it happens during early boot (survives crashes); lines from the menu phase are appended before the handoff:

```
=== LamBoot 0.18.0 (x86_64) boot log ===
=== 2026-04-05T02:01:49 ===

[2026-04-05T02:01:49] INFO: Crash counter: 0
[2026-04-05T02:01:49] INFO: System: QEMU Standard PC (Q35 + ICH9, 2009)
[2026-04-05T02:01:49] INFO: Hypervisor: KVM
[2026-04-05T02:01:49] INFO: Discovering boot entries...
[2026-04-05T02:01:49] INFO: Found 3 boot entries (7 total with tools)
[2026-04-05T02:01:49] INFO: Boot init: 0 ms
[2026-04-05T02:02:50] INFO: Selected: Fedora Linux 43 (6.19.9) (bls-fedora-6.19.9)
```

### `audit.log`

One line for every boot, with entry name and timestamp. LamBoot only appends, so the file grows by one line a boot; delete it whenever you like:

```
[2026-04-05T02:01:49] Boot: Fedora Linux 43 (6.19.9) (bls-fedora-6.19.9)
```

All reports are at `/boot/efi/EFI/LamBoot/reports/` (accessible from the booted OS).

---

## Filesystem Support

LamBoot reads `/boot` (and, where relevant, `/`) from a range of filesystems using **native, in-binary, read-only** readers — no firmware filesystem driver and no GPLv3 EfiFs `.efi` is needed for any of them:

| Filesystem | Notes |
|---|---|
| FAT (ESP) | Served by firmware; non-ESP FAT volumes read natively |
| ext4 | Native read-only reader |
| btrfs | Native read-only reader. An entry's files are looked for in the subvolume its `rootflags=` names (`subvol=` or `subvolid=`), then the default one, then the top level; entries in `/boot/loader/entries` of `@`, `@rootfs`, `root` and the default subvolume are listed |
| XFS | Native read-only reader; also reads XFS inside an `.iso` loopback region |
| exFAT | Native read-only reader; whole partitions only (removable boot media, including >4 GiB payloads) |
| ZFS | Native read-only reader for **unencrypted** boot pools (the Ubuntu/Debian root-on-ZFS `bpool` pattern). Single-disk, mirror, and single-parity RAIDZ1 vdevs only; RAIDZ2/3, dRAID, multi-vdev, special vdevs, and native encryption are rejected |
| Media: EROFS, ISO 9660, SquashFS, cramfs, romfs, UDF | Native read-only media stack. Media mounts are read-only but currently **unverified** (no integrity/trust-root check yet) |

ext4, btrfs, XFS and FAT are also read on an LVM logical volume (linear or RAID1) and on [software RAID1](INSTALL-REFERENCE.md#software-raid-mirrors). LUKS isn't opened.

Every reader above is **read-only by construction** — there is no write path. The ESP writer only ever targets FAT. For the filesystems LamBoot does not read natively (e.g. NTFS, F2FS), it loads a UEFI driver you put in `EFI/LamBoot/drivers/` on the ESP; LamBoot ships no third-party drivers from 0.17.0 on. Under Secure Boot the driver must be signed by a key your firmware or shim trusts. See [`--with-drivers-legacy`](INSTALL-REFERENCE.md).

## Booting from an ISO (opt-in)

LamBoot can boot a Linux distribution directly from an `.iso` file on a mounted volume, or from a physical optical disc. This is **opt-in and off by default** — enable it in `policy.toml`:

```toml
[boot-from-iso]
enabled = true   # boot from an .iso on a mounted volume (scans /isos and /boot/isos)
optical = true   # also boot from an inserted CD/DVD/BD
```

When present, LamBoot uses the distribution's own `/boot/grub/loopback.cfg`; otherwise it falls back to a per-distro-family recipe table (arch, ubuntu-casper, debian-live, fedora, opensuse, alpine, and their derivatives). Distribution kernels are Linux EFI-stub PEs, so the ISO path hands off via firmware `LoadImage`.

> **Experimental.** Only Arch 2026.05 and Fedora 44 have been live-ISO-booted end to end; the other families are recipe/table-validated but not yet live-booted. El Torito chainload is not yet wired.

---

## Crash Loop Recovery

LamBoot tracks boot success via NVRAM variables:

1. On each boot attempt, the **crash counter** increments and the state is set to `Booting`
2. After the OS starts successfully, `lamboot-mark-success.service` sets the state to `BootedOK` and resets the counter
3. If the counter reaches the **crash threshold** (default: 3), LamBoot enters crash loop mode:
   - If `fallback_order` is configured, the first available fallback entry is booted
   - Otherwise, the menu comes up with an 8-second countdown to the newest remaining kernel of the default installation (else the first bootable entry), so you can pick another and an unattended machine still boots
   - Either way, the entry started last is set aside while another bootable entry exists, so recovery doesn't pick the one that just crashed. If the next one fails too, the first gets its turn again. A machine with a single entry retries it.

The crash threshold is configurable in `policy.toml` under `security.crash_threshold`.

Two things to know about the counter:

- **A boot counts as good only once `lamboot-mark-success.service` has run**, and it runs after the system reaches its normal target. A machine restarted before that point (during a quick series of reboots, for instance) is counted as a failed boot each time, and three in a row reach the default threshold. The next good boot clears the counter.
- **An entry is set aside only on a system that has reported a good boot before.** Where nothing marks boots good (an operating system without the service), the counter rises on every boot and says nothing about crashes, so LamBoot leaves your default entry alone there.

### An Entry That Fails to Start

A kernel or UKI can fail before it boots: a missing initrd, a load error, or a kernel whose EFI stub gives up and returns. LamBoot doesn't hand that failure to the firmware, which would move on to its next boot option (another loader, a network boot, firmware setup). It recovers in the same boot, the way crash loop mode does:

- The failed entry is skipped for the rest of the boot
- If `fallback_order` names an entry that hasn't failed, LamBoot boots it
- Otherwise the menu comes up with the 8-second countdown to the newest remaining kernel, and a line saying which entry failed and why
- If every bootable entry has failed, the menu waits without a countdown
- If Secure Boot refuses the kernel on a system without shim (your own keys in `db`), the menu waits too, even with other entries left: That kernel would be refused at every start. Choose another entry, then sign the kernel (see the [Secure Boot guide](SECURE-BOOT-DEPLOYMENT.md))

The crash counter keeps the failure until a boot succeeds. A kernel booted after a failure in the same boot finds the failed kernel's measurement in TPM PCR 4 as well as its own, so a secret sealed to PCR 4 won't unseal for it.

### VM Snapshot Awareness

On QEMU/KVM, LamBoot reads the VM Generation ID (`vmgenid`). If the ID changes (indicating a snapshot restore), the crash counter is automatically reset to prevent false crash loop detection after rollback.

---

## Updating LamBoot

With a package installation, upgrading the package updates LamBoot on the ESP,
where `lamboot-install` installed it. BootOrder stays as it is and a failure
doesn't fail the upgrade. To switch this off, create
`/etc/lamboot/no-update-on-upgrade`. See "Updates from a package upgrade" in
[INSTALL-REFERENCE.md](INSTALL-REFERENCE.md). To update by hand:

```bash
sudo lamboot-install --update
```

From a release archive or a source tree, run that tree's own `lamboot-install`
(`sudo ./lamboot-install --update`).

If you changed from a release archive to a package, an old `lamboot-install` may
still be in `/usr/local/sbin` or `/usr/local/bin`. The shell finds that one
first, and it doesn't know today's options. The package names it when you install
it, and `type -a lamboot-install` lists every copy. Remove the old one:

```bash
sudo rm /usr/local/sbin/lamboot-install
```

The update:
- Replaces the binary only if the new one is different (SHA256 check), and keeps the old one as `lambootx64.efi.previous`
- Replaces `policy.toml` when it was never edited, and preserves an edited one (new defaults saved as `policy.toml.new`)
- Repairs [entries an earlier LamBoot damaged](INSTALL-REFERENCE.md#boot-entry-repair), and leaves all others alone
- Updates the install manifest

---

## Removing LamBoot

```bash
sudo lamboot-install --remove
```

This removes:
- The LamBoot binary from the ESP
- The UEFI boot entry
- All LamBoot files (modules, reports, the unchanged `policy.toml`) and the entries LamBoot wrote
- Systemd integration (mark-success service, kernel-install plugin), hooks, and LamBoot's EFI variables

A `policy.toml` you changed stays in `EFI/LamBoot` on the ESP, and `--remove` says so. A later installation uses it again.

The ESP itself and other bootloaders are not affected.

> **Note on the self-installed boot entry.** Since v0.16.3 LamBoot re-creates its own `Boot####` NVRAM entry at boot from the firmware environment (`[boot-entry] self_install`, default on). After a `--remove` the installer deletes the entry, but if the LamBoot binary remains on the ESP and is launched again it will re-add a `LamBoot` entry. To fully suppress self-install, set `[boot-entry] self_install = false` in `policy.toml` before removal, or remove the binary from the ESP. See the [Configuration Guide](CONFIGURATION-GUIDE.md).

---

## Preflight Validation

Before displaying the menu, LamBoot validates each boot entry:

| Check | What it validates | Indicator |
|-------|-------------------|-----------|
| File exists | Kernel/EFI binary present on ESP | `X` (error) |
| PE header | Valid MZ signature and PE format | `!` (warning) |
| Architecture | PE machine type matches current arch | `!` (warning) |
| Secure Boot | Image carries a signature (when SB is enabled). Whether it's a trusted one shows at the start | `!` (warning) |
| Initrd exists | Referenced initrd files present | `!` (warning) |
| Root parameter | A `root=UUID=` in the kernel options is well formed | `!` (warning) |

You can still select and boot a marked entry. An entry marked `X` never starts by itself.

---

## ESP Layout

After installation, the ESP contains:

```
EFI/LamBoot/
├── lambootx64.efi          # Main bootloader binary
├── lambootx64.efi.previous # The one before the last update
├── shimx64.efi, mmx64.efi  # Under Secure Boot with shim
├── policy.toml             # Boot policy configuration
├── .install-manifest       # Tracks installed files
├── drivers/                # Empty unless you add a UEFI filesystem driver
├── modules/
│   ├── manifest.toml       # Module display names
│   ├── diag-shell.efi
│   ├── pci-inventory.efi
│   └── ...
└── reports/
    ├── boot.json           # Last boot report
    ├── boot.log            # Boot trace log
    ├── audit.log           # Boot history
    └── pci-inventory.json  # PCI scan results (from module)
```

---

## See Also

- [Configuration Guide](CONFIGURATION-GUIDE.md) — policy.toml reference, SMBIOS OEM strings, advanced options
- [Proxmox Guide](PROXMOX-GUIDE.md) — VM fleet deployment, hookscript, monitoring
- [Troubleshooting Guide](TROUBLESHOOTING-GUIDE.md) — common problems and recovery
- [Security Guide](SECURITY-GUIDE.md) — Secure Boot, TPM, signing
- [Diagnostic Modules](DIAGNOSTIC-MODULES.md) — detailed module reference
- [Install Reference](INSTALL-REFERENCE.md) — lamboot-install complete CLI reference
- [LamBoot Tools](LAMBOOT-TOOLS-OVERVIEW.md) — companion diagnostic and repair toolkit
