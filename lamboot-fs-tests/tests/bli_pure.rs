//! Host tests for the Boot Loader Interface vocabulary in
//! `lamboot-core/src/bli_pure.rs`, included verbatim via `#[path]`.
//!
//! Dual contract: the identifiers, timeouts and request matching follow
//! systemd's BOOT_LOADER_INTERFACE.md so `bootctl` and `systemctl reboot
//! --boot-loader-entry=` work with LamBoot (flexibility), and LamBoot never
//! claims a feature it doesn't implement or lets a request pick an entry the
//! interface says it must skip (security).

use lamboot_fs_tests::{
    bli_pure::{
        auto_id, boot_count_exhausted, conf_id, decode_utf16_nul, glob_match, last_booted,
        parse_timeout, pick_entry, timeout_ms, uki_stem, utf16_nul, utf16_nul_list, LastBooted,
        PickedBy, Requests, SetAside, TimeoutRequest, LAMBOOT_FEATURES,
    },
    default_pick_pure::without_suffix,
};

fn ids(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| (*s).to_string()).collect()
}

// ---- identifiers ----

#[test]
fn conf_entries_are_named_as_systemd_boot_names_them() {
    assert_eq!(
        conf_id("Fedora-6.17.1-300.fc43.conf"),
        "fedora-6.17.1-300.fc43.conf"
    );
    assert_eq!(conf_id("arch+3-1.conf"), "arch.conf");
    assert_eq!(conf_id("arch+2.CONF"), "arch.conf");
    assert_eq!(conf_id("linux@1.conf"), "linux@1.conf");
    assert_eq!(
        conf_id("debian-7.3.6+0-amd64.conf"),
        "debian-7.3.6+0-amd64.conf"
    );
}

#[test]
fn entries_lamboot_found_itself_get_the_auto_prefix() {
    assert_eq!(auto_id("windows"), "auto-windows");
    assert_eq!(auto_id("tool-diag-shell.efi"), "auto-tool-diag-shell.efi");
    assert_eq!(auto_id("auto-already"), "auto-already");
    assert_eq!(uki_stem("/EFI/Linux/x.EFI"), "x");
}

#[test]
fn the_old_form_of_an_identifier_drops_only_the_suffix() {
    assert_eq!(without_suffix("a.conf"), "a");
    assert_eq!(without_suffix("a.efi"), "a");
    assert_eq!(without_suffix("a.efi@rescue"), "a@rescue");
    assert_eq!(without_suffix("a.conf.efi"), "a.conf");
    assert_eq!(without_suffix("auto-windows"), "auto-windows");
}

#[test]
fn both_forms_of_an_identifier_select_an_entry_without_regard_to_case() {
    let list = ids(&["arch.conf", "arch.efi", "arch.efi@rescue"]);
    let pick = |wanted| {
        pick_entry(
            &list,
            &[],
            &[],
            SetAside {
                exhausted: &[false; 3],
                refused: &[],
            },
            Requests {
                system_failure: None,
                one_shot: Some(wanted),
                preferred: None,
                default: None,
            },
        )
        .map(|p| p.0)
    };
    assert_eq!(pick("arch.efi"), Some(1));
    assert_eq!(pick("ARCH.EFI@Rescue"), Some(2));
    assert_eq!(pick("arch@rescue"), Some(2));
    assert_eq!(pick("arch"), Some(0), "the first listed, as with any tie");
    assert_eq!(pick("arch.conf"), Some(0));
}

#[test]
fn a_published_name_wins_over_another_entry_s_old_one() {
    let list = ids(&["x.efi.conf", "x.efi"]);
    let got = pick_entry(
        &list,
        &[],
        &[],
        SetAside {
            exhausted: &[false; 2],
            refused: &[],
        },
        Requests {
            system_failure: None,
            one_shot: None,
            preferred: None,
            default: Some("x.efi"),
        },
    );
    assert_eq!(got, Some((1, PickedBy::Default)));
}

#[test]
fn last_booted_is_kept_only_for_saved() {
    let call = |one_shot, default, saved| last_booted(one_shot, None, default, saved, "a.conf");
    assert_eq!(call(None, Some("@saved"), None), LastBooted::Store);
    assert_eq!(
        call(None, Some("@SAVED"), Some("b.conf")),
        LastBooted::Store
    );
    assert_eq!(call(None, Some("@saved"), Some("a.conf")), LastBooted::Keep);
    assert_eq!(
        call(None, Some("b.conf"), Some("b.conf")),
        LastBooted::Remove
    );
    assert_eq!(call(None, None, None), LastBooted::Keep);
    assert_eq!(
        call(Some("a.conf"), Some("@saved"), Some("b.conf")),
        LastBooted::Keep
    );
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
        &[],
        SetAside {
            exhausted: &none,
            refused: &[],
        },
        Requests {
            system_failure: None,
            one_shot: Some("auto-windows"),
            preferred: Some("fedora-6.16"),
            default: Some("fedora-6.17"),
        },
    );
    assert_eq!(got, Some((2, PickedBy::OneShot)));
}

#[test]
fn preferred_skips_an_entry_out_of_boot_count_tries_and_default_does_not() {
    let list = ids(&["fedora-6.17", "fedora-6.16"]);
    let exhausted = vec![true, false];
    assert_eq!(
        pick_entry(
            &list,
            &[],
            &[],
            SetAside {
                exhausted: &exhausted,
                refused: &[]
            },
            Requests {
                system_failure: None,
                one_shot: None,
                preferred: Some("fedora-*"),
                default: None
            }
        ),
        Some((1, PickedBy::Preferred))
    );
    assert_eq!(
        pick_entry(
            &list,
            &[],
            &[],
            SetAside {
                exhausted: &exhausted,
                refused: &[]
            },
            Requests {
                system_failure: None,
                one_shot: None,
                preferred: None,
                default: Some("fedora-6.17")
            }
        ),
        Some((0, PickedBy::Default))
    );
}

#[test]
fn a_glob_picks_the_first_entry_in_menu_order() {
    let list = ids(&["debian-7.0", "debian-6.19"]);
    assert_eq!(
        pick_entry(
            &list,
            &[],
            &[],
            SetAside {
                exhausted: &[false, false],
                refused: &[]
            },
            Requests {
                system_failure: None,
                one_shot: None,
                preferred: None,
                default: Some("debian-*")
            }
        ),
        Some((0, PickedBy::Default))
    );
}

#[test]
fn a_request_naming_lamboots_old_bls_id_still_matches() {
    let list = ids(&["fedora-6.17"]);
    let own = ids(&["bls-fedora-6.17"]);
    assert_eq!(
        pick_entry(
            &list,
            &own,
            &[],
            SetAside {
                exhausted: &[false],
                refused: &[]
            },
            Requests {
                system_failure: None,
                one_shot: Some("bls-fedora-6.17"),
                preferred: None,
                default: None
            }
        ),
        Some((0, PickedBy::OneShot))
    );
}

#[test]
fn an_unknown_request_picks_nothing() {
    let list = ids(&["fedora-6.17"]);
    assert_eq!(
        pick_entry(
            &list,
            &[],
            &[],
            SetAside {
                exhausted: &[false],
                refused: &[]
            },
            Requests {
                system_failure: None,
                one_shot: Some("gone"),
                preferred: None,
                default: Some("also-gone")
            }
        ),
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
    // counting (4), XBOOTLDR (5), random seed (6), sort-key (8), @saved (9),
    // ShimRetainProtocol (12), multi-profile UKIs (14), the BLS uki field
    // (16), active PCR banks (18), preferred entry (19), add-ons of an entry
    // factory reset (22), add-ons of an entry (24).
    let expected: u64 = [0, 1, 2, 3, 4, 5, 6, 8, 9, 12, 14, 16, 18, 19, 22, 24]
        .iter()
        .map(|bit| 1u64 << bit)
        .sum();
    assert_eq!(LAMBOOT_FEATURES, expected);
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

#[test]
fn a_request_for_a_refused_entry_falls_through() {
    let list = ids(&["addon.conf", "plain.conf"]);
    let pick = |one_shot, default| {
        pick_entry(
            &list,
            &[],
            &[],
            SetAside {
                exhausted: &[],
                refused: &[true, false],
            },
            Requests {
                system_failure: None,
                one_shot,
                preferred: None,
                default,
            },
        )
    };
    assert_eq!(pick(Some("addon.conf"), None), None);
    assert_eq!(
        pick(Some("addon.conf"), Some("plain.conf")),
        Some((1, PickedBy::Default))
    );
    assert_eq!(pick(Some("*.conf"), None), Some((1, PickedBy::OneShot)));
}

#[test]
fn the_system_failure_entry_wins_over_every_other_request() {
    let list = ids(&["linux.conf", "rescue.conf"]);
    let got = pick_entry(
        &list,
        &[],
        &[],
        SetAside::default(),
        Requests {
            system_failure: Some("rescue.conf"),
            one_shot: Some("linux.conf"),
            preferred: None,
            default: Some("linux.conf"),
        },
    );
    assert_eq!(got, Some((1, PickedBy::SystemFailure)));
    assert_eq!(PickedBy::SystemFailure.variable(), "LoaderEntrySysFail");
}

#[test]
fn a_system_failure_entry_that_is_gone_leaves_the_one_shot_request() {
    let list = ids(&["linux.conf", "rescue.conf"]);
    let got = pick_entry(
        &list,
        &[],
        &[],
        SetAside::default(),
        Requests {
            system_failure: Some("gone.conf"),
            one_shot: Some("rescue.conf"),
            ..Requests::default()
        },
    );
    assert_eq!(got, Some((1, PickedBy::OneShot)));
}

#[test]
fn keyboard_and_smbios_features_are_claimed_only_when_they_work() {
    use lamboot_fs_tests::bli_pure::features;
    let layout = 1 << 20;
    let smbios = 1 << 21;
    let factory_reset = 1 << 22;
    let menu_disabled = 1 << 13;
    assert_eq!(
        features(false, false) & (layout | smbios | menu_disabled),
        0
    );
    assert_eq!(features(true, false) & (layout | smbios), layout);
    assert_eq!(features(false, true) & (layout | smbios), smbios);
    assert_ne!(features(false, false) & factory_reset, 0);
}

#[test]
fn booleans_are_read_as_systemd_spells_them() {
    use lamboot_fs_tests::bli_pure::parse_boolean;
    for yes in ["1", "yes", "Y", "true", "T", "on"] {
        assert_eq!(parse_boolean(yes), Some(true), "{yes}");
    }
    for no in ["0", "no", "n", "False", "f", "off"] {
        assert_eq!(parse_boolean(no), Some(false), "{no}");
    }
    for neither in ["", "2", "yes please", " 1"] {
        assert_eq!(parse_boolean(neither), None, "{neither}");
    }
}
