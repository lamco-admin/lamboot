//! Host unit tests for the `reason=` code the trust log gives an LV that
//! failed to open.
//!
//! The module lives at `lamboot-core/src/lv_open_reason_pure.rs` and is
//! included verbatim via `#[path]`. The codes are a stable vocabulary that
//! audit tooling greps, so every one is pinned here as a literal. The messages
//! lamlvm builds are pinned as literals too: lamlvm 0.2.0 produces them as
//! `&'static str`, so a rewording upstream has to fail a test here instead of
//! quietly turning into `unsupported_other`. The real-lamlvm cases that build
//! each error from an image are in `reader_tests::lvm_images`.

use lamboot_fs_tests::lv_open_reason_pure::{self as reason, unsupported_reason};

#[test]
fn every_message_lamboot_builds_has_its_own_code() {
    for (message, code) in [
        (reason::NO_SUCH_LV, "no_such_lv"),
        (reason::CACHE_ORIGIN, "refused_cache_origin"),
        (reason::SNAPSHOT_STORE, "refused_snapshot_store"),
        (reason::MERGE_PENDING, "refused_merge_pending"),
        (reason::SEGMENT_COUNT_MISMATCH, "refused_segments"),
        (reason::SEGMENTS_NOT_CONTIGUOUS, "refused_segments"),
        (reason::UNKNOWN_LAYOUT, "unknown_layout"),
        (reason::UNKNOWN_PV_ERROR, "unknown_layout"),
        (reason::UNKNOWN_REFUSAL, "unknown_layout"),
        (reason::NO_KNOWN_FILESYSTEM, "unknown_fs"),
    ] {
        assert_eq!(unsupported_reason(message), code, "{message}");
    }
}

#[test]
fn the_wording_lamlvm_0_2_0_uses_maps_to_its_code() {
    for (message, code) in [
        ("segment is not linear", "not_linear"),
        (
            "segment data is on a different PV than the one opened",
            "other_pv",
        ),
        ("no RAID1 leg is on the PV opened", "other_pv"),
    ] {
        assert_eq!(unsupported_reason(message), code, "{message}");
    }
}

#[test]
fn a_message_nothing_knows_is_unsupported_other_and_never_free_text() {
    for message in [
        "",
        "segment extents overflow",
        "a RAID1 leg doesn't cover its LV",
        "LVM PV: wrong label magic",
        "something lamlvm 0.3 says",
    ] {
        assert_eq!(
            unsupported_reason(message),
            "unsupported_other",
            "{message}"
        );
    }
}

#[test]
fn the_codes_are_a_fixed_set_of_lowercase_tokens() {
    let known = [
        "no_such_lv",
        "not_linear",
        "other_pv",
        "refused_cache_origin",
        "refused_snapshot_store",
        "refused_merge_pending",
        "refused_segments",
        "unknown_layout",
        "unknown_fs",
        "unsupported_other",
    ];
    for message in ["", "x y z", "segment is not linear", reason::NO_SUCH_LV] {
        let code = unsupported_reason(message);
        assert!(known.contains(&code), "{code}");
        assert!(code.bytes().all(|b| b.is_ascii_lowercase() || b == b'_'));
    }
}
