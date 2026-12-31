# LamBoot Configuration Guide

**Version:** 0.18.0
**Updated:** 2026-12-30

---

## Overview

LamBoot is configured through several mechanisms:

| Mechanism | Location | Purpose |
|-----------|----------|---------|
| **policy.toml** | `\EFI\LamBoot\policy.toml` on ESP | Boot behavior, security, UI, modules |
| **manifest.toml** | `\EFI\LamBoot\modules\manifest.toml` on ESP | Diagnostic module display names |
| **SMBIOS OEM Strings** | QEMU/hypervisor config | VM identity (VMID, fleet ID) |
| **fw_cfg** | QEMU host config | Host-injected runtime data |
| **BLS Entries** | `/loader/entries/*.conf` on the ESP, XBOOTLDR or `/boot` | Boot entry definitions |

All configuration is optional. LamBoot works with sensible defaults out of the box.

---

## policy.toml Reference

The policy file is at `\EFI\LamBoot\policy.toml` on the ESP. All fields are optional — missing fields use defaults. The file uses TOML syntax with `[section]` headers.

When updating LamBoot via `lamboot-install --update`, a policy.toml that was never edited is replaced with the new version's. An edited one is preserved, and the new defaults are written to `policy.toml.new` for reference.

### Root-Level Options

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `version` | integer | `1` | Config format version. Always `1`. |
| `default_timeout_ms` | integer | `5000` | Auto-boot delay in milliseconds. Set to `0` for no auto-boot (wait forever). |
| `default_entry` | string | _(none)_ | Entry ID to auto-boot. If unset, and `default_pattern` matches nothing, the [newest kernel of the default installation](#which-entry-starts-by-itself) starts. |
| `default_pattern` | string | _(none)_ | Glob over entry `id`. When set, the default selector picks the highest-version entry whose `id` matches the pattern, across all sort-key cohorts. Wins over `default_entry` when both are set and the pattern matches at least one entry. Mirrors sd-boot's escape hatch for distros that emit `sort-key` inconsistently (see the note on mixed `sort-key` below). |
| `bls_ignore_sort_key` | boolean | `false` | When `true`, the menu order ignores the BLS `sort-key` field and goes by machine ID, version and file name. Mirrors Fedora bootupd's choice. It changes menu order, and with it which of two installations is listed first; it doesn't change which kernel of an installation is the default. Spec deviation when on. |

> **The OS can override these.** As with systemd-boot, an entry or timeout set through the Boot Loader Interface wins over `policy.toml`: `bootctl set-default` (`LoaderEntryDefault`), `bootctl set-preferred` (`LoaderEntryPreferred`, which skips an entry out of boot-count tries), `bootctl set-timeout` (`LoaderConfigTimeout`), and for one boot `systemctl reboot --boot-loader-entry=` (`LoaderEntryOneShot`) and `--boot-loader-menu=` (`LoaderConfigTimeoutOneShot`). These name entries [by their published identifiers](#entry-identifiers). Each one taken is recorded in the trust log (`bli_entry_requested`, `bli_timeout_requested`).

#### Entry identifiers

LamBoot publishes identifiers as systemd-boot does: the file name in lower case, with `.conf` or `.efi`, without the boot counter. A multi-profile UKI's first profile is `name.efi` and the others are `name.efi@<ID>`. What LamBoot finds on its own is `auto-<id>`. `default_entry`, `[security] fallback_order` and the three `LoaderEntry*` requests take these, the same names without `.conf` or `.efi` (what LamBoot published before 0.18) and LamBoot's own ids below.

`bootctl list` shows `name.efi@<ID>` for a first profile that has an `ID=`, where systemd-boot and LamBoot publish `name.efi`. `bootctl set-default` accepts both.

With `@saved` as the default or preferred entry (`bootctl set-default @saved`), LamBoot starts the entry it started last (`LoaderEntryLastBooted`).

**Entry IDs** are derived from BLS filenames: `fedora-6.19.9.conf` → entry ID `bls-fedora-6.19.9`. For other loaders: `windows`, `systemd-boot`, `grub`, `refind`, `limine`, `fallback`, a distribution's own GRUB as `grub-ubuntu`, and with the start of the partition's GUID behind it where another disk has a second one ([User Guide](USER-GUIDE.md#left-column--boot-entries)). For tools: `tool-diag-shell`, `tool-pci-inventory`, etc.

> **Mixed `sort-key`.** A distribution that writes `sort-key` on some kernels
> and not on others splits the menu in two, and LamBoot shows a notice. The
> default is still the newest kernel. For a single menu order, set
> `bls_ignore_sort_key = true`. New installs ship `false`; a `policy.toml`
> that says `true` keeps working.

#### Which entry starts by itself

The first of these that names an entry:

1. A request through the Boot Loader Interface (`bootctl`, `systemctl reboot --boot-loader-entry=`)
2. `default_pattern`
3. `default_entry`
4. The `default` line of `loader/loader.conf` on the ESP, as the newest kernel of the kind it names: With `default arch-7.3.10-arch1-1.conf` a 7.3.11 of the same installation starts, but a file for an LTS kernel stays on LTS. `*` stands for any characters. A line that names Windows, a rescue entry or a UKI profile is followed as it is, and so is a kernel pinned with `proxmox-boot-tool kernel pin`. `@saved` isn't.
5. The newest kernel of the default installation. With none that can start, the first other entry that isn't a tool, a named boot loader before `fallback` (`EFI Fallback`)

For the fifth:

- An **installation** is told apart by `root=` on the kernel command line, with the btrfs `subvol=` or `subvolid=` from `rootflags=`. Without `root=`, the machine ID counts. Under one machine ID, two names that can't be compared (a device path against `UUID=`, or `UUID=` against `PARTUUID=` or `LABEL=`) are one installation, if the subvolume is the same or one entry names none; two different values of one kind aren't. An entry with neither (many UKIs) joins the installation when there's only one and the distribution names don't disagree.
- The **default installation** is the one whose entry the menu lists first. A new kernel in another installation doesn't take the default, as long as the order of the two doesn't rest on a version: entries told apart by `sort-key`, machine ID or different file name prefixes are stable, and two UKI-only installations, whose menu order is by version, aren't.
- Versions are compared across the ESP, `/boot` and UKIs.
- Rescue, recovery and fallback entries, non-default UKI profiles and entries out of boot-count tries are never picked over a normal kernel. An entry whose kernel file is gone is passed over.
- An entry without a version that's listed first stays the default (kernelstub's `Pop_OS-current` names whatever kernel is newest).
- After a crash loop or a failed start, with no `fallback_order`, the same rule picks among the entries that haven't failed.

A choice in the menu lasts for one boot. To make it stick, press `d` on the entry in the menu, or use `bootctl set-default` or `default_entry`; either names one entry, so it stays on that version after an update. `default_pattern` follows updates. LamBoot reads nothing but `default` from `loader.conf`.

#### Example

```toml
default_timeout_ms = 10000
default_entry = "bls-fedora-6.19.9"
```

### `[security]` Section

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `secure_boot_required` | boolean | `false` | When `true` and Secure Boot is off, nothing boots automatically: The menu waits with a notice instead of counting down, crash-loop fallback included, and the trust log records `secure_boot_required_unmet`. An operator at the machine can still pick an entry. |
| `measured_boot` | boolean | `true` | With a TPM, LamBoot measures what it starts into PCR 4, 5 and 12, a UKI's system extensions into PCR 13, and SMBIOS into PCR 1 (see the [Security Guide](SECURITY-GUIDE.md)). `false` stops that: One "measured boot off" event goes into PCR 1, 4, 5, 12 and 13, and nothing more of LamBoot's. A secret sealed to any of them then doesn't unseal, and `lamboot-pcrlock` describes nothing. The firmware's and a UKI stub's own measurements aren't affected. |
| `crash_threshold` | integer | `3` | Number of failed boot attempts before crash loop fallback triggers. |
| `fallback_order` | array | `[]` | Entry IDs to try during a crash loop, or after an entry fails to start, in priority order. An entry that has failed this boot is skipped. If empty or none match, the menu counts down 8 seconds to the newest kernel that hasn't failed. |
| `allowlist` | array | `[]` | Allowed paths of kernels, UKIs and boot loaders, on whatever volume they are. If empty, all paths are allowed. **Everything it doesn't name disappears from the menu, your kernels included.** Supports `*` wildcards. |
| `denylist` | array | `[]` | Denied paths. Overrides the allowlist. Supports `*` wildcards. |

#### Crash Loop Example

```toml
[security]
crash_threshold = 3
fallback_order = ["bls-fedora-6.17.1", "fallback"]
```

If the system fails to boot 3 times in a row (without `lamboot-mark-success.service` running), LamBoot selects `bls-fedora-6.17.1`. If that entry doesn't exist, it tries `fallback`. If neither matches, the menu counts down 8 seconds to the newest kernel that hasn't failed. The same order is used at once when an entry fails to start, skipping entries that have already failed in that boot.

#### Path Filtering Example

```toml
[security]
# Only kernels, Unified Kernel Images and Windows. The first pattern covers
# \vmlinuz-6.12.0 and \boot\vmlinuz-6.12.0; without it no .conf entry is listed.
allowlist = ["*\\vmlinuz*", "\\EFI\\Linux\\*", "\\EFI\\Microsoft\\*"]

# Hide one bad kernel
denylist = ["*\\vmlinuz-6.18.0-broken"]
```

A path is the one in the entry's `linux` or `uki` line, or the loader's on its EFI partition, written with `\`. Matching is case-insensitive, and `*` stands for any characters anywhere in the pattern. Kernels named otherwise (`\<machine-id>\6.12.0\linux`, Pop!_OS's `\EFI\Pop_OS-...\vmlinuz.efi`) need a pattern of their own.

### `[menu]` Section

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `editor` | string | `"without-secure-boot"` | Whether `e` in the menu opens a Linux entry's command line for one start: `"off"`, `"without-secure-boot"` or `"always"`. Any other value turns the editor off. |
| `snapshots` | boolean | `true` | Whether the menu offers the [btrfs snapshots](USER-GUIDE.md#btrfs-snapshots) of the installed system. Only `false` turns it off. |
| `console_mode` | string | `"keep"` | `"native"` switches to the [resolution the display prefers](#screen-resolution); `"keep"` leaves the firmware's mode. Any other value keeps it. |

`"always"` also offers the editor under Secure Boot (or when `secure_boot_required` is set), except for a UKI, whose stub ignores a passed command line there. See [the security guide](SECURITY-GUIDE.md#the-command-line-editor) before using it.

```toml
[menu]
editor = "off"
```

### `[discovery]` Section

| Key | Type | Default | Description |
|---|---|---|---|
| `other_disks` | bool | `true` | Search every other EFI System Partition for Windows and other boot loaders. `false` leaves out whatever is on other ESPs. The allowlist and denylist apply to their paths either way. |

### `[modules]` Section

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `enabled` | boolean | `true` | Enable discovery of diagnostic modules from `\EFI\LamBoot\modules\`. Set to `false` to hide all modules from the boot menu. |

### `[watchdog]` Section

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `enabled` | boolean | `true` | The firmware watchdog resets the machine if LamBoot, or the image it starts, hangs for longer than `grace_seconds`. It's armed at start, off while LamBoot waits for a person (a held menu, a menu after a key or click, a confirmation prompt, a diagnostic tool), and armed again before an entry is loaded. `false` turns it off once the policy has been read, and the trust log records `watchdog_disabled`. |
| `grace_seconds` | integer | `300` | The watchdog's period in seconds, from `120` to `300`. A value outside the range is brought to the nearer end, and the trust log records the clamp for `watchdog_grace_seconds`. The floor is there because the period covers reading kernels and initrds through firmware I/O, which takes tens of seconds on slow media. |

Until 0.17 this key had no effect, and the example policy shipped `grace_seconds = 15`. `lamboot-install --update` rewrites that shipped line to `300`; any other value below 120 is left in the file and treated as 120. A `[ui]` section with `theme` and `font_size` in an older file is ignored.

### `[loader]` Section

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `native_pe` | enum string | `"auto"` | Controls whether UKIs and Linux kernels are loaded via LamBoot's native Rust PE loader or firmware's `BS->LoadImage` + `BS->StartImage`. Values: `"auto"`, `"always"`, `"never"` (case-insensitive). |
| `windows_start` | enum string | `"auto"` | How Windows Boot Manager is started. `"auto"`: By the firmware when the machine has a TPM, otherwise directly. `"bootnext"`: Always by the firmware. `"direct"`: Always directly. When the firmware has no entry for Windows, LamBoot writes one, as `Windows Boot Manager (LamBoot)`, outside `BootOrder`; `lamboot-install --remove` deletes it. |

#### Values

| Value | Behavior |
|-------|----------|
| `"auto"` (default) | Native loader when Secure Boot is off, or when it's on and `ShimLock::Verify` accepted the image bytes. With Secure Boot on and no shim, the firmware loads the kernel so its `db` check runs. A Unified Kernel Image under shim 16 or later is loaded by shim, which then accepts the kernel inside it. A kernel shim rejects isn't booted. |
| `"always"` | The native loader whenever that's safe: Secure Boot off, or on with shim verifying the bytes. With Secure Boot on and no shim, LamBoot ignores it and the firmware's `db` check runs, recording `native_pe_always_refused` in the trust log: `policy.toml` is a plain file on the ESP, so a setting there can't switch off verification. Under shim 16 a Unified Kernel Image then starts only if the kernel inside has a signature of its own. |
| `"never"` | Always use `BS->LoadImage`. One-flag rollback if the native loader ever hits an unexpected firmware quirk. |

#### Starting Windows

BitLocker's key is bound to what the TPM measured, and that covers every program the firmware ran before Windows. Started from LamBoot's menu, Windows would see LamBoot there and ask for the recovery key. So on a machine with a TPM, LamBoot names Windows' own firmware entry for the next start (`BootNext`) and restarts. The screen goes dark once more, and Windows then starts as if it had been picked in the firmware's own menu. This holds for one start: The next one brings LamBoot's menu again.

When the firmware has no entry for Windows, LamBoot writes one first. Windows starts directly, without the restart, only when that entry can't be written or when the firmware doesn't follow the request. The trust log says which: `windows_boot_next` or `windows_boot_next_skipped` with the reason.

#### Why this exists

Firmware's `BS->LoadImage` invokes the Security2Arch hook for every image. Under shim 15.8, that hook depends on `ShimLock` being installed. Shim 15.8 uninstalls `ShimLock` after `LoadImage`-ing any child binary (e.g. a legacy UEFI FS driver). On stock Ubuntu/Debian/Fedora, that sequence meant LamBoot under Secure Boot could not verify kernels after having loaded an ext4 driver.

The native loader reads and validates the PE bytes, allocates UEFI pages, applies relocations, installs `LoadedImageProtocol`, and transfers control via a raw function-pointer cast — zero `BS->LoadImage` calls. `ShimLock::Verify` runs ONCE on the bytes before any of this, stamping the trust verdict that the `image_loaded_native` trust-log event records with the image's SHA-256.

The Chainload path (Windows Boot Manager, GRUB, EFI Fallback) stays on the firmware path because those binaries may have imports that the native loader rejects by design.

---

### `[drivers]` Section

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `legacy_uefi_drivers` | enum string | `"auto"` | Controls loading of `.efi` filesystem drivers from `\EFI\LamBoot\drivers\`. Values: `"auto"`, `"always"`, `"never"` (case-insensitive). |

#### Values

| Value | Behavior |
|-------|----------|
| `"auto"` (default) | Load drivers only for filesystems LamBoot does **not** natively support. Skips `ext4_*.efi`, `ext2_*.efi`, `ext3_*.efi`, `btrfs_*.efi`, `xfs_*.efi`, and `zfs_*.efi` because the native in-binary readers cover those filesystems read-only. A driver for one of them isn't loaded even when present, because it would shadow the native backend. Drivers for filesystems without a native skip entry (`ntfs`, `f2fs`, `iso9660`) load if their `.efi` binary is present. LamBoot ships no drivers from 0.17.0 on, so these are drivers you added. |
| `"always"` | Load every driver in `\EFI\LamBoot\drivers\`, regardless of native coverage. Useful for A/B debugging; preserves the shim-15.8 interaction pattern. Loading a natively-covered driver emits a `legacy_driver_redundant` trust event. |
| `"never"` | Load no legacy drivers. Skip all, regardless of coverage. Security-conscious posture for systems whose filesystems are all natively covered — asserts LamBoot will never `LoadImage` a third-party UEFI binary at boot. If a required filesystem has no native backend, the boot enumerating that volume will fail. |

#### Why this exists

Loading any driver makes shim 15.8 uninstall `ShimLock`, and LamBoot could then no longer verify kernels through it. The built-in readers make drivers unnecessary for ext4, btrfs, XFS, ZFS and exFAT, so `"auto"` leaves them out. From 0.17.0 LamBoot ships no third-party drivers at all; the policy governs drivers you add yourself.

---

### `[diagnostics]` Section (v0.11.0+)

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `verbose` | boolean | `false` | When `true`, LamBoot writes a detailed trace of the boot path to `reports/audit.log` on the ESP. Turn it on only to investigate a boot problem. |

```toml
[diagnostics]
verbose = true
```

---

### `[boot-from-iso]` Section (v0.16.0+)

Boot a Linux distribution directly from an `.iso` image — either a file on a mounted volume or a physical optical disc — instead of from an installed BLS/UKI entry. **Experimental and opt-in; both keys default to `false`, so a default-config boot is byte-for-byte unaffected.**

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `enabled` | boolean | `false` | When `true`, LamBoot scans mounted volumes (ext4/btrfs/xfs/FAT, including the ESP) for `*.iso` boot candidates under `/isos` and `/boot/isos` and offers them in the menu. Default off — no ISO scan occurs. |
| `optical` | boolean | `false` | When `true`, LamBoot also enumerates physical CD/DVD/BD drives (`BlockIO` handles carrying a `CD001` primary volume descriptor) and offers an inserted disc as a boot candidate. Independent of `enabled` because the optical scan probes firmware handles directly. Default off. |

```toml
[boot-from-iso]
enabled = true
optical = true
```

When booting an ISO, LamBoot first parses the distribution's own `/boot/grub/loopback.cfg` (Path A1) to reuse the distro's exact kernel, initrd, and `iso-scan`/`findiso`/`root=live:` command line. When no usable `loopback.cfg` exists (and always for an optical disc), it fingerprints the distro family and applies a built-in recipe table covering arch, ubuntu-casper, debian-live, fedora, opensuse, and alpine — each transitively covering its derivatives (Path A2). Distribution kernels are Linux EFI-stub PEs, so the ISO path falls back from LamBoot's native PE loader to firmware `LoadImage`.

> **Validation status.** Only Arch 2026.05 and Fedora 44 are live-ISO-booted end to end. The other four families and their derivatives are recipe/table-validated and host-unit-tested, not yet live-booted. El Torito chainload (Path B) is not yet wired. Treat boot-from-ISO as experimental.

---

### `[boot-entry]` Section (v0.16.3+)

Controls LamBoot's bootloader-side NVRAM self-install. When enabled, LamBoot ensures a labeled `LamBoot` `Boot####` entry pointing at `\EFI\LamBoot\lambootx64.efi` exists and front-loads `BootOrder`, creating it directly from the UEFI environment if absent. This is the OS-independent pathway for the persistent boot entry — no `efibootmgr`, no OS, and no SELinux-confined-service block in the way (`Boot####`/`BootOrder` are non-authenticated, so no Secure Boot keys are involved). It is idempotent: it keys on the exact `LamBoot` description, so it never duplicates or churns NVRAM and coexists with the OS-side `efibootmgr` pathway.

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `self_install` | boolean | `true` | When `true` (the default), LamBoot self-installs/repairs its own `Boot####` NVRAM entry at boot. Set to `false` to opt out — for operators who manage firmware boot order externally. Only the literal `false` disables it; a malformed value fails safe to on. |

```toml
[boot-entry]
self_install = false
```

---

## Module Manifest

The file `\EFI\LamBoot\modules\manifest.toml` provides friendly display names for diagnostic modules. Without it, a module is shown under its file name.

### Format

```toml
[modules.diag-shell]
name = "Diagnostic Shell"

[modules.pci-inventory]
name = "PCI Device Inventory"

[modules.mem-quick]
name = "Quick Memory Test"

[modules.nvme-diag]
name = "NVMe Health Check"
```

The section ID (e.g., `diag-shell`) matches the `.efi` filename without the extension. Only the `name` field is read.

---

## SMBIOS OEM Strings

LamBoot reads SMBIOS Type 11 (OEM Strings) to get host-injected identity information. Strings must use the format `lamboot.KEY=VALUE`.

### Recognized Keys

| Key | Used In | Description |
|-----|---------|-------------|
| `lamboot.vmid` | GUI header, boot.json | VM identifier (e.g., Proxmox VMID). Displayed prominently in the boot menu header. |
| `lamboot.fleet-id` | boot.json | Fleet or cluster identifier for grouping VMs in monitoring. |

Other keys (e.g., `lamboot.role`, `lamboot.monitor`) aren't read from SMBIOS by LamBoot. A VM's role and host come through [fw_cfg](#fw_cfg-data-channel), whose values also win over the two above.

### Setting OEM Strings

**QEMU/KVM (direct)**:
```bash
qemu-system-x86_64 ... -smbios type=11,value=lamboot.vmid=201
```

**Proxmox (VM config)**:
```bash
qm set 201 --args "-smbios type=11,value=lamboot.vmid=201"
```

**Proxmox (automatic via hookscript)**: The LamBoot hookscript auto-injects the VMID on every VM start. See the [Proxmox Guide](PROXMOX-GUIDE.md).

**Other hypervisors**: Any method that sets SMBIOS Type 11 OEM strings will work. Consult your hypervisor documentation.

**Bare metal**: SMBIOS OEM strings are set by the hardware manufacturer. LamBoot reads them if present but does not require them.

---

## fw_cfg Data Channel

On QEMU/KVM (x86_64 only), LamBoot reads the QEMU fw_cfg device for host-injected configuration:

| fw_cfg File | Description |
|-------------|-------------|
| `opt/lamboot/config` | JSON from the host, with the VM's identity. The Proxmox hookscript writes it |
| `etc/vmgenid_guid` | VM Generation ID (used for snapshot detection) |

### Injecting fw_cfg Data

```bash
qemu-system-x86_64 ... -fw_cfg name=opt/lamboot/config,file=lamboot.json
```

```json
{"vmid": "201", "fleet_id": "web", "role": "frontend", "hostname": "pve-node1"}
```

LamBoot reads these four keys and reports them in `boot.json` (`hostname` as `host_node`). `vmid` shows in the menu's header too. Other keys are ignored, and nothing in the file changes how LamBoot boots.

The VM Generation ID (`etc/vmgenid_guid`) is read automatically to detect snapshot restores and reset the crash counter.

---

## BLS Entry Format

LamBoot discovers boot entries from BLS (Boot Loader Specification) Type 1 files in `/loader/entries/` on the ESP, on XBOOTLDR and on every other volume it reads, such as `/boot`.

### Recognized Fields

| Field | Required | Description |
|-------|----------|-------------|
| `title` | Yes | Display name in the boot menu |
| `version` | No | Kernel version (used for sorting) |
| `machine-id` | No | Machine identifier |
| `sort-key` | No | Sort priority prefix (e.g., distro name) |
| `linux` | Yes* | Kernel path (relative to the root of the entry's volume) |
| `initrd` | No | Initrd path(s), one per line. Multiple initrds supported. |
| `efi` | Yes* | EFI application path (alternative to `linux`) |
| `uki` | Yes* | A Unified Kernel Image on the entry's volume, checked and started like one in `\EFI\Linux`. It doesn't go with `linux` or `efi`. |
| `profile` | No | The UKI profile to start, counted from 0. A profile the UKI doesn't have breaks the entry. |
| `extra` | No | On a `uki` entry: A file passed to the UKI's stub. See [Extra files](#extra-files). Ignored on other entries (`bls_keys_ignored` in the trust log). |
| `uki-url` | No | Not supported and ignored. |
| `options` | No | Kernel command line arguments. Multiple `options` lines are concatenated. On a `uki` entry they replace the image's command line, which the UKI's stub honors only with Secure Boot off or without a `.cmdline` section. |
| `architecture` | No | Target architecture (e.g., `x64`, `aa64`). Entries for other architectures are hidden. |

*One of `linux`, `efi` and `uki` is required.

A `uki` entry whose file is missing, or whose `profile` the UKI lacks, is listed as broken and never starts by itself. A profile after the first is never picked automatically. A UKI in `\EFI\Linux` that an entry names isn't listed a second time. `initrd` lines on a `uki` entry aren't passed on.

### Extra files

`extra` works as in systemd-boot 263. It can appear several times, names a file on the entry's volume, and the file name's suffix says what it is.

| Suffix | How it reaches the system | Stub needed | Measured |
|---|---|---|---|
| `.addon.efi` | Offered to the stub, which loads it: Its command line is appended, and it can add a devicetree, initrd or microcode | systemd 263 | By the stub |
| `.cred`, `.confext.raw` | An initrd LamBoot builds, in `/.extra/credentials` and `/.extra/confext` | systemd 261 | By LamBoot, PCR 12 |
| `.sysext.raw` | The same, in `/.extra/sysext` | systemd 261 | By LamBoot, PCR 13 |

The version is the one in the UKI's own stub, not the system's.

An add-on can change the command line, so an entry doesn't start when one of its add-ons can't be applied: The stub is too old or isn't systemd's, the file is missing, it isn't a PE add-on, its `.uname` is another kernel's, or it isn't signed and Secure Boot is on. The first two show on the menu entry, "Needs an add-on that can't be passed on", and no setting starts it. The others are found when the entry is started, and the trust log names the reason (`uki_entry_refused`). systemd-boot starts such an entry without the add-on.

A credential or extension that's missing, empty or named otherwise is left out and the entry starts (`uki_extra_skipped`). So are all of them when the stub is older than 261, which would fail to start its kernel.

An add-on signed by a key the firmware and shim don't trust can't be told apart before the stub checks it: The stub ignores it and the system starts without it.

### Files beside a UKI

A UKI started by LamBoot knows the file it came from, so its stub finds what it would find under systemd-boot: `NAME.efi.extra.d/` next to the UKI, and `/loader/addons`, `/loader/credentials` and `/loader/extensions` on the UKI's volume. This holds for every UKI, from `\EFI\Linux`, a `uki` entry or a chainload. The stub verifies add-ons itself and ignores unsigned ones under Secure Boot; LamBoot neither reads nor verifies them, and lists them in the trust log (`uki_companions`). On a volume the firmware has no file system for, such as ext4, the stub can't read them, and it gets the ESP's `/loader` files on the native loader and none on the firmware route.

### Boot Counting

BLS entries support boot assessment via filename suffixes:

- `entry+3.conf` — 3 tries remaining, entry is being assessed
- `entry+0-2.conf` — 0 tries remaining, 2 attempts made, entry failed assessment
- `entry.conf` — no counters, entry is known good

LamBoot decrements the counter on each boot attempt. When tries reach 0, the entry is considered failed and sorted to the bottom.

### Sort Order

The menu is listed in this order, one volume after another (ESP first) and then the UKIs. It isn't the rule for the [default](#which-entry-starts-by-itself). Entries are sorted using the UAPI.10 algorithm:

1. `sort-key` (lexicographic, entries without sort-key come last)
2. Machine ID grouping
3. `version` (version-aware comparison — `6.19.9` > `6.17.1`)
4. Failed boot-count entries sorted to the bottom

### GRUB Variable Stripping

BLS entries written for GRUB may contain `$kernelopts`, `$tuned_params` or the like in the `options` field. LamBoot leaves out every word that starts with `$`, since only GRUB knows its value. Where the whole command line is in such a variable, `lamboot-install` writes entries with the real one on the ESP.

---

## Boot Loader Interface

### Random seed

Before a Linux entry starts, LamBoot mixes `\loader\random-seed`, the `LoaderSystemToken` variable, the firmware's random number generator and any seed an earlier loader left, as systemd-boot does, writes a new seed file and hands the kernel a seed of its own. The first boot creates the file when the firmware has a random number generator. A seed that can't be written isn't passed on, and the boot goes on. Set the file's read-only attribute to turn it off, for example in an image that's copied to many machines. The trust log records `random_seed_passed` or `random_seed_skipped`.

LamBoot reads `LoaderSystemToken` and never writes it; `bootctl random-seed` does. Without a firmware random number generator, LamBoot passes a seed only with Secure Boot off, a token of 32 bytes or more and an existing seed file.

On ASUS G10AJ-class firmware the seed is processed before the menu, for whichever entry starts.

### Console mode

`LoaderConfigConsoleMode`, which systemd-boot's menu stores, selects the text console mode for LamBoot's text menu and confirmation prompt. The graphical menu doesn't use it. While `console_mode = "native"` is in use it isn't applied, because a text mode can bring a resolution of its own.

### Screen resolution

```toml
[menu]
console_mode = "native"
```

LamBoot reads the display's EDID from the firmware, takes its preferred timing and switches to the graphics mode of exactly that size. The menu is drawn in it, and the system that starts gets the same framebuffer, as with any mode a boot loader sets; a driver in the system may change it later. The mode stays as it is when the firmware gives no EDID (many virtual machines don't), when the EDID is damaged, when displays prefer different sizes, when the firmware has no mode of that size, or when it's smaller than 640x480. The log then says why, and the trust log records `screen_resolution_kept`; a switch is recorded as `screen_resolution_native`.

The default leaves the firmware's mode, which every firmware is known to show. Turn `"native"` on where you can reach the ESP if the screen stays dark.

### Failed firmware updates

When the firmware's EFI System Resource Table says that the last system firmware update failed, LamBoot starts the entry that `bootctl set-sysfail ID` stored in `LoaderEntrySysFail`, over a one-shot or default entry, and puts the reason in `LoaderSysFailReason`. systemd clears the request once the system is up (`systemd-boot-clear-sysfail.service`).

### Factory reset

A factory reset of the system (`systemd-factory-reset request`) asks the boot loader to erase its EFI variables. LamBoot then shows a question and waits, however long it takes. `y` erases the Boot Loader Interface's variables and systemd's own, except `FactoryResetRequest`, which the system reads at its next start, and restarts. `n` or Escape keeps them, drops the request and goes on. LamBoot's own variables and the firmware's boot entries stay.

### Keyboard layout

When the firmware has a keyboard layout set, LamBoot passes its language tag, such as `de-DE`, in `LoaderKeyboardLayout`.

---

## See Also

- [User Guide](USER-GUIDE.md) — getting started, daily use
- [Proxmox Guide](PROXMOX-GUIDE.md) — VM fleet deployment, hookscript, VMID injection
- [Security Guide](SECURITY-GUIDE.md) — Secure Boot, TPM, signing pipeline
- [Install Reference](INSTALL-REFERENCE.md) — lamboot-install CLI reference
- [Architecture Guide](ARCHITECTURE.md) — internal design and boot phases
