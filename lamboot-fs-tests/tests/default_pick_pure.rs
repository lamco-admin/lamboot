//! Which entry starts when nothing else decides.
//!
//! Entries are parsed by the real parser and listed as discovery lists them:
//! each volume sorted by `bls_sort_compare` and the volumes concatenated, then
//! the UKIs.

use lamboot_fs_tests::{
    bli_pure,
    bls_parse::{bls_sort_compare, BlsEntry},
    default_pick_pure::{holds_for_refused, newest_kernel, pick_default, Candidate, KernelFacts},
    policy_pure::path_matches_pattern,
};

struct Listed {
    id: String,
    aliases: Vec<String>,
    kernel: Option<KernelFacts>,
    usable: bool,
}

fn conf(name: &str, mid: &str, version: &str, options: &str) -> BlsEntry {
    let mut text = format!("linux /vmlinuz-{version}\noptions {options}\n");
    if !mid.is_empty() {
        text.push_str(&format!("machine-id {mid}\n"));
    }
    if !version.is_empty() {
        text.push_str(&format!("version {version}\n"));
    }
    BlsEntry::parse(name, &text).unwrap()
}

fn with_sort_key(mut entry: BlsEntry, key: &str) -> BlsEntry {
    entry.sort_key = Some(key.into());
    entry
}

fn volume(mut entries: Vec<BlsEntry>, ignore_sort_key: bool) -> Vec<Listed> {
    entries.sort_by(|a, b| bls_sort_compare(a, b, ignore_sort_key));
    entries
        .iter()
        .map(|e| Listed {
            id: format!("bls-{}", e.id),
            aliases: Vec::new(),
            kernel: KernelFacts::from_bls(e),
            usable: true,
        })
        .collect()
}

fn uki(stem: &str, uname: &str, cmdline: Option<&str>, os: &str) -> Listed {
    Listed {
        id: format!("uki-{stem}"),
        aliases: vec![stem.into()],
        kernel: Some(KernelFacts::from_uki(
            stem,
            Some(uname),
            cmdline,
            Some(os),
            false,
            None,
        )),
        usable: true,
    }
}

fn other(id: &str) -> Listed {
    Listed {
        id: id.into(),
        aliases: Vec::new(),
        kernel: None,
        usable: true,
    }
}

fn candidates(listed: &[Listed]) -> Vec<Candidate<'_>> {
    listed
        .iter()
        .map(|l| Candidate {
            id: &l.id,
            listed: &l.id,
            aliases: &l.aliases,
            kernel: l.kernel.as_ref(),
            usable: l.usable,
            refused: false,
            tool: l.id.starts_with("tool-"),
        })
        .collect()
}

fn chosen<'a>(listed: &'a [Listed], pattern: Option<&str>, entry: Option<&str>) -> &'a str {
    let matches = |id: &str| pattern.is_some_and(|p| path_matches_pattern(id, p));
    let idx = pick_default(&candidates(listed), Some(&matches), entry, None).unwrap();
    &listed[idx].id
}

fn default_of(listed: &[Listed]) -> &str {
    chosen(listed, None, None)
}

const ROOT: &str = "root=UUID=1111-aaaa rw";
const OTHER: &str = "root=UUID=2222-bbbb rw";

fn cloned_vm() -> Vec<Listed> {
    volume(
        vec![
            with_sort_key(conf("pop-7.2.6.conf", "557a", "7.2.6", ROOT), "pop"),
            with_sort_key(conf("pop-7.2.15.conf", "a667", "7.2.15", ROOT), "pop"),
            with_sort_key(conf("pop-7.3.9.conf", "a667", "7.3.9", ROOT), "pop"),
        ],
        true,
    )
}

#[test]
fn a_new_machine_id_under_one_root_does_not_keep_the_old_kernel() {
    let listed = cloned_vm();
    assert_eq!(listed[0].id, "bls-pop-7.2.6", "menu order is unchanged");
    assert_eq!(default_of(&listed), "bls-pop-7.3.9");
}

#[test]
fn a_newer_entry_on_boot_beats_an_older_one_on_the_esp() {
    let mut listed = volume(
        vec![conf("a-6.8.conf", "m", "6.8.0-40-generic", ROOT)],
        false,
    );
    listed.extend(volume(
        vec![conf("a-6.8b.conf", "m", "6.8.0-100-generic", ROOT)],
        false,
    ));
    assert_eq!(default_of(&listed), "bls-a-6.8b");
}

#[test]
fn a_newer_uki_beats_an_older_conf() {
    let mut listed = volume(vec![conf("arch.conf", "m", "6.11.1-arch1-1", ROOT)], false);
    listed.push(uki("arch-linux", "6.12.4-arch1-1", Some(ROOT), "arch"));
    assert_eq!(default_of(&listed), "uki-arch-linux");
    // With no root= of its own it can only belong to the one installation.
    listed[1] = uki("arch-linux", "6.12.4-arch1-1", None, "arch");
    assert_eq!(default_of(&listed), "uki-arch-linux");
}

#[test]
fn a_uki_without_root_does_not_join_when_it_cannot_be_placed() {
    let mut listed = volume(
        vec![
            conf("a.conf", "aaaa", "6.11.1", ROOT),
            conf("b.conf", "bbbb", "6.11.1", OTHER),
        ],
        true,
    );
    listed.push(uki("arch-linux", "6.12.4", None, "arch"));
    assert_eq!(default_of(&listed), "bls-a");

    let mut listed = volume(
        vec![with_sort_key(
            conf("fedora.conf", "m", "6.11.4-301.fc41.x86_64", ROOT),
            "fedora",
        )],
        true,
    );
    listed.push(uki("arch-linux", "6.12.4-arch1-1", None, "arch"));
    assert_eq!(default_of(&listed), "bls-fedora");
}

#[test]
fn a_new_kernel_in_the_other_installation_does_not_take_the_default() {
    let mut listed = volume(
        vec![conf("a-old.conf", "aaaa", "6.1.0-9-amd64", ROOT)],
        true,
    );
    listed.extend(volume(
        vec![
            conf("a-new.conf", "aaaa", "6.1.0-28-amd64", ROOT),
            conf("b.conf", "bbbb", "6.12.4-arch1-1", OTHER),
        ],
        true,
    ));
    assert_eq!(default_of(&listed), "bls-a-new");
}

#[test]
fn subvolumes_of_one_filesystem_are_different_installations() {
    let at = |subvol: &str| format!("{ROOT} rootflags=subvol={subvol}");
    let listed = volume(
        vec![
            conf("a.conf", "aaaa", "6.11.1", &at("@")),
            conf("a2.conf", "aaaa", "6.11.2", &at("/@")),
            conf("b.conf", "bbbb", "6.12.0", &at("@other")),
        ],
        true,
    );
    assert_eq!(default_of(&listed), "bls-a2");
}

#[test]
fn spellings_of_one_root_are_one_installation() {
    let listed = volume(
        vec![
            conf("a.conf", "aaaa", "6.1", "root=UUID=AB12-CD rw"),
            conf("b.conf", "bbbb", "6.2", "root=/dev/disk/by-uuid/ab12-cd rw"),
        ],
        true,
    );
    assert_eq!(default_of(&listed), "bls-b");
}

#[test]
fn the_machine_id_identifies_only_without_root() {
    let listed = volume(
        vec![
            conf("a.conf", "aaaa", "6.1", "rw"),
            conf("a2.conf", "aaaa", "6.2", "rw"),
            conf("b.conf", "bbbb", "6.3", "rw"),
        ],
        true,
    );
    assert_eq!(default_of(&listed), "bls-a2");
}

#[test]
fn rescue_recovery_and_fallback_entries_never_beat_a_normal_kernel() {
    let rescue = "0-rescue-aaaa";
    // A rescue entry listed first, one with a newer version, and options that
    // ask for single-user mode.
    let listed = volume(
        vec![
            with_sort_key(conf("aaaa-0-rescue.conf", "aaaa", rescue, ROOT), "a"),
            with_sort_key(conf("normal.conf", "aaaa", "6.11.4", ROOT), "b"),
            with_sort_key(conf("arch-fallback.conf", "aaaa", "6.12.0", ROOT), "c"),
            with_sort_key(
                conf("mode.conf", "aaaa", "6.13.0", &format!("{ROOT} single")),
                "d",
            ),
        ],
        false,
    );
    assert_eq!(listed[0].id, "bls-aaaa-0-rescue");
    assert_eq!(default_of(&listed), "bls-normal");

    let only = volume(vec![conf("x-rescue.conf", "a", rescue, ROOT)], false);
    assert_eq!(default_of(&only), "bls-x-rescue");
}

#[test]
fn an_entry_out_of_tries_is_passed_over() {
    let listed = volume(
        vec![
            conf("a-old.conf", "m", "6.11.1", ROOT),
            conf("a-new+0-3.conf", "m", "6.12.0", ROOT),
        ],
        false,
    );
    assert_eq!(default_of(&listed), "bls-a-old");
    // On another volume it's listed first, and still isn't the default.
    let mut listed = volume(vec![conf("new+0-3.conf", "m", "6.12.0", ROOT)], false);
    listed.extend(volume(vec![conf("old.conf", "m", "6.11.1", ROOT)], false));
    assert_eq!(default_of(&listed), "bls-old");
}

#[test]
fn a_first_entry_with_no_version_stays() {
    // kernelstub's Pop_OS-current has no version and names the newest kernel.
    let listed = volume(
        vec![
            conf("Pop_OS-current.conf", "", "", ROOT),
            conf("Pop_OS-oldkern.conf", "", "", ROOT),
        ],
        false,
    );
    assert_eq!(default_of(&listed), "bls-Pop_OS-current");
}

#[test]
fn a_later_entry_with_no_version_does_not_beat_a_versioned_one() {
    let mut listed = volume(vec![conf("a.conf", "m", "6.1", ROOT)], false);
    listed.extend(volume(vec![conf("hand.conf", "", "", ROOT)], false));
    listed.extend(volume(vec![conf("b.conf", "m", "6.2", ROOT)], false));
    assert_eq!(default_of(&listed), "bls-b");
}

#[test]
fn version_styles_compare_by_number() {
    for (old, new) in [
        ("6.8.0-52-generic", "6.8.0-100-generic"),
        ("6.8.12-4-pve", "6.8.12-13-pve"),
        ("7.3.6+deb14-amd64", "7.3.12+deb14-amd64"),
        ("6.9.12-200.fc40.x86_64", "6.11.4-301.fc41.x86_64"),
        ("6.12.9-arch1-1", "6.12.10-arch1-1"),
    ] {
        let mut listed = volume(vec![conf("old.conf", "m", old, ROOT)], false);
        listed.extend(volume(vec![conf("new.conf", "m", new, ROOT)], false));
        assert_eq!(default_of(&listed), "bls-new", "{old} -> {new}");
    }
}

#[test]
fn a_memory_tester_is_not_a_kernel() {
    let mut memtest = conf("memtest.conf", "m", "99.0", ROOT);
    memtest.linux = Some("\\memtest86+x64.bin".into());
    assert!(KernelFacts::from_bls(&memtest).is_none());
}

#[test]
fn an_entry_whose_kernel_is_gone_is_passed_over() {
    let mut listed = volume(
        vec![
            conf("a.conf", "m", "6.1", ROOT),
            conf("b.conf", "m", "6.2", ROOT),
        ],
        false,
    );
    listed[0].usable = false;
    assert_eq!(default_of(&listed), "bls-a");
}

#[test]
fn default_pattern_and_default_entry_stay_above_the_rule() {
    let listed = cloned_vm();
    assert_eq!(
        chosen(&listed, None, Some("bls-pop-7.2.6")),
        "bls-pop-7.2.6"
    );
    assert_eq!(
        chosen(&listed, Some("bls-pop-7.2*"), Some("bls-pop-7.3.9")),
        "bls-pop-7.2.15"
    );
    // A setting that names nothing falls through to the rule.
    assert_eq!(
        chosen(&listed, Some("bls-gone*"), Some("bls-gone")),
        "bls-pop-7.3.9"
    );
}

fn with_loader_conf<'a>(listed: &'a [Listed], line: &str, entry: Option<&str>) -> &'a str {
    let matches = |id: &str| path_matches_pattern(id, line);
    let idx = pick_default(&candidates(listed), None, entry, Some(&matches)).unwrap();
    &listed[idx].id
}

fn arch_with_lts() -> Vec<Listed> {
    volume(
        vec![
            conf("arch-7.3.11-arch1-2", "m1", "7.3.11-arch1-2", ROOT),
            conf("arch-7.3.6-arch1-1", "m1", "7.3.6-arch1-1", ROOT),
            conf("arch-7.1.9-1-lts", "m1", "7.1.9-1-lts", ROOT),
            conf("arch-7.1.5-1-lts", "m1", "7.1.5-1-lts", ROOT),
            conf("other-7.4.0-arch1-1", "m2", "7.4.0-arch1-1", OTHER),
        ],
        false,
    )
}

#[test]
fn loader_conf_names_a_kind_of_kernel_and_its_newest_starts() {
    let listed = arch_with_lts();
    for (line, starts) in [
        ("bls-arch-7.3.6-arch1-1", "bls-arch-7.3.11-arch1-2"),
        ("bls-arch-7.1.5-1-lts", "bls-arch-7.1.9-1-lts"),
        ("bls-other-*", "bls-other-7.4.0-arch1-1"),
        ("bls-arch-*", "bls-arch-7.3.11-arch1-2"),
    ] {
        assert_eq!(with_loader_conf(&listed, line, None), starts, "{line}");
    }
}

#[test]
fn a_kernel_pinned_with_proxmox_boot_tool_starts_and_without_a_pin_the_newest_does() {
    let mut listed = volume(
        vec![
            conf("proxmox-6.17.13-21-pve", "m1", "6.17.13-21-pve", ROOT),
            conf("proxmox-6.17.2-1-pve", "m1", "6.17.2-1-pve", ROOT),
        ],
        false,
    );
    // As `bootctl` lists them, which is what the tool writes.
    for entry in &mut listed {
        entry.id = format!("{}.conf", &entry.id["bls-".len()..]);
    }
    for (line, starts) in [
        ("proxmox-6.17.2-1-pve.conf", "proxmox-6.17.2-1-pve.conf"),
        ("proxmox-*", "proxmox-6.17.13-21-pve.conf"),
        ("proxmox-6.17.1-1-pve.conf", "proxmox-6.17.13-21-pve.conf"),
    ] {
        assert_eq!(with_loader_conf(&listed, line, None), starts, "{line}");
    }
}

#[test]
fn a_choice_in_lamboot_stays_above_loader_conf() {
    let listed = arch_with_lts();
    assert_eq!(
        with_loader_conf(&listed, "bls-other-*", Some("bls-arch-7.3.6-arch1-1")),
        "bls-arch-7.3.6-arch1-1"
    );
}

#[test]
fn a_loader_conf_line_that_names_nothing_that_starts_changes_nothing() {
    let mut listed = arch_with_lts();
    assert_eq!(
        with_loader_conf(&listed, "gone.conf", None),
        default_of(&listed)
    );
    let other = listed.iter().position(|l| l.id.contains("other")).unwrap();
    listed[other].usable = false;
    assert_eq!(
        with_loader_conf(&listed, "bls-other-*", None),
        "bls-arch-7.3.11-arch1-2"
    );
}

#[test]
fn loader_conf_may_name_windows_or_a_rescue_entry() {
    let mut listed = arch_with_lts();
    listed.extend(volume(
        vec![conf("arch-0-rescue", "m1", "0-rescue", ROOT)],
        false,
    ));
    listed.push(other("windows"));
    assert_eq!(with_loader_conf(&listed, "windows", None), "windows");
    assert_eq!(
        with_loader_conf(&listed, "bls-arch-0-rescue", None),
        "bls-arch-0-rescue"
    );
}

/// Omarchy names the file alone, and the live system is its first profile.
#[test]
fn a_uki_named_without_a_profile_is_its_first_profile() {
    let entry = |id: &'static str, listed: &'static str| Candidate {
        id,
        listed,
        aliases: &[],
        kernel: None,
        usable: true,
        refused: false,
        tool: false,
    };
    let entries = [
        entry("uki-9", "other.efi"),
        entry("uki-0", "omarchy.efi@omarchy"),
        entry("uki-1", "omarchy.efi@snapshot-1"),
    ];
    for (line, picked) in [
        ("omarchy.efi", 1),
        ("omarchy.efi@snapshot-1", 2),
        ("OMARCHY", 9),
    ] {
        let matches = |id: &str| path_matches_pattern(id, line);
        let got = pick_default(&entries, None, None, Some(&matches));
        assert_eq!(got, Some(if picked == 9 { 0 } else { picked }), "{line}");
    }
}

#[test]
fn each_loader_interface_request_stays_above_the_rule() {
    let listed = cloned_vm();
    let ids: Vec<String> = listed.iter().map(|l| l.id[4..].to_string()).collect();
    let own: Vec<String> = listed.iter().map(|l| l.id.clone()).collect();
    let aliases = vec![Vec::new(); ids.len()];
    let asked = Some("pop-7.2.6");
    for (one_shot, preferred, default) in [
        (asked, None, None),
        (None, asked, None),
        (None, None, asked),
    ] {
        let (idx, _) = bli_pure::pick_entry(
            &ids,
            &own,
            &aliases,
            bli_pure::SetAside {
                exhausted: &[false; 3],
                refused: &[],
            },
            crate::bli_pure::Requests {
                system_failure: None,
                one_shot,
                preferred,
                default,
            },
        )
        .unwrap();
        // `bli::apply_os_requests` puts the request in `default_entry`.
        assert_eq!(chosen(&listed, None, Some(&own[idx])), "bls-pop-7.2.6");
    }
}

#[test]
fn a_set_aside_entry_gives_way_to_the_next_newest_of_its_installation() {
    let mut listed = cloned_vm();
    listed.push(other("grub"));
    let newest = listed.iter().position(|l| l.id == "bls-pop-7.3.9").unwrap();
    listed[newest].usable = false;
    let idx = newest_kernel(&candidates(&listed)).unwrap();
    assert_eq!(listed[idx].id, "bls-pop-7.2.15");
}

#[test]
fn another_installation_only_when_this_one_has_nothing_left() {
    let mut listed = volume(
        vec![
            conf("a.conf", "aaaa", "6.1", ROOT),
            conf("b.conf", "bbbb", "6.2", OTHER),
        ],
        true,
    );
    listed[0].usable = false;
    assert_eq!(default_of(&listed), "bls-b");
}

#[test]
fn without_a_kernel_the_first_entry_starts() {
    let listed = vec![other("windows"), other("grub")];
    assert_eq!(default_of(&listed), "windows");
    assert!(pick_default(&[], None, None, None).is_none());
}

#[test]
fn the_default_does_not_depend_on_ignore_sort_key() {
    let entries = || {
        vec![
            conf("debian-6.19.conf", "m", "6.19.11", ROOT),
            with_sort_key(conf("debian-6.12.conf", "m", "6.12.1", ROOT), "debian"),
        ]
    };
    for ignore in [false, true] {
        assert_eq!(
            default_of(&volume(entries(), ignore)),
            "bls-debian-6.19",
            "ignore_sort_key={ignore}"
        );
    }
}

/// An older entry on the ESP and a newer one on `/boot`.
fn esp_and_boot(old: (&str, &str), new: (&str, &str)) -> Vec<Listed> {
    let mut listed = volume(vec![conf("old.conf", old.0, "6.1", old.1)], false);
    listed.extend(volume(vec![conf("new.conf", new.0, "6.2", new.1)], false));
    listed
}

#[test]
fn two_names_for_one_root_under_one_machine_id_are_one_installation() {
    for other_name in [
        "/dev/mapper/vg-root",
        "/dev/nvme0n1p2",
        "PARTUUID=9999-cccc",
        "LABEL=root",
    ] {
        let spelled = format!("root={other_name} rw");
        for (old, new) in [(ROOT, spelled.as_str()), (spelled.as_str(), ROOT)] {
            let listed = esp_and_boot(("aaaa", old), ("aaaa", new));
            assert_eq!(default_of(&listed), "bls-new", "{old} and {new}");
        }
    }
    let listed = esp_and_boot(
        ("aaaa", "root=/dev/sda2 rootflags=subvol=@"),
        ("aaaa", ROOT),
    );
    assert_eq!(default_of(&listed), "bls-new");
}

#[test]
fn two_names_stay_two_installations_under_different_machine_ids() {
    for (old_id, new_id) in [("aaaa", "bbbb"), ("", ""), ("unknown", "unknown")] {
        let listed = esp_and_boot((old_id, ROOT), (new_id, "root=/dev/sda2 rw"));
        assert_eq!(default_of(&listed), "bls-old", "{old_id:?} {new_id:?}");
    }
}

#[test]
fn one_machine_id_does_not_merge_names_that_can_be_compared() {
    let at = |subvol: &str| format!("{ROOT} rootflags=subvol={subvol}");
    // A snapshot clone keeps the machine ID and has another subvolume.
    let clone = esp_and_boot(("aaaa", &at("@")), ("aaaa", &at("@clone")));
    assert_eq!(default_of(&clone), "bls-old");
    let renamed = esp_and_boot(
        ("aaaa", "root=/dev/sda2 rootflags=subvol=@"),
        ("aaaa", &at("@clone")),
    );
    assert_eq!(default_of(&renamed), "bls-old");
    for (old, new) in [
        (ROOT, OTHER),
        ("root=/dev/sda2", "root=/dev/sdb2"),
        ("root=ZFS=rpool/ROOT/a", ROOT),
    ] {
        let listed = esp_and_boot(("aaaa", old), ("aaaa", new));
        assert_eq!(default_of(&listed), "bls-old", "{old} and {new}");
    }
}

#[test]
fn an_entry_with_no_identity_still_joins_a_root_spelled_two_ways() {
    let mut listed = esp_and_boot(("aaaa", ROOT), ("aaaa", "root=/dev/sda2 rw"));
    listed.push(uki("arch-linux", "6.3", None, "arch"));
    assert_eq!(default_of(&listed), "uki-arch-linux");
}

fn uki_conf(name: &str, extra: &str) -> Listed {
    let text = format!("uki /EFI/opensuse/{name}.efi\n{extra}");
    let entry = BlsEntry::parse(&format!("{name}.conf"), &text).unwrap();
    Listed {
        id: format!("bls-{name}"),
        aliases: Vec::new(),
        kernel: KernelFacts::from_bls_uki(&entry, Some("6.18.0"), Some(ROOT), Some("suse")),
        usable: true,
    }
}

#[test]
fn a_uki_entry_takes_version_and_root_from_itself_and_then_the_image() {
    let bare = uki_conf("a", "").kernel.unwrap();
    assert_eq!(bare.version.as_deref(), Some("6.18.0"));
    assert_eq!(bare.os.as_deref(), Some("suse"));
    let said = uki_conf("a", "version 9.1\nsort-key tw\noptions root=UUID=2\n")
        .kernel
        .unwrap();
    assert_eq!(said.version.as_deref(), Some("9.1"));
    assert_eq!(said.os.as_deref(), Some("tw"));
    assert!(bare.installation != said.installation);
}

#[test]
fn a_uki_entry_of_a_later_profile_is_never_the_newest_kernel() {
    let listed = [
        uki_conf("rescue", "version 9\nprofile 1\n"),
        uki_conf("normal", "version 8\n"),
    ];
    assert_eq!(default_of(&listed), "bls-normal");
}

#[test]
fn default_entry_accepts_the_published_identifier_in_both_forms() {
    let listed = [other("bls-a"), other("bls-b")];
    let published = ["a.conf", "b.conf"];
    let mut candidates = candidates(&listed);
    for (candidate, name) in candidates.iter_mut().zip(published) {
        candidate.listed = name;
    }
    for wanted in ["b.conf", "B.CONF", "b", "bls-b"] {
        assert_eq!(
            pick_default(&candidates, None, Some(wanted), None),
            Some(1),
            "{wanted}"
        );
    }
}

/// As openSUSE's sdbootutil writes it: the snapshot's command line is in an
/// add-on.
const SDBOOTUTIL: &str = "title openSUSE Tumbleweed (snapshot 42)\n\
    uki /opensuse-tumbleweed/6.18.0-1-default/linux-0a1b.efi\n\
    version 42.6.18.0-1-default\n\
    sort-key opensuse-tumbleweed\n\
    machine-id 0123456789abcdef0123456789abcdef\n\
    extra /opensuse-tumbleweed/6.18.0-1-default/cmdline-9f2c4a1b7d3e5f60.addon.efi\n";

#[test]
fn an_entry_as_sdbootutil_writes_it_needs_its_add_on() {
    let entry = BlsEntry::parse("opensuse-tumbleweed-commit_42.6.18.0.conf", SDBOOTUTIL).unwrap();
    assert!(entry.needs_addon());
    let only_data = "uki /a.efi\nextra /t/a.cred\nextra /t/b.sysext.raw\nextra /t/c.confext.raw\n";
    assert!(!BlsEntry::parse("a.conf", only_data).unwrap().needs_addon());
    let upper = "uki /a.efi\nextra /t/X.ADDON.EFI\n";
    assert!(BlsEntry::parse("a.conf", upper).unwrap().needs_addon());
}

#[test]
fn no_rule_and_no_setting_picks_a_refused_entry() {
    let listed = [
        conf("new.conf", "m", "9", ROOT),
        conf("old.conf", "m", "8", ROOT),
    ];
    let listed = volume(listed.into(), false);
    let mut entries = candidates(&listed);
    entries[0].refused = true;
    entries[0].usable = false;
    entries[0].listed = "new.conf";
    let new = |id: &str| id.contains("new");
    assert_eq!(pick_default(&entries, None, None, None), Some(1));
    assert_eq!(
        pick_default(&entries, Some(&new), Some("bls-new"), None),
        Some(1)
    );
    assert_eq!(
        pick_default(&entries, None, Some("new.conf"), None),
        Some(1)
    );
    assert!(!holds_for_refused(&entries, None, None, None));
}

#[test]
fn with_no_kernel_left_the_menu_holds_unless_a_setting_names_an_entry() {
    let kernels = volume(vec![conf("new.conf", "m", "9", ROOT)], false);
    let windows = other("windows");
    let listed: Vec<_> = kernels.into_iter().chain([windows]).collect();
    let mut entries = candidates(&listed);
    entries[0].refused = true;
    entries[0].usable = false;
    assert!(holds_for_refused(&entries, None, None, None));
    assert!(holds_for_refused(&entries, None, Some("bls-new"), None));
    assert!(!holds_for_refused(&entries, None, Some("windows"), None));
    entries.truncate(1);
    assert_eq!(pick_default(&entries, None, None, None), None);
}

// Tumbleweed's entries of 2026-12-28, both kinds with the same machine ID.
fn tumbleweed(id: &str, title: &str, version: &str) -> BlsEntry {
    let mut entry = conf(id, "m", version, ROOT);
    entry.title = Some(title.into());
    entry
}

#[test]
fn a_snapper_snapshot_never_starts_by_itself() {
    let snapshots = || {
        vec![
            tumbleweed(
                "s9.conf",
                "Snapper: openSUSE Tumbleweed (9,7.3.10-1-default)",
                "9_7.3.10",
            ),
            tumbleweed(
                "s7.conf",
                "Snapper: *openSUSE Tumbleweed (7,7.3.10-1-default)",
                "7_7.3.10",
            ),
        ]
    };
    let mut confs = snapshots();
    confs.push(tumbleweed("now.conf", "openSUSE Tumbleweed", "1_7.3.10"));
    let listed = volume(confs, false);
    let mut entries = candidates(&listed);
    let now = entries.iter().position(|e| e.id == "bls-now").unwrap();
    assert_eq!(newest_kernel(&entries), Some(now));
    assert!(!holds_for_refused(&entries, None, None, None));
    entries[now].refused = true;
    entries[now].usable = false;
    assert!(holds_for_refused(&entries, None, None, None));
    // The highlight while it waits: Another loader before an old snapshot.
    let mut confs = snapshots();
    confs.push(tumbleweed("now.conf", "openSUSE Tumbleweed", "1_7.3.10"));
    let listed: Vec<_> = volume(confs, false)
        .into_iter()
        .chain([other("systemd-boot")])
        .collect();
    let mut entries = candidates(&listed);
    let now = entries.iter().position(|e| e.id == "bls-now").unwrap();
    entries[now].refused = true;
    entries[now].usable = false;
    let highlighted = pick_default(&entries, None, None, None).unwrap();
    assert_eq!(entries[highlighted].id, "systemd-boot");
}

#[test]
fn another_loader_starts_before_a_tool_when_there_is_no_kernel() {
    let listed = [other("tool-memtest"), other("tool-shell"), other("grub")];
    assert_eq!(default_of(&listed), "grub");
    // With nothing but tools one of them still starts, and a setting may name one.
    assert_eq!(default_of(&listed[..2]), "tool-memtest");
    assert_eq!(chosen(&listed, None, Some("tool-shell")), "tool-shell");
}

// CachyOS's version strings of December 2026, as the installer writes them.
fn cachyos(version: &str) -> BlsEntry {
    with_sort_key(
        conf(
            &format!("cachyos-{version}.conf"),
            "m",
            version,
            "root=UUID=a rw",
        ),
        "cachyos",
    )
}

#[test]
fn a_flavor_kernels_real_version_beats_the_lts_one() {
    for order in [
        ["7.3.9-1-cachyos", "6.18.68-1-cachyos-lts"],
        ["6.18.68-1-cachyos-lts", "7.3.9-1-cachyos"],
    ] {
        let listed = volume(order.map(cachyos).into(), false);
        assert_eq!(default_of(&listed), "bls-cachyos-7.3.9-1-cachyos");
    }
}

// Up to 0.17 the version was the package's name, and the LTS one compared newer.
#[test]
fn package_names_as_versions_picked_the_lts_kernel() {
    let listed = volume(
        ["linux-cachyos", "linux-cachyos-lts"].map(cachyos).into(),
        false,
    );
    assert_eq!(default_of(&listed), "bls-cachyos-linux-cachyos-lts");
}

// Flavors of one release differ only by their suffix, which compares as newer.
#[test]
fn of_two_flavors_of_one_release_the_suffixed_one_compares_newer() {
    let listed = volume(
        ["7.3.9-1-cachyos", "7.3.9-1-cachyos-bore"]
            .map(cachyos)
            .into(),
        false,
    );
    assert_eq!(default_of(&listed), "bls-cachyos-7.3.9-1-cachyos-bore");
}

// openSUSE after its only entry's kernel was replaced: The removable path's
// loader is listed before the distribution's own.
#[test]
fn a_named_loader_starts_before_efi_fallback() {
    let mut kernel = volume(vec![conf("old.conf", "m", "6.1", ROOT)], false);
    kernel[0].usable = false;
    for named in [
        "grub-opensuse",
        "grub",
        "systemd-boot",
        "limine",
        "grub-debian-1a2b3c4d",
    ] {
        let mut listed = volume(vec![conf("old.conf", "m", "6.1", ROOT)], false);
        listed[0].usable = false;
        listed.push(other("fallback"));
        listed.push(other(named));
        assert_eq!(default_of(&listed), named);
        assert_eq!(chosen(&listed, None, Some("fallback")), "fallback");
    }
    // With no loader of its own to start, the fallback is still the pick.
    let listed = [other("tool-shell"), other("fallback"), other("windows")];
    assert_eq!(default_of(&listed), "fallback");
    let mut listed = [other("fallback"), other("grub-opensuse")];
    listed[1].usable = false;
    assert_eq!(default_of(&listed), "fallback");
}
