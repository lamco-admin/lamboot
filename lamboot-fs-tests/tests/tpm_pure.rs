//! Host tests for the TPM event-log records in
//! `lamboot-core/src/tpm_pure.rs`, included verbatim via `#[path]`.
//!
//! The PCR 4 image events must parse the way systemd-pcrlock and
//! tpm2_eventlog parse firmware's own (TCG PC Client Platform Firmware
//! Profile `UEFI_IMAGE_LOAD_EVENT`): pcrlock rejects an event whose
//! device-path length doesn't match the bytes that follow, or whose device
//! path doesn't end in an end node.

use lamboot_fs_tests::tpm_pure::{
    file_device_path, image_load_event, load_options_bytes, pe_image_base, tagged_event,
    LOADER_CONF_EVENT_TAG_ID,
};

fn u64_at(b: &[u8], off: usize) -> u64 {
    u64::from_le_bytes(b[off..off + 8].try_into().unwrap())
}

/// A minimal PE32+ header with `ImageBase` set.
fn pe_with_base(base: u64) -> Vec<u8> {
    let mut b = vec![0u8; 0x200];
    b[0..2].copy_from_slice(b"MZ");
    b[0x3C..0x40].copy_from_slice(&0x80u32.to_le_bytes());
    b[0x80..0x84].copy_from_slice(b"PE\0\0");
    let opt = 0x80 + 24;
    b[opt..opt + 2].copy_from_slice(&0x20Bu16.to_le_bytes());
    b[opt + 0x18..opt + 0x20].copy_from_slice(&base.to_le_bytes());
    b
}

#[test]
fn device_path_is_one_file_path_node_and_an_end_node() {
    let dp = file_device_path("\\EFI\\Linux\\a.efi");
    assert_eq!(&dp[0..2], &[0x04, 0x04], "media / file path");
    let node_len = usize::from(u16::from_le_bytes([dp[2], dp[3]]));
    let name: Vec<u16> = "\\EFI\\Linux\\a.efi\0".encode_utf16().collect();
    assert_eq!(
        node_len,
        4 + name.len() * 2,
        "length includes the 4-byte header"
    );
    let got: Vec<u16> = dp[4..node_len]
        .as_chunks::<2>()
        .0
        .iter()
        .map(|c| u16::from_le_bytes(*c))
        .collect();
    assert_eq!(got, name);
    assert_eq!(&dp[node_len..], &[0x7F, 0xFF, 0x04, 0x00], "end node");
}

#[test]
fn slashes_become_backslashes() {
    let dp = file_device_path("/boot/vmlinuz");
    let units: Vec<u16> = dp[4..dp.len() - 4]
        .as_chunks::<2>()
        .0
        .iter()
        .map(|c| u16::from_le_bytes(*c))
        .collect();
    assert_eq!(String::from_utf16(&units).unwrap(), "\\boot\\vmlinuz\0");
}

#[test]
fn a_path_too_long_for_one_node_logs_an_empty_device_path() {
    let long = "x".repeat(40_000);
    assert_eq!(file_device_path(&long), vec![0x7F, 0xFF, 0x04, 0x00]);
}

#[test]
fn image_load_event_layout_matches_the_tcg_struct() {
    let image = pe_with_base(0xFFFF_FFFF_8100_0000);
    let ev = image_load_event(&image, "\\vmlinuz");
    assert_eq!(
        u64_at(&ev, 0),
        image.as_ptr() as u64,
        "ImageLocationInMemory"
    );
    assert_eq!(u64_at(&ev, 8), image.len() as u64, "ImageLengthInMemory");
    assert_eq!(
        u64_at(&ev, 16),
        0xFFFF_FFFF_8100_0000,
        "ImageLinkTimeAddress"
    );
    let dp_len = u64_at(&ev, 24) as usize;
    assert_eq!(
        dp_len,
        ev.len() - 32,
        "LengthOfDevicePath matches what follows"
    );
    assert_eq!(&ev[32..], file_device_path("\\vmlinuz").as_slice());
}

#[test]
fn image_base_is_read_only_from_a_well_formed_pe32_plus() {
    assert_eq!(
        pe_image_base(&pe_with_base(0x1_4000_0000)),
        Some(0x1_4000_0000)
    );
    let mut pe32 = pe_with_base(0x40_0000);
    pe32[0x80 + 24..0x80 + 26].copy_from_slice(&0x10Bu16.to_le_bytes());
    assert_eq!(
        pe_image_base(&pe32),
        None,
        "PE32 isn't read with PE32+ offsets"
    );
    assert_eq!(pe_image_base(b"MZ"), None, "short input");
    let mut far = vec![0u8; 0x40];
    far[0x3C..0x40].copy_from_slice(&u32::MAX.to_le_bytes());
    assert_eq!(pe_image_base(&far), None, "e_lfanew past the end");
    assert_eq!(pe_image_base(&[]), None);
}

#[test]
fn command_line_is_measured_with_its_nul() {
    // systemd-boot measures strsize16(options), the terminator included
    assert_eq!(load_options_bytes("ab"), [b'a', 0, b'b', 0, 0, 0]);
    assert_eq!(load_options_bytes(""), [0, 0]);
}

#[test]
fn loader_conf_event_is_a_tagged_event() {
    let event = tagged_event(LOADER_CONF_EVENT_TAG_ID, "loader.conf");
    assert_eq!(event[..4], [0x2a, 0x58, 0xbc, 0xf5]);
    assert_eq!(event[4..8], 24u32.to_le_bytes());
    assert_eq!(event.len(), 8 + 24);
    assert_eq!(event[8..10], [b'l', 0]);
}
