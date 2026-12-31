# LamBoot Tools: The Companion Toolkit

**Toolkit version this describes:** 0.10.1
**Updated:** 2026-12-30

---

## Overview

lamboot-tools is a separate set of command-line tools for the UEFI boot chain:
Diagnosis, repair, backup, boot entries, the EFI system partition, BIOS to UEFI
conversion, Unified Kernel Images and Secure Boot keys. It works with GRUB,
systemd-boot, rEFInd, Limine or no boot manager at all. LamBoot doesn't need it,
and it doesn't need LamBoot.

This page says which tool to reach for. The tools' own documentation is in the
[`lamboot-tools`](https://github.com/lamco-admin/lamboot-tools) repository and at
[lamco.ai](https://lamco.ai/products/lamboot-tools/); `<tool> --help` and the
manual pages have every option.

---

## Packages

| Package | Contents |
|---|---|
| `lamboot-tools` | `lamboot-diagnose`, `lamboot-doctor`, `lamboot-repair`, `lamboot-backup`, `lamboot-nvram`, `lamboot-esp`, `lamboot-migrate`, `lamboot-uki-build`, `lamboot-signing-keys`, `lamboot-inspect` and `lamboot-toolkit` |
| `lamboot-migrate` | `lamboot-migrate` alone, for a BIOS to UEFI conversion without the rest |
| `lamboot-toolkit-pve` | For a Proxmox VE host: `lamboot-pve-setup`, `lamboot-pve-fleet`, `lamboot-pve-migrate`, `lamboot-pve-monitor` and `lamboot-pve-ovmf-vars` |

There are packages for Debian and Ubuntu (apt.lamco.ai), Fedora, openSUSE and
AlmaLinux, and Arch Linux; the website's Install page has the repositories. From
a release tarball, `sudo make install` installs the tools and `sudo make
install-pve` the Proxmox ones.

After an installation on a terminal, `lamboot-install` offers the toolkit
(`--install-toolkit` and `--no-install-toolkit` answer in advance).

---

## When to use which tool

| Situation | Command |
|---|---|
| Something is wrong with the boot, or might be | `sudo lamboot-diagnose` (changes nothing) |
| Go through the fixes one by one | `sudo lamboot-doctor` |
| Keep the boot configuration before a change | `sudo lamboot-backup save` |
| Repair boot entries, the fallback loader, `fstab` or the ESP | `sudo lamboot-repair preview`, then `sudo lamboot-repair` |
| A VM won't boot: repair it from the Proxmox host | `sudo lamboot-repair --offline /dev/pve/vm-VMID-disk-N` |
| Clear out dead firmware entries | `sudo lamboot-nvram inventory`, then `clean` |
| See what's on the ESP, check it, clean it | `sudo lamboot-esp inventory`, `check`, `clean` |
| Convert a BIOS installation to UEFI | `sudo lamboot-migrate preflight`, then `to-uefi`; `rollback` undoes it |
| Replace GRUB with LamBoot | `sudo lamboot-migrate to-lamboot --remove-grub` |
| Build, sign and install Unified Kernel Images | `sudo lamboot-migrate to-uki`, or `lamboot-uki-build` for the single steps |
| Make, enroll, rotate and use your own Secure Boot keys | `lamboot-signing-keys` |
| Read LamBoot's logs and reports | `sudo lamboot-inspect summary` ([its guide](LAMBOOT-INSPECT.md)) |
| Set up a Proxmox VM so that LamBoot knows its VMID | `sudo lamboot-pve-setup setup VMID` |
| The same for a whole node | `sudo lamboot-pve-fleet setup --all` |
| Watch the boot health of a node's VMs | `sudo lamboot-pve-monitor` |
| Put LamBoot's certificate into a VM's firmware | `lamboot-pve-ovmf-vars` ([guide](OVMF-VARS-PROXMOX.md)) |

`lamboot-toolkit status` shows what's installed, and `lamboot-toolkit explain ID`
what a finding means and how to fix it.

---

## Good to know

- **Exit codes:** A scan exits 0 when it found nothing or only warnings, and 2
  when it found an error. `--fail-on LEVEL` changes that limit. `--json` prints
  the same envelope from every tool.
- **Before a change** the tools take a backup and refuse to go on when it can't
  be written. `--dry-run` shows the plan.
- **GRUB's removal** with `--remove-grub` happens at the first boot where LamBoot
  has proved itself, not at once.
- **Two copies of `lamboot-inspect`:** LamBoot's packages ship it as well. The two
  install together, and the newer one is the one on `PATH`.
- **On a Proxmox host**, `lamboot-pve-setup` attaches LamBoot's hookscript, which
  has to be version 0.8.5 or later. `lamboot-pve-setup doctor-hookscript` checks
  it. What the setup consists of is in the
  [Guest-Integration Layer](PROXMOX-GUEST-INTEGRATION-LAYER.md) document.

---

## See Also

- [User Guide](USER-GUIDE.md): LamBoot bootloader usage
- [Troubleshooting Guide](TROUBLESHOOTING-GUIDE.md): common problems and recovery
- [Install Reference](INSTALL-REFERENCE.md): `lamboot-install`
- [Proxmox Guide](PROXMOX-GUIDE.md): LamBoot in Proxmox VMs
