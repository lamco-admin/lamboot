//! Layer: 1 (pure) — Device paths for the images LamBoot starts.
//!
//! A started loader finds its own files through its loaded image: `DeviceHandle`
//! names the volume it came from and `FilePath` where it sits on it. The
//! firmware fills both in from a full device path given to `LoadImage`: the
//! volume's path followed by one file-path node. Built here as bytes so
//! `lamboot-fs-tests` can check it on the host.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::vec::Vec;

const END_TYPE: u8 = 0x7F;
const END_ENTIRE: u8 = 0xFF;
const MEDIA_TYPE: u8 = 0x04;
const MEDIA_FILE_PATH: u8 = 0x04;
const END_NODE: [u8; 4] = [END_TYPE, END_ENTIRE, 4, 0];

/// The file-path device path of `path` on its volume: one `MEDIA_FILEPATH` node
/// (UCS-2, NUL-terminated, backslashes, from the root) and the end node. This
/// is what `LoadedImage.FilePath` holds. `None` for a path a node can't hold.
pub fn file_device_path(path: &str) -> Option<Vec<u8>> {
    let relative = path.trim_start_matches(['\\', '/']);
    if relative.is_empty() {
        return None;
    }
    let mut name = Vec::new();
    for c in core::iter::once('\\').chain(relative.chars()) {
        let c = if c == '/' { '\\' } else { c };
        let unit = u16::try_from(u32::from(c)).ok().filter(|unit| *unit != 0)?;
        name.extend_from_slice(&unit.to_le_bytes());
    }
    name.extend_from_slice(&[0, 0]);
    let [low, high] = u16::try_from(name.len() + 4).ok()?.to_le_bytes();
    let mut out = Vec::from([MEDIA_TYPE, MEDIA_FILE_PATH, low, high]);
    out.append(&mut name);
    out.extend_from_slice(&END_NODE);
    Some(out)
}

/// The full device path of `path` on the volume whose device path is `volume`:
/// the volume's nodes, then the file. `None` if `volume` isn't a well-formed
/// single device path.
pub fn full_device_path(volume: &[u8], path: &str) -> Option<Vec<u8>> {
    let mut at = 0;
    loop {
        let header = volume.get(at..at + 4)?;
        if header[0] == END_TYPE {
            if header[1] != END_ENTIRE {
                return None;
            }
            break;
        }
        let len = usize::from(u16::from_le_bytes([header[2], header[3]]));
        if len < 4 {
            return None;
        }
        at += len;
    }
    let mut out = volume[..at].to_vec();
    out.append(&mut file_device_path(path)?);
    Some(out)
}
