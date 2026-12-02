//! Host tests for the Boot Loader Interface vocabulary in
//! `lamboot-core/src/bli_pure.rs`, included verbatim via `#[path]`.
//!
//! Dual contract: the identifiers, timeouts and request matching follow
//! systemd's BOOT_LOADER_INTERFACE.md so `bootctl` and `systemctl reboot
//! --boot-loader-entry=` work with LamBoot (flexibility), and LamBoot never
//! claims a feature it doesn't implement or lets a request pick an entry the
//! interface says it must skip (security).

use lamboot_fs_tests::bli_pure::{
    bli_id, boot_count_exhausted, decode_utf16_nul, glob_match, parse_timeout, pick_entry,
    timeout_ms, uki_stem, utf16_nul, utf16_nul_list, PickedBy, TimeoutRequest, LAMBOOT_FEATURES,
};

fn ids(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| (*s).to_string()).collect()
}

// ---- identifiers ----

#[test]
fn bls_entries_are_named_by_their_file_name() {
    assert_eq!(
        bli_id("bls-fedora-6.17.1-300.fc43", None),
        "fedora-6.17.1-300.fc43"
    );
}

#[test]
fn ukis_are_named_by_their_file_name_without_efi() {
    let stem = uki_stem("\\EFI\\Linux\\arch-linux.efi");
    assert_eq!(stem, "arch-linux");
    assert_eq!(bli_id("uki-0", Some(stem)), "arch-linux");
    assert_eq!(uki_stem("/EFI/Linux/x.EFI"), "x");
}

#[test]
fn entries_lamboot_found_itself_get_the_auto_prefix() {
    assert_eq!(bli_id("windows", None), "auto-windows");
    assert_eq!(
        bli_id("tool-diag-shell.efi", None),
        "auto-tool-diag-shell.efi"
    );
    assert_eq!(bli_id("auto-already", None), "auto-already");
}

// ---- timeouts ----

#[test]
fn timeout_values_parse_as_the_interface_spells_them() {
    assert_eq!(parse_timeout("5"), Some(TimeoutRequest::Seconds(5)));
    assert_eq!(parse_timeout(" 0 "), Some(TimeoutRequest::Seconds(0)));
    assert_eq!(parse_timeout("menu-force"), Some(TimeoutRequest::MenuForce));
    assert_eq!(
        parse_timeout("menu-hidden"),
        Some(TimeoutRequest::MenuHidden)
    );
    assert_eq!(
        parse_timeout("menu-disabled"),
        Some(TimeoutRequest::MenuDisabled)
    );
    assert_eq!(parse_timeout("soon"), None);
    assert_eq!(parse_timeout("-1"), None);
}

#[test]
fn persistent_zero_boots_at_once_but_one_shot_zero_holds() {
    // LoaderConfigTimeout=0 boots the default at once; the one-shot 0 that
    // `systemctl reboot --boot-loader-menu=0` sets shows the menu indefinitely.
    // LamBoot's 0 is "hold", so "at once" is the shortest positive wait.
    assert_eq!(timeout_ms(TimeoutRequest::Seconds(0), false), 1);
    assert_eq!(timeout_ms(TimeoutRequest::Seconds(0), true), 0);
    assert_eq!(timeout_ms(TimeoutRequest::MenuForce, false), 0);
    assert_eq!(timeout_ms(TimeoutRequest::MenuHidden, true), 1);
    assert_eq!(timeout_ms(TimeoutRequest::Seconds(7), false), 7000);
    assert_eq!(
        timeout_ms(TimeoutRequest::Seconds(u32::MAX), false),
        u32::MAX
    );
}

// ---- requests ----

#[test]
fn one_shot_wins_over_preferred_and_default() {
    let list = ids(&["fedora-6.17", "fedora-6.16", "auto-windows"]);
    let none = vec![false; 3];
    let got = pick_entry(
        &list,
        &[],
        &none,
        Some("auto-windows"),
        Some("fedora-6.16"),
        Some("fedora-6.17"),
    );
    assert_eq!(got, Some((2, PickedBy::OneShot)));
}

#[test]
fn preferred_skips_an_entry_out_of_boot_count_tries_and_default_does_not() {
    let list = ids(&["fedora-6.17", "fedora-6.16"]);
    let exhausted = vec![true, false];
    assert_eq!(
        pick_entry(&list, &[], &exhausted, None, Some("fedora-*"), None),
        Some((1, PickedBy::Preferred))
    );
    assert_eq!(
        pick_entry(&list, &[], &exhausted, None, None, Some("fedora-6.17")),
        Some((0, PickedBy::Default))
    );
}

#[test]
fn a_glob_picks_the_first_entry_in_menu_order() {
    let list = ids(&["debian-7.0", "debian-6.19"]);
    assert_eq!(
        pick_entry(&list, &[], &[false, false], None, None, Some("debian-*")),
        Some((0, PickedBy::Default))
    );
}

#[test]
fn a_request_naming_lamboots_old_bls_id_still_matches() {
    let list = ids(&["fedora-6.17"]);
    let own = ids(&["bls-fedora-6.17"]);
    assert_eq!(
        pick_entry(&list, &own, &[false], Some("bls-fedora-6.17"), None, None),
        Some((0, PickedBy::OneShot))
    );
}

#[test]
fn an_unknown_request_picks_nothing() {
    let list = ids(&["fedora-6.17"]);
    assert_eq!(
        pick_entry(&list, &[], &[false], Some("gone"), None, Some("also-gone")),
        None
    );
}

#[test]
fn boot_counter_names_mark_exhausted_entries() {
    assert!(boot_count_exhausted("fedora-6.17+0.conf"));
    assert!(boot_count_exhausted("fedora-6.17+0-3.conf"));
    assert!(!boot_count_exhausted("fedora-6.17+2-1.conf"));
    assert!(!boot_count_exhausted("fedora-6.17.conf"));
}

#[test]
fn glob_matching() {
    assert!(glob_match("fedora-*", "fedora-6.17"));
    assert!(glob_match("*", ""));
    assert!(glob_match("fe?ora-6.1*", "fedora-6.17"));
    assert!(!glob_match("fedora-*", "debian-6.17"));
    assert!(!glob_match("fedora", "fedora-6.17"));
}

// ---- encodings ----

#[test]
fn strings_round_trip_through_utf16_with_a_nul() {
    let enc = utf16_nul("LamBoot 0.17.0");
    assert_eq!(&enc[enc.len() - 2..], &[0, 0]);
    assert_eq!(decode_utf16_nul(&enc).as_deref(), Some("LamBoot 0.17.0"));
    assert_eq!(decode_utf16_nul(&[0x41]), None, "odd length is unset");
}

#[test]
fn loader_entries_is_each_id_nul_terminated_back_to_back() {
    let enc = utf16_nul_list(&ids(&["a", "bc"]));
    assert_eq!(enc, vec![b'a', 0, 0, 0, b'b', 0, b'c', 0, 0, 0]);
}

// ---- features ----

#[test]
fn features_claim_only_what_lamboot_implements() {
    // Honoured: timeouts (0, 1), default and one-shot entries (2, 3), boot
    // counting (4), XBOOTLDR (5), sort-key (8), ShimRetainProtocol (12),
    // active PCR banks (18), preferred entry (19).
    let expected: u64 = (1 << 0)
        | (1 << 1)
        | (1 << 2)
        | (1 << 3)
        | (1 << 4)
        | (1 << 5)
        | (1 << 8)
        | (1 << 12)
        | (1 << 18)
        | (1 << 19);
    assert_eq!(LAMBOOT_FEATURES, expected);
    // Never claimed: random seed (6), @saved (9), menu-disabled (13),
    // multi-profile UKIs (14), the BLS uki field (16).
    for bit in [6u32, 7, 9, 10, 11, 13, 14, 15, 16, 17, 20, 21] {
        assert_eq!(
            LAMBOOT_FEATURES & (1 << bit),
            0,
            "bit {bit} must not be claimed"
        );
    }
}

#[test]
fn a_plus_that_isnt_a_counter_never_marks_an_entry_exhausted() {
    assert!(boot_count_exhausted("debian+0.conf"));
    assert!(boot_count_exhausted("debian+0-3.conf"));
    assert!(boot_count_exhausted("debian+00-3.conf"));
    assert!(!boot_count_exhausted("debian-7.3.6+0-amd64.conf"));
    assert!(!boot_count_exhausted("debian-7.3.6+deb14-amd64.conf"));
    assert!(!boot_count_exhausted("debian+1-2.conf"));
    assert!(!boot_count_exhausted("debian+0-.conf"));
}
