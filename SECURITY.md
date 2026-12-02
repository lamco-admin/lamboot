# Security Policy

## Reporting a vulnerability

If you believe you've found a security vulnerability in LamBoot, please report it privately, either through GitHub's private vulnerability reporting (the repository's **Security** tab, then **Report a vulnerability**) or by email to **security@lamco.io** (or **office@lamco.io**). We'd like a responsible-disclosure process:

1. Send us a description of the issue, affected versions, and any proof-of-concept.
2. If you email, you can encrypt to the key that signs our releases: `CA11F781516743D5D9A1A12F17B95B68A50CD3A7` (`gpg --recv-keys CA11F781516743D5D9A1A12F17B95B68A50CD3A7`).
3. We aim to acknowledge within 48 hours.
4. We coordinate with you on disclosure timing — typically 60-90 days to allow patching in releases downstream.
5. We credit reporters in the release notes unless you prefer anonymity.

## What counts as a security issue

**In scope:**
- Memory corruption in LamBoot's Rust code (even in `unsafe` blocks)
- Signature verification bypasses or logic errors in LamBoot-specific code
- MOK enrollment flaws in `lamboot-install`
- Trust-evidence log tampering vulnerabilities (beyond its known limit: The log is advisory, neither signed nor measured; see the [threat model](https://lamco.ai/products/lamboot/docs/threat-model/))
- TPM measurement gaps or incorrect PCR extensions
- Filesystem driver invocation flaws specific to LamBoot
- Information disclosure of signing keys or MOK passwords through LamBoot code paths

**Out of scope (report upstream):**
- Bugs in `shim`, `grub`, the Linux kernel, OVMF, UEFI firmware, EfiFs drivers, or other dependencies. Report those to their respective projects.
- The class of "bootloader → kernel handoff is not verified" — this is an ecosystem-wide design reality documented in our [security model](https://lamco.ai/products/lamboot/docs/threat-model/) §3. Not a bug in LamBoot.
- Secure Boot disabled by user (out of scope for any bootloader).

## Supported versions

Only the latest released LamBoot version receives security updates during v0.x; post-v1.0 will adopt a formal N/N-1 support window.

| Version | Supported |
|---|---|
| 0.17.x (current) | ✅ |
| 0.16.x and earlier | ❌ Upgrade to the current release |

## Signing keys

See the [key-generation guide](https://lamco.ai/products/lamboot/docs/key-generation/) for the production key hierarchy (PK/KEK RSA 4096, db RSA 2048 per shim-MOK compatibility constraints).

The public certificate is in each release tarball as `lamboot-signing.der`, for MOK enrollment.

**Key rotation policy:**
- PK/KEK: 10-year validity; rotated only on key compromise or scheduled expiry
- db: 3-year validity; rotation planned for 2029 via KEK re-signing

If the db signing key is compromised, expect an emergency release signed with a new key and an advisory. Machines that trust LamBoot through MOK replace the cert with `mokutil`. Machines that enrolled LamBoot's cert in firmware db need the old cert removed from db, or added to dbx, by whoever holds their KEK; LamBoot doesn't hold a KEK for them. Subscribe to release announcements for advisories.

## What LamBoot does differently

LamBoot is written in Rust with `unsafe` encapsulated in audited primitives. We maintain a trust-evidence log (`\loader\boot-trust.log`) that records every image-authentication decision; we know of no other Linux bootloader that writes a per-image authentication record. See the [threat model](https://lamco.ai/products/lamboot/docs/threat-model/) for the full threat model and our honest statement of what we defend against vs. what remains in the broader ecosystem.
