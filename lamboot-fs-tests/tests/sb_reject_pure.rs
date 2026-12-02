//! Host unit tests for the deterministic Secure-Boot-reject classifier (#17).
//!
//! The module lives at `lamboot-core/src/sb_reject_pure.rs` and is included
//! verbatim into this test crate via `#[path]`. `run_bootloader` computes the
//! two inputs from the real `uefi::Status` (ACCESS_DENIED/SECURITY_VIOLATION)
//! and `secure::SecureBootState`, then acts on the result: on `true` it fails
//! actionably (names the remedies, clears the crash counter, holds the menu)
//! instead of propagating the error into a watchdog reset loop.
//!
//! The classification MUST be true only for a firmware auth failure under
//! ActiveDirect — the one posture where nothing but the firmware `db` could
//! have authenticated the kernel, so a `db` miss is unrecoverable on this
//! system. Every other combination is either not an auth failure or has its
//! own recovery (the native-loader fallback, or a shim/MOK re-verify), so it
//! must NOT be treated as a deterministic dead-end.

use lamboot_fs_tests::sb_reject_pure::is_deterministic_sb_reject;

#[test]
fn auth_failure_under_active_direct_is_deterministic() {
    assert!(is_deterministic_sb_reject(true, true));
}

#[test]
fn auth_failure_without_active_direct_is_not_deterministic() {
    // Same ACCESS_DENIED, but a shim/MOK path (or SB-off) exists to recover.
    assert!(!is_deterministic_sb_reject(true, false));
}

#[test]
fn non_auth_failure_is_never_deterministic() {
    // A missing file / parse error under ActiveDirect is not a db reject and
    // must not be misclassified as an unrecoverable Secure Boot dead-end.
    assert!(!is_deterministic_sb_reject(false, true));
    assert!(!is_deterministic_sb_reject(false, false));
}
