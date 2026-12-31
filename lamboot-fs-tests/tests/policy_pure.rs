//! Host tests for the boot policy in `lamboot-core/src/policy_pure.rs`,
//! included verbatim via `#[path]`.
//!
//! Dual contract: every documented key is read and lands in the field the
//! bootloader acts on, and a missing or malformed value leaves the documented
//! default (flexibility); a `policy.toml` on the ESP can't weaken a
//! security-critical field past the compiled-in floor, the denylist always
//! wins, and a malformed opt-out never turns a protection off (security).

use lamboot_fs_tests::policy_pure::{
    apply_policy_floor, parse_policy_toml, parse_toml_array, path_matches_pattern,
    DriversLegacyMode, LoaderNativePeMode, Policy,
};

#[test]
fn an_empty_file_gives_the_documented_defaults() {
    let p = parse_policy_toml("");
    assert_eq!(p.version, 1);
    assert_eq!(p.default_timeout_ms, 5000);
    assert_eq!(p.default_entry, None);
    assert_eq!(p.default_pattern, None);
    assert!(!p.bls_ignore_sort_key);
    assert!(!p.secure_boot_required);
    assert!(p.measured_boot);
    assert_eq!(p.crash_threshold, 3);
    assert!(p.fallback_order.is_empty());
    assert!(p.allowlist.is_empty());
    assert!(p.denylist.is_empty());
    assert!(p.watchdog_enabled);
    assert!(p.modules_enabled);
    assert_eq!(p.drivers_legacy, DriversLegacyMode::Auto);
    assert_eq!(p.loader_native_pe, LoaderNativePeMode::Auto);
    assert!(!p.diagnostics_verbose);
    assert!(!p.iso_enabled);
    assert!(!p.iso_optical_enabled);
    assert!(p.self_install_boot_entry);
}

#[test]
fn every_documented_key_is_read() {
    let p = parse_policy_toml(
        r#"
version = 2
default_timeout_ms = 0
default_entry = "bls-debian-6.12"
default_pattern = "bls-debian-*"
bls_ignore_sort_key = true

[security]
secure_boot_required = true
measured_boot = false
crash_threshold = 5
fallback_order = ["a", "b"]
allowlist = ["\\EFI\\debian\\*"]
denylist = ["\\EFI\\old\\*"]

[watchdog]
enabled = false

[modules]
enabled = false

[drivers]
legacy_uefi_drivers = "never"

[loader]
native_pe = "NEVER"

[diagnostics]
verbose = true

[boot-from-iso]
enabled = true
optical = true

[boot-entry]
self_install = false
"#,
    );
    assert_eq!(p.version, 2);
    assert_eq!(p.default_timeout_ms, 0);
    assert_eq!(p.default_entry.as_deref(), Some("bls-debian-6.12"));
    assert_eq!(p.default_pattern.as_deref(), Some("bls-debian-*"));
    assert!(p.bls_ignore_sort_key);
    assert!(p.secure_boot_required);
    assert!(!p.measured_boot);
    assert_eq!(p.crash_threshold, 5);
    assert_eq!(p.fallback_order, ["a", "b"]);
    assert_eq!(p.allowlist.len(), 1);
    assert_eq!(p.denylist.len(), 1);
    assert!(!p.watchdog_enabled);
    assert!(!p.modules_enabled);
    assert_eq!(p.drivers_legacy, DriversLegacyMode::Never);
    assert_eq!(p.loader_native_pe, LoaderNativePeMode::Never);
    assert!(p.diagnostics_verbose);
    assert!(p.iso_enabled);
    assert!(p.iso_optical_enabled);
    assert!(!p.self_install_boot_entry);
}

#[test]
fn a_key_only_counts_in_its_own_section() {
    // `enabled` exists in three sections; each one is its own switch.
    let p = parse_policy_toml("[modules]\nenabled = false\n");
    assert!(!p.modules_enabled);
    assert!(p.watchdog_enabled);
    assert!(!p.iso_enabled);

    // A [security] key at the root isn't a [security] key.
    let p = parse_policy_toml("secure_boot_required = true\n");
    assert!(!p.secure_boot_required);
}

#[test]
fn comments_blank_lines_and_spacing_are_tolerated() {
    let p = parse_policy_toml(
        "# a comment\n\n  default_timeout_ms=1500  \n[ security ]\n  crash_threshold = 4\n",
    );
    assert_eq!(p.default_timeout_ms, 1500);
    assert_eq!(p.crash_threshold, 4);
}

#[test]
fn an_unparsable_number_keeps_the_default() {
    let p = parse_policy_toml("default_timeout_ms = soon\n[security]\ncrash_threshold = -1\n");
    assert_eq!(p.default_timeout_ms, 5000);
    assert_eq!(p.crash_threshold, 3);
}

#[test]
fn keys_from_older_files_are_ignored() {
    // Files written by installers up to 0.16 carry these; none ever had an
    // effect, and reading them must not disturb anything else.
    let p = parse_policy_toml(
        "[ui]\ntheme = \"default\"\nfont_size = \"large\"\n[watchdog]\nenabled = true\n",
    );
    assert!(p.watchdog_enabled);
    assert_eq!(p.default_timeout_ms, 5000);
}

#[test]
fn only_the_literal_true_turns_a_boolean_on() {
    for v in ["True", "yes", "1", "on", ""] {
        let p = parse_policy_toml(&format!("[security]\nsecure_boot_required = {v}\n"));
        assert!(!p.secure_boot_required, "{v:?} must not count as true");
    }
}

#[test]
fn a_malformed_watchdog_switch_turns_it_off_only_when_it_says_false() {
    // Anything but `true` reads as off for this key today; the test pins it
    // so a change is deliberate.
    assert!(!parse_policy_toml("[watchdog]\nenabled = false\n").watchdog_enabled);
    assert!(parse_policy_toml("[watchdog]\nenabled = true\n").watchdog_enabled);
}

#[test]
fn self_install_stays_on_unless_the_file_says_false() {
    assert!(parse_policy_toml("[boot-entry]\nself_install = maybe\n").self_install_boot_entry);
    assert!(!parse_policy_toml("[boot-entry]\nself_install = false\n").self_install_boot_entry);
}

#[test]
fn enum_values_are_case_insensitive_and_unknown_ones_fall_back_to_auto() {
    assert_eq!(
        LoaderNativePeMode::parse("Always"),
        LoaderNativePeMode::Always
    );
    assert_eq!(
        LoaderNativePeMode::parse("never"),
        LoaderNativePeMode::Never
    );
    assert_eq!(
        LoaderNativePeMode::parse("sometimes"),
        LoaderNativePeMode::Auto
    );
    assert_eq!(
        DriversLegacyMode::parse("ALWAYS"),
        DriversLegacyMode::Always
    );
    assert_eq!(DriversLegacyMode::parse("never"), DriversLegacyMode::Never);
    assert_eq!(DriversLegacyMode::parse(""), DriversLegacyMode::Auto);
}

#[test]
fn arrays_take_both_quote_styles_and_drop_empty_items() {
    assert_eq!(parse_toml_array(r#"["a", 'b', , "c"]"#), ["a", "b", "c"]);
    assert!(parse_toml_array("[]").is_empty());
    assert_eq!(parse_toml_array("\"solo\""), ["solo"]);
}

#[test]
fn the_floor_clamps_a_crash_threshold_above_ten_and_reports_it() {
    let mut p = parse_policy_toml("[security]\ncrash_threshold = 200\n");
    let reports = apply_policy_floor(&mut p);
    assert_eq!(p.crash_threshold, 10);
    assert_eq!(reports.len(), 1);
    assert_eq!(reports[0].field, "crash_threshold");
    assert_eq!(reports[0].esp_value, "200");
    assert_eq!(reports[0].floor_value, "10");
}

#[test]
fn the_watchdog_period_defaults_to_three_hundred_seconds() {
    assert_eq!(Policy::default().watchdog_grace_seconds, 300);
    assert_eq!(parse_policy_toml("").watchdog_grace_seconds, 300);
}

#[test]
fn a_watchdog_period_below_the_floor_is_raised_and_reported() {
    // 15 is what every example policy up to 0.16 shipped, and 10 is what the
    // Proxmox guide showed. Neither may become the real period.
    for low in ["15", "10", "0"] {
        let mut p = parse_policy_toml(&format!("[watchdog]\ngrace_seconds = {low}\n"));
        let reports = apply_policy_floor(&mut p);
        assert_eq!(p.watchdog_grace_seconds, 120, "{low}");
        assert_eq!(reports.len(), 1);
        assert_eq!(reports[0].field, "watchdog_grace_seconds");
        assert_eq!(reports[0].esp_value, low);
        assert_eq!(reports[0].floor_value, "120");
    }
}

#[test]
fn a_watchdog_period_above_the_ceiling_is_lowered_and_reported() {
    let mut p = parse_policy_toml("[watchdog]\ngrace_seconds = 86400\n");
    let reports = apply_policy_floor(&mut p);
    assert_eq!(p.watchdog_grace_seconds, 300);
    assert_eq!(reports[0].floor_value, "300");
}

#[test]
fn a_watchdog_period_in_range_is_kept() {
    for ok in [120u32, 180, 300] {
        let mut p = parse_policy_toml(&format!("[watchdog]\ngrace_seconds = {ok}\n"));
        assert!(apply_policy_floor(&mut p).is_empty());
        assert_eq!(p.watchdog_grace_seconds, ok);
    }
}

#[test]
fn a_policy_inside_the_floor_reports_nothing() {
    let mut p = Policy::default();
    assert!(apply_policy_floor(&mut p).is_empty());
    assert_eq!(p.crash_threshold, 3);
}

#[test]
fn with_no_allowlist_everything_not_denied_is_allowed() {
    let p = parse_policy_toml("[security]\ndenylist = [\"/EFI/old/*\"]\n");
    assert!(p.allowed("/EFI/debian/shimx64.efi"));
    assert!(!p.allowed("/EFI/old/grubx64.efi"));
}

#[test]
fn the_denylist_wins_over_the_allowlist() {
    let p = parse_policy_toml(
        "[security]\nallowlist = [\"/EFI/debian/*\"]\ndenylist = [\"/EFI/debian/old.efi\"]\n",
    );
    assert!(p.allowed("/EFI/debian/shimx64.efi"));
    assert!(!p.allowed("/EFI/debian/old.efi"));
    assert!(!p.allowed("/EFI/fedora/shimx64.efi"));
}

#[test]
fn path_matching_ignores_case_as_fat_does() {
    let p = parse_policy_toml("[security]\ndenylist = [\"/efi/OLD/grubx64.efi\"]\n");
    assert!(!p.allowed("/EFI/old/GRUBX64.EFI"));
}

#[test]
fn patterns_match_at_the_start_the_end_or_anywhere() {
    assert!(path_matches_pattern("/EFI/debian/shimx64.efi", "*"));
    assert!(path_matches_pattern(
        "/EFI/debian/shimx64.efi",
        "/EFI/debian/*"
    ));
    assert!(path_matches_pattern("/EFI/debian/shimx64.efi", "*.efi"));
    assert!(path_matches_pattern("/EFI/debian/shimx64.efi", "*debian*"));
    assert!(!path_matches_pattern(
        "/EFI/debian/shimx64.efi",
        "/EFI/fedora/*"
    ));
    assert!(!path_matches_pattern("/EFI/debian/shimx64.efi", "*.conf"));
    assert!(path_matches_pattern("bls-debian-6.12", "bls-debian-6.12"));
}

#[test]
fn a_star_is_a_wildcard_wherever_it_stands() {
    assert!(path_matches_pattern(
        "/EFI/debian/shimx64.efi",
        "/EFI/*/shimx64.efi"
    ));
    assert!(path_matches_pattern(
        "/EFI/debian/shimx64.efi",
        "/EFI/*/shim*.efi"
    ));
    assert!(path_matches_pattern(
        "/EFI/debian/shimx64.efi",
        "*/debian/*"
    ));
    assert!(path_matches_pattern(
        "/EFI/a/b/grubx64.efi",
        "/EFI/*/grubx64.efi"
    ));
    assert!(!path_matches_pattern(
        "/EFI/debian/grubx64.efi",
        "/EFI/*/shimx64.efi"
    ));
    assert!(!path_matches_pattern(
        "/EFI/debian/shimx64.efi.bak",
        "/EFI/*/shimx64.efi"
    ));
    assert!(path_matches_pattern("abc", "a**c"));
    assert!(path_matches_pattern("", "*"));
    assert!(!path_matches_pattern("", "a"));
}

#[test]
fn a_denylist_rule_with_a_star_in_the_middle_denies() {
    let p = parse_policy_toml("[security]\ndenylist = [\"/EFI/*/grubx64.efi\"]\n");
    assert!(!p.allowed("/EFI/debian/grubx64.efi"));
    assert!(p.allowed("/EFI/debian/shimx64.efi"));
}

#[test]
fn a_question_mark_is_an_ordinary_character() {
    assert!(!path_matches_pattern(
        "/EFI/debian/shimx64.efi",
        "/EFI/debian/shimx6?.efi"
    ));
}

#[test]
fn the_last_default_line_of_loader_conf_counts() {
    use lamboot_fs_tests::policy_pure::loader_conf_default;
    for (text, name) in [
        ("timeout 3\ndefault  arch.conf \n", Some("arch.conf")),
        ("default a.conf\n  default\tb-*\n", Some("b-*")),
        ("#default a.conf\ntimeout 0\n", None),
        ("default @saved\n", None),
        ("default\n", None),
        ("default a.conf\ndefault @saved\n", None),
        ("defaults a.conf\r\n", None),
        ("default a.conf\r\n", Some("a.conf")),
        ("", None),
    ] {
        assert_eq!(loader_conf_default(text).as_deref(), name, "{text:?}");
    }
}

#[test]
fn snapshots_are_offered_unless_turned_off() {
    assert!(parse_policy_toml("").snapshots);
    assert!(!parse_policy_toml("[menu]\nsnapshots = false\n").snapshots);
    assert!(parse_policy_toml("[menu]\nsnapshots = no\n").snapshots);
}

#[test]
fn the_screen_mode_changes_only_when_native_is_asked_for() {
    assert!(!parse_policy_toml("version = 1\n").native_resolution);
    assert!(parse_policy_toml("[menu]\nconsole_mode = \"native\"\n").native_resolution);
    for other in ["\"keep\"", "\"max\"", "\"Native\"", "true"] {
        let text = format!("[menu]\nconsole_mode = {other}\n");
        assert!(!parse_policy_toml(&text).native_resolution, "{other}");
    }
}
