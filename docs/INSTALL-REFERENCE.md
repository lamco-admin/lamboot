# lamboot-install Command Reference

**Applies to:** lamboot-install as shipped with LamBoot v0.18.0
**Installer protocol:** v1 (see `--protocol-version`, `--capabilities`)

`lamboot-install` installs, updates, or removes the LamBoot UEFI
bootloader on the local system, or stages it into a target root for a
distro installer. It is a single bash script (bash 4.0+) and is the
only supported way to put LamBoot onto an ESP — it owns the ESP file
layout, the UEFI boot entry, BLS-entry generation, the Secure Boot
shim chain, and the systemd integration. (Since v0.16.3 the bootloader
also self-installs its own `Boot####` NVRAM entry from the firmware
environment as an OS-independent fallback — see `[boot-entry]
self_install` in the [Configuration Guide](CONFIGURATION-GUIDE.md) — so a
firmware-visible LamBoot entry no longer depends solely on the
installer's NVRAM write.)

This document is the authoritative reference for the command-line
surface. For task walkthroughs see the [User Guide](USER-GUIDE.md) and
[Secure Boot Deployment Guide](SECURE-BOOT-DEPLOYMENT.md); for the
machine-readable contract consumed by distro installers see
`--capabilities`.

---

## Synopsis

```
lamboot-install [OPTIONS]
```

There is no positional command. The operation is selected by flags:

| Operation | Selector | Notes |
|---|---|---|
| Install (default) | *(no operation flag)* | Fresh install or re-install |
| Update | `--update` | Preserve config; refresh binary + entries |
| Package upgrade | `--package-upgrade` | What a package's upgrade script calls; see "Updates from a package upgrade" |
| Remove | `--remove` | Reads the install manifest |
| Refresh (hook) | `--refresh` | BLS regen only; called by kernel hooks |
| Repair BLS | `--repair-bls` | Force-rebuild ESP BLS entries |

`--capabilities`, `--protocol-version`, `--version`, and `--help` are
informational short-circuits: they print and exit without touching the
system.

---

## Quick reference — all options

Grouped by purpose. Every long option the parser accepts is listed.

### Operation selectors

| Flag | Effect |
|---|---|
| *(none)* | Install (or re-install) LamBoot |
| `--update` | Update an existing install, with the options it was installed with; preserve `policy.toml`; skip unchanged files (exit `3` if nothing changed). Installs nothing where there's no LamBoot (exit `7`) |
| `--package-upgrade` | Update LamBoot where this system installed it; always exits `0` |
| `--remove` | Remove LamBoot using `.install-manifest`. Deletes every UEFI entry labelled LamBoot, restores the BootOrder recorded at install (leaving out entries deleted since and keeping entries created since), removes the services, hooks, the first-boot unit and its state, the entries LamBoot's installer and kernel hook wrote (any version's), the Timeshift restore hook, and the `layout=bls` line the installer added, and withdraws a pending MOK import that holds only LamBoot's certificate. It warns when no other boot loader for Linux is left |
| `--refresh` | Hook-callback mode: ensure every `/boot/vmlinuz-*` has an ESP BLS entry, then exit. **Additive** — never modifies existing entries. Not for direct operator use |
| `--repair-bls` | Repair LamBoot's entries (see [Boot entry repair](#boot-entry-repair)), then force-rebuild ESP BLS entries: re-derive cmdline, overwrite all, prune removed kernels. Implies `--proxmox-host` + `--refresh` |
| `--refresh-shim` | Hook-callback mode (0.17.0): copy the distribution's shim over LamBoot's copy when it has changed, after the firmware db check, then exit. Changes nothing else. Not for direct operator use; see [Shim refresh](#shim-refresh) |

### Target / ESP

| Flag | Effect |
|---|---|
| `--esp PATH` | Override ESP auto-detection with an explicit mount point |
| `--force-foreign-esp` | Write to a FAT partition that isn't typed as an EFI System Partition, for removable media or another machine's disk. `--force` alone doesn't allow it |
| `--root PATH` | Operate against a chroot/target root (distro-installer use). NVRAM ops defer to first boot; `--fallback` auto-enables (see below). `--root=PATH` also accepted |

### Boot entry / default

| Flag | Effect |
|---|---|
| `--set-default` / `--make-default` | Make LamBoot the default (first in `BootOrder`). This is already the install default; retained for explicit scripts |
| `--no-make-default` | Do **not** promote LamBoot. Prior default stays first; LamBoot is appended **last** in `BootOrder`. No BootOrder guard is installed, and an `--update` with this flag removes an earlier one. The choice is recorded in `/etc/lamboot/no-make-default`, so later updates, including the ones kernel hooks run, keep it until `--make-default` |
| `--no-efi-entry` | Do not create a UEFI boot entry (file copy only) |
| `--kernel-cmdline LINE` | The command line for the boot entries, instead of the target's `/etc/kernel/cmdline` or mounts. `root=` is added from the target when `LINE` has none |
| `--fallback` | Also install at `\EFI\BOOT\BOOT{X64,AA64}.EFI` (removable-media path). Auto-enabled under `--root` |
| `--no-fallback` | Suppress the `--root` fallback auto-enable. Resulting install has no firmware-visible path on first boot unless arranged externally |
| `--replace` | Replace an existing bootloader (backup + make-default). Implies `--set-default` |

### Secure Boot

| Flag | Effect |
|---|---|
| `--signed` | Deploy the pre-signed binary. From 0.17.1 it's chosen without the flag when Secure Boot is on and the tree has a signed binary (`--force` keeps the unsigned one; under `--root` the installer passes it) |
| `--no-shim` | Skip shim-chain setup even when SB is on. **Requires a firmware-DB-signed kernel** — pair with `--kernel-firmware-db-signed`. Stock MOK-chained distro kernels will fail to load under LamBoot without shim |
| `--no-mok` | Skip the MOK-enrollment prompt. Shim is still deployed; trust relies on a pre-enrolled MokList |
| `--kernel-firmware-db-signed` | Assert the kernel is signed by a cert in firmware DB. Unblocks `--no-shim` under SB. Rare |

### Filesystem drivers

| Flag | Effect |
|---|---|
| `--with-drivers-legacy=MODE` | Legacy UEFI FS-driver install policy. Release packages ship no filesystem drivers from 0.17.0 on, so this only acts on a driver present in the source tree; for a `/boot` LamBoot can't read itself (f2fs, ntfs, iso9660), put the driver in the ESP's `EFI/LamBoot/drivers/` and the installer keeps it. `auto` (default): consider a driver only for a `/boot` filesystem LamBoot does **not** natively cover. ext2/3/4, btrfs, XFS, ZFS and exFAT are read by native in-binary backends, and a driver for one of them is skipped at boot (loading it would shadow the native reader). `all`: install every applicable driver (v0.8.3 behavior). `none`: install no drivers |
| `--with-drivers` | Alias for `--with-drivers-legacy=all` |
| `--with-modules` | Install diagnostic modules to `EFI/LamBoot/modules/` |

> On `--update` in `auto` mode, the installer **prunes** every driver
> on the ESP whose filesystem LamBoot reads natively (`ext{2,3,4}_*`,
> `btrfs_*`, and `xfs_*`/`zfs_*` when the binary has those readers).
> They're never loaded at boot, and loading any UEFI FS driver makes
> shim 15.8 uninstall ShimLock. Once no driver is left it also removes
> the license files earlier releases installed beside them. A driver
> for a filesystem LamBoot can't read (f2fs, ntfs, iso9660) stays, and
> one an earlier release installed stays in the install manifest so
> `--remove` still cleans it up. Use `--with-drivers-legacy=all` on
> update to skip the pruning.

### Removal modifiers

| Flag | Effect |
|---|---|
| `--keep-entries` | With `--remove`: keep generated BLS entries, the kernel hook's included |
| `--keep-logs` | With `--remove`: keep `boot.log` / `boot.json` / `audit.log` / `error.json` forensic data under `reports/`, and `/var/log/lamboot-first-boot.log` |

`--remove` takes back everything the installer and its hooks wrote. From
0.17.0 that includes LamBoot's own EFI variables (boot state, crash counter
and the rest, all under LamBoot's vendor GUID), the trust-log rotation tool,
and copies of `lamboot-install` that an earlier hand install left under
`/usr/local`. Variables LamBoot shares with other software (the Boot Loader
Interface ones, `ShimRetainProtocol`) are left alone. Files in `EFI/LamBoot`
that the installer didn't put there are left and named in a warning.

An enrolled signing key (MOK) stays, because taking it off needs a restart and
an answer in MokManager. `--remove` says so and prints the command.

### Firmware that Linux can't add a boot entry to

With U-Boot, and any firmware whose EFI variables are read-only under Linux, an
installation without these flags is refused before anything is written:

```bash
sudo lamboot-install --fallback --no-efi-entry
```

Add `--replace-fallback` when another loader is at `\EFI\BOOT` already, as the
message says. `--remove` puts that one back. A good start is reported there
with a file, `EFI/LamBoot/reports/good-start`, which LamBoot deletes at the next
start. That needs the ESP at `/boot/efi`, `/efi` or `/boot`.

### Proxmox VE host modes

See [Proxmox host install](#proxmox-ve-host-install) below for the path
framework.

| Flag | Effect |
|---|---|
| `--proxmox-host` | Coexist install (PATH C). LamBoot deploys alongside Proxmox shim+GRUB; a chainload menuentry is added to `/etc/grub.d/40_custom`; GRUB stays default, and `--make-default` is refused. No BLS generation, no kernel hooks, no NVRAM displacement |
| `--replace-grub` | PATH A subset. Adds BLS-entry generation + `/etc/kernel/cmdline` derivation from `/etc/default/grub` + the `00-lamboot-cmdline-sync` kernel hook. GRUB stays the default unless `--make-default` is given too. Implies `--proxmox-host` |

### Installer protocol (v1) — for distro installers

| Flag | Effect |
|---|---|
| `--protocol-version` | Print the protocol version integer and exit |
| `--capabilities` | Print the capability JSON (filesystems, signing modes, SB, flags, exit codes) and exit. Pure read; no privileged ops |
| `--json` | Emit structured JSON events on stdout instead of human text |
| `--no-prompt` | Non-interactive: never prompt; exit with a documented code where input would be required |
| `--mok-password-stdin` | Read the MOK enrollment password from the first line of standard input, so an unattended install can stage the enrollment (from 0.17.1; ignored under `--root`) |
| `--capcheck-json PATH` | Consume a `lamboot-capcheck` audit JSON (schema v1) for install hints (driver selection, SB setup, warnings). No subprocess call; capcheck is not a runtime dependency. Does not override explicit flags. `--capcheck-json=PATH` also accepted |

### Toolkit recommendation

| Flag | Effect |
|---|---|
| `--install-toolkit` | Print lamboot-tools install guidance at the end (non-interactive) |
| `--no-install-toolkit` | Suppress the recommendation. (Default: prompt `[y/N]` on a TTY; skip otherwise) |

### Output / safety / info

| Flag | Effect |
|---|---|
| `--dry-run` | Show what would happen without doing it |
| `--force` | Skip safety checks |
| `--allow-downgrade` | Replace a newer installed LamBoot with this older release. Without it, a `lamboot-install` older than the installed loader refuses before writing anything and exits `4`. The installed version is read from the `LAMBOOT_VERSION=` marker in the loader image on the ESP, and from the manifest's `# Version:` line only when the loader has no marker. The new version is the marker in the loader being installed, or the installer's own when that has none. `--force` allows it too |
| `--no-bls` | Do not generate BLS entries (use existing ones) |
| `--allow-bios-boot` | Install on a BIOS-booted system, for a disk that will boot through UEFI. Lifts only that refusal |
| `--quiet` | Minimal output (mutually exclusive with `--verbose`) |
| `--verbose` | Detailed output |
| `--version` | Print `lamboot-install <version>` and exit |
| `--help`, `-h` | Print usage and exit |

---

## Updates from a package upgrade

Upgrading the LamBoot package updates LamBoot on the ESP by running
`lamboot-install --package-upgrade`. It acts only when all of this is true:

- `/etc/lamboot/no-update-on-upgrade` doesn't exist.
- This is the running system: Not a chroot, container, image build or
  transaction.
- The ESP is mounted, and this system installed the LamBoot on it.

It keeps the options the installation was made with, leaves `BootOrder` as it
is, and creates no boot entry where there never was one. A boot entry that has
vanished is written again at the end of `BootOrder`. A failure is one warning
with the command to run, and the upgrade goes on.

On image-based systems (openSUSE MicroOS and Aeon, Fedora Atomic) the package
can't write the ESP. To update at the next boot:

```sh
sudo systemctl enable lamboot-update.service
```

On Fedora Atomic, layer the package with `rpm-ostree install`, restart, and run
`sudo lamboot-install`. Its services go to `/etc`, since `/usr` is read-only.
LamBoot lists the boot entries ostree writes. If you roll back to a system from
before LamBoot was installed and update from there, run
`sudo lamboot-install --update` once: That system's `/etc` has none of them.

**Signed loaders.** A signed loader is never replaced by an unsigned one. Where
sbctl's file database names the loader (`sbctl sign -s`), the new loader is
signed with sbctl first and then put in place; when signing fails, the old one
stays. A loader signed with another key stays too, and
`lamboot-install --update --force` replaces it.

## Mutual exclusions

The parser rejects these combinations with a fatal error:

- `--remove` with `--fallback`
- `--remove` with `--update`
- `--quiet` with `--verbose`
- `--refresh` with any of `--remove`, `--update`, `--replace`

`--remove` silently disables `--set-default` (promoting a removed
loader is meaningless). The Proxmox-host modes adjust defaults
automatically (see below).

---

## Exit codes

The installer-protocol v1 vocabulary. Codes 0–3 retain their
historical meaning; 4–7 were added for installer integration.

| Code | Name | Meaning |
|---|---|---|
| 0 | `EXIT_OK` | Success |
| 1 | `EXIT_ERROR` | Fatal error — installation failed |
| 2 | `EXIT_PARTIAL` | Partial success — some steps completed, some failed (e.g. deferred NVRAM under `--root`) |
| 3 | `EXIT_NOOP` | Nothing to do — already up to date (`--update` only: no file on the ESP or under the root, and no boot entry, changed, and no step failed). The pacman hook and the openSUSE scripts report it as success |
| 4 | `EXIT_UNSAFE` | Refused on safety grounds; `--force` may override |
| 5 | `EXIT_ABORT` | Operator declined a prompt |
| 6 | `EXIT_NOT_APPLICABLE` | Operation does not apply to this system |
| 7 | `EXIT_PREREQUISITE_MISSING` | A required tool (e.g. efibootmgr) is absent, or an unattended update was refused because shim doesn't trust LamBoot's certificate yet (see "Unattended runs under Secure Boot") |
| 8 | `EXIT_BUSY` | Another `lamboot-install` is writing to the ESP (it holds the lock file `lamboot-install.lock` in `/run/lock`, under `--root` if given). Nothing was written; run again when it finishes |
| 9 | `EXIT_KERNELS_UNREADABLE` | LamBoot can't read the kernels in `/boot` (inside LUKS, on software RAID other than RAID1, an unsupported filesystem or volume layout) and no readable copy exists. Nothing was written. See [Kernels LamBoot can't read](TROUBLESHOOTING-GUIDE.md#lamboot-install-says-lamboot-cant-read-the-kernels) |

---

## Installation phases

A standard install runs these phases in order. Proxmox-host and
`--root` modes insert or skip phases as noted.

With `--root`, the entries' `root=` comes from what's mounted at `PATH`. With
nothing mounted there, as in an image build from a directory tree, it comes from
the target's `/etc/kernel/cmdline`, its `/etc/fstab` or `--kernel-cmdline`, and
never from the machine that runs the install. With none of these the run stops
with exit 4 before anything is written.

| Phase | Name | What it does |
|---|---|---|
| 1 | Detect environment | Arch, ESP mount, distro, existing install, ESP detection; warn when the ESP parent disk differs from the OS root disk under a hypervisor (v0.16.2) — on Proxmox/QEMU OVMF a named NVRAM entry on a non-boot-indexed disk is pruned on reboot; the warning names the actionable `qm set --boot` (or `--fallback`) fix and emits an `esp_on_separate_disk` trust event |
| 2 | Assess drivers | Determine whether a legacy FS driver is needed for `/boot` |
| 3 | Discover entries | Inventory existing BLS entries + installed kernels in `/boot` |
| 3a | Check the kernels can be read | From what's mounted at `/boot` and the layers under it; exit 9 before anything is written when nothing could start |
| 3b | Backup & migrate | Back up a prior bootloader / migrate state when relevant |
| 4 | Install files | Deploy binary (canonical name; signed variant under `--signed`), any driver in the source tree, modules, `policy.toml` (an edited one stays, with `policy.toml.new` beside it). Atomic writes; tracked in `.install-manifest` |
| 4b | Proxmox GRUB integration | *(Proxmox-host)* add the `40_custom` chainload menuentry; write `/etc/kernel/cmdline` on PATH A |
| 4c | Chroot initramfs fixup | *(`--root` on mkinitcpio distros)* add `lvm2` / `sd-encrypt` HOOKS as needed, regenerate initramfs |
| 5 | Generate BLS | Write per-kernel BLS `.conf` to the ESP `loader/entries/`; gap-fill only what is missing. Entries an older LamBoot kernel hook wrote without a `sort-key` (hooks up to v0.11.20) get one, so they no longer sort below older kernels; nothing else in them changes, and their manifest hash is refreshed (0.17.0) |
| 5b | Proxmox BLS backfill | *(PATH A)* retire the legacy root-fs `/boot/loader/entries` scheme |
| 6 | UEFI boot entry | Create the `Boot####` entry; set/preserve `BootOrder` per `--*-default`; deferred to first boot under `--root` |
| 7 | Systemd integration | Install + enable `lamboot-mark-success.service` (which also runs `lamboot-kernel-hook start-check`, see [After a restore](USER-GUIDE.md#btrfs-snapshots)); where Timeshift is installed, `/etc/timeshift/restore-hooks.d/50-lamboot`; install the `90-lamboot.install` kernel-install plugin and Debian/Ubuntu hooks; where LamBoot is the default, install the BootOrder guard: On Debian-family systems the apt hook and debconf `grub2/update_nvram=false`, and wherever systemd is present `lamboot-bootorder-guard.service` (0.17.0, see [BootOrder guard](#bootorder-guard)); where LamBoot's entry starts its shim copy, the shim refresh hook (0.17.0, see [Shim refresh](#shim-refresh)); when SELinux is enabled, `restorecon` the installed files + payload dir so a hand-deployed (through-`/tmp`) install isn't left `user_tmp_t` and blocked from first-boot service exec on enforcing RHEL (v0.16.3; idempotent no-op on rpm/non-SELinux) |
| 7b | Proxmox hooks | *(Proxmox-host)* marker file, observability units, cmdline-sync hook (PATH A) |
| 8 | Verify | Binary present, UEFI entry present, every BLS entry's kernel + initrd resolve, coverage + hook checks |
| 8b | Proxmox drift check | *(Proxmox-host)* compare cmdline against `/etc/default/grub` |
| 9 | Toolkit prompt | Recommend lamboot-tools (TTY prompt / `--install-toolkit` / skip) |

Under Secure Boot, Phase 4 also deploys the shim and places LamBoot at
shim's chainload-target name(s) — `grubx64.efi` plus the shim-embedded
name (e.g. SUSE `grub.efi`).

Before it copies the shim, the installer checks that firmware db holds a
CA the shim is signed by (0.17.0). Since 2026-06-27 Microsoft signs shims
with Microsoft UEFI CA 2023 only, and some distributions' shims carry only
that signature or only the 2011 one, while many machines' db holds only one
of the two CAs. It reads the shim's Authenticode signatures with `openssl`
and db with `mokutil --db`. If db holds none of the shim's CAs, the
installer uses another shim the distribution ships that db does trust
(`/usr/lib/shim/shimx64.efi.signed`, `.signed.latest`, `.signed.previous`,
or a shim in another ESP directory); failing that, it keeps the shim
LamBoot installed before, or, on a machine with none, points the entry
directly at LamBoot. Each of these warns, naming the CA the shim needs and
the CAs db holds, and emits a `shim_not_trusted_by_db` event whose `action`
is `used_alternative`, `kept_previous` or `direct_loader`; the last two
also make the exit partial. Without `openssl` or `mokutil`, when
`mokutil --db` lists nothing, and under `--root` (the live machine's db
needn't be the target's), the check is skipped and the shim is copied as
before.

An entry that points directly at LamBoot boots under Secure Boot only if
firmware db trusts LamBoot's own signature: A cert that's only in MOK counts
for nothing without shim. When `mokutil --db` shows db holds none of the CAs
the installed LamBoot binary is signed by, the installer doesn't make
LamBoot the default or install the BootOrder guard (0.17.0); a new entry
goes last in `BootOrder`. It warns and emits a `lamboot_not_trusted_by_db`
event. `--make-default` still makes LamBoot the default, with a warning.
Nothing is recorded, so a later `--update` asks db again and makes LamBoot
the default once db trusts it. When db trusted the LamBoot binary the run
replaced, the owner signs LamBoot with their own db key (on Arch, sbctl's
pacman hook signs it again after LamBoot's hook has copied the release-signed
binary over it), so LamBoot is made the default as before, with a warning
that the new copy needs signing again. The cases that skip the shim check
skip this one too.

With Secure Boot on and no shim on the ESP, the install is complete when db
trusts LamBoot (or trusted the copy the run replaced, as above), since
that entry is all a machine without shim needs: It exits `0` with no
`secure_boot_no_shim` warning or event (0.17.0). Before, every such run
exited partial, and on Arch, where the pacman hook runs `--update` on every
kernel update, pacman reported LamBoot's hook as failed each time. A LamBoot
db doesn't trust, or a db that can't be read, still gives the warning and a
partial exit.

### Unattended runs under Secure Boot

Enrolling a MOK takes a person twice: `mokutil --import` asks for a password,
and the enrollment is confirmed at the console on the next boot. A run with
`--no-prompt` can do neither. From 0.17.0, where Secure Boot is on, a shim
chain is in use, and LamBoot's signing certificate is neither an enrolled MOK
nor in firmware db:

- **`--update` is refused**, with exit code 7, before LamBoot on the ESP is
  touched. The message gives the `mokutil --import` command. Enroll the
  certificate, then run the update again. Before 0.17.0 the update went
  ahead, and the next boot stopped at shim's "Verification failed" box until
  someone pressed a key. `--no-mok` skips the check.
- **A fresh install goes ahead**, but LamBoot isn't made the default boot
  entry and gets no BootOrder guard, and the exit code is 2 (partial).
  `--make-default` makes it the default anyway. After the enrollment,
  `lamboot-install --update` makes LamBoot the default.

A pending request doesn't count as trust: nothing is trusted until it is
confirmed at MokManager. `--root` installs are unchanged; their first-boot
script does the import on the target.

**An installer can supply the password** (from 0.17.1) with
`--mok-password-stdin`: lamboot-install reads the first line of standard
input as the enrollment password and stages the request with it, without a
terminal. A fresh install then stays the default entry and exits 0, and on the
next boot shim shows the blue MokManager screen, where the key is enrolled
with that password. Calamares passes the password its user chose for the new
account. The password is kept in memory only and never written to a log or a
JSON event. Under `--root` the option is ignored, since the first-boot script
does the import on the target. That script makes up a password, shows it on the
console and to everyone logged in, and asks up to three times if the MokManager
screen is missed. At the start after the enrollment it makes LamBoot the default.

On a fresh install the ESP has no shim yet, because the distribution's GRUB
step, which puts it there, is the step such an installer replaces. From 0.17.1
the installer then takes shim and MokManager from shim-signed's files under
`/usr/lib/shim`.

### MokManager

Shim starts MokManager (`mmx64.efi`, `MokManager.efi` on openSUSE) from its own
directory. LamBoot's entry
starts LamBoot's copy of shim, so from 0.17.0 the installer copies MokManager
beside it and keeps the two together on a shim refresh, so a MOK enrollment
completes from LamBoot's own boot entry. `lamboot-install --update` adds
MokManager to an existing install, including when the update itself is
refused as described above. If shim reports that it can't start MokManager,
see the troubleshooting guide.

### Shim refresh

When LamBoot's entry starts LamBoot's own copy of the distribution's shim
(`\EFI\LamBoot\shimx64.efi`), a shim update replaces the distribution's copy
and leaves LamBoot's at the old version. Once the new shim has run from the
distribution's entry and raised the machine's SBAT level, firmware can
refuse the old one, and LamBoot's entry stops booting. From 0.17.0, wherever
LamBoot's entry starts its shim copy, the installer adds a hook that runs
`lamboot-install --refresh-shim` after the distribution's shim changes:

- **An apt hook** (Debian family).
  `/etc/apt/apt.conf.d/99lamboot-shim-refresh` runs after every dpkg run,
  since `shim-signed`'s postinst updates the shim on the ESP through
  `grub-install` while GRUB is installed. It never fails the apt run.
- **A systemd path unit** (elsewhere). `lamboot-shim-refresh.path` watches
  the distribution's shim the install found on the ESP (`shim-x64` writes
  `\EFI\fedora\shimx64.efi` or `\EFI\redhat\shimx64.efi` directly) and
  starts `lamboot-shim-refresh.service`. Under `--root` it's enabled with
  the `paths.target.wants/` symlink.

`--refresh-shim` copies the distribution's shim over LamBoot's copy only
when the two differ and db trusts the new one, using the same check as an
install (above): It uses another shim the distribution ships that db trusts,
or keeps LamBoot's copy, with the same warning. A shim it turned down is
remembered by hash in `/var/lib/lamboot/shim-refresh.refused`, so the warning
comes once, not after every dpkg run. It updates the shim's row in the
install manifest, which the BootOrder guard checks, and when the new shim
looks for its second stage under another name, it places LamBoot there too.
It changes nothing else, and does nothing when LamBoot has no shim copy.

Both hooks run `/usr/bin/lamboot-install`, where LamBoot's packages put it.
An install from the release tarball without it there installs no hook and
warns; run `lamboot-install --update` after each shim update instead. An
entry that starts LamBoot directly gets no hook, and an `--update` that
finds one removes it. `--remove` removes both hooks and the record.

### BootOrder guard

While GRUB stays installed, every `shim-signed` or `grub-efi-*` upgrade
runs `grub-install` from the package's postinst, and `grub-install` puts
GRUB first in `BootOrder` again. Ubuntu's `grub-install` also copies its
shim over `\EFI\BOOT\BOOTX64.EFI`. Without a countermeasure LamBoot stops
being the default after the next GRUB or shim update. From 0.17.0, when
LamBoot is the default (not `--no-make-default`, `--no-efi-entry` or
Proxmox coexist), the installer sets up three things:

- **debconf `grub2/update_nvram=false`** (Debian family). Debian's grub-efi
  postinst then passes `--no-nvram`. The value it replaces is kept in
  `/etc/lamboot/grub-update-nvram.prior` and restored by `--remove`.
  Ubuntu's `shim-signed` and `grub-efi-amd64-signed` call
  `grub-multi-install`, which never reads this question, so on Ubuntu the
  setting alone doesn't keep LamBoot first (verified on Ubuntu 26.04.1,
  2026-10-15).
- **An apt hook** (Debian family).
  `/etc/apt/apt.conf.d/99lamboot-bootorder-guard` runs
  `/usr/local/bin/lamboot-bootorder-guard` after every dpkg run. It never
  fails the apt run.
- **A boot-time unit** (wherever systemd is present, any distro).
  `lamboot-bootorder-guard.service` runs the same guard once per boot, so a
  takeover outside apt (a manual `grub-install`, `dpkg-reconfigure`, another
  OS, firmware setup) is undone at the next boot. It can't fail the boot.
  Under `--root` it's enabled with the `multi-user.target.wants/` symlink.

The guard does two things, each only when it's safe:

- If the `LamBoot` entry isn't first, it moves it to the front and keeps
  every other entry in its order, but only after checking that the loader
  chain the entry boots is on the ESP and matches the install manifest. It
  never creates or deletes an entry.
- If the install manifest records the fallback loader
  (`\EFI\BOOT\BOOTX64.EFI`, or `BOOTAA64.EFI`), meaning `lamboot-install`
  put it there with `--fallback` or `--root`, and the file no longer matches
  the recorded hash, it restores the file from the LamBoot binary the
  manifest records with that same hash, and checks the result. A fallback
  path LamBoot doesn't own is never touched, and neither is
  `BOOTX64.EFI.lamboot-backup`, the loader that was there before LamBoot.

Nothing on the ESP is touched unless the ESP is mounted. Each change is
logged to the journal (`journalctl -t lamboot-bootorder-guard`) and, from the
apt hook, to apt's output. The settings are in
`/etc/lamboot/bootorder-guard.conf`. `--remove` deletes the hook, the unit,
the guard and its settings and restores the debconf value.

---

## Scenarios

### Homelab, Secure Boot off

```sh
sudo lamboot-install
```

Native install, LamBoot promoted to default. No signing, no shim.

### Stock distro, Secure Boot on (shim + MOK)

```sh
sudo lamboot-install --signed
```

Deploys the signed binary behind the distro shim and stages MOK
enrollment (a MokManager prompt appears on the next reboot). This is
the common SB path for Ubuntu/Debian/Fedora/openSUSE whose kernels are
MOK-chained.

### Trial install alongside the existing loader

```sh
sudo lamboot-install --no-make-default
```

LamBoot is installed and appended **last** in `BootOrder`; the existing
default still boots. Select LamBoot from the firmware menu to try it. Later
updates keep it last; when you're ready, `sudo lamboot-install --update
--make-default` makes it the default.

### Distro-installer integration (chroot)

```sh
lamboot-install --root /mnt --signed --no-prompt --json
```

Operates against the target at `/mnt`. NVRAM writes defer to first
boot; `--fallback` auto-enables so the firmware can find LamBoot on
that first boot. JSON events stream to stdout for the installer to
parse. Typically exits `2` (partial) to signal the deferred NVRAM step.

### Proxmox host, coexist (recommended first deployment)

```sh
sudo lamboot-install --proxmox-host
```

PATH C. LamBoot installs alongside GRUB; pick "LamBoot (chainload)" at
the GRUB menu or `grub-reboot` for a one-shot test. Non-destructive;
rollback is `--remove`.

### Proxmox host, LamBoot owns the menu

```sh
sudo lamboot-install --replace-grub
```

PATH A. Run only after `--proxmox-host` has validated. Generates BLS
entries for every Proxmox kernel and installs the cmdline-sync hook.

### Preview any of the above

```sh
sudo lamboot-install --update --signed --dry-run
```

`--dry-run` prints the planned actions without writing. Run it before
any real install/update on a production host.

---

## Proxmox VE host install

Three integration paths, in increasing order of how much of the boot
chain LamBoot owns:

| Path | Flag | LamBoot role | Boot chain | Rollback |
|---|---|---|---|---|
| C (coexist) | `--proxmox-host` | Opt-in via GRUB menu | GRUB → LamBoot (chainload) | `--remove` strips the menuentry |
| A (replace-grub) | `--replace-grub` | Owns BLS entries + cmdline | GRUB chainloads LamBoot; LamBoot reads `/boot` via lvm2-view+ext4-view | `--remove` |
| B (proxmox-boot-tool) | none: Found by itself on a ZFS or btrfs root | Lists the entries `proxmox-boot-tool` writes, or writes them where that tool uses GRUB (Secure Boot) | Proxmox's loader stays the default; LamBoot has its own firmware entry | `--remove` |

PATH C is the safe first deployment on any Proxmox host. Escalate to
PATH A only after C boots cleanly. The `dpkg-divert` of `grubx64.efi`
(making the firmware reach LamBoot without a GRUB menu pick) is future
work; today both paths keep the `40_custom` chainload as the entry
point.

Kernel-update integration on a Proxmox host is handled by the
`zzzz-lamboot-proxmox` dpkg trigger plus the `--refresh` /
`--repair-bls` callbacks, gated by `/etc/lamboot/proxmox-host.conf`.

---

## ESP detection

When `--esp` is not given, the ESP is found in priority order:

1. `--esp PATH` (explicit override)
2. `findmnt --target /boot/efi`
3. `findmnt --target /efi`
4. `lsblk` scan for the ESP partition-type GUID
   `c12a7328-f81f-11d2-ba4b-00a0c93ec93b`

Under `--root`, a vfat mountpoint at `<root>/boot` is accepted as the
ESP even before an `EFI/` directory exists (fresh-install flow), and
the directory is created.

Before phase 3b and phase 4 write anything, the installer works out how much room the run needs (the files it will copy, each rounded up to the ESP's cluster size, plus the copy of the old loader it keeps as `lambootx64.efi.previous`, plus 64 KiB for the manifest and entries) and refuses if the ESP has less. A file already on the ESP with the same SHA-256 needs no room. `--force` goes ahead anyway and says so. `--remove` doesn't check.

---

### Software RAID mirrors

`/boot`, the root filesystem, a volume group and the ESP can each be on an md
RAID1, as Fedora's and Debian's installers set it up. LamBoot reads one half of
the mirror and assembles nothing. A half that dropped out of the array and has
old data is left out, so a disk that was away for a while doesn't bring back an
old kernel.

With the ESP on a mirror, its metadata must be at the end of the partition
(version 1.0 or 0.90), because the firmware reads each half as a plain
filesystem. LamBoot then does two things differently:

- **One firmware entry for each disk:** `lamboot-install` adds
  `LamBoot (mirror)` right behind `LamBoot`, so the machine still starts when the
  first disk fails. After replacing a disk, let the array finish, then run
  `lamboot-install --update`, which gives the new disk its entry.
- **No writes from the boot loader:** Before Linux runs, a write would reach one
  half only and make the two differ. So there's no `boot.log`, `boot.json` or
  `boot-trust.log`, no random seed for the kernel, and an entry's tries (`+3` in
  its file name) aren't counted down. Crash protection still works, because its
  counter is in the firmware's variables.

## Initramfs and boot entries

The installer and the kernel hook don't write an entry for a kernel that needs
an initramfs when none is beside it. A kernel needs one when an initramfs
generator builds for it (an mkinitcpio preset for that kernel, initramfs-tools,
dracut, mkinitfs or booster) or the command line names the root by filesystem
UUID, label, device mapper or LUKS. A kernel that exists only inside a UKI gets
no `.conf` entry: The UKI is its entry. To say that a kernel starts without an
initramfs (built in, say), list its version or flavor, one a line, in
`/etc/lamboot/no-initrd`; `*` means every kernel.

### Kernel names

There's one entry per installed kernel, `<token>-<version>.conf`, titled
`<name> (<version>)`. `<token>` is `/etc/kernel/entry-token`, or else
`os-release`'s `IMAGE_ID` or `ID`, and is the entry's `sort-key` too.
`<version>` is the kernel's own version. Where `/boot/vmlinuz-*` is named after
a package (the Arch family's `vmlinuz-linux-cachyos-lts`) or a series
(Manjaro's `vmlinuz-6.12-x86_64`), the version is read from the image, or from
`/usr/lib/modules/<version>/pkgbase`. The entry names that image, the microcode
images beside it and its initramfs. The installer, the kernel hook and the
pacman hook write the same entry.

An image whose version has no modules installed, on a system that has other
kernels' modules, is a left-over copy: It gets no entry, and `--update` takes
away LamBoot's entry for it.

### openSUSE with GRUB

With `LOADER_TYPE="lamboot"` the kernel packages call LamBoot's scripts in
`/usr/lib/bootloader/lamboot`. With `LOADER_TYPE="grub2-efi"`, installing or
removing a kernel runs `grub2-mkconfig` and nothing else. The installer writes
`/etc/grub.d/99_lamboot` there, which runs `lamboot-kernel-hook sync`: It
writes the missing entries, with the command line of the newest entry (or
`/etc/kernel/cmdline`), and removes LamBoot's entries for kernels that are
gone. It adds nothing to `grub.cfg` and never fails `grub2-mkconfig`. A
`grub2-mkconfig` run by hand does the same.

With either, where the root is a Snapper snapshot with `/boot` inside it, the
default on btrfs, the entries are in `/boot/loader/entries` there and not on the ESP, so
`snapper rollback` takes them back with their kernels. Rolling back to a
snapshot from before the entries moved there leaves no LamBoot kernel entry, and
LamBoot starts openSUSE's GRUB; run `lamboot-install --update` once you're in.
With GRUB as the loader type on openSUSE, and on Debian-based systems with GRUB
set up, a change to `GRUB_CMDLINE_LINUX` or `GRUB_CMDLINE_LINUX_DEFAULT` reaches
LamBoot's entries at the next `grub2-mkconfig` (YaST runs it) or `update-grub`,
through `/etc/grub.d/99_lamboot`: What was taken out of the two is taken out of
the `options` lines, and what was added is added. Other options in an entry stay.
While `/etc/kernel/cmdline` exists, it decides and GRUB's change isn't taken
over: Write it there and run `lamboot-install --update --force`.

**Limine's layout** (CachyOS with `limine-mkinitcpio-hook`): The kernels are
`/boot/<machine-id>/<package>/vmlinuz` with `initramfs` beside them, and the
`/boot/vmlinuz-<package>` copies from the installation are never written again.
While the hook is installed, its copies are the ones listed, `limine_history`
isn't, and entries on the left-over copies are replaced. Microcode is passed as
Limine passes it: Each `initrd=` of its command line becomes an `initrd` line.
In a chroot or with `--root`, the command line comes from `/etc/default/limine`
and `limine-entry-tool`'s other configuration, unless `/etc/kernel/cmdline`
exists.

Of two flavors of one release, the loader takes the one with the suffix as the
newer (`7.3.9-1-cachyos-bore` over `7.3.9-1-cachyos`, Arch's `zen` over
`arch`). Choose the one to start in the menu or with `default_pattern` if that
isn't the one wanted.

## Boot entry repair

`--update` and `--repair-bls` look at the entries LamBoot wrote: Those whose
first line says `# Written by lamboot-install` or `# Written by
lamboot-kernel-hook`, and unmarked ones from earlier releases that have exactly
LamBoot's lines, the name `<token>-<version>.conf` and this machine's ID.
Everything else is left alone.

| Found | Done |
|---|---|
| No initrd, the kernel needs one, the initramfs is there | The line is added |
| The same, with only a UKI carrying the kernel | The entry is removed |
| The same, with neither | Reported, not changed |
| A kernel hook entry holding only root, `rw`, subvolume and LUKS options, while `/etc/kernel/cmdline` or the running system has more | The options are replaced |
| `--update`: An entry whose kernel is gone | Removed |
| `--update`: An older version's entry for an image a package overwrites (`vmlinuz-linux`), or one up to 0.17 titled with the package's name, once the current entry exists | Removed |

A copy of each changed or removed entry goes to `EFI/LamBoot/entry-backup/`.
An entry whose hash differs from the manifest's is reported and left. The
command line isn't changed from a chroot without `/etc/kernel/cmdline`, from a
rescue or recovery boot, or when it names another root. `--dry-run` only says
what would be done.

## Configuration preservation

**On `--update`:** A `policy.toml` that was never edited since LamBoot
wrote it is replaced with the new version's. An edited one is never
overwritten: The new defaults are written to `policy.toml.new` for
reference. Other files are updated by
SHA-256 comparison; unchanged files are skipped (exit `3` if nothing
changed).

**On `--remove`:** every file in `.install-manifest` is removed, the
UEFI entry is deleted, services are disabled, empty ESP directories are
pruned. BLS entries and forensic logs are removed unless
`--keep-entries` / `--keep-logs` are given. A `policy.toml` you changed
stays and is named; `--force` deletes it too.

---

## Requirements

| Requirement | Usage |
|---|---|
| bash 4.0+ | Script execution (associative arrays, arithmetic). Not dash/ash/busybox/bash 3.x |
| GNU coreutils **or** uutils | File ops (cp, mv, stat, sha256sum, …) |
| util-linux | `findmnt`, `lsblk`, `mount`, `mountpoint` |
| efibootmgr | UEFI boot-entry management (checked at runtime) |
| systemctl *(optional)* | Service enable/disable; skipped if absent |
| file *(optional)* | Arch kernel-version detection; skipped if absent |

Tested on the systems the [User Guide](USER-GUIDE.md#requirements) names, and
with earlier releases on Alpine (with `apk add bash`). Not supported on non-Linux
systems, RHEL/CentOS 6 (bash 3.x), or environments without util-linux.

---

## The capabilities contract

`lamboot-install --capabilities` emits a JSON object describing what
this installer supports — filesystems (native vs via-driver), signing
modes, Secure Boot shim search paths, the trust-log token vocabulary,
the command/flag set, and the exit-code map. Downstream installers
(archinstall, Calamares, openSUSE script-contract) negotiate against it
via `--protocol-version`. It is generated from the same build-time
constants the installer uses, so it cannot drift from the real
behavior — treat it as the machine-readable companion to this
document.

---

## See also

- [User Guide](USER-GUIDE.md) — getting started, daily use
- [Configuration Guide](CONFIGURATION-GUIDE.md) — `policy.toml` reference
- [Secure Boot Deployment Guide](SECURE-BOOT-DEPLOYMENT.md) — trust configurations
- [MOK Enrollment Guide](MOK-ENROLLMENT-GUIDE.md) — MokManager walkthrough
- [Proxmox Guide](PROXMOX-GUIDE.md) — host + guest integration
- [Troubleshooting Guide](TROUBLESHOOTING-GUIDE.md) — common problems
