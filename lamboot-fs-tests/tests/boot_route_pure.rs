//! Host unit tests for the native-vs-firmware load-route decision.
//!
//! The module lives at `lamboot-core/src/boot_route_pure.rs` and is included
//! verbatim into this test crate via `#[path]`. `boot::choose_load_path` adapts
//! the real `LoaderNativePeMode` / `SecureBootState` into these mirror enums and
//! delegates here, so this is the authoritative test of the 9-row truth table
//! (policy `native_pe` × Secure Boot posture).
//!
//! Dual contract: the flexibility rows assert that every legitimate deployment
//! (SB-off homelab, shim-verified enterprise, the operator `always`/`never`
//! escape hatches) takes the route the docs promise; the security rows are
//! every mode under `ActiveDirect` (the C1 fix), which MUST route firmware so
//! the firmware `db` check runs rather than executing an unauthenticated
//! kernel through the native loader.

use lamboot_fs_tests::boot_route_pure::{
    always_refused, decide_load_route, LoadRoute, NativePeMode, SbPosture,
};

// ---- Never: rollback escape hatch — always firmware, every posture ----

#[test]
fn never_disabled_routes_firmware() {
    assert_eq!(
        decide_load_route(NativePeMode::Never, SbPosture::Disabled),
        LoadRoute::Firmware
    );
}

#[test]
fn never_shim_routes_firmware() {
    assert_eq!(
        decide_load_route(NativePeMode::Never, SbPosture::ActiveWithShim),
        LoadRoute::Firmware
    );
}

#[test]
fn never_direct_routes_firmware() {
    assert_eq!(
        decide_load_route(NativePeMode::Never, SbPosture::ActiveDirect),
        LoadRoute::Firmware
    );
}

// ---- Always: operator asks for the native loader; refused only without a verifier ----

#[test]
fn always_disabled_routes_native() {
    assert_eq!(
        decide_load_route(NativePeMode::Always, SbPosture::Disabled),
        LoadRoute::Native
    );
}

#[test]
fn always_shim_routes_native() {
    assert_eq!(
        decide_load_route(NativePeMode::Always, SbPosture::ActiveWithShim),
        LoadRoute::Native
    );
}

#[test]
fn always_direct_routes_firmware() {
    // Secure Boot on, no shim: `always` comes from policy.toml, a plain file
    // anyone who can write the ESP can change, so it can't switch off the
    // firmware db check. Honoring it booted unsigned kernels on machines that
    // report Secure Boot as on.
    assert_eq!(
        decide_load_route(NativePeMode::Always, SbPosture::ActiveDirect),
        LoadRoute::Firmware
    );
}

#[test]
fn always_refused_only_under_active_direct() {
    assert!(always_refused(
        NativePeMode::Always,
        SbPosture::ActiveDirect
    ));
    assert!(!always_refused(NativePeMode::Always, SbPosture::Disabled));
    assert!(!always_refused(
        NativePeMode::Always,
        SbPosture::ActiveWithShim
    ));
    assert!(!always_refused(NativePeMode::Auto, SbPosture::ActiveDirect));
    assert!(!always_refused(
        NativePeMode::Never,
        SbPosture::ActiveDirect
    ));
}

// ---- Auto (default): native unless db-direct with no verifier ----

#[test]
fn auto_disabled_routes_native() {
    assert_eq!(
        decide_load_route(NativePeMode::Auto, SbPosture::Disabled),
        LoadRoute::Native
    );
}

#[test]
fn auto_shim_routes_native() {
    assert_eq!(
        decide_load_route(NativePeMode::Auto, SbPosture::ActiveWithShim),
        LoadRoute::Native
    );
}

#[test]
fn auto_direct_routes_firmware_c1_security_row() {
    // SB on, no shim, operator did NOT assert trust: the native loader performs
    // no cryptographic check, so routing native would execute the kernel
    // unauthenticated — a silent Secure Boot bypass. MUST route firmware.
    assert_eq!(
        decide_load_route(NativePeMode::Auto, SbPosture::ActiveDirect),
        LoadRoute::Firmware
    );
}
