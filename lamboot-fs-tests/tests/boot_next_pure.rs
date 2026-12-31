//! Host tests for `lamboot-core/src/boot_next_pure.rs`: finding the firmware
//! entry that starts Windows, and noticing a firmware that ignores `BootNext`.

use lamboot_fs_tests::{
    boot_entry_pure::encode_load_option,
    boot_next_pure::{
        boot_number, next_request, partition_guid, stamp, starts, Requests, WINDOWS_BOOT_MANAGER,
    },
};

const PARTITION: [u8; 16] = [7; 16];
const END: [u8; 4] = [0x7F, 0xFF, 4, 0];

fn node(kind: u8, sub: u8, data: &[u8]) -> Vec<u8> {
    let len = u16::try_from(data.len() + 4).unwrap().to_le_bytes();
    [&[kind, sub, len[0], len[1]][..], data].concat()
}

fn hard_drive(guid: [u8; 16], signature_type: u8) -> Vec<u8> {
    let mut data = vec![0u8; 20];
    data.extend(guid);
    data.extend([2, signature_type]);
    node(4, 1, &data)
}

fn file(name: &str) -> Vec<u8> {
    let units: Vec<u8> = name
        .encode_utf16()
        .chain([0])
        .flat_map(u16::to_le_bytes)
        .collect();
    node(4, 4, &units)
}

fn option(attributes: u32, path: &[Vec<u8>]) -> Vec<u8> {
    let path = [path.concat(), END.to_vec()].concat();
    encode_load_option(attributes, "Windows Boot Manager", &path, b"WINDOWS\0")
}

fn starts_windows(entry: &[u8]) -> bool {
    starts(entry, &PARTITION, WINDOWS_BOOT_MANAGER)
}

#[test]
fn windows_own_entry_is_found_in_the_forms_firmwares_write() {
    let pci = node(2, 1, &[0xD0, 0x41, 0x03, 0x0A, 0, 0, 0, 0]);
    let disk = hard_drive(PARTITION, 2);
    for path in [
        vec![disk.clone(), file(WINDOWS_BOOT_MANAGER)],
        vec![disk.clone(), file("\\EFI\\MICROSOFT\\BOOT\\BOOTMGFW.EFI")],
        vec![pci, disk.clone(), file(WINDOWS_BOOT_MANAGER)],
        vec![disk, file("\\EFI\\Microsoft"), file("Boot\\bootmgfw.efi")],
    ] {
        assert!(starts_windows(&option(1, &path)));
    }
}

#[test]
fn another_disk_another_file_and_a_disabled_entry_do_not_count() {
    let disk = hard_drive(PARTITION, 2);
    let windows = file(WINDOWS_BOOT_MANAGER);
    let lamboot = file("\\EFI\\LamBoot\\lambootx64.efi");
    for (what, entry) in [
        (
            "another partition",
            option(1, &[hard_drive([8; 16], 2), windows.clone()]),
        ),
        (
            "an MBR signature",
            option(1, &[hard_drive(PARTITION, 1), windows.clone()]),
        ),
        ("another loader", option(1, &[disk.clone(), lamboot])),
        (
            "a disabled entry",
            option(0, &[disk.clone(), windows.clone()]),
        ),
        ("no partition", option(1, &[windows])),
        ("no file", option(1, &[disk])),
    ] {
        assert!(!starts_windows(&entry), "{what}");
    }
}

#[test]
fn a_cut_or_broken_entry_never_panics_and_a_cut_one_never_matches() {
    let whole = option(1, &[hard_drive(PARTITION, 2), file(WINDOWS_BOOT_MANAGER)]);
    for len in 0..whole.len() - b"WINDOWS\0".len() {
        assert!(!starts_windows(&whole[..len]), "{len}");
    }
    for at in 0..whole.len() {
        let mut broken = whole.clone();
        broken[at] ^= 0xFF;
        let _ = starts_windows(&broken);
    }
}

#[test]
fn the_volume_names_its_partition() {
    let volume = [hard_drive(PARTITION, 2), END.to_vec()].concat();
    assert_eq!(partition_guid(&volume), Some(PARTITION));
    assert_eq!(partition_guid(&END), None);
    assert_eq!(partition_guid(&volume[..20]), None);
}

#[test]
fn only_boot_entries_have_a_number() {
    assert_eq!(boot_number("Boot00AF"), Some(0xAF));
    for name in [
        "BootNext",
        "BootOrder",
        "Boot1",
        "Boot00000",
        "Boot00G0",
        "Driver0001",
    ] {
        assert_eq!(boot_number(name), None, "{name}");
    }
}

#[test]
fn a_boot_next_left_behind_means_the_firmware_ignored_it() {
    assert_eq!(next_request(None, Some(100), true), None);
}

#[test]
fn a_firmware_that_always_comes_straight_back_ends_in_a_direct_start() {
    let (mut last, mut now, mut restarts) = (None, 1000, 0);
    while let Some(request) = next_request(last, Some(now), false) {
        (last, now, restarts) = (Some(request), now + 15, restarts + 1);
        assert!(restarts < 20, "restarts without end");
    }
    assert_eq!(restarts, 5);
}

#[test]
fn updates_and_daily_use_never_reach_the_limit() {
    let mut last = None;
    for start in 0..100 {
        last = next_request(last, Some(1000 + start * 61), false);
        assert_eq!(last.map(|l| l.count), Some(1), "start {start}");
    }
    // A clock set back isn't a quick restart either.
    assert_eq!(next_request(last, Some(5), false).map(|l| l.count), Some(1));
}

#[test]
fn without_a_clock_the_restarts_still_end() {
    let (mut last, mut restarts) = (None, 0);
    while let Some(request) = next_request(last, None, false) {
        (last, restarts) = (Some(request), restarts + 1);
        assert!(restarts < 20);
    }
}

#[test]
fn requests_survive_storing_and_a_stamp_only_grows() {
    let requests = Requests {
        count: 3,
        at: stamp(2026, 12, 27, 23, 59, 59),
    };
    assert_eq!(Requests::from_bytes(&requests.to_bytes()), Some(requests));
    assert_eq!(Requests::from_bytes(&[1, 2]), None);
    assert!(stamp(2027, 1, 1, 0, 0, 0) > requests.at);
    assert!(stamp(2026, 3, 1, 0, 0, 0) > stamp(2026, 2, 28, 23, 59, 59));
}
