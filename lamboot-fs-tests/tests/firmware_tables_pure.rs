//! Host tests for the firmware tables LamBoot reads for the Boot Loader
//! Interface: `keyboard_layout_pure.rs`, `sysfail_pure.rs` and
//! `smbios_measure_pure.rs`, included verbatim via `#[path]`.
//!
//! Dual contract: the values systemd would see are found (flexibility), and a
//! broken table yields nothing and is never read past its end.

use lamboot_fs_tests::{
    keyboard_layout_pure::layout_language,
    smbios_measure_pure::{measured_structures, tagged_event},
    sysfail_pure::{esrt_length, firmware_update_failed, ESRT_MAX_ENTRIES},
};

fn layout(description: &str) -> Vec<u8> {
    let mut out = vec![0u8; 23];
    out[18..22].copy_from_slice(&23u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    for unit in description.encode_utf16().chain([0]) {
        out.extend_from_slice(&unit.to_le_bytes());
    }
    let length = u16::try_from(out.len()).unwrap();
    out[..2].copy_from_slice(&length.to_le_bytes());
    out
}

#[test]
fn the_language_of_a_layout_is_the_tag_before_the_first_space() {
    assert_eq!(
        layout_language(&layout("de-DE German Keyboard")),
        Some("de-DE".into())
    );
}

#[test]
fn a_broken_layout_names_no_language() {
    assert_eq!(layout_language(&[]), None);
    assert_eq!(layout_language(&layout("de-DE")), None, "no space");
    assert_eq!(layout_language(&layout(" German")), None, "no tag");
    assert_eq!(layout_language(&layout("de\u{1b}[2J x")), None);
    let mut length = layout("en-US English");
    length[0] += 1;
    assert_eq!(layout_language(&length), None);
    let mut offset = layout("en-US English");
    offset[18..22].copy_from_slice(&u32::MAX.to_le_bytes());
    assert_eq!(layout_language(&offset), None);
}

fn esrt(entries: &[(u32, u32)]) -> Vec<u8> {
    let mut out = vec![0u8; 16];
    out[..4].copy_from_slice(&u32::try_from(entries.len()).unwrap().to_le_bytes());
    for &(kind, status) in entries {
        let mut entry = [0u8; 40];
        entry[16..20].copy_from_slice(&kind.to_le_bytes());
        entry[36..40].copy_from_slice(&status.to_le_bytes());
        out.extend_from_slice(&entry);
    }
    out
}

#[test]
fn only_a_failed_system_firmware_update_is_a_system_failure() {
    assert!(firmware_update_failed(&esrt(&[(2, 0), (1, 1)])));
    assert!(!firmware_update_failed(&esrt(&[(2, 1), (1, 0)])));
    assert!(!firmware_update_failed(&esrt(&[(2, 1)])));
    assert!(!firmware_update_failed(&[]));
    assert!(!firmware_update_failed(&esrt(&[(1, 1)])[..40]));
}

#[test]
fn a_table_that_claims_too_many_entries_is_cut() {
    let mut header = [0u8; 16];
    header[..4].copy_from_slice(&u32::MAX.to_le_bytes());
    assert_eq!(esrt_length(&header), 16 + ESRT_MAX_ENTRIES as usize * 40);
}

fn structure(kind: u8, formatted: u8, strings: &[&str]) -> Vec<u8> {
    let mut out = vec![0xAA; usize::from(formatted)];
    out[0] = kind;
    out[1] = formatted;
    for s in strings {
        out.extend_from_slice(s.as_bytes());
        out.push(0);
    }
    if strings.is_empty() {
        out.push(0);
    }
    out.push(0);
    out
}

#[test]
fn types_1_2_and_11_are_measured_whole_with_the_wake_up_type_zeroed() {
    let bios = structure(0, 24, &["BIOS"]);
    let system = structure(1, 27, &["Vendor", "Product"]);
    let board = structure(2, 8, &[]);
    let oem = structure(11, 5, &["a=b"]);
    let end = structure(127, 4, &[]);
    let mut table = [bios, system.clone(), board.clone(), oem.clone(), end].concat();
    table.extend(structure(2, 8, &[]));

    let got = measured_structures(&table);
    let tags: Vec<_> = got.iter().map(|m| (m.tag_id, m.description)).collect();
    assert_eq!(
        tags,
        [
            (0xd5cb_7cbc, "smbios:type1"),
            (0xe0d4_7bc8, "smbios:type2"),
            (0xc0b3_bd23, "smbios:type11"),
        ]
    );
    let mut zeroed = system;
    zeroed[0x18] = 0;
    assert_eq!(got[0].bytes.as_ref(), zeroed);
    assert_eq!(got[1].bytes.as_ref(), board);
    assert_eq!(got[2].bytes.as_ref(), oem);
}

#[test]
fn a_type_1_too_short_for_the_field_is_measured_as_it_is() {
    let system = structure(1, 8, &["Vendor"]);
    assert_eq!(measured_structures(&system)[0].bytes.as_ref(), system);
}

#[test]
fn a_structure_that_runs_past_the_table_ends_the_walk() {
    let mut table = structure(2, 8, &[]);
    table.extend([11, 200, 0, 0]);
    assert_eq!(measured_structures(&table).len(), 1);
    assert!(measured_structures(&[1, 2, 0, 0, 0, 0]).is_empty());
    assert!(measured_structures(&[1, 4, 0, 0, b'x']).is_empty());
}

#[test]
fn the_tagged_event_is_the_tag_the_size_and_the_name_in_utf16() {
    let event = tagged_event(0xd5cb_7cbc, "ab");
    assert_eq!(
        event,
        [0xbc, 0x7c, 0xcb, 0xd5, 6, 0, 0, 0, b'a', 0, b'b', 0, 0, 0]
    );
}
