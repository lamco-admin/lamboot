//! Host tests for `lamboot-core/src/other_esp_pure.rs`: which volumes are
//! searched, what's found, what counts as one system, names and ids.

use lamboot_fs_tests::{
    discovery_pure::X64_LOADER_FILES,
    other_esp_pure::{
        disk_and_partition, entry_id, find_loaders, is_esp, is_lamboot, nothing_starts_itself,
        told_apart, without_volume_serials, Dir, Loader, Place, TableType,
    },
};

fn dirs(tree: &[(&str, &[&str])]) -> Vec<Dir> {
    tree.iter()
        .map(|(name, files)| Dir {
            name: (*name).to_string(),
            files: files.iter().map(|f| (*f).to_string()).collect(),
        })
        .collect()
}

fn loaders(tree: &[(&str, &[&str])], secure_boot: bool) -> Vec<(Loader, String)> {
    find_loaders(&X64_LOADER_FILES, &dirs(tree), secure_boot)
        .into_iter()
        .map(|f| (f.loader, f.start))
        .collect()
}

#[test]
fn a_gpt_type_decides_and_without_one_an_efi_directory_does() {
    assert!(is_esp(TableType::GptEsp, false));
    assert!(!is_esp(TableType::GptOther, true));
    assert!(!is_esp(TableType::GptXbootldr, true));
    assert!(is_esp(TableType::Mbr(0xEF), false));
    assert!(is_esp(TableType::Mbr(0x0C), true));
    assert!(!is_esp(TableType::Mbr(0x0C), false));
    assert!(is_esp(TableType::None, true));
    assert!(!is_esp(TableType::None, false));
}

#[test]
fn every_kind_of_loader_is_found_in_listing_order() {
    let found = loaders(
        &[
            ("arch-limine", &["BOOTX64.EFI"]),
            ("BOOT", &["BOOTX64.EFI"]),
            ("fedora", &["grubx64.efi", "shimx64.efi"]),
            ("grub", &["grubx64.efi"]),
            ("refind", &["refind_x64.efi"]),
            ("systemd", &["systemd-bootx64.efi"]),
        ],
        true,
    );
    let ids: Vec<String> = found.iter().map(|(l, _)| l.id()).collect();
    assert_eq!(
        ids,
        ["systemd-boot", "grub", "grub-fedora", "refind", "limine"]
    );
    assert_eq!(found[2].1, "\\EFI\\fedora\\shimx64.efi");
    assert_eq!(found[4].1, "\\EFI\\arch-limine\\BOOTX64.EFI");
}

#[test]
fn windows_is_found_one_directory_further_down() {
    let found = loaders(
        &[
            ("BOOT", &["BOOTX64.EFI"]),
            ("Microsoft\\Boot", &["bootmgfw.efi", "BCD"]),
        ],
        false,
    );
    assert_eq!(
        found,
        [(
            Loader::Windows,
            "\\EFI\\Microsoft\\Boot\\bootmgfw.efi".to_string()
        )]
    );
}

#[test]
fn limine_is_known_by_its_own_name_too() {
    let found = loaders(&[("Linux", &["limine_x64.efi"])], false);
    assert_eq!(
        found,
        [(Loader::Limine, "\\EFI\\Linux\\limine_x64.efi".to_string())]
    );
}

#[test]
fn the_fallback_is_listed_only_when_it_is_all_there_is() {
    let alone = loaders(&[("Boot", &["bootx64.efi"])], false);
    assert_eq!(
        alone,
        [(Loader::Fallback, "\\EFI\\Boot\\bootx64.efi".to_string())]
    );
    let beside = loaders(
        &[("Boot", &["bootx64.efi"]), ("refind", &["refind_x64.efi"])],
        false,
    );
    assert_eq!(beside.len(), 1);
    assert_eq!(beside[0].0, Loader::Refind);
}

#[test]
fn a_fallback_shim_is_judged_by_what_it_loads() {
    let found = find_loaders(
        &X64_LOADER_FILES,
        &dirs(&[("BOOT", &["BOOTX64.EFI", "grubx64.efi"])]),
        true,
    );
    assert_eq!(found[0].start, "\\EFI\\BOOT\\BOOTX64.EFI");
    assert_eq!(found[0].image, "\\EFI\\BOOT\\grubx64.efi");
}

#[test]
fn a_lamboot_is_known_by_its_vendor_guid() {
    let mut image = vec![0u8; 64];
    assert!(!is_lamboot(&image));
    image[10..26].copy_from_slice(&[
        0x42, 0x4D, 0x41, 0x4C, 0x4F, 0x4F, 0x00, 0x54, 0, 0, 0, 0, 0, 0, 0, 1,
    ]);
    assert!(is_lamboot(&image));
}

#[test]
fn volume_serials_dont_tell_mirrors_apart_but_uuids_do() {
    let a = without_volume_serials(b"search.fs_uuid 1A2B-3C4D root");
    let b = without_volume_serials(b"search.fs_uuid 9F00-00AA root");
    assert_eq!(a, b);
    let a = without_volume_serials(b"root=6a1b2c3d-1111-2222-3333-444455556666");
    let b = without_volume_serials(b"root=6a1b2c3d-9999-2222-3333-444455556666");
    assert_ne!(a, b);
    assert_eq!(without_volume_serials(b"1A2B-3C4D"), [0u8; 9]);
}

fn place<'a>(name: Option<&'a str>, label: Option<&'a str>, disk: usize) -> Place<'a> {
    Place {
        partition_name: name,
        filesystem_label: label,
        disk,
        partition: 1,
    }
}

#[test]
fn names_carry_a_label_only_when_two_share_one() {
    let a = place(Some("EFI System Partition"), Some("WINGAMES"), 1);
    let b = place(Some("Work disk"), None, 2);
    let c = place(None, Some("NO NAME"), 3);
    assert_eq!(
        told_apart(&[("Windows Boot Manager", &a), ("GRUB Bootloader", &b)]),
        ["Windows Boot Manager", "GRUB Bootloader"]
    );
    assert_eq!(
        told_apart(&[
            ("Windows Boot Manager", &a),
            ("Windows Boot Manager", &b),
            ("Windows Boot Manager", &c),
        ]),
        [
            "Windows Boot Manager (WINGAMES)",
            "Windows Boot Manager (Work disk)",
            "Windows Boot Manager (disk 3)",
        ]
    );
}

#[test]
fn equal_labels_give_way_to_the_position() {
    let a = place(Some("data"), None, 1);
    let b = place(Some("data"), None, 2);
    assert_eq!(
        told_apart(&[("Limine", &a), ("Limine", &b)]),
        [
            "Limine (disk 1, partition 1)",
            "Limine (disk 2, partition 1)"
        ]
    );
}

#[test]
fn the_plain_id_stays_while_only_one_wants_it() {
    assert_eq!(entry_id("windows", 1, false, "abcd"), "windows");
    assert_eq!(entry_id("windows", 1, true, "abcd"), "windows-abcd");
    assert_eq!(entry_id("windows", 2, false, "abcd"), "windows-abcd");
}

#[test]
fn a_partitions_disk_is_the_path_before_its_hard_drive_node() {
    let mut path = vec![1, 1, 6, 0, 2, 3];
    path.extend([4, 1, 42, 0, 2, 0, 0, 0]);
    path.extend([0; 34]);
    path.extend([0x7F, 0xFF, 4, 0]);
    assert_eq!(disk_and_partition(&path), Some((&path[..6], 2)));
    assert_eq!(disk_and_partition(&[0x7F, 0xFF, 4, 0]), None);
}

#[test]
fn only_loaders_from_other_disks_wait_for_a_choice() {
    assert!(nothing_starts_itself(&[true, true], false));
    assert!(!nothing_starts_itself(&[true, true], true));
    assert!(!nothing_starts_itself(&[true, false], false));
    assert!(!nothing_starts_itself(&[], false));
}
