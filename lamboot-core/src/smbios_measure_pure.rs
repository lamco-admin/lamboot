//! Layer: 0 (pure) — Which SMBIOS structures go into PCR 1, byte for byte as
//! systemd-boot and systemd-stub measure them (systemd's
//! TPM2_PCR_MEASUREMENTS.md), so that whichever of them or LamBoot runs first,
//! the value is the same. Split out so `lamboot-fs-tests` can include it
//! verbatim via `#[path]`.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::{borrow::Cow, vec::Vec};

/// Offset of type 1's "Wake-up Type", which differs between a cold start and a
/// resume and is measured as zero
const WAKE_UP_TYPE: usize = 0x18;
const END_OF_TABLE: u8 = 127;

/// One structure to measure.
#[derive(Debug, PartialEq, Eq)]
pub struct Measured<'a> {
    pub tag_id: u32,
    pub description: &'static str,
    pub bytes: Cow<'a, [u8]>,
}

/// Length of the structure at the start of `rest`: the formatted area and the
/// string set with its two NULs. `None` when it runs past the table.
fn structure_len(rest: &[u8]) -> Option<usize> {
    let formatted = usize::from(*rest.get(1)?);
    if formatted < 4 {
        return None;
    }
    let strings = rest.get(formatted..)?;
    let end = strings.windows(2).position(|w| w == [0, 0])?;
    Some(formatted + end + 2)
}

/// The type 1, 2 and 11 structures of a structure table, in table order. A
/// malformed structure ends the walk.
pub fn measured_structures(table: &[u8]) -> Vec<Measured<'_>> {
    let mut out = Vec::new();
    let mut rest = table;
    while let Some(&kind) = rest.first() {
        if kind == END_OF_TABLE {
            break;
        }
        let Some(len) = structure_len(rest) else {
            break;
        };
        let (structure, next) = rest.split_at(len);
        rest = next;
        let (tag_id, description) = match kind {
            1 => (0xd5cb_7cbc, "smbios:type1"),
            2 => (0xe0d4_7bc8, "smbios:type2"),
            11 => (0xc0b3_bd23, "smbios:type11"),
            _ => continue,
        };
        let mut bytes = Cow::Borrowed(structure);
        if kind == 1 && usize::from(structure[1]) > WAKE_UP_TYPE {
            bytes.to_mut()[WAKE_UP_TYPE] = 0;
        }
        out.push(Measured {
            tag_id,
            description,
            bytes,
        });
    }
    out
}

/// The data of an `EV_EVENT_TAG` event (`TCG_PCClientTaggedEvent`), with the
/// description in UTF-16 and its NUL.
pub fn tagged_event(tag_id: u32, description: &str) -> Vec<u8> {
    let text: Vec<u8> = description
        .encode_utf16()
        .chain([0])
        .flat_map(u16::to_le_bytes)
        .collect();
    let mut event = Vec::with_capacity(8 + text.len());
    event.extend_from_slice(&tag_id.to_le_bytes());
    event.extend_from_slice(&u32::try_from(text.len()).unwrap_or(0).to_le_bytes());
    event.extend_from_slice(&text);
    event
}
