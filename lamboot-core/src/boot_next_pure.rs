//! Layer: 4 (pure) — The firmware boot entry that starts a file, for `BootNext`.
//!
//! BitLocker binds its key to PCR 4, which holds every program the firmware
//! ran before Windows, LamBoot included. So with a TPM, Windows is started by
//! the firmware itself: LamBoot names Windows' own `Boot####` entry in
//! `BootNext` and restarts. What's found here is that entry, and whether a
//! firmware keeps ignoring the request.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::{string::String, vec::Vec};

use crate::boot_entry_pure::LOAD_OPTION_ACTIVE;

pub const WINDOWS_BOOT_MANAGER: &str = "\\EFI\\Microsoft\\Boot\\bootmgfw.efi";

const MEDIA_TYPE: u8 = 0x04;
const MEDIA_HARD_DRIVE: u8 = 0x01;
const MEDIA_FILE_PATH: u8 = 0x04;
const SIGNATURE_TYPE_GUID: u8 = 2;
const END_TYPE: u8 = 0x7F;

/// The nodes of a device path as (type, subtype, data), up to its end node.
/// `None` for one that isn't well formed.
fn nodes(path: &[u8]) -> Option<Vec<(u8, u8, &[u8])>> {
    let mut out = Vec::new();
    let mut at = 0;
    loop {
        let header = path.get(at..at + 4)?;
        let len = usize::from(u16::from_le_bytes([header[2], header[3]]));
        if header[0] == END_TYPE {
            return Some(out);
        }
        if len < 4 {
            return None;
        }
        out.push((header[0], header[1], path.get(at + 4..at + len)?));
        at += len;
    }
}

/// The GPT partition GUID a device path names.
pub fn partition_guid(path: &[u8]) -> Option<[u8; 16]> {
    nodes(path)?.into_iter().find_map(|(kind, sub, data)| {
        // Partition number, start and size, then the signature and its type.
        if (kind, sub) != (MEDIA_TYPE, MEDIA_HARD_DRIVE)
            || data.get(37) != Some(&SIGNATURE_TYPE_GUID)
        {
            return None;
        }
        data.get(20..36)?.try_into().ok()
    })
}

fn file_of(path: &[u8]) -> Option<String> {
    let mut name = String::new();
    for (kind, sub, data) in nodes(path)? {
        if (kind, sub) != (MEDIA_TYPE, MEDIA_FILE_PATH) {
            continue;
        }
        let units: Vec<u16> = data
            .as_chunks::<2>()
            .0
            .iter()
            .map(|c| u16::from_le_bytes(*c))
            .take_while(|unit| *unit != 0)
            .collect();
        // A path may be spread over several nodes.
        if !name.is_empty() && !name.ends_with('\\') && units.first() != Some(&0x5C) {
            name.push('\\');
        }
        name.push_str(&String::from_utf16(&units).ok()?);
    }
    (!name.is_empty()).then_some(name)
}

/// Whether an `EFI_LOAD_OPTION` is active and starts `file` from the partition
/// `partition`.
pub fn starts(option: &[u8], partition: &[u8; 16], file: &str) -> bool {
    let check = || {
        let attributes = u32::from_le_bytes(option.get(..4)?.try_into().ok()?);
        let path_len = usize::from(u16::from_le_bytes(option.get(4..6)?.try_into().ok()?));
        let description = option
            .get(6..)?
            .as_chunks::<2>()
            .0
            .iter()
            .position(|c| *c == [0, 0])?;
        let start = 6 + (description + 1) * 2;
        let path = option.get(start..start + path_len)?;
        Some(
            attributes & LOAD_OPTION_ACTIVE != 0
                && partition_guid(path).as_ref() == Some(partition)
                && file_of(path)?
                    .trim_start_matches('\\')
                    .eq_ignore_ascii_case(file.trim_start_matches('\\')),
        )
    };
    check().unwrap_or(false)
}

/// The number in a variable name such as `Boot0003`.
pub fn boot_number(name: &str) -> Option<u16> {
    let digits = name.strip_prefix("Boot")?;
    (digits.len() == 4 && digits.bytes().all(|b| b.is_ascii_hexdigit()))
        .then(|| u16::from_str_radix(digits, 16).ok())
        .flatten()
}

/// Requests to the firmware that came right after one another.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Requests {
    pub count: u8,
    /// `stamp` of the last one
    pub at: u64,
}

impl Requests {
    pub fn from_bytes(raw: &[u8]) -> Option<Self> {
        let raw: [u8; 9] = raw.try_into().ok()?;
        Some(Self {
            count: raw[0],
            at: u64::from_le_bytes(raw[1..].try_into().ok()?),
        })
    }

    pub fn to_bytes(self) -> [u8; 9] {
        let mut raw = [0; 9];
        raw[0] = self.count;
        raw[1..].copy_from_slice(&self.at.to_le_bytes());
        raw
    }
}

/// Seconds that only have to grow: Months count 31 days.
pub fn stamp(year: u16, month: u8, day: u8, hour: u8, minute: u8, second: u8) -> u64 {
    let days = (u64::from(year) * 12 + u64::from(month)) * 31 + u64::from(day);
    ((days * 24 + u64::from(hour)) * 60 + u64::from(minute)) * 60 + u64::from(second)
}

/// Windows restarts itself quickly while it installs updates, so a few requests
/// in a row are normal. A firmware that never honors them comes back faster and
/// without end.
const QUICK_SECONDS: u64 = 60;
const QUICK_REQUESTS: u8 = 5;

/// What to store for the next request, or `None` when the firmware doesn't
/// honor them: `BootNext` is still there, which a firmware removes before it
/// follows it, or LamBoot keeps coming straight back.
pub fn next_request(
    last: Option<Requests>,
    now: Option<u64>,
    boot_next_pending: bool,
) -> Option<Requests> {
    if boot_next_pending {
        return None;
    }
    let quick = last.filter(|last| {
        now.is_none_or(|now| now.checked_sub(last.at).is_some_and(|s| s < QUICK_SECONDS))
    });
    let count = quick.map_or(0, |last| last.count).saturating_add(1);
    (count <= QUICK_REQUESTS).then_some(Requests {
        count,
        at: now.unwrap_or(0),
    })
}
