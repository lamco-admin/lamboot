# MOK Enrollment Guide

**Audience:** anyone running `lamboot-install --signed` on a Secure-Boot-enabled system that uses the distro shim (Config 3 from `docs/SECURE-BOOT-DEPLOYMENT.md` — Ubuntu, Debian, Fedora, and derivatives).

**Time required:** about two minutes during the next reboot.

**What you need handy:** keyboard access to the physical console (or VM console / VNC), a password you will remember for the next couple of minutes.

---

## 1. What this is and why

The distro's shim bootloader is signed by Microsoft's UEFI CA, so every modern firmware trusts it. Shim then decides whether to trust the next-stage bootloader (LamBoot) by checking its signature against two key stores:

1. the firmware's `db` (which only Microsoft-signed things live in by default), then
2. shim's own **MOK** (Machine Owner Key) store, which *you* can add keys to.

LamBoot's signing cert is not in firmware `db` — we don't have a Microsoft-signed presence there. So we need shim to trust it via MOK. The procedure: stage an import, reboot, and confirm the enrollment in **MokManager** (the blue screen shim launches when there's a pending import).

You see MokManager exactly **once** per key enrolled. After that, shim silently trusts LamBoot binaries signed with that cert forever.

---

## 2. What the install script already did

When you ran `lamboot-install --signed` on a Secure-Boot-enabled system, the script:

1. Copied `db.der` (LamBoot's signing cert) to `/boot/efi/EFI/LamBoot/db.der`
2. Ran `mokutil --import /boot/efi/EFI/LamBoot/db.der`
3. Prompted you for a one-time enrollment password — **remember this password.** You will type it in MokManager in a few moments.
4. Staged the pending import in `MokNew` (a UEFI variable that shim reads at next boot)
5. Set MokManager to wait for a key at that boot (`mokutil --timeout -1`)

It also puts a copy of the certificate at the top of the ESP as
`lamboot-certificate.der`, which is the file to pick if you ever have to enroll
it from the disk (§4a).

If any of that didn't happen, see §6 Troubleshooting.

Two things changed in 0.17.0:

- The script also copies MokManager (`mmx64.efi`) beside LamBoot's copy of
  shim. Shim looks for MokManager in its own directory, so a MOK enrollment
  completes from LamBoot's own boot entry.
- A run with `--no-prompt` can't ask for the password, so it doesn't stage
  the import. An unattended fresh install leaves LamBoot installed but not
  the default entry, and an unattended update is refused, each with the
  `mokutil --import` command to run. Run that command yourself, reboot, and
  continue from §3.

From 0.17.1, an install from Calamares stages the import with the password
you chose for your account on Calamares' users page. The first boot shows
MokManager: Enroll the key with that password and continue from §4.

An installation from outside without a password (archinstall, `--root`)
makes one up at the system's first start. It's shown on the console and to
everyone logged in, and until the key is enrolled you can read it with
`sudo cat /var/lib/lamboot/enrollment-password`. Restart, and enroll the
key with it. If you miss the screen, the next start asks again with the same
password, three times in all. Once the key is enrolled, LamBoot becomes the
default by itself.

---

## 3. What happens on the next reboot

Reboot the machine now:

```
sudo reboot
```

The firmware hands off to shim as usual. Shim reads the pending-import state and, instead of booting the OS, **launches MokManager**.

From 0.18 this one start goes through your distribution's own boot entry, whose
shim shows the same screen. After the enrollment LamBoot starts your system. Where
the distribution has no shim entry of its own, or the firmware ignores the request
for a single start (`BootNext`), LamBoot's own entry shows the screen.

---

## 4. MokManager, screen by screen

MokManager is an EFI text-mode application — keyboard-only, blue background, menu-driven. It looks old-fashioned on purpose; that's shim.

### Screen 1 — main menu

A blue box titled `Perform MOK management`:

```
Continue boot
Enroll MOK
Enroll key from disk
Enroll hash from disk
```

`Continue boot` is highlighted, so pressing Enter at once drops the request
(see §4a). **Press Down once to "Enroll MOK" → Enter.**

With a `mokutil` too old to set the timeout, a screen titled `Shim UEFI key
management` comes first: `Press any key to perform MOK management`, `Booting in
10 seconds`. Press a key before it runs out, or see §4a.

### Screen 3 — view key list

```
View key 0
Continue
```

**Select "View key 0" → Enter** to sanity-check the cert before accepting it.

### Screen 4 — cert details

You'll see the cert's fingerprint and subject. For LamBoot production keys, expect:

```
Subject: C=US, ST=IL, O=Lamco Development LLC, OU=LamBoot,
         CN=LamBoot Release Signing Key 2026,
         emailAddress=office@lamco.io
Issued: Jun 21 16:06:38 2026 GMT
Expires: Jun 20 16:06:38 2029 GMT
Public key: RSA 2048
```

LamBoot 0.16.5 and earlier came with a certificate for the same key that says `O=Lamco Development`, issued Apr 21 2026. It's genuine too. If the subject has any other `CN`, **do not enroll**: Abort with Esc and [report it](../SECURITY.md).

**Press any key to return to the previous screen.**

### Screen 5 — confirm enrollment

```
Enroll the key(s)?
  No
  Yes
```

**Select "Yes" → Enter.**

### Screen 6 — password prompt

```
Password:
```

**Type the password you set during `lamboot-install --signed`.** Keystrokes are not echoed. Enter when done.

### Screen 7 — final menu

```
Reboot
Continue
```

**Select "Reboot" → Enter.** Shim trusts LamBoot from now on, and LamBoot starts your system.

---

## 4a. If the prompt was missed or you chose Continue boot

The request is gone: shim deletes it as soon as MokManager starts, also when
the countdown runs out or the machine is switched off at that screen.

**From 0.18 your system starts as before**, now and at the next starts, through your
distribution's loader. LamBoot isn't in use then. To try again, run `sudo lamboot-install --update`, choose a
password and restart.

The rest of this section is for a machine where LamBoot is the only loader or its
own entry showed the screen, and for enrolling without a password. Shim
then doesn't trust LamBoot, and every start of LamBoot's entry goes like this
until the certificate is enrolled. You don't need live media or a password.
If another loader starts first by now (see the end of this section), choose
`LamBoot` in the firmware's boot menu to get here.

1. A blue box, `ERROR`, `Verification failed: (0x1A) Security Violation`, with
   one button, `OK`. It waits as long as it takes. **Press Enter.**
2. `Shim UEFI key management`, `Press any key to perform MOK management`,
   counting down from 10. **Press a key.**
3. `Perform MOK management`. Choose **Enroll key from disk**.
4. `Select Key`, a list of disks. **Choose the EFI system partition** (usually
   the only one; it shows the partition's label if it has one).
5. The top of the partition. Choose **`lamboot-certificate.der`**. (An install
   without it has the same certificate as `EFI/` → `LamBoot/` → `db.der`.)
6. `View key 0` / `Continue`. Choose **Continue**.
7. `Enroll the key(s)?` starts on `No`. Choose **Yes**.
8. Choose **Reboot**. LamBoot starts. If another loader had been put first, that
   one starts once more, and LamBoot from the next start on.

If nobody presses a key at step 2, the same `ERROR` box comes once more. After
Enter, the firmware goes on to its next boot entry: with another loader
installed, that one starts. With LamBoot as the only loader the firmware
reports nothing to boot; switch off and on and begin again at step 1.

Don't choose `Reset MOK` if the menu offers it (it does on the start after the
machine was switched off at MokManager): it removes every enrolled key.

On a Debian-family or systemd system where LamBoot was made the default beside
another loader, the BootOrder guard notices on the next successful start that
the request is gone, puts the loader that did start first, and moves LamBoot
back to the front once the certificate is enrolled.

---

## 5. How to verify enrollment worked

After the second reboot (the one after MokManager), log in and run:

```
sudo mokutil --list-enrolled | grep -A3 LamBoot
```

Expected: subject line with `CN=LamBoot Release Signing Key 2026`. If present, enrollment succeeded.

Also confirm no pending imports remain:

```
sudo mokutil --list-new
```

Should say `MokNew is empty` (or produce no output).

Now try booting LamBoot — set it as first in boot order or select it from the firmware boot menu (usually F12/F11 at POST). It should load normally through the shim chain.

---

## 6. Troubleshooting

### MokManager never appeared

**Symptom:** you rebooted, the machine booted straight into Linux, no blue screen.

**Most likely cause:** the pending import was cancelled or never staged.

**Fix:**
```
sudo mokutil --import /boot/efi/EFI/LamBoot/db.der
# enter a password twice
sudo reboot
```

**Second-most likely:** the prompt was missed, or `Continue boot` was chosen. Same fix, or enroll from the disk (§4a).

**Also check** that `mmx64.efi` is in LamBoot's directory on the ESP. Shim
starts MokManager from its own directory; see the next entry.

### Shim reports "Failed to start MokManager"

**Symptom:** with a MOK request pending, shim prints `Failed to start
MokManager: Not Found` and doesn't go on to boot.

**Cause:** there is no MokManager (`mmx64.efi`) beside the shim that
LamBoot's entry starts.

**Fix:** boot the distribution's own entry once from the firmware boot menu
(its shim has MokManager and will process the request), then put MokManager
in place:

```
sudo cp /boot/efi/EFI/<distro>/mmx64.efi /boot/efi/EFI/LamBoot/
```

`<distro>` is `fedora`, `ubuntu`, `debian` and so on. `lamboot-install
--update` from 0.17.0 does the same copy.

### MokManager appeared but key was rejected with "Failed to match password"

**Cause:** you typed the wrong password. The password is the one you set during `mokutil --import`, not your user password and not the sudo password.

**Fix:** press Esc to exit MokManager, boot into Linux, then:
```
sudo mokutil --import /boot/efi/EFI/LamBoot/db.der
# set a new password you'll remember
sudo reboot
```

### Boot hangs after selecting LamBoot

**Most likely symptoms:**
- blue shim splash, then black screen forever
- "Failed to open MokManager" briefly then hang

**Likely cause (specific to this release):** shim has a known hang when verifying binaries via RSA 4096 MOK keys. LamBoot's `db` key is RSA 2048 precisely to avoid this, but if you see the hang, confirm:

```
openssl x509 -in /boot/efi/EFI/LamBoot/db.der -inform DER -noout -text \
    | grep 'Public-Key:'
```

Expected: `Public-Key: (2048 bit)`. If it says 4096, something went wrong in the release build — report the issue.

### "Invalid signature" or verification error

**Cause:** the bootloader was signed with a different key than the one in MOK.

**Fix:**
```
# Verify what's on the ESP
sbverify --cert /boot/efi/EFI/LamBoot/db.der /boot/efi/EFI/LamBoot/grubx64.efi
```

If verification fails, re-run the install:
```
sudo lamboot-install --signed
sudo reboot
```

### MokManager loops — accepts the password but never completes

**Cause:** rare firmware bug; some older AMI firmware has issues writing large MOK variables.

**Fix:**
```
# Boot back to Linux via firmware fallback (F12)
sudo mokutil --revoke-import   # cancel the pending import
# Then try direct db enrollment (Config 2) instead of MOK (Config 3)
# Requires firmware-setup access; see docs/SECURE-BOOT-DEPLOYMENT.md §5
```

### Need to un-enroll a previously accepted cert

```
sudo mokutil --delete /boot/efi/EFI/LamBoot/db.der
# enter a one-time password
sudo reboot
# MokManager appears again; select "Delete MOK" and confirm
```

After `lamboot-install --remove` that file is gone. The command it prints at the
end names a copy it kept in `/var/tmp`.

### Everything is hopeless — emergency firmware-level recovery

If MokManager is broken on this firmware and you can't get in, your options are:

1. **Physical hardware:** reset to Setup Mode via firmware setup → re-enroll platform keys from scratch
2. **VM:** stop the VM, use `qemu-nbd` to mount the ESP from the host, replace LamBoot with the original bootloader, restart
3. **Last resort for VMs:** reset the NVRAM variable store — `qm set <VMID> --delete efidisk0 && qm set <VMID> --efidisk0 ...` — but this wipes ALL enrolled keys including shim's; only useful if you're starting fresh

See `docs/SECURE-BOOT-DEPLOYMENT.md` §7 for detailed recovery procedures.

---

## 7. Why this UX is so bad

Fair question. The answer is: MokManager runs before any OS is loaded, in 16-bit-ish EFI text mode, with a keyboard and not much else. It has to be bulletproof against malicious OS software (otherwise an attacker could script-enroll keys invisibly), so all user confirmation has to happen in a pre-OS environment that nothing in Linux can script. The blue screen, the password prompt, the arrow-key navigation — all deliberate anti-automation measures.

You only go through it once per key, per machine. Future LamBoot updates signed with the same key are accepted automatically.

---

## 8. Related documentation

- `docs/SECURE-BOOT-DEPLOYMENT.md` — the master deployment guide and decision tree
- `docs/KEY-GENERATION.md` — how LamBoot's signing keys were generated
