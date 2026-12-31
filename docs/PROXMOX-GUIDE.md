# LamBoot Proxmox Integration Guide

**Version:** 0.18.0
**Updated:** 2026-12-30

For hosts installed unattended, see
[LamBoot in a Proxmox VE Automated Installation](PROXMOX-AUTOMATED-INSTALL.md).

## Overview

LamBoot is designed as a VM-first bootloader for Proxmox/QEMU/KVM environments. Its key advantages over GRUB and systemd-boot in VM fleets:

- **GUI system info display** — VM ID, hypervisor, Secure Boot state visible at boot
- **Host-side boot health monitoring** via NVRAM variables (no guest agent needed)
- **VM identity from the host**: One command per VM (`lamboot-pve-setup`), then the VMID, fleet and role reach LamBoot at every start
- **Crash loop detection** with automatic fallback and snapshot-aware reset
- **Compact binary** for fast VM cold boot
- **Pre-boot diagnostics** accessible without booting the guest OS
- **Offline repair** from the Proxmox host using lamboot-repair

## Installation in a Proxmox VM

### Prerequisites

- Proxmox VE 8 or 9 (the tools are tested on 9)
- VM configured with OVMF (UEFI) firmware (`bios: ovmf` in VM config)
- EFI disk (`efidisk0`) present

### Step 1: Install LamBoot in the Guest

Install the package for the guest's distribution, or unpack a release tarball (see the [Quick Start](../QUICKSTART.md)), then:

```bash
sudo lamboot-install --with-modules
```

The installer finds the ESP, writes the boot entries, sets up the kernel hooks and the service that reports good starts, and makes LamBoot the default. The [Install Reference](INSTALL-REFERENCE.md) has every option.

LamBoot also keeps its firmware entry itself: At every start it makes sure that a `LamBoot` entry exists, without `efibootmgr` or the operating system. Disable that with `[boot-entry] self_install = false` in `policy.toml` if you manage the boot order externally.

> **Proxmox/OVMF caveat:** if the ESP lives on a disk that is not in the VM's `boot:` order, OVMF prunes the named `Boot####` entry on reboot — self-install cannot prevent this. Add the ESP's disk to the boot order on the host (`qm set VMID --boot order=...`) or install via the removable-media fallback (`lamboot-install --update --fallback`). The installer emits an `esp_on_separate_disk` warning when it detects this layout.

### Step 2: Configure Policy (Optional)

`EFI/LamBoot/policy.toml` on the ESP has the settings, with a comment for each. For a server that should start quickly and fall back by itself:

```toml
default_timeout_ms = 3000

[security]
crash_threshold = 3
fallback_order = ["fallback"]
```

A `/boot` on ext4, btrfs, XFS, exFAT, ZFS (single disk, mirror or RAIDZ1) or FAT needs no driver. For f2fs or NTFS, copy a UEFI driver into `EFI/LamBoot/drivers/` on the ESP; under Secure Boot it must be signed by a key your firmware or shim trusts.

## Host-Side Monitoring

### Setup on Proxmox Host

```bash
# From apt.lamco.ai: the monitor, with its timer
apt install lamboot-toolkit-pve

# Or by hand, from a LamBoot release tarball
install -m 0755 lamboot-monitor.py /usr/local/bin/lamboot-pve-monitor

# Test it
lamboot-pve-monitor
```

### Automated Monitoring

The package brings `lamboot-monitor.timer`, which checks every five minutes and appends to `/var/log/lamboot/fleet.jsonl`:

```bash
systemctl enable --now lamboot-monitor.timer
```

### Webhook Integration

With `alert_webhook` in `/etc/lamboot/fleet.toml`, or `--webhook URL`, the monitor sends a JSON alert when a VM enters or leaves the critical state, once for each change. The URL must be HTTPS:

```json
{
  "alert": "lamboot-crash-loop",
  "host": "pve-node1",
  "timestamp": "2026-12-27T12:00:00",
  "vms": [
    {
      "vmid": 102,
      "name": "broken-vm",
      "state": "Booting",
      "crash_count": 5,
      "last_entry": "fedora-6.12.0",
      "status": "critical"
    }
  ]
}
```

Each entry in `vms` has all the fields of the monitor's `--json` output.

## VM Identity and Fleet Management

### Displaying VMID on the Boot Screen

The boot menu shows the VMID, and the boot report has the VMID, fleet and role. The host passes them in, in one of two ways.

**With the hookscript (recommended):** `sudo lamboot-pve-setup setup VMID` (from `lamboot-toolkit-pve`) attaches the hookscript and adds one line to the VM's configuration, on a stopped VM:

```
args: -fw_cfg name=opt/lamboot/config,file=/var/lib/lamboot/201.json
```

The hookscript then writes that file at every start. `/etc/lamboot/fleet.toml` says which fleet and role a VM has. The [Guest-Integration Layer](PROXMOX-GUEST-INTEGRATION-LAYER.md) document describes the files and how to set this up by hand.

**With SMBIOS strings:** For a VMID and a fleet name without a hookscript, add them to `/etc/pve/qemu-server/<vmid>.conf`:

```
args: -smbios type=11,value=lamboot.vmid=201,value=lamboot.fleet-id=prod-cluster
```

LamBoot reads `lamboot.vmid` and `lamboot.fleet-id`; values from fw_cfg win over these.

**What the boot report includes:**

```json
{
  "lamboot_version": "0.18.0",
  "vmid": "201",
  "fleet_id": "prod-cluster",
  "role": "webserver",
  "host_node": "pve-node1",
  "hypervisor": "KVM",
  "system_manufacturer": "QEMU",
  "system_product": "Standard PC (Q35 + ICH9, 2009)",
  "iommu": "Intel VT-d",
  "iommu_units": 2,
  "boot_timing": {"health":5,"drivers":120,"discovery":45,"total":210}
}
```

**For VM templates:** Run `lamboot-pve-setup setup` on each clone. A copied `args:` line names the template's VMID.

### Hypervisor Detection

LamBoot automatically detects the hypervisor via CPUID:
- **KVM** (Proxmox/QEMU): Detected as "KVM", also in a VM whose OS type is Windows
- **Hyper-V**, **VMware**, **Xen**, **VirtualBox** — all detected
- Bare metal — "not detected" (graceful)

This appears in the boot report `hypervisor` field and serial console output.

### IOMMU Group Detection

LamBoot parses ACPI DMAR (Intel VT-d) or IVRS (AMD-Vi) tables to detect IOMMU hardware units. This is valuable for PCI passthrough troubleshooting — you can see IOMMU group assignments before Linux boots.

The boot report includes `iommu` (type) and `iommu_units` (count of DRHD/IVHD blocks).

## VM Template Workflow

### Creating a LamBoot-Ready Template

1. Create a new VM in Proxmox with OVMF firmware
2. Install your base OS (Fedora, Ubuntu, Debian, etc.)
3. Install LamBoot (steps above)
4. Test: reboot and verify LamBoot shows the boot menu
5. Convert to template in Proxmox

### Cloning from Template

VMs cloned from the template automatically get LamBoot. Each clone has a copy of the template's ESP and efidisk, with LamBoot, its boot entries and its firmware variables.

## How NVRAM Monitoring Works

```
[Guest VM]                              [Proxmox Host]
LamBoot writes UEFI NVRAM vars   ->   OVMF stores to efidisk0
  - LamBootState                        (qcow2 or raw image)
  - LamBootCrashCount                          |
  - LamBootLastEntry                           v
  - LamBootTimestamp              lamboot-monitor.py reads the
                                  efidisk directly, running VM
                                  or not, and never writes to it
                                           |
                                           v
                                  Searches for LAMBOOT vendor
                                  GUID bytes in the variable
                                  store, extracts values
                                           |
                                           v
                                  Assesses health:
                                    healthy  = counter 0
                                    warning  = counter above 0
                                    critical = counter at threshold
                                    unknown  = guest never reported
                                               a good start
                                           |
                                           v
                                  Alert via webhook / JSON / table
```

No guest agent is needed. The monitoring is completely non-intrusive.

## Hookscript: Identity and Boot Health at Every Start

### Installation

```bash
# On the Proxmox host:
cp lamboot-hookscript.pl /var/lib/vz/snippets/     # from LamBoot's repository, tools/
chmod +x /var/lib/vz/snippets/lamboot-hookscript.pl

# For each VM, with the VM stopped:
sudo lamboot-pve-setup setup 201
```

### What It Does

| Phase | Action |
|-------|--------|
| **pre-start** | Writes the VM's identity to `/var/lib/lamboot/<VMID>.json`, which QEMU passes to LamBoot. Reads the previous boot's health and logs a warning after a crash loop. |
| **post-start** | Logs the start. |
| **post-stop** | Reads the boot's health with the monitor and appends it to the fleet log. |

It never changes the VM's configuration, and an error in it never keeps a VM from starting. The `args:` line and the hookscript are set once per VM, by `lamboot-pve-setup` or by hand.

### Fleet Log

The hookscript appends health assessments to `/var/log/lamboot/fleet.jsonl` (one line per record). This provides a historical record of boot health across all VMs with the hookscript enabled.

## GUI System Information

When running in a Proxmox VM with VMID configured, the LamBoot boot menu header shows:

- **VM ID** (large text, top right): e.g., `VM 201`
- **Hypervisor**: Auto-detected via CPUID (shows `KVM` for Proxmox)
- **Build info**: Secure Boot state, filesystem driver count

This information is gathered automatically — the VMID from the host's fw_cfg file or SMBIOS strings, the hypervisor from CPUID, and Secure Boot from UEFI variables.

## Deployment Options

### Option A: Guest-Side Install (Recommended)

Use `lamboot-install` inside the guest VM:

```bash
# SSH into the VM
ssh root@vm-hostname

# Run the installer
sudo lamboot-install --with-modules
```

This is the standard approach — the installer handles ESP detection, driver selection, BLS entry generation, and systemd integration automatically.

### Option B: Host-Side Deploy via qemu-nbd

For a VM that can't boot, to put a working loader in place:

```bash
# On the Proxmox host:
qm stop VMID
lvchange -ay pve/vm-VMID-disk-N
qemu-nbd --connect=/dev/nbd0 -f raw /dev/pve/vm-VMID-disk-N
mount /dev/nbd0p1 /tmp/esp

# Replace the loader
cp lambootx64.efi /tmp/esp/EFI/LamBoot/       # the file the VM's boot entry starts

umount /tmp/esp
qemu-nbd -d /dev/nbd0
qm start VMID
```

This bypasses the installer. Under Secure Boot use the signed file, and put it at the name shim starts (`grubx64.efi` beside LamBoot's `shimx64.efi`) as well. Run `sudo lamboot-install --update` in the guest once it's up.

### Option C: Offline Repair

If a VM won't boot, use `lamboot-repair` from the host:

```bash
sudo lamboot-repair --offline /dev/pve/vm-VMID-disk-N
```

See [LamBoot Tools](LAMBOOT-TOOLS-OVERVIEW.md) for details.

## Troubleshooting

### LamBoot doesn't appear in boot menu

```bash
# Check if UEFI entry exists
efibootmgr -v

# Write it again (from the guest; pick another entry in the firmware's boot menu to get there)
sudo lamboot-install --update --make-default
```

### BLS entries not found

```bash
# Verify entries exist
ls /boot/efi/loader/entries/ /boot/loader/entries/
```

LamBoot reads `/boot` natively (ext4/btrfs/XFS/exFAT/ZFS/FAT) — no EfiFs driver is needed. The [Troubleshooting Guide](TROUBLESHOOTING-GUIDE.md) has the causes of an empty menu.

### VM stuck in CrashLoop

On the Proxmox host:
```bash
lamboot-pve-monitor --vmid 102
```

In the VM's console, pick an entry that works in LamBoot's menu. A good start resets the counter. Don't remove the efidisk to reset it: That also deletes every boot entry and enrolled key.

### Monitor can't read OVMF_VARS

```bash
# Check permissions
ls -la /var/lib/vz/images/100/

# pvesm path may need root access
sudo lamboot-pve-monitor --vmid 100
```

---

## See Also

- [User Guide](USER-GUIDE.md) — general LamBoot usage
- [Configuration Guide](CONFIGURATION-GUIDE.md) — policy.toml, SMBIOS OEM strings
- [Troubleshooting Guide](TROUBLESHOOTING-GUIDE.md) — comprehensive problem solving
- [LamBoot Tools](LAMBOOT-TOOLS-OVERVIEW.md) — diagnostic and repair toolkit
- [Security Guide](SECURITY-GUIDE.md) — TPM, Secure Boot, crash loop details
