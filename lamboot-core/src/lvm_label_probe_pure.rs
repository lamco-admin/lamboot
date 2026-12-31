//! Layer: 4 (pure) — where an LVM2 physical volume's label may sit.
//!
//! LVM2 writes the PV label into one of the first four 512-byte sectors, and
//! `lamlvm` reads all four. The partition probe asks "does this partition look
//! like a PV" before the volume group is parsed, and a probe that looks at sector
//! 1 only drops a PV whose label is in another sector, which `lamlvm` would have
//! opened. The probe stays a pre-filter: `lamlvm::Lvm2::open` still decides, from
//! the label's own sector number and checksum, once the partition is opened.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::string::String;

/// Bytes from the start of the partition that can hold a label, and so how much
/// the probe reads.
pub const LABEL_AREA_BYTES: usize = 4 * LVM_SECTOR;

/// LVM2 counts label sectors in 512 bytes whatever the device's block size is.
const LVM_SECTOR: usize = 512;

/// Which of the first four sectors of `start` begins with the `LABELONE`
/// signature, if any. `start` is the partition's first bytes; a shorter slice
/// just has fewer sectors to look at.
pub fn pv_label_sector(start: &[u8]) -> Option<usize> {
    (0..LABEL_AREA_BYTES / LVM_SECTOR).find(|sector| {
        let at = sector * LVM_SECTOR;
        start.get(at..at + 8) == Some(b"LABELONE".as_slice())
    })
}

/// The volume group and logical volume a `root=` names by path, as
/// `/dev/mapper/VG-LV` or `/dev/VG/LV`. Device mapper joins the two with a
/// hyphen and doubles the hyphens inside either name.
pub fn root_logical_volume(options: &str) -> Option<(String, String)> {
    let device = options
        .split_ascii_whitespace()
        .take_while(|word| *word != "--")
        .filter_map(|word| word.strip_prefix("root="))
        .last()?
        .trim_matches('"');
    let (vg, lv) = if let Some(mapped) = device.strip_prefix("/dev/mapper/") {
        let mut vg = String::new();
        let mut rest = mapped;
        loop {
            let at = rest.find('-')?;
            vg.push_str(&rest[..at]);
            rest = &rest[at + 1..];
            match rest.strip_prefix('-') {
                Some(after) => {
                    vg.push('-');
                    rest = after;
                }
                None => break,
            }
        }
        (vg, rest.replace("--", "-"))
    } else {
        let (vg, lv) = device.strip_prefix("/dev/")?.split_once('/')?;
        (String::from(vg), String::from(lv))
    };
    let named = |name: &str| !name.is_empty() && !name.contains('/');
    (named(&vg) && named(&lv)).then_some((vg, lv))
}
