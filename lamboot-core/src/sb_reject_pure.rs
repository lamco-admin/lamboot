//! Layer: 4 (pure) — deterministic Secure-Boot-reject classification.
//!
//! Split out so `lamboot-fs-tests` can include it verbatim via `#[path]` and
//! exercise the classification on the host, keeping this security-relevant
//! decision in one tested place (the sibling of `boot_route_pure`).
//!
//! Under the `ActiveDirect` posture, `boot_route_pure` routes a kernel
//! to firmware `BS->LoadImage` so the firmware `db` check runs (the C1
//! must-reject rows). A stock distro kernel is signed by a key that lives in
//! shim's vendor CA or MOK, not in `db`, so firmware returns `ACCESS_DENIED` /
//! `SECURITY_VIOLATION`. That failure is *deterministic*: no retry on this
//! system can make the kernel pass, so the boot must fail actionably — surface
//! the operator remedy, do not count it as a crash — rather than propagate an
//! error into a watchdog reset loop.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

/// Is a firmware `BS->LoadImage` failure a deterministic Secure Boot `db`
/// reject that retrying can never fix?
///
/// * `firmware_auth_failure` — the load returned `ACCESS_DENIED` or
///   `SECURITY_VIOLATION` (firmware refused to authenticate the image).
/// * `posture_is_active_direct` — Secure Boot is on with no shim in the chain,
///   so nothing but the firmware `db` could have authenticated the kernel.
///
/// Both together mean the kernel is not in `db` and no shim/MOK path exists to
/// vouch for it on this system. The only remedies are changes the operator
/// makes outside LamBoot (install a shim and enroll the distro key in MOK, or
/// sign the kernel with a key in `db`), so the boot must halt actionably
/// instead of reset-looping.
///
/// A firmware auth failure under any *other* posture (SB off, or shim in the
/// chain) is NOT classified deterministic here — those have their own recovery
/// (the native-loader fallback, or a shim/MOK re-verify) and may be transient.
pub fn is_deterministic_sb_reject(
    firmware_auth_failure: bool,
    posture_is_active_direct: bool,
) -> bool {
    firmware_auth_failure && posture_is_active_direct
}
