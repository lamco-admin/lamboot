# LamBoot in a Proxmox VE Automated Installation

If you install Proxmox VE hosts unattended, the answer file can run a script
when the new host first starts. LamBoot's script, `lamboot-first-boot.sh`,
installs LamBoot there. It's for Proxmox VE 9 on x86_64 or arm64, started in
UEFI mode.

## What you get

LamBoot gets a firmware boot entry of its own, after Proxmox's. **The host
keeps starting the way Proxmox set it up.** You can pick LamBoot in the
firmware's boot menu, or make it the default.

| Host | What the script does |
|---|---|
| ext4 or xfs on LVM (GRUB) | Installs LamBoot with entries for Proxmox's kernels, kept up to date at each kernel update |
| ZFS or btrfs, Secure Boot off (systemd-boot) | Installs LamBoot on the first disk's EFI System Partition. It lists the entries `proxmox-boot-tool` writes |
| ZFS or btrfs, Secure Boot on (GRUB on the EFI System Partition) | Installs LamBoot there, with entries for the kernels `proxmox-boot-tool` copies, kept up to date by it. Needs LamBoot 0.18.0 or later |
| BIOS | Nothing: LamBoot is for UEFI |
| Anything else | Nothing |

## Prepare the ISO

On a Debian or Proxmox machine:

```bash
apt install proxmox-auto-install-assistant xorriso
proxmox-auto-install-assistant validate-answer answer-example.toml
proxmox-auto-install-assistant prepare-iso proxmox-ve.iso \
    --fetch-from iso --answer-file answer-example.toml \
    --on-first-boot lamboot-first-boot.sh
```

Both files are in the release tarball, under
`packaging/installers/proxmox/`. Start from `answer-example.toml` and change the password, the disk list and the names. The part that matters is:

```toml
[first-boot]
source = "from-iso"
ordering = "fully-up"
```

To serve the script from your own server instead, use `source = "from-url"`
with `url` (and `cert-fingerprint` for a certificate of your own), and leave
out `--on-first-boot`:

```toml
[first-boot]
source = "from-url"
ordering = "fully-up"
url = "https://deploy.example.internal/lamboot-first-boot.sh"
cert-fingerprint = "AA:BB:..."
```

The fingerprint is what
`openssl x509 -in cert.pem -noout -fingerprint -sha256` prints after the `=`.
The installer fetches the script before it writes to the disks. With a wrong
fingerprint it stops there: "Fingerprint did not match".

## Settings

Edit the lines at the top of the script before you prepare the ISO, or put
`KEY=value` lines in `/etc/lamboot/first-boot.conf`.

| Setting | Default | Meaning |
|---|---|---|
| `VERSION` | the script's release | The LamBoot release to install |
| `MODE` | `auto` | `auto` and `beside`: An own boot entry. `chainload`: Only an entry in GRUB's menu |
| `MAKE_DEFAULT` | `no` | `yes` starts LamBoot first |
| `MIRROR_URL` | GitHub | A directory on your own server with the release's `.tar.gz`, `.asc` and `.sha256` |
| `LOCAL_SOURCE` | none | A directory with those three files, or `media` |
| `MOK_PASSWORD` | none | Secure Boot: See below |

The script checks the signature against LamBoot's release key, whose
fingerprint is in the script, then the checksum. It installs nothing that
fails either check, wherever the files came from.

### Without internet access

Use `MIRROR_URL`, or set `LOCAL_SOURCE="media"` and put the three files in a
`lamboot/` directory on a second USB stick, on a disk labeled `LAMBOOT`, or in
the ISO itself:

```bash
cp prepared.iso prepared-offline.iso
xorriso -boot_image any keep -dev prepared-offline.iso -map ./lamboot /lamboot
```

`keep` leaves the image's boot parts as they are, as Proxmox's own tool does
when it adds files. With `replay` xorriso stops with "Overlapping MBR partition
entries requested".

The medium has to stay attached until the first start has finished.

## Secure Boot

Shim must trust LamBoot's certificate before LamBoot can start, and only a
person at the console can confirm that. So on a Secure Boot host where nothing
trusts it yet, LamBoot is installed but **never made the default**, whatever
`MAKE_DEFAULT` says. Proxmox starts as usual.

To finish, on the host:

```bash
mokutil --import /usr/share/lamboot/lamboot-signing.der   # choose a one-time password
reboot                                                    # MokManager: Enroll MOK
lamboot-install --update --make-default                   # if you want it first
```

With `MOK_PASSWORD` set, the script stages the request itself, and MokManager
asks for that password at the next restart. If nobody answers, it waits a few
seconds and boots on. The password is in the ISO or your server's copy of the
script, so use one that's good for nothing else.

## Check what happened

```bash
cat /var/log/lamboot-first-boot.log
journalctl -u proxmox-first-boot-multi-user
efibootmgr
```

If the script fails, Proxmox shows the unit `proxmox-first-boot-multi-user` as
failed and runs the script again at the next start. The boot order is left as
Proxmox set it. To stop the retries: `apt purge proxmox-first-boot`.

## Updates

**Kernels.** On LVM hosts, LamBoot's kernel hook writes an entry for each new
kernel. On ZFS and btrfs hosts, `proxmox-boot-tool` writes the entries and
LamBoot reads them. With Secure Boot, LamBoot writes them whenever that tool
refreshes its kernels. A kernel pinned with it starts in LamBoot too.

**LamBoot itself** isn't updated by the script. LamBoot's apt repository has a
Debian package that takes over the files the script put in
`/usr/share/lamboot`:

```bash
curl -fsSL https://apt.lamco.ai/key.gpg | gpg --dearmor -o /usr/share/keyrings/lamco.gpg
echo 'deb [signed-by=/usr/share/keyrings/lamco.gpg] https://apt.lamco.ai stable main' \
    > /etc/apt/sources.list.d/lamco.list
apt update && apt install lamboot
```

Run `lamboot-install --update` once after that. From then on,
each upgrade of the package updates LamBoot on the EFI System Partition too.

ZFS and btrfs hosts don't mount that partition. LamBoot mounts it for as long
as an update takes, so the package updates it there too.

## Go back

LamBoot isn't the default unless you asked, so there's nothing to do to start
Proxmox's loader. To remove LamBoot:

```bash
lamboot-install --remove
rm -rf /usr/share/lamboot /usr/bin/lamboot-install /var/lib/lamboot-first-boot
```

If you installed the `lamboot` package, run `apt purge lamboot` after
`lamboot-install --remove`, instead of the `rm` line's first two paths.

If LamBoot is the default and won't start, open the firmware's boot menu and
pick `proxmox` (or `Linux Boot Manager` on systemd-boot hosts).
