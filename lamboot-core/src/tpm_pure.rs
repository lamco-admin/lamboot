//! Layer: 1 (pure) — TPM event-log records.
//!
//! The event data LamBoot logs with its PCR 4 image measurements, built from
//! bytes alone so `lamboot-fs-tests` can include it verbatim via `#[path]`.
//! `tpm.rs` does the TCG2 calls. The layout follows the TCG PC Client
//! Platform Firmware Profile: `UEFI_IMAGE_LOAD_EVENT` is four little-endian
//! u64 fields (image address, image length, link-time address, device-path
//! length) and the device path.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::vec::Vec;

/// A `UEFI_IMAGE_LOAD_EVENT` (TCG PC Client Platform Firmware Profile) for an
/// image measured from `data`, read from `path`: the buffer's location and
/// length, the PE's link-time base, and a device path holding one file-path
/// node, so event-log tools name the file as they do for firmware loads.
/// LamBoot measures the image as read, before any load, so the path is the
/// file's path on its volume, without a disk node.
pub fn image_load_event(data: &[u8], path: &str) -> Vec<u8> {
    let dp = file_device_path(path);
    let mut ev = Vec::with_capacity(32 + dp.len());
    ev.extend_from_slice(&(data.as_ptr() as u64).to_le_bytes());
    ev.extend_from_slice(&(data.len() as u64).to_le_bytes());
    ev.extend_from_slice(&pe_image_base(data).unwrap_or(0).to_le_bytes());
    ev.extend_from_slice(&(dp.len() as u64).to_le_bytes());
    ev.extend_from_slice(&dp);
    ev
}

/// A media file-path node (type 4, subtype 4) for `path`, then the end node.
/// UEFI paths use backslashes, so slashes are turned into them.
pub fn file_device_path(path: &str) -> Vec<u8> {
    let mut name: Vec<u8> = Vec::with_capacity((path.len() + 1) * 2);
    for unit in path.encode_utf16() {
        let unit = if unit == u16::from(b'/') {
            u16::from(b'\\')
        } else {
            unit
        };
        name.extend_from_slice(&unit.to_le_bytes());
    }
    name.extend_from_slice(&[0, 0]);
    let node_len = 4 + name.len();
    let Ok(node_len) = u16::try_from(node_len) else {
        // A path too long for one node: log the end node alone, which reads
        // as an empty device path.
        return alloc::vec![0x7F, 0xFF, 0x04, 0x00];
    };
    let mut dp = Vec::with_capacity(usize::from(node_len) + 4);
    dp.extend_from_slice(&[0x04, 0x04]);
    dp.extend_from_slice(&node_len.to_le_bytes());
    dp.extend_from_slice(&name);
    dp.extend_from_slice(&[0x7F, 0xFF, 0x04, 0x00]);
    dp
}

/// The PE32+ optional header's `ImageBase`, read from fixed offsets. A few
/// header bytes are all this needs, so it doesn't take the PE loader (a higher
/// layer) as a dependency.
pub fn pe_image_base(data: &[u8]) -> Option<u64> {
    let rd32 = |o: usize| {
        data.get(o..o + 4)
            .map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    };
    let nt = rd32(0x3C)? as usize;
    if data.get(nt..nt + 4)? != b"PE\0\0" {
        return None;
    }
    let opt = nt.checked_add(24)?;
    if data.get(opt..opt + 2)? != [0x0B, 0x02] {
        return None; // not PE32+
    }
    let b = data.get(opt + 0x18..opt + 0x20)?;
    Some(u64::from_le_bytes([
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
    ]))
}

/// systemd's tag for `loader.conf` in an `EV_EVENT_TAG` event
pub const LOADER_CONF_EVENT_TAG_ID: u32 = 0xf5bc_582a;

/// What goes into each of LamBoot's PCRs when the policy turns measuring off.
pub const MEASUREMENT_OFF: &[u8] = b"LamBoot: Measured boot off";

/// A command line as PCR 12 takes it: UTF-16LE with the terminating NUL.
pub fn load_options_bytes(line: &str) -> Vec<u8> {
    line.encode_utf16()
        .chain([0])
        .flat_map(u16::to_le_bytes)
        .collect()
}

/// The event data of an `EV_EVENT_TAG` event, `TCG_PCClientTaggedEvent`: the
/// tag, the length of what follows, and a description in UTF-16LE.
pub fn tagged_event(tag: u32, description: &str) -> Vec<u8> {
    let text = load_options_bytes(description);
    let mut out = Vec::with_capacity(8 + text.len());
    out.extend_from_slice(&tag.to_le_bytes());
    out.extend_from_slice(&u32::try_from(text.len()).unwrap_or(0).to_le_bytes());
    out.extend_from_slice(&text);
    out
}
