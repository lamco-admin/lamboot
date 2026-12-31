//! Host tests for `lamboot-core/src/image_path_pure.rs`: the device paths that
//! give a started image its `DeviceHandle` and `FilePath`.

use lamboot_fs_tests::image_path_pure::{file_device_path, full_device_path};

/// A partition's device path, cut to what matters here: a hardware node and
/// the end node.
const VOLUME: [u8; 10] = [0x01, 0x01, 6, 0, 0, 0x1F, 0x7F, 0xFF, 4, 0];

fn node(name: &str) -> Vec<u8> {
    let units: Vec<u8> = name
        .encode_utf16()
        .chain([0])
        .flat_map(u16::to_le_bytes)
        .collect();
    let mut out = vec![0x04, 0x04];
    out.extend_from_slice(&u16::try_from(units.len() + 4).unwrap().to_le_bytes());
    out.extend(units);
    out.extend([0x7F, 0xFF, 4, 0]);
    out
}

#[test]
fn a_file_path_is_one_node_from_the_root() {
    let expected = node("\\EFI\\BOOT\\BOOTX64.EFI");
    for path in [
        "\\EFI\\BOOT\\BOOTX64.EFI",
        "/EFI/BOOT/BOOTX64.EFI",
        "EFI\\BOOT/BOOTX64.EFI",
    ] {
        assert_eq!(file_device_path(path), Some(expected.clone()), "{path}");
    }
}

#[test]
fn a_path_no_node_can_hold_is_refused() {
    assert_eq!(file_device_path(""), None);
    assert_eq!(file_device_path("\\"), None);
    assert_eq!(file_device_path("\\a\0b"), None);
    assert_eq!(file_device_path("\\\u{1F600}.efi"), None);
    assert_eq!(file_device_path(&"a".repeat(40_000)), None);
}

#[test]
fn the_full_path_is_the_volume_then_the_file() {
    let mut expected = VOLUME[..6].to_vec();
    expected.extend(node("\\vmlinuz"));
    assert_eq!(full_device_path(&VOLUME, "\\vmlinuz"), Some(expected));
}

#[test]
fn a_malformed_volume_path_is_refused() {
    // No end node, a node shorter than its header, one running past the end,
    // and the end of one instance of a multi-instance path.
    for volume in [
        &VOLUME[..6],
        &[0x01, 0x01, 2, 0, 0x7F, 0xFF, 4, 0][..],
        &[0x01, 0x01, 200, 0, 0x7F, 0xFF, 4, 0][..],
        &[0x7F, 0x01, 4, 0][..],
    ] {
        assert_eq!(full_device_path(volume, "\\a.efi"), None, "{volume:?}");
    }
}
