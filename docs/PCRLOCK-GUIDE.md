# Sealing a disk to LamBoot with systemd-pcrlock

systemd-pcrlock predicts the TPM's PCR values for future boots from component files and stores the prediction as a policy in the TPM. Without component files for LamBoot's measurements it drops PCRs 4, 5 and 12 from every policy. `lamboot-pcrlock` writes those files, so a policy can cover the loader, the boot entry and the command line.

## What you get

`lamboot-install` installs `/usr/local/bin/lamboot-pcrlock` and runs `lamboot-pcrlock generate` after a successful install or update. It writes under `/var/lib/pcrlock.d`:

- `610-lamboot-loader.pcrlock.d` for the LamBoot image, after shim where shim starts it (PCR 4),
- `620-lamboot-kernel.pcrlock.d` for each entry's kernel (PCR 4),
- `645-lamboot-loader-conf.pcrlock.d` for `\loader\loader.conf` when there is one (PCR 5),
- `650-lamboot-policy.pcrlock.d` and `655-lamboot-manifest.pcrlock.d` when policy.toml and the module manifest exist (PCR 5),
- `660-lamboot-entry.pcrlock.d` for each entry's text (PCR 5),
- `670-lamboot-cmdline.pcrlock.d` for each entry's command line (PCR 12).

It never creates a policy, never touches TPM NV state without one, and never enrolls anything into LUKS. Without systemd-pcrlock (systemd 255 or newer) it skips with a message.

## Requirements

- Put `systemd.tpm2_measured_os=1` on the kernel command line (in `/etc/kernel/cmdline` so the kernel hook copies it into new entries). On systemd 261 and later the initrd measurements pcrlock expects only run with it, and without them pcrlock drops every PCR.
- Keep at most two entries on systemd before 263 (see below).

## Sealing

```
systemd-pcrlock lock-firmware-code
systemd-pcrlock lock-secureboot-policy
systemd-pcrlock lock-secureboot-authority
systemd-pcrlock lock-gpt
lamboot-pcrlock generate
systemd-pcrlock make-policy --pcr=0 --pcr=2 --pcr=4 --pcr=5 --pcr=7 --pcr=12
lamboot-pcrlock status
systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock=/var/lib/systemd/pcrlock.json /dev/DEVICE
```

`status` should end with "The policy covers PCRs 4, 5 and 12." If `make-policy` reports PCR 4, 5 or 12 dropped, `systemd-pcrlock log --pcr=4 --pcr=5 --pcr=12` shows which event no component matched.

## At a kernel update

The kernel hook (`lamboot-kernel-hook`, called by the apt, kernel-install and pacman paths) writes the new entry, or leaves that to the system where it does so itself, and then runs `lamboot-pcrlock add` or `remove`, which refreshes the policy if one exists. Reboot afterwards and the keyslot still unseals. A failure in this step prints a warning and never fails the kernel install; re-run `lamboot-pcrlock generate`.

What the running system measured stays described until the next boot, beside what replaces it (`*.booted.pcrlock`), so the policy still matches the current boot's log. That holds for the entry, the kernel, policy.toml, `loader.conf` and LamBoot itself. `lamboot-install --update` refreshes an existing policy too. An entry you remove by hand, or edit, needs `lamboot-pcrlock add ENTRY` (or `generate`) before the next reboot, or the keyslot won't unseal. Changing an entry, policy.toml, the kernel or LamBoot's image without that step is what the policy is there to catch.

## Limits

systemd before 263 builds a policy from at most eight alternatives per PCR, and the firmware's components use a factor of four on PCR 5, so two entries fit, and fewer while a variant of the running boot is kept. `lamboot-pcrlock` describes the running entry and the newest others by version, and names any it leaves out; a left-out entry doesn't unseal. Once there's a policy, that's a warning, also at kernel updates. `LAMBOOT_PCRLOCK_MAX_VARIANTS` overrides the budget.

Unified Kernel Images, from their files or from `uki` entries, are described for PCR 4 and 12. Without Secure Boot PCR 4 takes the image and then the kernel inside it; `lamboot-pcrlock` reads that from the image's `.linux` section, which needs python3. PCR 11 is the stub's: Describe it with `systemd-pcrlock lock-uki` or seal it with signed PCR policies.

Under Secure Boot each kernel or UKI goes into PCR 4 twice, once by LamBoot and once by what verifies it, and `lamboot-pcrlock` describes both. Run `lamboot-pcrlock generate` and `systemd-pcrlock make-policy` again after turning Secure Boot on or off. This is tested with a key in the firmware's `db`, and with shim and a Machine Owner Key on Fedora 44 (shim 16.1, systemd 259, a virtual TPM): A sealed volume unlocked after a restart, after another kernel was removed, after a kernel update and after a LamBoot update, and stayed locked with a changed command line.

A filesystem driver loaded from `EFI/LamBoot/drivers` is measured by the firmware into PCR 2: `systemd-pcrlock lock-firmware-code` covers it when run after a start that loaded it, so run it again after adding, replacing or removing a driver. Under shim the driver goes into PCR 4 instead, which isn't described, and pcrlock then leaves PCR 4 out. This hasn't been checked with `make-policy` on a machine that loads a driver.

LamBoot measures SMBIOS into PCR 1 as systemd-boot 261 does. `lamboot-pcrlock` doesn't describe PCR 1; `systemd-pcrlock lock-firmware-config` records it with the firmware's own events there.

Not described: what a stub measures of add-ons, credentials and extensions, or LamBoot of a `.conf` entry's `extra` files (PCR 12 and 13).

LamBoot passes a UKI no command line of its own unless it has one: A line you edited in the menu, a `.conf` entry's `options`, or the `@N` that picks a profile. PCR 12 of a UKI start is therefore what it is under systemd-boot. When something is passed, LamBoot measures it into PCR 12 as systemd-boot does, and the stub measures what it takes of it. LamBoot 0.17 and earlier builds passed every UKI its own `.cmdline`, which the stub measured into PCR 12 without Secure Boot. If you sealed a secret against PCR 12 on such a machine, seal it once more after this update.

## Updating from 0.17

LamBoot 0.18 measures some things differently (see the CHANGELOG). `lamboot-install --update` and the package upgrade run `lamboot-pcrlock generate`, which refreshes an existing policy for the new form and keeps the old one for the running boot. If a PCR can't be kept, a warning names it, and the first `lamboot-pcrlock generate` after a restart takes it back. Reboot once, then run `lamboot-pcrlock generate` again to drop the old form. If you bound a disk to PCR 1, 4, 5 or 12 by value and not through pcrlock, keep a recovery key ready and enroll again after the first boot.

## Removing

`lamboot-install --remove` runs `lamboot-pcrlock clean`, which removes only the files listed in `/var/lib/pcrlock.d/lamboot-pcrlock.manifest`. Run `systemd-pcrlock make-policy` afterwards to refresh the policy.
