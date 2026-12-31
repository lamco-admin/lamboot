# LamBoot Secure Boot & Signing Strategy

**Updated:** 2026-12-30 (shim-review requirements verified 2026-06-19; see banner)
**Original:** 2026-04-05

---

> **Verified-requirements update (2026-06-19).** The shim-review / Microsoft-signing
> material in this document (Options 3 and 4, the staging table, the cost line) was
> verified against primary sources (the shim-review repository, Microsoft's signing
> requirements v9.0, and accepted and rejected review issues) and partially corrected.
> Corrections to what is written below:
> - **shim-review exempts the annual security audit** (the audit applies only to the
>   Option 4 direct-CA path), so "annual audit" is not a cost of Option 3.
> - **Reaching shim-review acceptance costs $0.** The EV code-signing cert (~$280/yr,
>   ongoing) and Microsoft Hardware Dev Center account are required only at the final
>   `.cab` submission, after acceptance. Azure Trusted Signing and OV / open-source
>   certs are not accepted.
> - **Microsoft signing requirements v9.0** (2025-10-20) now mandate `NX_COMPAT`, W^X
>   sections, page alignment, `EFI_MEMORY_ATTRIBUTE_PROTOCOL`, and a signed `.sbom`
>   section on the loader.
> - **Precedent:** non-GRUB loaders do get accepted (iPXE, Trusted Disk), but the only
>   Rust kernel-loader analog, crdyboot, was rejected for bringing its own trust root
>   instead of delegating to shim/SBAT. LamBoot's `ShimLock::Verify` delegation is on
>   the correct side of that line.
> - **$0 path for controlled fleets:** custom firmware-`db` key enrollment gives
>   MOK-free Secure Boot on hardware we provision (Proxmox) with no Microsoft cost.

## Current Status

LamBoot uses **self-signed keys + MOK enrollment** (Stage 1). The signing pipeline (`sign-lamboot.sh`) adds SBAT metadata and signs all binaries with an RSA-2048 key through `sbsign`. Users enroll the key via `mokutil --import`.

This works but requires manual key enrollment on each machine/VM. This document outlines the path forward.

---

## The UEFI Secure Boot Trust Chain

```
PK (Platform Key) — root of trust, ONE per system
 └─ KEK (Key Exchange Key) — authorizes changes to db/dbx
     ├─ db (Allowed Signatures) — trusted certs that can load binaries
     │   ├─ Microsoft Windows Production PCA 2011
     │   ├─ Microsoft UEFI CA 2011/2023 (third-party)
     │   └─ OEM certificates
     └─ dbx (Forbidden Signatures) — revoked hashes/certs (VETO, checked FIRST)

SEPARATE (software layer, managed by shim):
 └─ MOK (Machine Owner Key) — extends db without modifying firmware keys
     └─ MOKX — extends dbx
```

**Key fact:** KEK is for key management, NOT for verifying boot binaries. db/dbx do the actual trust decisions. MOK extends db at the software level via shim.

---

## Signing Options for LamBoot

### Option 1: Self-Signed + MOK Enrollment (Current)

```
UEFI firmware → distro shim (Microsoft-signed) → LamBoot (MOK-verified) → kernel
```

- Generate keys locally, sign with `sbsign`, user enrolls via `mokutil --import`
- No external approval needed
- Manual enrollment per machine/VM
- **Best for:** Development, testing, self-managed environments

### Option 2: Pre-Enrolled Keys in OVMF (Proxmox/VM)

```
UEFI firmware (custom OVMF with LamBoot key in db) → LamBoot → kernel
```

- Build custom OVMF with LamBoot's signing key pre-enrolled in db
- Zero user interaction — LamBoot loads without MOK enrollment
- Requires distributing custom OVMF or enrolling keys in Proxmox templates
- **Best for:** Proxmox VM fleets, controlled environments

### Option 3: Custom Shim via rhboot/shim-review (Future)

```
UEFI firmware → LamBoot shim (Microsoft-signed) → LamBoot → kernel
```

- Build a custom shim with LamBoot's signing key embedded
- Submit to `rhboot/shim-review` on GitHub for peer review
- Reviewed shim gets signed by Microsoft
- **Requirements:**
  - Start from shim 16.1+ source tarball
  - Reproducible Docker build
  - SBAT metadata in all signed binaries
  - CVE compliance and security posture
  - Open-source bootloader chain
  - Convincing case for a new bootloader (rhboot team is cautious)
- **Timeline:** Weeks to months for review process
- **Best for:** Public distribution, distro packages

### Option 4: Microsoft UEFI CA Direct Signing (Not Recommended Now)

- Microsoft Partner Program membership
- EV code signing certificate
- Annual independent security audit (OCP SAFE Program)
- No GPL v3 code (Microsoft will not sign it)
- **Cost:** Partner fees + EV cert + annual audit
- **Best for:** Large commercial products only

### Recommended Staging

| Stage | When | Approach | Approval Needed |
|-------|------|----------|-----------------|
| **1. Development** | Now | Self-signed + MOK | None |
| **2. Proxmox fleets** | Near-term | Pre-enrolled OVMF keys | None |
| **3. Public distribution** | When stable | Custom shim via rhboot/shim-review | Peer review |
| **4. OEM/enterprise** | If needed | Microsoft direct signing | Microsoft + audit |

---

## Cryptographic Details

| Parameter | Value | Notes |
|-----------|-------|-------|
| **Signature** | RSA-2048 + SHA-256 | Standard. All firmware and shim versions support it. |
| **Key hierarchy** | PK and KEK (RSA-4096), db (RSA-2048, signs every binary) | Made as [KEY-GENERATION.md](KEY-GENERATION.md) describes |
| **Key validity** | PK and KEK 10 years, db 3 years | Self-signed; db is replaced in 2029 |
| **SBAT section** | Required by shim 15.3+ | `dist/sbat.csv`, added via `objcopy` |
| **SBAT generation** | `lamboot,1` | Increment on security fixes |

**Do NOT use RSA-4096 for a key that signs binaries.** MOK enrollment freezes on many systems with 4096-bit keys. RSA-2048 is the industry standard for Secure Boot.

---

## SBAT (Secure Boot Advanced Targeting)

Every signed LamBoot binary includes a `.sbat` PE section:

```csv
sbat,1,SBAT Version,sbat,1,https://github.com/rhboot/shim/blob/main/SBAT.md
lamboot,1,Lamco Development,lamboot,0.18.0,https://github.com/lamco-admin/lamboot
```

When a security vulnerability is found and fixed:
1. Increment the generation number (`lamboot,1` → `lamboot,2`)
2. Distros update their `SbatLevel` UEFI variable
3. Old LamBoot binaries with lower generation are automatically rejected by shim
4. This replaces the need to add individual binary hashes to dbx

---

## Ubuntu GRUB Integration Notes

### What Ubuntu's GRUB Does

Ubuntu uses GRUB loaded via shim, with:
- `grub.cfg` generated by scripts in `/etc/grub.d/` (not BLS)
- Kernel install hooks in `/etc/kernel/postinst.d/` and `/etc/kernel/postrm.d/`
- Plymouth splash screen integration via `splash quiet` kernel params
- All GRUB modules compiled into a single signed monolithic binary (no runtime `insmod` under Secure Boot)
- `os-prober` for multi-OS detection

### What LamBoot Needs for Ubuntu Coexistence

1. **Kernel install hooks** — `/etc/kernel/postinst.d/zz-lamboot` and `/etc/kernel/postrm.d/zz-lamboot` that create/remove BLS entries when kernels are installed/removed. Ubuntu does NOT use `kernel-install(8)` by default, so both hook systems are needed.

2. **Don't touch grub.cfg** — when coexisting with GRUB, LamBoot should leave `/boot/grub/grub.cfg` alone. BLS entries are the parallel discovery mechanism.

3. **Plymouth compatibility** — LamBoot's UEFI stub boot path already preserves the framebuffer correctly. BLS entries should include `splash quiet` when appropriate.

4. **Secure Boot chain** — when loaded via Ubuntu's shim, LamBoot's signing key must be in MOK (not just in the firmware db). The key must NOT have the "Module-signing only" OID — that restricts to kernel module signing and would prevent bootloader loading.

### What systemd-boot and rEFInd Do

| Bootloader | Signing Method | Notes |
|------------|---------------|-------|
| **systemd-boot** | Distro shim + signed binary, or auto-enroll custom keys from ESP (since v252) | Debian Trixie ships signed systemd-boot |
| **rEFInd** | Ships pre-signed with own key + MOK enrollment | `refind-install --shim --localkeys` |
| **Sprout** | Secure Boot "beta" status | Rust UEFI bootloader, still developing SB support |

---

## Security Levels

### Secure Boot is All-or-Nothing

There is no "partial" Secure Boot. When enabled, ALL EFI binaries must be signed and verified. However, practical granularity comes from the chain — each link chooses its verification behavior:

- Firmware verifies shim (or LamBoot directly if key is in db)
- Shim verifies bootloader (via db + MOK)
- Bootloader verifies kernel: on the shim path LamBoot's `secure.rs` calls `ShimLock::Verify` and fails closed (a kernel that does not verify is rejected, not booted); on the direct-firmware path the kernel is handed to firmware `LoadImage`, which verifies it against `db`

### LamBoot's Three Detection States

```rust
enum SecureBootState {
    Disabled,          // SB off or not supported
    ActiveWithShim,    // SB on, loaded via shim (ShimLock protocol available)
    ActiveDirect,      // SB on, loaded directly (self-signed in firmware db)
}
```

### TPM vs Secure Boot

| Feature | Secure Boot | TPM Measured Boot |
|---------|------------|-------------------|
| **Purpose** | PREVENT unauthorized code | RECORD what ran |
| **Enforcement** | Blocks unsigned binaries | Never blocks — advisory only |
| **Verification** | At load time (before execution) | After boot (remote attestation) |
| **LamBoot PCRs** | N/A | PCR 1 (SMBIOS), PCR 4 (kernel), PCR 5 (config), PCR 12 (cmdline), PCR 13 (system extensions) |

Both are complementary. LamBoot implements both.

---

## Action Items

### Immediate

- [x] Signing pipeline works (`sign-lamboot.sh`)
- [x] SBAT section included in signed binaries
- [x] Three-state Secure Boot detection in `secure.rs`
- [x] ShimLock protocol verification
- [ ] Fix MOK enrollment documentation (note "Module-signing only" OID restriction)
- [x] Create Ubuntu kernel hooks (`/etc/kernel/postinst.d/zz-lamboot`)
- [x] The install script deploys the signed binary, by itself where Secure Boot is on

### Near-Term (Proxmox)

- [x] An OVMF variable store with LamBoot's key for VM templates (`OVMF_VARS_lamboot.fd`)
- [x] Document key enrollment on Proxmox ([OVMF-VARS-PROXMOX.md](OVMF-VARS-PROXMOX.md))
- [ ] Hookscript auto-enrollment option

### Future (Public Distribution)

- [ ] Prepare rhboot/shim-review submission
- [x] LamBoot's own binaries build reproducibly ([REPRODUCIBLE-BUILDS.md](REPRODUCIBLE-BUILDS.md))
- [ ] Set up reproducible Docker build for shim
- [ ] Establish security response process (SBAT generation incrementing)
- [x] `secure_boot_required` holds the menu when Secure Boot is off

---

## See Also

- [Security Guide](SECURITY-GUIDE.md) — TPM, crash loop, boot counting
- [Install Reference](INSTALL-REFERENCE.md) — lamboot-install CLI
- [Proxmox Guide](PROXMOX-GUIDE.md) — VM deployment

---

## Operator tooling — `lamboot-signing-keys`

The strategy described in this document is consumed at the user level by
the `lamboot-signing-keys` tool in the companion toolkit (shipped in the
`lamboot-tools` package; see [`LAMBOOT-TOOLS-OVERVIEW.md`](LAMBOOT-TOOLS-OVERVIEW.md)).

Relevant subcommands:

- **`sign-binary`** — signs a PE binary with `.sbat` injection per the
  policy described under "SBAT" here. Resolution order for SBAT contents:
  `--sbat-file PATH > --sbat "csv"` > `/etc/lamboot/sbat.csv` > built-in
  default. Preserves any existing `.sbat` section.
- **`rotate {db,kek,pk}`** — rotates a key.
  Cross-signs with the parent key (db ← KEK, KEK ← PK, PK self-signed with
  warning). Records a `rotation.json` manifest.
- **`inspect`** and **`status`** — show a key's or certificate's details and
  what's enrolled on this machine.

The tool is one safe execution path; hand-run `sbsign` + `objcopy` remains
equally valid. Canonical key-handling procedure lives in
[`KEY-GENERATION.md`](KEY-GENERATION.md).

Tool-level documentation lives with the [`lamboot-tools`](https://github.com/lamco-admin/lamboot-tools) repository.
