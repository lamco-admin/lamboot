# LamBoot Security Guide

**Version:** 0.18.0
**Updated:** 2026-12-30

> See also:
> - [`SECURITY-MODEL.md`](SECURITY-MODEL.md) — honest threat model (what LamBoot defends vs. what it doesn't)
> - [`SECURE-BOOT-DEPLOYMENT.md`](SECURE-BOOT-DEPLOYMENT.md) — four Secure Boot deployment configurations
> - [`KEY-GENERATION.md`](KEY-GENERATION.md) — production PK/KEK/db key hierarchy
> - [`MOK-ENROLLMENT-GUIDE.md`](MOK-ENROLLMENT-GUIDE.md) — MokManager walkthrough
> - [`PCRLOCK-GUIDE.md`](PCRLOCK-GUIDE.md) — disks sealed to the TPM

---

## Overview

LamBoot provides layered security features that integrate with the UEFI platform:

- **Secure Boot** — verification of loaded images via ShimLock protocol
- **TPM 2.0 Measured Boot** — extending PCR registers with boot component hashes
- **Crash Loop Detection** — NVRAM-based state machine preventing boot loops
- **Boot Counting** — BLS entry assessment protocol for kernel update safety
- **Policy Controls** — path allowlist/denylist for entry filtering
- **Signing Pipeline** — tools for creating signed binaries and enrolling keys

A missing TPM or missing Secure Boot doesn't stop a boot. `secure_boot_required = true` is the exception: With Secure Boot off, nothing then starts by itself.

---

## Secure Boot

### Detection Modes

LamBoot detects three Secure Boot states:

| State | Description |
|-------|-------------|
| **Disabled** | Secure Boot is off or not supported. All images load freely. |
| **Active with Shim** | Secure Boot is on, LamBoot was loaded via shim. ShimLock protocol is available for image verification. |
| **Active Direct** | Secure Boot is on, LamBoot was loaded directly (self-signed or enrolled in firmware). |

The current state is displayed in the GUI header ("SB: on" or "SB: off") and recorded in `boot.json`.

### Image Verification

When Secure Boot is active and shim is present, LamBoot calls the ShimLock `Verify` protocol on every kernel and UKI it loads. If verification fails, LamBoot records `shim_rejected` in the trust log and refuses to boot that entry. With Secure Boot on and no shim, every kernel goes to the firmware's LoadImage, where the firmware `db` check runs; `native_pe = "always"` doesn't change that, since `policy.toml` is a plain file on the ESP. Chainloaded applications (other loaders, diagnostic modules) are loaded and checked by the firmware's LoadImage.

Since v0.16.1, the native PE loader that loads the verified kernel bytes is a hand-rolled `no_std` PE/COFF reader that parses only the load-bearing header fields from fixed offsets; the third-party `goblin` PE parser (and its transitive `plain`/`scroll` crates) was dropped from `lamboot-core`, removing a third-party parser from the boot trust and attack surface.

Since v0.16.0, LamBoot reads its on-disk filesystems with native, in-binary, memory-safe Rust readers — ext4/ext2/ext3, btrfs, and FAT, joined by read-only XFS, exFAT, and ZFS (single-disk/mirror/RAIDZ1 unencrypted boot pools) and a read-only media stack (EROFS, ISO 9660, SquashFS, cramfs, romfs, UDF). All are read-only by construction. The practical security effect is that a default install loads no GPLv3 EfiFs `*.efi` filesystem driver for these filesystems; see `SECURITY-MODEL.md` for the full driver-trust story.

With `secure_boot_required = true`, a machine whose Secure Boot is off doesn't boot anything automatically: the menu waits with a notice, and the trust log gets a `secure_boot_required_unmet` event. An operator at the machine can still pick an entry, so this stops unattended boots, not a person at the console.

---

### The command line editor

A kernel command line is as powerful as root: `init=/bin/sh` is enough. Secure Boot doesn't cover it. A Boot Loader Specification entry is an unsigned file, so whoever can write to the ESP can give any signed kernel any command line, under Secure Boot too, and whoever can write `policy.toml` is that person. An ESP setting of `[menu] editor = "always"` therefore gives them nothing new.

It does give something to a person who has only the keyboard: a locked case, a kiosk, a BMC or serial console. So the default, `"without-secure-boot"`, offers no editor under Secure Boot. That matters most with a disk the TPM unlocks against PCR 7 alone (the `systemd-cryptenroll` default), where an edited line would give a shell on the unlocked disk. Binding to PCR 12 as well closes that, since LamBoot measures the edited line there.

With Secure Boot off, anyone at the console can edit, as with systemd-boot and GRUB. Set `editor = "off"` where that isn't wanted, and protect the firmware setup too: a console user who can boot other media needs no editor.

`d` (make default) is always offered. It only picks among entries the console user could start anyway, but the pick persists; it's recorded as `bli_default_set`.

`policy.toml` is measured into PCR 5, so a change to the setting shows in that register. An edited start is recorded in the trust log (`cmdline_edited`, with the line) and in `boot.json`. Don't type secrets into the line.

## TPM 2.0 Measured Boot

LamBoot measures boot components into TPM Platform Configuration Registers (PCRs) using the TCG2 protocol and the Linux TPM PCR Registry (UAPI Group) allocation.

### PCR Allocation

| PCR | Contents | Event Type | Description |
|-----|----------|------------|-------------|
| **1** | SMBIOS | `EV_EVENT_TAG` | SMBIOS types 1, 2 and 11, as systemd-boot 261 and later measures them, unless a loader before LamBoot did |
| **4** | Kernel image | `EV_EFI_BOOT_SERVICES_APPLICATION` | PE/COFF hash of the kernel or UKI being booted, or of a chainloaded application |
| **2** or **4** | Filesystem drivers | by firmware or shim | A driver you added is measured by whatever verifies it, not by LamBoot: The firmware into PCR 2, or shim into PCR 4. A default install loads none |
| **5** | Boot configuration | `EV_EVENT_TAG` | `\loader\loader.conf` when there is one, as systemd-boot 257 and later measures it |
| **5** | Boot configuration | `EV_IPL` | `policy.toml`, the module manifest, and the selected BLS entry's file contents |
| **12** | Kernel command line | `EV_IPL` | Command line options as UTF-16 LE with the terminating NUL, as systemd-boot measures them, for BLS kernels. For a UKI, only what LamBoot passes it (an edited line, a `.conf` entry's `options`, a profile's `@N`); its stub measures what it uses. Also the credential and configuration extension archives of a `uki` entry's `extra` files; its system extensions go to PCR 13 |

Chainloaded applications (diagnostic modules, other loaders) are measured into PCR 4 the same way before the firmware's LoadImage starts them. Each image event carries a `UEFI_IMAGE_LOAD_EVENT` with the file's path, as firmware writes for the images it loads, so `systemd-pcrlock` and `tpm2_eventlog` read them as image loads. LamBoot extends the command line into PCR 12 once per boot, for a kernel booted from a BLS entry and for load options it passes to a UKI. A UKI it passes nothing runs on its own `.cmdline` section, which is in the stub's PCR 11 measurement, and PCR 12 takes nothing for it. The configuration events in PCR 5 are `EV_IPL` with a short ASCII description.

### Turning it off

`[security] measured_boot = false` in `policy.toml` stops LamBoot's measurements. Because anyone who can write to the ESP can set it, LamBoot first extends PCR 1, 4, 5, 12 and 13 with one event, `LamBoot: Measured boot off`, so the values a disk was sealed to can't be produced afterwards.

### When TPM is Not Present

If no TPM 2.0 is detected (common in VMs without emulated TPM), all measurement calls are silently skipped. Boot proceeds normally. The boot log will show:

```
TPM 2.0: not available, measurements skipped
```

### Adding a TPM to a Proxmox VM

```bash
qm set VMID --tpmstate0 local-lvm:1,version=v2.0
```

After adding a TPM, LamBoot will automatically detect it on the next boot and begin measuring.

---

## Bootloader-Side NVRAM Self-Install

Since v0.16.3, LamBoot ensures its own UEFI boot entry exists directly from the firmware environment, without depending on `efibootmgr` or an OS-side service. At boot it checks for a labeled `Boot####` entry pointing at `\EFI\LamBoot\lambootx64.efi` and, if absent, creates it and front-loads `BootOrder`.

This operation writes only the **non-authenticated** UEFI variables `Boot####` and `BootOrder`. It does **not** touch the signed Secure Boot key stores (`PK`, `KEK`, `db`) or any authenticated variable, so it requires no platform keys and has no effect on the Secure Boot trust chain. It is idempotent — keyed on the exact `LamBoot` description — so it never duplicates or churns NVRAM, and it coexists with the OS-side `efibootmgr` pathway.

It is gated by a policy option (default **on**):

```toml
[boot-entry]
self_install = true   # set false to manage UEFI boot order externally
```

## Crash Loop Detection

### State Machine

LamBoot tracks boot health via NVRAM variables under a custom vendor GUID (`4C414D42-4F4F-5400-0000-000000000001`):

```
Fresh ─── (first boot) ──→ Booting ─── (OS success) ──→ BootedOK
                              │                              │
                              │ (crash/power loss)           │ (next boot)
                              ↓                              ↓
                           Booting ──── (count >= threshold) → CrashLoop
```

### NVRAM Variables

| Variable | Type | Description |
|----------|------|-------------|
| `LamBootState` | u8 | 0=Fresh, 1=Booting, 2=BootedOK. CrashLoop (3) follows from the counter and is never written |
| `LamBootCrashCount` | u8 | Incremented on each boot attempt, cleared on success |
| `LamBootLastEntry` | UTF-8 | Entry ID of the last attempted boot |
| `LamBootTimestamp` | 8 bytes | Packed date/time of last boot |
| `LamBootVersion` | u32 LE | Bootloader version (major<<16 \| minor<<8 \| patch) |
| `LamBootTelemetry` | binary | Compact per-phase boot timing |
| `LamBootVmGenId` | 16 bytes | Stored VM Generation ID for snapshot detection |
| `LamBootSuccessSeen` | u8 | A good start has been reported on this system before |

### How It Works

1. LamBoot reads `LamBootCrashCount` and increments it
2. Sets `LamBootState = Booting`
3. After the OS boots successfully, `lamboot-mark-success.service` sets `LamBootState = BootedOK` and resets the counter to 0. Where Linux can't change EFI variables, it writes `reports/good-start` on the ESP, and LamBoot does the rest at the next start
4. If the counter reaches `crash_threshold` (default: 3), LamBoot enters CrashLoop mode:
   - The entry that failed is set aside while another one can start
   - `fallback_order` entries are tried in sequence
   - If no fallback matches, the menu comes up with an 8-second countdown to the newest kernel that hasn't failed
5. An entry that fails to start in a boot (a load error, or a kernel or UKI that comes back with an error) gets the same recovery at once, in that boot: It's skipped for the rest of the boot, the next fallback or the recovery menu follows, and when every bootable entry has failed the menu waits. The failure stays on the crash counter. A kernel booted after the failure finds the failed kernel's measurement in PCR 4 too, so a secret sealed to PCR 4 won't unseal for it.

### VM Snapshot Awareness

On QEMU/KVM, LamBoot reads the VM Generation ID via fw_cfg (`etc/vmgenid_guid`). If the ID changes (snapshot restore), the crash counter is reset to 0 and the state is set to Fresh. This prevents false crash loop detection after rollback.

---

## Boot Counting (BLS Assessment)

LamBoot implements the BLS boot counting protocol for safe kernel updates:

### Filename Convention

```
entry+3.conf      # 3 tries remaining, being assessed
entry+2-1.conf    # 2 tries remaining, 1 attempt made
entry+0-3.conf    # 0 tries remaining, 3 attempts made → FAILED
entry.conf        # No counters → known good
```

### Behavior

1. When booting an entry with `+N` suffix, LamBoot decrements N (renames the file on the ESP)
2. If `N` reaches 0, the entry is considered failed and sorted to the bottom of the menu
3. The OS-side service (`systemd-bless-boot.service`) removes the counter on successful boot, marking the entry as known good

---

## Policy Security Controls

### Path Allowlist/Denylist

Control which kernels, UKIs and boot loaders appear in the boot menu:

```toml
[security]
# Only kernels and Unified Kernel Images, no other loader
allowlist = ["*\\vmlinuz*", "\\EFI\\Linux\\*"]

# Block one kernel
denylist = ["*\\vmlinuz-6.18.0-broken"]
```

- If `allowlist` is empty, all paths are allowed (unless denied). Otherwise everything it doesn't name is hidden, your kernels included
- `denylist` overrides `allowlist`
- Matching is case-insensitive
- `*` stands for any characters, anywhere in the pattern

### Secure Boot Required

```toml
[security]
secure_boot_required = true
```

With Secure Boot off, nothing then starts by itself: The menu waits with a notice, and the trust log records `secure_boot_required_unmet`. A person at the machine can still pick an entry.

---

## Signing Pipeline

LamBoot includes a signing script for Secure Boot compatibility.

### Usage

```bash
source tools/sign-unlock      # once per terminal
./tools/sign-lamboot.sh

# Or give the passphrase for each binary
./tools/sign-lamboot.sh --interactive
```

### What It Does

It needs `keys/db.key` and `keys/db.crt`; the [key guide](KEY-GENERATION.md) says how to make them. A build signed with a key of your own needs `LAMBOOT_SINGLE_CERT=1`, because the script otherwise adds a second signature with LamBoot's earlier certificate.

1. **Finds the binaries** `build.sh` made, for x86_64 and aarch64
2. **Adds SBAT section**: Appends Secure Boot Advanced Targeting metadata from `dist/sbat.csv`
3. **Signs binaries**: Signs the loaders and all module `.efi` files with `sbsign`

### Key Enrollment

**OVMF (Proxmox/QEMU)**:
1. Boot into UEFI firmware setup (F2)
2. Navigate to Device Manager → Secure Boot Configuration
3. Enroll the certificate from a USB drive or the ESP into `db`: `lamboot-signing.der` from the release, or your own `db.der`

**Physical hardware**:
```bash
sudo mokutil --import lamboot-signing.der   # or your own db.der
# Reboot and accept in MOK Manager
```

---

## See Also

- [Configuration Guide](CONFIGURATION-GUIDE.md) — policy.toml security options
- [Architecture Guide](ARCHITECTURE.md) — internal design details
- [Troubleshooting Guide](TROUBLESHOOTING-GUIDE.md) — crash loop recovery
- [User Guide](USER-GUIDE.md) — getting started
