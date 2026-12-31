# Ubuntu with `/boot` on btrfs, XFS, ZFS or LVM

Ubuntu 26.04 doesn't let you upgrade to 26.10 if `/boot` isn't on a plain ext4
partition. This guide says why, and how to upgrade with LamBoot as the boot
loader. It's for UEFI machines.

## What Ubuntu does

Ubuntu plans to take most filesystem code out of its signed GRUB in a release
after 26.10; the upgrade tool's own notes name 27.04. GRUB 26.10 still reads
these layouts. But since December 2026 the upgrade from 26.04 stops for anyone
who would be stuck later:

```
Sorry, cannot upgrade this system to 26.10
The system's /boot configuration is unsupported in the next release for the
following reasons: Unsupported boot configuration:
- Unsupported boot filesystem: btrfs
```

It accepts `/boot` on ext2, ext3 or ext4, on a disk, a partition or a software
RAID1. It refuses btrfs, XFS, ZFS, LVM and encryption, with Secure Boot on or
off. To see what yours is:

```bash
findmnt -T /boot -o SOURCE,FSTYPE
```

## Your choices

| Choice | Good for |
|---|---|
| **Stay on 26.04** | It's a long-term release. Nothing is broken, and nothing has to be done now |
| **Move `/boot` to an ext4 partition** | What Ubuntu's check accepts, if you have about 2 GB to spare for a partition. You keep Ubuntu's GRUB. A btrfs snapshot then no longer holds the kernels |
| **Start Ubuntu with LamBoot** | You keep your disk as it is. LamBoot reads `/boot` itself, so what GRUB can read no longer decides whether the system starts |

The third is the rest of this guide. **Ubuntu doesn't support it:** You step
around a check that Ubuntu put there on purpose. LamBoot covers the starting,
not the rest of the upgrade.

## Which layouts LamBoot starts

| `/boot` is | Starts with LamBoot | Notes |
|---|---|---|
| On btrfs, inside the root or a subvolume of it (`@`) | Yes | Also the layout of Kubuntu's btrfs option |
| On XFS | Yes | |
| On an LVM volume, linear or RAID1 | Yes | The volume holding the root, with `/boot` inside it. A `/boot` volume of its own only under one of the names [LamBoot looks for](../README.md#filesystem-reading) |
| In a ZFS pool (`bpool`) | Yes, unencrypted | Single disk, mirror or RAIDZ1 |
| On software RAID | RAID1 | The same on Ubuntu, on ext4 |
| Inside LUKS or ZFS encryption | No | |

For an encrypted `/boot`, move `/boot` out of the encryption or stay on 26.04.
The other limits are in
[Troubleshooting](TROUBLESHOOTING-GUIDE.md#lamboot-install-says-lamboot-cant-read-the-kernels);
`lamboot-install` checks them and says so before it makes itself the default.

## Upgrade with LamBoot

**1. Make a backup** you can restore from another machine or a USB stick. A
snapshot on the same disk helps if the upgrade goes wrong, not if the disk does.

**2. Install LamBoot** as the [Quickstart](../QUICKSTART.md) shows. With Secure
Boot on, use `--signed` and enroll the certificate at the next start
([walkthrough](MOK-ENROLLMENT-GUIDE.md)).

**3. Restart, and check that LamBoot started the system.** Don't go on before
this works:

```bash
sudo cat /sys/firmware/efi/efivars/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | tr -d '\0'; echo
```

It has to say `LamBoot` and a version.

**4. Bring 26.04 up to date** and restart if it asks for it:

```bash
sudo apt update && sudo apt full-upgrade
```

**5. Move GRUB's configuration aside and upgrade.** The check looks only at
systems that have this file:

```bash
sudo mv /boot/grub/grub.cfg /boot/grub/grub.cfg.before-upgrade
sudo do-release-upgrade
```

If no new release is offered, set `Prompt=normal` in
`/etc/update-manager/release-upgrades`: 26.10 isn't a long-term release.

**If you stop the upgrade, or it stops by itself,** put GRUB's configuration
back before you restart. Without it, Ubuntu's GRUB shows only a prompt:

```bash
sudo update-grub
```

**6. Before you restart, look at the entries.** There has to be one for the new
kernel, and LamBoot has to be first in the boot order:

```bash
ls /boot/efi/loader/entries
efibootmgr
```

**7. Restart.** `uname -r` shows the new kernel.

## After the upgrade

- **Kernel updates** need nothing from you. LamBoot's kernel hook writes the
  entry for a new kernel and removes the entry of one that's gone.
- **GRUB stays installed,** since `shim-signed` needs its packages. The upgrade
  writes `grub.cfg` again, and `Ubuntu` in the firmware's boot menu still starts
  the system in 26.10. When Ubuntu takes the filesystem out of GRUB, that entry
  stops working. LamBoot's doesn't depend on it.
- **Later upgrades** may have another check. We can't promise that this way
  works from 26.10 to 27.04, which isn't released yet.
- You can delete `/boot/grub/grub.cfg.before-upgrade`.

## Go back to GRUB

While GRUB can still read your `/boot`:

```bash
sudo update-grub
sudo lamboot-install --remove
```

That restores the boot order from before LamBoot. If a system doesn't start,
choose `Ubuntu` in the firmware's boot menu.

## What was tested

On 2026-12-28, in a virtual machine with UEFI, with Secure Boot off and a
development build of LamBoot 0.18:

| Layout | Tested |
|---|---|
| btrfs, root in `@` | Everything in this guide: The refusal, the upgrade from 26.04.1 to 26.10, the restart, a kernel update after it, and one start through Ubuntu's GRUB |
| XFS root; ext4 root on LVM; ZFS `bpool` for `/boot` | Ubuntu 26.10 moved onto the layout, LamBoot installed there, started, a kernel update, started again |

Not tested: the upgrade itself on XFS, LVM and ZFS, a desktop installation, and
this upgrade with Secure Boot on.
