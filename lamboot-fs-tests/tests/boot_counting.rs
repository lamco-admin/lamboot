//! Boot-counting renames, checked against the UAPI.1 Boot Loader
//! Specification ("Boot counting") and systemd's Automatic Boot Assessment:
//! each attempt turns `name+LEFT[-DONE]` into `name+(LEFT-1)-(DONE+1)`, so
//! `+3` is followed by `+2-1`, `+1-2` and `+0-3`. systemd-bless-boot and
//! systemd-boot-check-no-failures read the counter in that form.

use std::cell::RefCell;

use lamboot_fs_tests::{
    bli_pure::boot_count_exhausted,
    bls_parse::{bump_boot_counter, next_boot_counter_name, split_boot_counter},
};

fn next(name: &str) -> Option<String> {
    next_boot_counter_name(name)
}

#[test]
fn a_fresh_counter_walks_through_every_spec_state() {
    assert_eq!(next("a+3.conf").as_deref(), Some("a+2-1.conf"));
    assert_eq!(next("a+2-1.conf").as_deref(), Some("a+1-2.conf"));
    assert_eq!(next("a+1-2.conf").as_deref(), Some("a+0-3.conf"));
    assert_eq!(next("a+0-3.conf"), None);
}

#[test]
fn the_walk_ends_in_a_name_the_menu_treats_as_bad() {
    let mut name = String::from("a+3.conf");
    while let Some(n) = next(&name) {
        name = n;
    }
    assert_eq!(name, "a+0-3.conf");
    assert!(boot_count_exhausted(&name));
    let (base, counter) = split_boot_counter("a+0-3");
    assert_eq!((base, counter), ("a", Some((0, 3))));
}

#[test]
fn an_entry_already_at_zero_is_left_alone() {
    assert_eq!(next("a+0.conf"), None);
    assert_eq!(next("a+0-0.conf"), None);
    assert_eq!(next("a+00-07.conf"), None);
}

#[test]
fn a_single_try_goes_straight_to_bad() {
    assert_eq!(next("a+1.conf").as_deref(), Some("a+0-1.conf"));
}

#[test]
fn names_without_a_counter_are_not_renamed() {
    assert_eq!(next("a.conf"), None);
    assert_eq!(next("fedora-6.17.9-200.fc43.x86_64.conf"), None);
    assert_eq!(next("debian-7.3.6+deb14-amd64.conf"), None);
}

#[test]
fn malformed_counters_are_not_renamed() {
    for name in [
        "a+.conf",
        "a+x.conf",
        "a+3-.conf",
        "a+3-x.conf",
        "a+-1.conf",
        "a+3-1-2.conf",
        "a+ 3.conf",
        "a+3",
        "a+3.txt",
        "a+3.conf.bak",
        "+.conf",
        ".conf",
        "",
        "a+99999999999.conf",
    ] {
        assert_eq!(next(name), None, "{name}");
    }
}

#[test]
fn a_dash_or_plus_in_the_name_does_not_change_the_counter() {
    assert_eq!(
        next("debian-12+3.conf").as_deref(),
        Some("debian-12+2-1.conf")
    );
    assert_eq!(
        next("debian-7.3.6+deb14-amd64+3.conf").as_deref(),
        Some("debian-7.3.6+deb14-amd64+2-1.conf")
    );
    assert_eq!(next("a-1-22+2-1.conf").as_deref(), Some("a-1-22+1-2.conf"));
}

#[test]
fn counter_widths_are_kept() {
    assert_eq!(next("a+03.conf").as_deref(), Some("a+02-01.conf"));
    assert_eq!(next("a+10.conf").as_deref(), Some("a+09-01.conf"));
    assert_eq!(next("a+10-00.conf").as_deref(), Some("a+09-01.conf"));
    assert_eq!(next("a+3-00.conf").as_deref(), Some("a+2-01.conf"));
    assert_eq!(next("a+01-0098.conf").as_deref(), Some("a+00-0099.conf"));
}

#[test]
fn tries_done_stops_at_the_largest_number_its_width_holds() {
    assert_eq!(next("a+2-9.conf").as_deref(), Some("a+1-9.conf"));
    assert_eq!(next("a+2-99.conf").as_deref(), Some("a+1-99.conf"));
}

#[test]
fn unified_kernel_image_names_follow_the_same_rule() {
    assert_eq!(next("ci+3.efi").as_deref(), Some("ci+2-1.efi"));
    assert_eq!(next("ci+2-1.efi").as_deref(), Some("ci+1-2.efi"));
    assert_eq!(next("ci+0-3.efi"), None);
    assert_eq!(next("ci+3.EFI").as_deref(), Some("ci+2-1.EFI"));
    assert_eq!(next("ci.efi"), None);
}

#[test]
fn a_successful_rename_reports_the_new_name_and_asks_for_exactly_that_rename() {
    let seen = RefCell::new(Vec::new());
    let out = bump_boot_counter("a+3.conf", |old, new| -> Result<(), ()> {
        seen.borrow_mut().push((old.to_string(), new.to_string()));
        Ok(())
    });
    assert_eq!(out.as_deref(), Some("a+2-1.conf"));
    assert_eq!(
        seen.into_inner(),
        vec![("a+3.conf".to_string(), "a+2-1.conf".to_string())]
    );
}

#[test]
fn a_rename_that_fails_on_a_read_only_volume_gives_none_and_does_not_panic() {
    let out = bump_boot_counter("a+3.conf", |_, _| Err("write-protected"));
    assert_eq!(out, None);
}

#[test]
fn nothing_is_renamed_for_names_without_tries_left() {
    for name in ["a.conf", "a+0-3.conf", "a+0.conf", "a+x.conf"] {
        let out = bump_boot_counter(name, |_, _| -> Result<(), ()> {
            panic!("rename must not run for {name}")
        });
        assert_eq!(out, None, "{name}");
    }
}
