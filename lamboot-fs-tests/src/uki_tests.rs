//! Tests for `uki.rs`, which had none. The module reads a UKI's PE section table
//! and its `.osrel` section on every boot, and parses os-release text from every
//! volume discovery visits, so a panic in either aborts the boot.

use alloc::vec::Vec;

use crate::{
    bli_pure::{pick_entry, uki_entry_id, PickedBy, SetAside},
    bls_parse::next_boot_counter_name,
    fs::Volume,
    uki::{embedded_cmdline, parse_os_release_text, read_uki_metadata, UkiMetadata},
    uki_entries_pure::{
        conf_uki, fallback_name, menu_order, path_counter, plan_uki, position_order, settle_ids,
        uki_load_options, HostFacts, PlannedEntry, UkiPlan,
    },
};

/// Where the first section header sits in `pe_with_sections` images.
const SECTION_TABLE: usize = 0x80 + 4 + 20 + 0xF0;

/// A PE image with the given sections, laid out as `objcopy --add-section` does:
/// the headers first, then each section's bytes.
fn pe_with_sections(sections: &[(&[u8], &[u8])]) -> Vec<u8> {
    const PE_OFFSET: usize = 0x80;
    const OPTIONAL_HEADER_SIZE: u16 = 0xF0;
    // Headers end on a 0x200 boundary, and a table of many sections pushes that out.
    let headers_end = (SECTION_TABLE + sections.len() * 40)
        .next_multiple_of(0x200)
        .max(0x400);

    let mut image = Vec::new();
    image.extend_from_slice(b"MZ");
    image.resize(0x3C, 0);
    image.extend_from_slice(&(PE_OFFSET as u32).to_le_bytes());
    image.resize(PE_OFFSET, 0);
    image.extend_from_slice(b"PE\0\0");
    image.extend_from_slice(&0x8664u16.to_le_bytes());
    image.extend_from_slice(&(sections.len() as u16).to_le_bytes());
    image.extend_from_slice(&[0; 12]);
    image.extend_from_slice(&OPTIONAL_HEADER_SIZE.to_le_bytes());
    image.extend_from_slice(&0x22u16.to_le_bytes());
    image.extend_from_slice(&[0; OPTIONAL_HEADER_SIZE as usize]);

    let mut at = headers_end;
    let mut data = Vec::new();
    for (name, body) in sections {
        let mut entry = [0u8; 40];
        entry[..name.len()].copy_from_slice(name);
        entry[8..12].copy_from_slice(&(body.len() as u32).to_le_bytes());
        entry[16..20].copy_from_slice(&(body.len() as u32).to_le_bytes());
        entry[20..24].copy_from_slice(&(at as u32).to_le_bytes());
        image.extend_from_slice(&entry);
        data.extend_from_slice(body);
        at += body.len();
    }
    image.resize(headers_end, 0);
    image.extend_from_slice(&data);
    image
}

fn metadata_of(file: Vec<u8>) -> Option<UkiMetadata> {
    read_uki_metadata(&mut Volume { file }, "/EFI/Linux/test.efi")
}

#[test]
fn reads_the_three_sections_of_a_uki() {
    let image = pe_with_sections(&[
        (b".osrel", b"PRETTY_NAME=\"Fedora Linux 42\"\nID=fedora\n"),
        (b".cmdline", b"root=UUID=1234 ro quiet\0"),
        (b".uname", b"6.12.1-1.fc42.x86_64\0"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.os_name.as_deref(), Some("Fedora Linux 42"));
    assert_eq!(metadata.os_id.as_deref(), Some("fedora"));
    assert_eq!(metadata.cmdline.as_deref(), Some("root=UUID=1234 ro quiet"));
    assert_eq!(
        metadata.kernel_version.as_deref(),
        Some("6.12.1-1.fc42.x86_64")
    );
}

#[test]
fn a_file_that_is_not_a_pe_is_none() {
    assert!(metadata_of(b"not a PE file at all, just text".to_vec()).is_none());
    assert!(metadata_of(Vec::new()).is_none());
}

#[test]
fn a_pe_offset_near_the_top_of_usize_is_none() {
    let mut image = pe_with_sections(&[(b".osrel", b"ID=x\n")]);
    image[0x3C..0x40].copy_from_slice(&u32::MAX.to_le_bytes());
    assert!(metadata_of(image).is_none());
}

#[test]
fn a_section_count_that_overruns_the_header_is_none() {
    let mut image = pe_with_sections(&[(b".osrel", b"ID=x\n")]);
    // The COFF header's section count sits 6 bytes after the PE signature.
    image[0x80 + 6..0x80 + 8].copy_from_slice(&u16::MAX.to_le_bytes());
    assert!(metadata_of(image).is_none());
}

#[test]
fn truncating_a_uki_anywhere_never_panics() {
    let image = pe_with_sections(&[
        (b".osrel", b"PRETTY_NAME=\"Fedora\"\nID=fedora\n"),
        (b".cmdline", b"quiet\0"),
        (b".uname", b"6.12.1\0"),
    ]);
    for end in 0..image.len() {
        let _ = metadata_of(image[..end].to_vec());
    }
}

// Found by fuzzing the UKI reader: a value that is a single quote character both
// starts and ends with a quote, and the strip sliced `value[1..0]`.
#[test]
fn a_lone_quote_as_a_value_is_kept_not_sliced() {
    for text in ["NAME=\"\n", "PRETTY_NAME='\n", "ID=\"", "VERSION_ID='"] {
        let _ = parse_os_release_text(text);
    }
    let (name, id) = parse_os_release_text("PRETTY_NAME=\"\nID=fedora\n");
    assert_eq!(name.as_deref(), Some("\""));
    assert_eq!(id.as_deref(), Some("fedora"));
}

#[test]
fn matching_quotes_are_stripped_and_empty_quotes_are_empty() {
    let (name, id) = parse_os_release_text("PRETTY_NAME=\"Fedora Linux\"\nID='fedora'\n");
    assert_eq!(name.as_deref(), Some("Fedora Linux"));
    assert_eq!(id.as_deref(), Some("fedora"));
    let (name, _) = parse_os_release_text("PRETTY_NAME=\"\"\n");
    assert_eq!(name.as_deref(), Some(""));
}

#[test]
fn display_name_prefers_pretty_name_then_name_then_id() {
    assert_eq!(
        parse_os_release_text("ID=a\nNAME=b\nPRETTY_NAME=c\n")
            .0
            .as_deref(),
        Some("c")
    );
    assert_eq!(
        parse_os_release_text("ID=a\nNAME=b\n").0.as_deref(),
        Some("b")
    );
    assert_eq!(parse_os_release_text("ID=a\n").0.as_deref(), Some("a"));
}

fn patch_section_field(image: &mut [u8], index: usize, field: usize, value: u32) {
    let at = SECTION_TABLE + index * 40 + field;
    image[at..at + 4].copy_from_slice(&value.to_le_bytes());
}

const RAW_SIZE: usize = 16;
const RAW_OFFSET: usize = 20;

fn profile_ids(metadata: &UkiMetadata) -> Vec<Option<&str>> {
    metadata.profiles.iter().map(|p| p.id.as_deref()).collect()
}

// The example from the UAPI.5 text: one regular boot and two special profiles.
fn three_profile_uki() -> Vec<u8> {
    pe_with_sections(&[
        (b".linux", b"kernel"),
        (b".osrel", b"PRETTY_NAME=\"Fedora Linux 42\"\nID=fedora\n"),
        (b".cmdline", b"quiet\0"),
        (b".profile", b"ID=regular\nTITLE=\"Regular boot\"\n"),
        (
            b".profile",
            b"ID=factory-reset\nTITLE=\"Reset Device to Factory Defaults\"\n",
        ),
        (b".cmdline", b"quiet systemd.unit=factory-reset.target\0"),
        (
            b".profile",
            b"ID=storagetm\nTITLE=\"Boot into Storage Target Mode\"\n",
        ),
        (
            b".cmdline",
            b"quiet rd.systemd.unit=storage-target-mode.target\0",
        ),
    ])
}

#[test]
fn lists_the_id_and_title_of_every_profile() {
    let metadata = metadata_of(three_profile_uki()).expect("a valid UKI");
    assert_eq!(metadata.profile_count, 3);
    assert_eq!(
        profile_ids(&metadata),
        [Some("regular"), Some("factory-reset"), Some("storagetm")]
    );
    assert_eq!(
        metadata.profiles[1].title.as_deref(),
        Some("Reset Device to Factory Defaults")
    );
    assert_eq!(
        metadata.profile_summary(),
        "@0 regular, @1 factory-reset, @2 storagetm"
    );
}

// The stub boots @0 when no selector is passed, and LamBoot passes none. The
// command line handed over must be the one @0 resolves to, not the last one in
// the file (which an earlier reader returned, and with Secure Boot off the stub
// would have used as the load options).
#[test]
fn the_default_profile_resolves_to_the_base_cmdline_not_the_last_profiles() {
    let metadata = metadata_of(three_profile_uki()).expect("a valid UKI");
    assert_eq!(metadata.cmdline.as_deref(), Some("quiet"));
}

#[test]
fn a_cmdline_in_profile_zero_overrides_the_base() {
    let image = pe_with_sections(&[
        (b".cmdline", b"base\0"),
        (b".profile", b"ID=a\n"),
        (b".cmdline", b"zero\0"),
        (b".profile", b"ID=b\n"),
        (b".cmdline", b"one\0"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.cmdline.as_deref(), Some("zero"));
}

#[test]
fn profile_zero_inherits_the_base_osrel_and_uname() {
    let image = pe_with_sections(&[
        (b".osrel", b"PRETTY_NAME=Base\n"),
        (b".uname", b"6.1.0\0"),
        (b".profile", b"ID=a\n"),
        (b".cmdline", b"zero\0"),
        (b".profile", b"ID=b\n"),
        (b".osrel", b"PRETTY_NAME=Other\n"),
        (b".uname", b"9.9.9\0"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.os_name.as_deref(), Some("Base"));
    assert_eq!(metadata.kernel_version.as_deref(), Some("6.1.0"));
}

#[test]
fn a_uki_without_profiles_has_an_empty_profile_list() {
    let metadata = metadata_of(pe_with_sections(&[(b".cmdline", b"quiet\0")])).unwrap();
    assert!(metadata.profiles.is_empty());
    assert_eq!(metadata.profile_count, 0);
    assert_eq!(metadata.profile_summary(), "");
}

#[test]
fn a_profile_section_first_in_the_table_leaves_the_base_empty() {
    let image = pe_with_sections(&[
        (b".profile", b"ID=only\n"),
        (b".cmdline", b"in-zero\0"),
        (b".osrel", b"PRETTY_NAME=Zero\n"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.cmdline.as_deref(), Some("in-zero"));
    assert_eq!(metadata.os_name.as_deref(), Some("Zero"));
    assert_eq!(profile_ids(&metadata), [Some("only")]);
}

// Within one profile the first section of a name wins, as in the stub.
#[test]
fn the_first_duplicate_section_wins() {
    let image = pe_with_sections(&[
        (b".cmdline", b"first\0"),
        (b".cmdline", b"second\0"),
        (b".osrel", b"PRETTY_NAME=One\n"),
        (b".osrel", b"PRETTY_NAME=Two\n"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.cmdline.as_deref(), Some("first"));
    assert_eq!(metadata.os_name.as_deref(), Some("One"));
}

#[test]
fn a_thousand_duplicate_sections_still_read_the_first() {
    let mut sections: Vec<(&[u8], &[u8])> = vec![(b".cmdline", b"first\0")];
    sections.extend(core::iter::repeat_n(
        (&b".cmdline"[..], &b"later\0"[..]),
        999,
    ));
    sections.push((b".osrel", b"PRETTY_NAME=Late\n"));
    let metadata = metadata_of(pe_with_sections(&sections)).expect("a valid UKI");
    assert_eq!(metadata.cmdline.as_deref(), Some("first"));
    assert_eq!(metadata.os_name.as_deref(), Some("Late"));
}

// A section table longer than the first 4096-byte read, as an aarch64 UKI with
// many `.dtbauto` sections has.
#[test]
fn a_section_table_longer_than_the_first_read_is_still_parsed() {
    let mut sections: Vec<(&[u8], &[u8])> = Vec::new();
    for _ in 0..300 {
        sections.push((b".dtbauto", b"dtb"));
    }
    sections.push((b".osrel", b"PRETTY_NAME=\"Many Sections\"\n"));
    sections.push((b".cmdline", b"root=/dev/vda ro\0"));
    let metadata = metadata_of(pe_with_sections(&sections)).expect("a valid UKI");
    assert_eq!(metadata.os_name.as_deref(), Some("Many Sections"));
    assert_eq!(metadata.cmdline.as_deref(), Some("root=/dev/vda ro"));
}

#[test]
fn a_section_table_past_the_header_limit_is_none() {
    let mut image = pe_with_sections(&[(b".osrel", b"ID=x\n")]);
    image[0x80 + 6..0x80 + 8].copy_from_slice(&1700u16.to_le_bytes());
    assert!(metadata_of(image).is_none());
}

#[test]
fn a_section_count_larger_than_the_file_is_none_not_a_panic() {
    let mut image = pe_with_sections(&[(b".osrel", b"ID=x\n")]);
    image[0x80 + 6..0x80 + 8].copy_from_slice(&1000u16.to_le_bytes());
    assert!(metadata_of(image).is_none());
}

#[test]
fn an_optional_header_size_that_pushes_the_table_out_of_range_is_none() {
    let mut image = pe_with_sections(&[(b".osrel", b"ID=x\n")]);
    image[0x80 + 4 + 16..0x80 + 4 + 18].copy_from_slice(&u16::MAX.to_le_bytes());
    assert!(metadata_of(image).is_none());
}

#[test]
fn profiles_past_the_listing_cap_are_counted_not_listed() {
    let mut sections: Vec<(&[u8], &[u8])> = Vec::new();
    for _ in 0..40 {
        sections.push((b".profile", b"ID=p\n"));
    }
    let metadata = metadata_of(pe_with_sections(&sections)).expect("a valid UKI");
    assert_eq!(metadata.profile_count, 40);
    assert_eq!(metadata.profiles.len(), 32);
    assert!(metadata.profile_summary().ends_with(", and 8 more"));
}

#[test]
fn profile_text_is_sanitized_and_bounded() {
    let long_title = alloc::format!("TITLE={}\n", "T".repeat(500));
    let escape_title = b"TITLE=\"\x1b[2JWipe\x07 this\r\"\nID=ok\n";
    let image = pe_with_sections(&[
        (b".profile", escape_title),
        (b".profile", long_title.as_bytes()),
        (b".profile", b"ID=has space\nTITLE=x\n"),
        (b".profile", "ID=caf\u{e9}\n".as_bytes()),
        (
            b".profile",
            alloc::format!("ID={}\n", "i".repeat(65)).as_bytes(),
        ),
        (b".profile", b"ID=a\nID=b\nTITLE=\"\"\n"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.profiles[0].title.as_deref(), Some("[2JWipe this"));
    assert_eq!(metadata.profiles[0].id.as_deref(), Some("ok"));
    assert_eq!(
        metadata.profiles[1].title.as_deref().map(str::len),
        Some(64)
    );
    assert_eq!(metadata.profiles[2].id, None);
    assert_eq!(metadata.profiles[2].title.as_deref(), Some("x"));
    assert_eq!(metadata.profiles[3].id, None);
    assert_eq!(metadata.profiles[4].id, None);
    assert_eq!(metadata.profiles[5].id.as_deref(), Some("b"));
    assert_eq!(metadata.profiles[5].title, None);
}

#[test]
fn nul_padding_after_a_section_does_not_spoil_the_last_value() {
    let image = pe_with_sections(&[
        (b".osrel", b"PRETTY_NAME=Padded\0\0\0\0"),
        (b".profile", b"ID=padded\0\0\0\0\0"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.os_name.as_deref(), Some("Padded"));
    assert_eq!(metadata.profiles[0].id.as_deref(), Some("padded"));
}

#[test]
fn a_profile_section_that_is_not_text_gives_an_unnamed_profile() {
    let image = pe_with_sections(&[
        (b".profile", &[0xFF, 0xFE, 0x80, 0x00, 0x41]),
        (b".profile", &[]),
        (b".profile", b"ID=after\n"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.profile_count, 3);
    assert_eq!(profile_ids(&metadata), [None, None, Some("after")]);
    assert_eq!(
        metadata.profile_summary(),
        "@0 (unnamed), @1 (unnamed), @2 after"
    );
}

#[test]
fn an_oversized_profile_section_is_not_read_but_keeps_its_index() {
    let big = vec![b'x'; 5000];
    let image = pe_with_sections(&[(b".profile", &big), (b".profile", b"ID=second\n")]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(profile_ids(&metadata), [None, Some("second")]);
}

// The first section of a name is the one the stub uses, so an unusable first
// one is not replaced by a later or a base one.
#[test]
fn an_oversized_first_cmdline_hides_the_later_ones() {
    let big = vec![b'x'; 70_000];
    let image = pe_with_sections(&[
        (b".cmdline", &big),
        (b".cmdline", b"later\0"),
        (b".profile", b"ID=a\n"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.cmdline, None);
}

#[test]
fn sections_that_point_outside_the_file_read_as_absent() {
    let mut image = pe_with_sections(&[
        (b".osrel", b"PRETTY_NAME=Gone\n"),
        (b".cmdline", b"quiet\0"),
        (b".uname", b"6.1\0"),
        (b".profile", b"ID=a\n"),
    ]);
    patch_section_field(&mut image, 0, RAW_OFFSET, u32::MAX);
    patch_section_field(&mut image, 1, RAW_SIZE, u32::MAX);
    patch_section_field(&mut image, 2, RAW_OFFSET, u32::MAX - 2);
    patch_section_field(&mut image, 3, RAW_OFFSET, 0xFFFF_0000);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.os_name, None);
    assert_eq!(metadata.cmdline, None);
    assert_eq!(metadata.kernel_version, None);
    assert_eq!(profile_ids(&metadata), [None]);
}

#[test]
fn a_section_that_overlaps_the_headers_never_panics() {
    let mut image = pe_with_sections(&[(b".cmdline", b"quiet\0"), (b".profile", b"ID=a\n")]);
    patch_section_field(&mut image, 0, RAW_OFFSET, 0);
    patch_section_field(&mut image, 1, RAW_OFFSET, 0x3C);
    let _ = metadata_of(image);
}

#[test]
fn truncating_a_multi_profile_uki_anywhere_never_panics() {
    let image = three_profile_uki();
    for end in 0..image.len() {
        let _ = metadata_of(image[..end].to_vec());
    }
}

// Section names compare on all eight bytes, so a name that only starts with a
// known one is not that section.
#[test]
fn a_section_name_that_only_looks_like_a_known_one_is_ignored() {
    let image = pe_with_sections(&[
        (b".cmdlin", b"short\0"),
        (b".profil", b"ID=nope\n"),
        (b".PROFILE", b"ID=nope\n"),
        (b".osrel", b"PRETTY_NAME=Real\n"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.cmdline, None);
    assert_eq!(metadata.profile_count, 0);
    assert_eq!(metadata.os_name.as_deref(), Some("Real"));
}

#[test]
fn addon_and_devicetree_sections_are_never_surfaced() {
    let image = pe_with_sections(&[
        (b".dtb", b"devicetree"),
        (b".dtbauto", b"devicetree"),
        (b".splash", b"BM"),
        (b".initrd", b"initrd"),
        (b".osrel", b"PRETTY_NAME=Plain\n"),
    ]);
    let metadata = metadata_of(image).expect("a valid UKI");
    assert_eq!(metadata.os_name.as_deref(), Some("Plain"));
    assert_eq!(metadata.cmdline, None);
    assert!(metadata.profiles.is_empty());
}

// --- Menu entries: profiles, ids, aliases ---

const HOST: HostFacts = HostFacts {
    tpm_present: true,
    secure_boot: false,
};

fn plan_of(file: Vec<u8>, stem: &str, position: usize, host: HostFacts) -> UkiPlan {
    let metadata = metadata_of(file);
    plan_uki(stem, position, "Test OS", metadata.as_ref(), host)
}

fn plan_settled(file: Vec<u8>, stem: &str) -> Vec<PlannedEntry> {
    let mut entries = plan_of(file, stem, 3, HOST).entries;
    settle_ids(&mut entries);
    entries
}

fn two_profiles(first: &[u8], second: &[u8]) -> Vec<u8> {
    pe_with_sections(&[
        (b".linux", b"kernel"),
        (b".osrel", b"PRETTY_NAME=Base\n"),
        (b".cmdline", b"base\0"),
        (b".profile", first),
        (b".profile", second),
        (b".cmdline", b"second\0"),
    ])
}

#[test]
fn a_multi_profile_uki_gets_one_entry_per_profile() {
    let entries = plan_settled(three_profile_uki(), "fedora");
    let names: Vec<&str> = entries.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(
        names,
        [
            "Test OS: Regular boot",
            "Test OS: Reset Device to Factory Defaults",
            "Test OS: Boot into Storage Target Mode"
        ]
    );
    let selectors: Vec<u32> = entries
        .iter()
        .map(|e| e.profile.as_ref().unwrap().selector)
        .collect();
    assert_eq!(selectors, [0, 1, 2]);
}

/// Omarchy puts each snapshot into the UKI as a profile with an os-release of
/// its own, and `TITLE=` holds only the version and the date.
#[test]
fn a_profile_with_its_own_os_release_goes_by_that_name() {
    let uki = pe_with_sections(&[
        (b".linux", b"kernel"),
        (b".osrel", b"PRETTY_NAME=Omarchy\n"),
        (b".cmdline", b"base\0"),
        (b".profile", b"ID=omarchy\nTITLE=omarchy\n"),
        (
            b".profile",
            b"ID=snapshot-1\nTITLE=\"4.6.3-1 \xc2\xb7 Dec 27\"\n",
        ),
        (b".osrel", b"PRETTY_NAME=\"Snapshot 1\"\n"),
        (b".profile", b"ID=same\nTITLE=Same\n"),
        (b".osrel", b"PRETTY_NAME=\"Omarchy\"\n"),
    ]);
    let entries = plan_settled(uki, "omarchy");
    let names: Vec<&str> = entries.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(
        names,
        [
            "Test OS: omarchy",
            "Snapshot 1: 4.6.3-1 \u{b7} Dec 27",
            "Test OS: Same"
        ]
    );
}

#[test]
fn a_uki_with_no_or_one_profile_stays_one_plain_entry() {
    let plain = plan_settled(pe_with_sections(&[(b".cmdline", b"quiet\0")]), "plain");
    let lone = plan_settled(
        pe_with_sections(&[
            (b".profile", b"ID=only\nTITLE=Only\n"),
            (b".cmdline", b"x\0"),
        ]),
        "lone",
    );
    for entries in [&plain, &lone] {
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].id, "uki-3");
        assert_eq!(entries[0].name, "Test OS");
        assert!(entries[0].profile.is_none());
    }
}

#[test]
fn a_profile_title_falls_back_to_its_id_and_then_its_number() {
    let image = pe_with_sections(&[
        (b".profile", b"ID=main\nTITLE=Main\n"),
        (b".profile", b"ID=rescue\n"),
        (b".profile", b"CONFIRM_NOT=1\n"),
    ]);
    let names: Vec<String> = plan_settled(image, "x")
        .into_iter()
        .map(|e| e.name)
        .collect();
    assert_eq!(
        names,
        ["Test OS: Main", "Test OS: rescue", "Test OS: profile 2"]
    );
}

#[test]
fn the_first_entry_keeps_the_old_id_and_the_others_get_uuid_ids() {
    let entries = plan_settled(three_profile_uki(), "fedora");
    assert_eq!(entries[0].id, "uki-3");
    for entry in &entries[1..] {
        let uuid = entry.uuid.as_ref().unwrap();
        assert_eq!(entry.id, format!("uki-{uuid}"));
        assert_eq!(uuid.len(), 36);
        assert_eq!(uuid.as_bytes()[14], b'5', "version 5");
        assert!(
            matches!(uuid.as_bytes()[19], b'8' | b'9' | b'a' | b'b'),
            "variant"
        );
    }
    let first_uuid = entries[0].uuid.clone().unwrap();
    assert!(entries[0].aliases.contains(&format!("uki-{first_uuid}")));
    assert!(entries[0].aliases.contains(&first_uuid));
}

#[test]
fn the_uuid_matches_a_reference_version_5_uuid() {
    // Python's hashlib SHA-1 over the namespace, the tag and the empty
    // fields, with the version and variant bits set: it pins SHA-1, the byte
    // order and those bits.
    let uuid = crate::uki_entries_pure::entry_uuid(&[], &[], None);
    assert_eq!(uuid, "70768363-6e4a-5f14-9725-92a180c2526d");
}

#[test]
fn the_same_bytes_give_the_same_id_whatever_the_file_is_called() {
    let a = plan_settled(three_profile_uki(), "fedora-6.12");
    let b = plan_settled(three_profile_uki(), "renamed-copy");
    let ids = |entries: &[PlannedEntry]| entries.iter().map(|e| e.uuid.clone()).collect::<Vec<_>>();
    assert_eq!(ids(&a), ids(&b));
    assert_eq!(a[1].id, b[1].id);
    assert_ne!(
        a[1].aliases, b[1].aliases,
        "only the file-name alias differs"
    );
}

#[test]
fn changing_a_cmdline_or_a_profile_id_changes_the_id() {
    let base = plan_settled(two_profiles(b"ID=a\n", b"ID=b\n"), "x");
    let cmdline = {
        let mut image = two_profiles(b"ID=a\n", b"ID=b\n");
        let at = image.windows(6).position(|w| w == b"second").unwrap();
        image[at] = b'S';
        plan_settled(image, "x")
    };
    let renamed = plan_settled(two_profiles(b"ID=a\n", b"ID=c\n"), "x");
    assert_ne!(base[1].uuid, cmdline[1].uuid);
    assert_ne!(base[1].uuid, renamed[1].uuid);
    assert_eq!(
        base[0].uuid, renamed[0].uuid,
        "another profile's text is not part of this entry's id"
    );
}

#[test]
fn a_changed_osrel_or_extra_section_changes_the_id() {
    let one = plan_settled(pe_with_sections(&[(b".osrel", b"PRETTY_NAME=A\n")]), "x");
    let two = plan_settled(pe_with_sections(&[(b".osrel", b"PRETTY_NAME=B\n")]), "x");
    let three = plan_settled(
        pe_with_sections(&[(b".osrel", b"PRETTY_NAME=A\n"), (b".initrd", b"i")]),
        "x",
    );
    assert_ne!(one[0].uuid, two[0].uuid);
    assert_ne!(one[0].uuid, three[0].uuid);
}

#[test]
fn a_missing_or_repeated_id_falls_back_to_the_profile_number() {
    let image = pe_with_sections(&[
        (b".profile", b"ID=same\n"),
        (b".profile", b"ID=SAME\n"),
        (b".profile", b"TITLE=No id\n"),
        (b".profile", b"ID=unique\n"),
    ]);
    let entries = plan_settled(image, "x");
    let labels: Vec<&str> = entries
        .iter()
        .map(|e| e.profile.as_ref().unwrap().label.as_str())
        .collect();
    assert_eq!(labels, ["0", "1", "2", "unique"]);
    let mut uuids: Vec<_> = entries.iter().map(|e| e.uuid.clone()).collect();
    uuids.sort();
    uuids.dedup();
    assert_eq!(
        uuids.len(),
        4,
        "profiles that look alike still get distinct ids"
    );
}

#[test]
fn a_condition_that_is_not_met_hides_the_profile() {
    let image = pe_with_sections(&[
        (b".profile", b"ID=any\n"),
        (b".profile", b"ID=sb\nCONDITION_SECUREBOOT=yes\n"),
        (b".profile", b"ID=nosb\nCONDITION_SECUREBOOT=no\n"),
        (b".profile", b"ID=notpm\nCONDITION_TPM=0\n"),
        (b".profile", b"ID=tpm\nCONDITION_TPM=On\n"),
    ]);
    let shown = |host| -> Vec<String> {
        plan_of(image.clone(), "x", 0, host)
            .entries
            .iter()
            .map(|e| e.profile.as_ref().unwrap().label.clone())
            .collect()
    };
    assert_eq!(shown(HOST), ["any", "nosb", "tpm"]);
    let secured = HostFacts {
        tpm_present: false,
        secure_boot: true,
    };
    assert_eq!(shown(secured), ["any", "sb", "notpm"]);
}

#[test]
fn a_condition_that_cannot_be_parsed_or_evaluated_counts_as_met() {
    let image = pe_with_sections(&[
        (
            b".profile",
            b"ID=junk\nCONDITION_TPM=maybe\nCONDITION_SECUREBOOT=\n",
        ),
        (
            b".profile",
            b"ID=net\nCONDITION_NETBOOT=yes\nCONDITION_COCO=yes\n",
        ),
        (b".profile", b"ID=unknown\nCONDITION_FUTURE=no\n"),
    ]);
    assert_eq!(plan_of(image, "x", 0, HOST).entries.len(), 3);
}

#[test]
fn a_uki_whose_profiles_are_all_hidden_has_no_entry() {
    let image = pe_with_sections(&[
        (b".profile", b"ID=a\nCONDITION_SECUREBOOT=yes\n"),
        (b".profile", b"ID=b\nCONDITION_SECUREBOOT=yes\n"),
    ]);
    let plan = plan_of(image, "x", 0, HOST);
    assert!(plan.entries.is_empty());
    assert_eq!(plan.notes.len(), 2);
}

#[test]
fn the_default_profile_is_the_first_visible_one_without_a_confirmation() {
    let image = pe_with_sections(&[
        (b".profile", b"ID=wipe\nCONFIRM=\"This erases the disk\"\n"),
        (b".profile", b"ID=hidden\nCONDITION_SECUREBOOT=yes\n"),
        (b".profile", b"ID=normal\n"),
        (b".profile", b"ID=other\n"),
    ]);
    let entries = plan_settled(image, "x");
    let order: Vec<&str> = entries
        .iter()
        .map(|e| e.profile.as_ref().unwrap().label.as_str())
        .collect();
    assert_eq!(order, ["normal", "wipe", "other"]);
    assert_eq!(entries[0].id, "uki-3");
    assert!(entries[0].profile.as_ref().unwrap().is_default);
    let wipe = &entries[1];
    assert_eq!(
        wipe.profile.as_ref().unwrap().confirm.as_deref(),
        Some("This erases the disk")
    );
    assert!(wipe.name.ends_with("[asks to confirm]"));
    assert!(!wipe.profile.as_ref().unwrap().is_default);
}

#[test]
fn when_every_profile_asks_for_confirmation_the_first_visible_is_the_default() {
    let image = pe_with_sections(&[
        (b".profile", b"ID=a\nCONFIRM=one\n"),
        (b".profile", b"ID=b\nCONFIRM=two\n"),
    ]);
    let entries = plan_settled(image, "x");
    assert_eq!(entries[0].profile.as_ref().unwrap().label, "a");
    assert_eq!(entries[0].id, "uki-3");
}

#[test]
fn hostile_profile_sections_cost_a_bounded_read_and_never_break_the_plan() {
    let huge = vec![b'A'; 100_000];
    let mut sections: Vec<(&[u8], &[u8])> = vec![(b".osrel", b"PRETTY_NAME=H\n")];
    for _ in 0..200 {
        sections.push((b".profile", &huge));
        sections.push((b".cmdline", &huge));
    }
    sections.push((b".profile", b"ID=ok\nCONFIRM=\x01\x02evil\x1b[2J\n"));
    let metadata = metadata_of(pe_with_sections(&sections)).unwrap();
    assert_eq!(metadata.profile_count, 201);
    assert_eq!(metadata.profiles.len(), 32);
    let plan = plan_uki("x", 0, "H", Some(&metadata), HOST);
    assert_eq!(plan.entries.len(), 32);
    for entry in &plan.entries {
        assert!(entry.name.chars().all(|c| !c.is_control()));
    }
}

#[test]
fn confirm_text_is_stripped_of_control_characters_and_bounded() {
    let long = format!("ID=a\nCONFIRM={}\n", "x".repeat(1000));
    let image = pe_with_sections(&[
        (b".profile", long.as_bytes()),
        (b".profile", b"ID=b\nCONFIRM=a\x1b[2Jb\x07\n"),
    ]);
    let metadata = metadata_of(image).unwrap();
    assert_eq!(
        metadata.profiles[0]
            .confirm
            .as_ref()
            .unwrap()
            .chars()
            .count(),
        240
    );
    assert_eq!(metadata.profiles[1].confirm.as_deref(), Some("a[2Jb"));
}

#[test]
fn an_empty_confirm_asks_nothing() {
    let metadata = metadata_of(pe_with_sections(&[(b".profile", b"ID=a\nCONFIRM=\n")])).unwrap();
    assert_eq!(metadata.profiles[0].confirm, None);
}

#[test]
fn a_short_id_that_two_entries_share_is_lengthened() {
    let entry = |uuid: &str| PlannedEntry {
        id: String::from("uki-0"),
        name: String::new(),
        profile: None,
        aliases: Vec::new(),
        uuid: Some(String::from(uuid)),
        id_is_uuid: false,
        short_id: None,
        tries_left: None,
        tries_done: None,
    };
    let mut entries = [
        entry("1a2b3c4d-0000-5000-8000-000000000001"),
        entry("1a2b3c4d-5e6f-5000-8000-000000000002"),
        entry("ffffffff-5e6f-5000-8000-000000000003"),
    ];
    settle_ids(&mut entries);
    let shorts: Vec<_> = entries
        .iter()
        .map(|e| e.short_id.clone().unwrap())
        .collect();
    assert_eq!(shorts, ["uki-1a2b3c4d0", "uki-1a2b3c4d5", "uki-ffffffff5"]);
    assert!(entries[0].aliases.contains(&shorts[0]));
}

#[test]
fn a_short_id_stays_eight_digits_when_nothing_collides() {
    let entries = plan_settled(three_profile_uki(), "x");
    for entry in &entries {
        let short = entry.short_id.as_ref().unwrap();
        assert_eq!(short.len(), "uki-".len() + 8);
        assert!(entry.aliases.contains(short));
    }
    assert_eq!(
        entries[1].profile.as_ref().unwrap().short_id,
        *entries[1].short_id.as_ref().unwrap()
    );
}

#[test]
fn two_files_with_the_same_bytes_get_distinct_ids() {
    let mut entries = plan_of(two_profiles(b"ID=a\n", b"ID=b\n"), "one", 0, HOST).entries;
    entries.extend(plan_of(two_profiles(b"ID=a\n", b"ID=b\n"), "two", 1, HOST).entries);
    settle_ids(&mut entries);
    let mut ids: Vec<_> = entries.iter().map(|e| e.id.clone()).collect();
    ids.sort();
    ids.dedup();
    assert_eq!(ids.len(), 4);
    assert!(entries[3].id.ends_with("-2"));
    let uuid = entries[1].uuid.clone().unwrap();
    assert!(entries[1].aliases.contains(&uuid));
    assert!(
        !entries[3].aliases.contains(&uuid),
        "a UUID that two entries share names neither"
    );
}

#[test]
fn the_file_name_names_the_default_entry_and_each_profile_entry() {
    let entries = plan_settled(three_profile_uki(), "fedora-6.12");
    let path = "/EFI/Linux/fedora-6.12.efi";
    let ids: Vec<String> = entries
        .iter()
        .map(|e| uki_entry_id(path, e.profile.as_ref()))
        .collect();
    assert_eq!(
        ids,
        [
            "fedora-6.12.efi",
            "fedora-6.12.efi@factory-reset",
            "fedora-6.12.efi@storagetm"
        ]
    );
    assert!(entries[0]
        .aliases
        .contains(&String::from("fedora-6.12@regular")));
    assert!(entries[0].aliases.contains(&String::from("fedora-6.12")));
    assert!(entries[2]
        .aliases
        .contains(&String::from("fedora-6.12@storagetm")));
}

#[test]
fn a_request_by_file_name_picks_the_right_entry_and_an_id_beats_an_alias() {
    let entries = plan_settled(three_profile_uki(), "fedora-6.12");
    let own: Vec<String> = entries.iter().map(|e| e.id.clone()).collect();
    let aliases: Vec<Vec<String>> = entries.iter().map(|e| e.aliases.clone()).collect();
    let path = "/EFI/Linux/fedora-6.12.efi";
    let ids: Vec<String> = entries
        .iter()
        .map(|e| uki_entry_id(path, e.profile.as_ref()))
        .collect();
    let pick = |wanted: &str| {
        pick_entry(
            &ids,
            &own,
            &aliases,
            SetAside {
                exhausted: &[false; 3],
                refused: &[],
            },
            crate::bli_pure::Requests {
                system_failure: None,
                one_shot: None,
                preferred: None,
                default: Some(wanted),
            },
        )
        .map(|(i, by)| {
            assert_eq!(by, PickedBy::Default);
            i
        })
    };
    assert_eq!(pick("fedora-6.12"), Some(0));
    assert_eq!(pick("fedora-6.12@regular"), Some(0));
    assert_eq!(pick("fedora-6.12@storagetm"), Some(2));
    assert_eq!(pick("uki-3"), Some(0));
    assert_eq!(pick(&entries[1].id), Some(1));
    assert_eq!(pick(entries[2].uuid.as_deref().unwrap()), Some(2));
    assert_eq!(pick(entries[2].short_id.as_deref().unwrap()), Some(2));
    assert_eq!(pick(entries[0].uuid.as_deref().unwrap()), Some(0));
    assert_eq!(pick("nothing"), None);

    // A UKI named like another entry's id: the id wins, the alias is a fallback.
    let ids = [String::from("a"), String::from("b")];
    let own = [String::from("uki-0"), String::from("uki-1")];
    let aliases = [Vec::new(), vec![String::from("uki-0")]];
    let got = pick_entry(
        &ids,
        &own,
        &aliases,
        SetAside {
            exhausted: &[false; 2],
            refused: &[],
        },
        crate::bli_pure::Requests {
            system_failure: None,
            one_shot: None,
            preferred: None,
            default: Some("uki-0"),
        },
    );
    assert_eq!(got, Some((0, PickedBy::Default)));
}

#[test]
fn the_editors_line_comes_from_the_bytes_given() {
    let at_discovery = pe_with_sections(&[(b".cmdline", b"discovered=1\0")]);
    let later = pe_with_sections(&[(b".cmdline", b"later=1\0")]);
    let discovered = metadata_of(at_discovery).unwrap();
    assert_eq!(discovered.cmdline.as_deref(), Some("discovered=1"));
    assert_eq!(embedded_cmdline(&later, None), "later=1");
    let without = pe_with_sections(&[(b".osrel", b"PRETTY_NAME=X\n")]);
    assert_eq!(embedded_cmdline(&without, None), "");
    assert_eq!(embedded_cmdline(b"not a pe", Some(2)), "");
}

#[test]
fn each_profile_has_its_own_cmdline() {
    let image = two_profiles(b"ID=a\n", b"ID=b\n");
    assert_eq!(embedded_cmdline(&image, None), "base");
    assert_eq!(embedded_cmdline(&image, Some(1)), "second");
}

#[test]
fn a_uki_is_passed_only_what_it_doesnt_have() {
    assert_eq!(uki_load_options(None, None), None);
    assert_eq!(uki_load_options(Some(0), None), None);
    assert_eq!(uki_load_options(Some(1), None).as_deref(), Some("@1"));
    assert_eq!(uki_load_options(None, Some("a=1")).as_deref(), Some("a=1"));
    assert_eq!(
        uki_load_options(Some(0), Some("a=1")).as_deref(),
        Some("a=1")
    );
    assert_eq!(
        uki_load_options(Some(2), Some("a=1")).as_deref(),
        Some("@2 a=1")
    );
    assert_eq!(uki_load_options(Some(2), Some("")).as_deref(), Some("@2"));
}

#[test]
fn truncating_a_planned_uki_anywhere_never_panics() {
    let image = three_profile_uki();
    for len in 0..image.len() {
        let metadata = metadata_of(image[..len].to_vec());
        let mut entries = plan_uki("x", 0, "T", metadata.as_ref(), HOST).entries;
        settle_ids(&mut entries);
        let _ = embedded_cmdline(&image[..len], Some(1));
    }
}

// --- Boot counting in a UKI's file name (UAPI.1) ---------------------------------

fn plain_uki() -> Vec<u8> {
    pe_with_sections(&[
        (b".linux", b"kernel"),
        (b".osrel", b"PRETTY_NAME=\"Fedora Linux 42\"\n"),
        (b".cmdline", b"quiet\0"),
    ])
}

fn counters_of(entries: &[PlannedEntry]) -> Vec<(Option<u32>, Option<u32>)> {
    entries
        .iter()
        .map(|e| (e.tries_left, e.tries_done))
        .collect()
}

#[test]
fn a_counter_in_the_file_name_gives_tries_left_and_done() {
    let of = |stem: &str| counters_of(&plan_settled(plain_uki(), stem));
    assert_eq!(of("x+3"), [(Some(3), Some(0))]);
    assert_eq!(of("x+2-1"), [(Some(2), Some(1))]);
    assert_eq!(of("x+0-3"), [(Some(0), Some(3))]);
    assert_eq!(of("x+03-01"), [(Some(3), Some(1))]);
    assert_eq!(of("x"), [(None, None)]);
}

#[test]
fn a_name_that_only_looks_like_a_counter_is_not_one() {
    for stem in [
        "x+",
        "x+a",
        "x+3-",
        "x+3-a",
        "x+-1",
        "x+ 3",
        "x+3.5",
        "x+deb13",
        "+3",
        "+2-1",
        "x+99999999999",
        "x+3-99999999999",
    ] {
        let entries = plan_settled(plain_uki(), stem);
        assert_eq!(counters_of(&entries), [(None, None)], "{stem}");
        assert_eq!(entries[0].aliases[0], stem, "{stem} keeps its whole name");
    }
    // The last `+` is the counter's, as in systemd-boot.
    assert_eq!(
        counters_of(&plan_settled(plain_uki(), "x+1+3")),
        [(Some(3), Some(0))]
    );
}

#[test]
fn a_counted_uki_shows_the_name_it_shows_without_the_counter() {
    assert_eq!(
        plan_settled(plain_uki(), "x+3")[0].name,
        plan_settled(plain_uki(), "x")[0].name
    );
    for counted in ["x+3", "x+2-1", "x+0-3"] {
        assert_eq!(
            fallback_name(&format!("\\EFI\\Linux\\{counted}.efi")),
            fallback_name("\\EFI\\Linux\\x.efi"),
        );
    }
    assert_eq!(fallback_name("\\EFI\\Linux\\x+3.efi"), "Linux (x)");
    assert_eq!(fallback_name("\\EFI\\Linux\\+3.efi"), "Linux (+3)");
}

#[test]
fn a_rename_keeps_the_uuid_the_ids_and_the_published_name() {
    for file in [plain_uki(), three_profile_uki()] {
        let before = plan_settled(file.clone(), "x+3");
        let after = plan_settled(file.clone(), "x+2-1");
        let bare = plan_settled(file, "x");
        for other in [&after, &bare] {
            assert_eq!(
                before
                    .iter()
                    .map(|e| (&e.id, &e.uuid, &e.short_id))
                    .collect::<Vec<_>>(),
                other
                    .iter()
                    .map(|e| (&e.id, &e.uuid, &e.short_id))
                    .collect::<Vec<_>>(),
            );
        }
        for stem in ["x+3", "x+2-1", "x+1-2", "x+0-3", "x"] {
            let path = format!("/EFI/Linux/{stem}.efi");
            for entry in &before {
                assert_eq!(
                    uki_entry_id(&path, entry.profile.as_ref()),
                    uki_entry_id("/EFI/Linux/x.efi", entry.profile.as_ref()),
                    "{stem}"
                );
            }
        }
    }
    assert_eq!(uki_entry_id("\\EFI\\Linux\\x+3.efi", None), "x.efi");
    assert_eq!(uki_entry_id("\\EFI\\Linux\\+3.efi", None), "+3.efi");
}

#[test]
fn the_file_name_selects_the_entry_with_the_counter_and_without_it() {
    let pick = |stem: &str, wanted: &str| {
        let entries = plan_settled(plain_uki(), stem);
        let ids = [uki_entry_id(&format!("/EFI/Linux/{stem}.efi"), None)];
        let own = [entries[0].id.clone()];
        let aliases = [entries[0].aliases.clone()];
        pick_entry(
            &ids,
            &own,
            &aliases,
            SetAside {
                exhausted: &[false],
                refused: &[],
            },
            crate::bli_pure::Requests {
                system_failure: None,
                one_shot: None,
                preferred: None,
                default: Some(wanted),
            },
        )
        .map(|(i, _)| i)
    };
    for stem in ["x+3", "x+2-1", "x+0-3"] {
        assert_eq!(
            pick(stem, "x"),
            Some(0),
            "{stem} by the name without the counter"
        );
        assert_eq!(pick(stem, stem), Some(0), "{stem} by the name as it is");
        assert_eq!(pick(stem, "x+*"), Some(0), "{stem} by a glob");
    }
    assert_eq!(
        pick("x+2-1", "x+3"),
        None,
        "the old name selects nothing after the rename"
    );

    let entries = plan_settled(three_profile_uki(), "multi+3");
    let names: Vec<&String> = entries.iter().flat_map(|e| &e.aliases).collect();
    for want in [
        "multi",
        "multi+3",
        "multi@regular",
        "multi+3@regular",
        "multi@storagetm",
        "multi+3@storagetm",
    ] {
        assert!(names.iter().any(|a| *a == want), "{want}");
    }
}

#[test]
fn every_profile_of_a_counted_uki_shares_its_counter_and_its_rename() {
    let entries = plan_settled(three_profile_uki(), "multi+3");
    assert_eq!(entries.len(), 3);
    assert_eq!(counters_of(&entries), [(Some(3), Some(0)); 3]);
    // One file, so whichever profile is booted the file gets the same new name.
    let renames: Vec<Option<String>> = entries
        .iter()
        .map(|_| next_boot_counter_name("multi+3.efi"))
        .collect();
    assert!(renames
        .iter()
        .all(|r| r.as_deref() == Some("multi+2-1.efi")));
    assert_eq!(path_counter("/EFI/Linux/multi+2-1.efi"), Some((2, 1)));
}

#[test]
fn a_uki_file_walks_the_counter_through_every_transition() {
    let steps = [
        ("x+3.efi", Some("x+2-1.efi")),
        ("x+2-1.efi", Some("x+1-2.efi")),
        ("x+1-2.efi", Some("x+0-3.efi")),
        ("x+0-3.efi", None),
        ("x+3-0.efi", Some("x+2-1.efi")),
        ("x+10.efi", Some("x+09-01.efi")),
        ("x+03-09.efi", Some("x+02-10.efi")),
        ("x+1.EFI", Some("x+0-1.EFI")),
        ("x.efi", None),
        ("x+deb13.efi", None),
    ];
    for (from, to) in steps {
        assert_eq!(next_boot_counter_name(from).as_deref(), to, "{from}");
    }
    assert_eq!(path_counter("/EFI/Linux/x+0-3.efi"), Some((0, 3)));
    assert_eq!(path_counter("\\EFI\\Linux\\x+1.EFI"), Some((1, 0)));
    assert_eq!(path_counter("/EFI/Linux/x.efi"), None);
    assert_eq!(path_counter("/EFI/Linux/+3.efi"), None);
}

#[test]
fn a_uki_with_no_tries_left_sorts_after_every_other_and_is_never_first() {
    // (kernel version, tries left), as discovery gives them.
    let mut ukis = vec![
        ("6.9.0", Some(0u32)),
        ("6.12.0", Some(0)),
        ("6.1.0", None),
        ("6.8.0", Some(2)),
    ];
    ukis.sort_by(|a, b| menu_order(a.0, a.1, b.0, b.1));
    assert_eq!(
        ukis,
        [
            ("6.8.0", Some(2)),
            ("6.1.0", None),
            ("6.12.0", Some(0)),
            ("6.9.0", Some(0))
        ],
        "healthy and counting entries first, newest first within each, exhausted last"
    );
    assert_ne!(ukis[0].1, Some(0));

    // A newer exhausted kernel doesn't beat an older healthy one.
    assert_eq!(
        menu_order("7.0", Some(0), "6.1", None),
        core::cmp::Ordering::Greater
    );
    assert_eq!(
        menu_order("6.1", None, "7.0", Some(0)),
        core::cmp::Ordering::Less
    );
    // Entries that both have tries left keep the newest-first order.
    assert_eq!(
        menu_order("7.0", Some(1), "6.1", Some(3)),
        core::cmp::Ordering::Less
    );
}

#[test]
fn a_request_for_the_preferred_entry_skips_the_uki_with_no_tries_left() {
    let entries = [
        plan_settled(plain_uki(), "new+0-3").remove(0),
        plan_settled(plain_uki(), "old+2-1").remove(0),
    ];
    let own: Vec<String> = (0..2).map(|i| format!("uki-{i}")).collect();
    let ids = [String::from("new"), String::from("old")];
    let aliases: Vec<Vec<String>> = entries.iter().map(|e| e.aliases.clone()).collect();
    let exhausted: Vec<bool> = entries.iter().map(|e| e.tries_left == Some(0)).collect();
    assert_eq!(exhausted, [true, false]);
    let preferred = |wanted: &str| {
        pick_entry(
            &ids,
            &own,
            &aliases,
            SetAside {
                exhausted: &exhausted,
                refused: &[],
            },
            crate::bli_pure::Requests {
                system_failure: None,
                one_shot: None,
                preferred: Some(wanted),
                default: None,
            },
        )
        .map(|(i, _)| i)
    };
    assert_eq!(preferred("*"), Some(1));
    assert_eq!(preferred("new"), None);
    // The default and the one-shot request still name an exhausted entry, as for a .conf.
    assert_eq!(
        pick_entry(
            &ids,
            &own,
            &aliases,
            SetAside {
                exhausted: &exhausted,
                refused: &[]
            },
            crate::bli_pure::Requests {
                system_failure: None,
                one_shot: None,
                preferred: None,
                default: Some("new")
            }
        ),
        Some((0, PickedBy::Default))
    );
}

#[test]
fn a_rename_never_changes_which_position_a_uki_file_is_numbered_at() {
    let numbered = |names: &[&str]| {
        let mut paths: Vec<String> = names
            .iter()
            .map(|n| format!("/EFI/Linux/{n}.efi"))
            .collect();
        paths.sort_by(|a, b| position_order(a, b));
        paths
            .iter()
            .map(|p| uki_entry_id(p, None))
            .collect::<Vec<_>>()
    };
    // A rename moves the file's directory entry, so the firmware may list the
    // renamed file last: the numbering must not depend on that.
    let before = numbered(&["a+3", "b", "c+1"]);
    for listing in [
        ["a+2-1", "b", "c+1"],
        ["b", "c+1", "a+2-1"],
        ["c+0-1", "a+3", "b"],
    ] {
        assert_eq!(numbered(&listing), before, "{listing:?}");
    }
    assert_eq!(before, ["a.efi", "b.efi", "c.efi"]);
    assert_eq!(
        numbered(&["B", "a"]),
        ["a.efi", "b.efi"],
        "by name, ignoring case"
    );
}

#[test]
fn a_conf_entry_names_a_profile_the_uki_has_or_is_broken() {
    let meta = metadata_of(three_profile_uki()).unwrap();
    let of = |profile, options| conf_uki(profile, options, Some(&meta));
    let first = of(None, "");
    assert_eq!(
        (first.selector, first.broken, first.options),
        (None, None, None)
    );
    let third = of(Some(2), "quiet");
    assert_eq!(third.selector, Some(2));
    assert_eq!(
        uki_load_options(third.selector, third.options.as_deref()).as_deref(),
        Some("@2 quiet")
    );
    let first = of(Some(0), "a=1");
    assert_eq!(first.selector, None);
    assert_eq!(first.options.as_deref(), Some("a=1"));
    assert!(of(Some(3), "").broken.is_some());
    assert!(conf_uki(None, "", None).broken.is_some(), "no file");
    let plain = metadata_of(plain_uki()).unwrap();
    assert!(conf_uki(Some(1), "", Some(&plain)).broken.is_some());
    assert!(conf_uki(Some(0), "", Some(&plain)).broken.is_none());
}

use crate::uki_extras_pure::{self as extras, ExtraKind};

fn addon(sections: &[(&[u8], &[u8])], signed: bool) -> Vec<u8> {
    let mut image = pe_with_sections(sections);
    let optional = 0x80 + 24;
    image[optional..optional + 2].copy_from_slice(&0x20Bu16.to_le_bytes());
    image[optional + 108..optional + 112].copy_from_slice(&16u32.to_le_bytes());
    if signed {
        image[optional + 112 + 36..optional + 112 + 40].copy_from_slice(&8u32.to_le_bytes());
    }
    image
}

#[test]
fn an_unsigned_addon_is_refused_under_secure_boot_only() {
    let uki = pe_with_sections(&[(b".uname", b"6.1.0"), (b".linux", b"MZ")]);
    let unsigned = addon(&[(b".cmdline", b"a=1")], false);
    let signed = addon(&[(b".cmdline", b"a=1")], true);
    assert_eq!(extras::addon_defect(&unsigned, &uki, false), None);
    assert!(extras::addon_defect(&unsigned, &uki, true).is_some());
    assert_eq!(extras::addon_defect(&signed, &uki, true), None);
}

#[test]
fn an_addon_the_stub_would_skip_is_a_defect() {
    let uki = pe_with_sections(&[(b".uname", b"6.1.0\0"), (b".linux", b"MZ")]);
    assert!(extras::addon_defect(b"text", &uki, false).is_some());
    let kernel = addon(&[(b".linux", b"MZ")], true);
    assert!(extras::addon_defect(&kernel, &uki, false).is_some());
    let other = addon(&[(b".uname", b"6.2.0"), (b".cmdline", b"a")], true);
    assert!(extras::addon_defect(&other, &uki, false).is_some());
    let same = addon(&[(b".uname", b"6.1.0"), (b".cmdline", b"a")], true);
    assert_eq!(extras::addon_defect(&same, &uki, false), None);
}

#[test]
fn the_stub_version_comes_from_sdmagic() {
    let magic = b"#### LoaderInfo: systemd-stub 263.1-2.fc44 ####\0";
    assert_eq!(crate::uki::stub_version(magic), Some(263));
    assert_eq!(
        crate::uki::stub_version(b"#### LoaderInfo: other 1 ####"),
        None
    );
    let uki = pe_with_sections(&[(b".sdmagic", magic), (b".linux", b"MZ")]);
    assert_eq!(metadata_of(uki).and_then(|m| m.stub_version), Some(263));
}

#[test]
fn addons_need_a_stub_that_takes_them_and_their_files() {
    let extra = [
        String::from("\\a\\x.addon.efi"),
        String::from("\\a\\y.cred"),
    ];
    assert_eq!(extras::addon_problem(&extra, Some(263), |_| true), None);
    assert_eq!(
        extras::addon_problem(&extra, Some(262), |_| true),
        Some(extras::STUB_TOO_OLD)
    );
    assert_eq!(
        extras::addon_problem(&extra, None, |_| true),
        Some(extras::STUB_TOO_OLD)
    );
    assert_eq!(
        extras::addon_problem(&extra, Some(263), |_| false),
        Some(extras::ADDON_MISSING)
    );
    // Data files alone never refuse an entry.
    assert_eq!(
        extras::addon_problem(&extra[1..], Some(257), |_| false),
        None
    );
}

#[test]
fn extra_files_are_known_by_their_suffix() {
    assert_eq!(ExtraKind::of("\\a\\X.Addon.EFI"), Some(ExtraKind::Addon));
    assert_eq!(ExtraKind::of("/a/b.cred"), Some(ExtraKind::Credential));
    assert_eq!(ExtraKind::of("b.sysext.raw"), Some(ExtraKind::Sysext));
    assert_eq!(ExtraKind::of("b.confext.raw"), Some(ExtraKind::Confext));
    for other in ["b.raw", "b.efi", "b.hwids", "\u{e4}.cred"] {
        assert_eq!(ExtraKind::of(other), None, "{other}");
    }
}

/// The records of a `newc` archive: inode, mode, name and content.
fn records(mut bytes: &[u8]) -> Vec<(u32, u32, String, Vec<u8>)> {
    let mut out = Vec::new();
    while !bytes.is_empty() {
        assert_eq!(&bytes[..6], b"070701");
        let word = |n: usize| {
            let text = core::str::from_utf8(&bytes[6 + n * 8..14 + n * 8]).expect("hex");
            u32::from_str_radix(text, 16).expect("hex")
        };
        let (size, name_size) = (word(6) as usize, word(11) as usize);
        let name = String::from_utf8(bytes[110..110 + name_size - 1].to_vec()).expect("ascii");
        let at = (110 + name_size).next_multiple_of(4);
        out.push((word(0), word(1), name, bytes[at..at + size].to_vec()));
        bytes = &bytes[(at + size).next_multiple_of(4)..];
    }
    out
}

#[test]
fn data_files_become_the_archives_systemd_boot_builds() {
    let archives = extras::archives(&[
        (ExtraKind::Sysext, "s.sysext.raw", b"S"),
        (ExtraKind::Credential, "a.cred", b"one"),
        (ExtraKind::Credential, "b.cred", b"two"),
    ]);
    let kinds: Vec<_> = archives.iter().map(|a| (a.kind, a.kind.pcr())).collect();
    assert_eq!(
        kinds,
        [(ExtraKind::Credential, 12), (ExtraKind::Sysext, 13)]
    );
    let creds = records(&archives[0].bytes);
    let dir = |inode, name: &str, mode| (inode, mode, String::from(name), Vec::new());
    // Inodes run across the archives in the entry's order, and the leading
    // directories come before every file.
    assert_eq!(creds[0], dir(4, ".extra", 0o040_555));
    assert_eq!(creds[1], dir(5, ".extra/credentials", 0o040_500));
    assert_eq!(
        creds[2],
        (
            6,
            0o100_400,
            String::from(".extra/credentials/a.cred"),
            b"one".to_vec()
        )
    );
    assert_eq!(creds[5].0, 9);
    assert_eq!(creds[6], dir(0, "TRAILER!!!", 0));
    assert_eq!(archives[0].bytes.len() % 4, 0);
    // systemd writes this one number in upper case, and it's measured.
    assert_eq!(
        &archives[0].bytes[archives[0].bytes.len() - 30..][..8],
        b"0000000B"
    );
}

#[test]
fn an_addon_is_offered_under_its_name() {
    let path = extras::addon_device_path("a").expect("a node");
    assert_eq!(&path[..4], [4, 3, 20, 0]);
    assert_eq!(&path[4..20], extras::ADDON_MEDIA_GUID);
    assert_eq!(&path[20..], [4, 4, 8, 0, b'a', 0, 0, 0, 0x7F, 0xFF, 4, 0]);
}

#[test]
fn a_counted_uki_has_two_names_for_its_directory() {
    assert_eq!(
        extras::own_directories("\\EFI\\Linux\\a+2-1.efi"),
        [
            "\\EFI\\Linux\\a+2-1.efi.extra.d",
            "\\EFI\\Linux\\a.efi.extra.d"
        ]
    );
    assert_eq!(extras::own_directories("\\a+x.efi").len(), 1);
    assert!(extras::is_companion("x.ADDON.efi") && !extras::is_companion("x.txt"));
}

#[test]
fn a_uki_is_known_by_its_kernel_section() {
    let uki = pe_with_sections(&[(b".osrel", b"ID=x\n"), (b".linux", b"MZ")]);
    assert!(crate::uki::is_uki(&uki));
    assert!(!crate::uki::is_uki(&pe_with_sections(&[(b".text", b"c")])));
}
