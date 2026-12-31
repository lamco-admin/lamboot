//! Layer: 0 (pure) — The language tag of a UEFI HII keyboard layout.
//!
//! The bytes are what `EFI_HII_DATABASE_PROTOCOL.GetKeyboardLayout` returned,
//! laid out as the UEFI specification packs `EFI_HII_KEYBOARD_LAYOUT`. Split
//! out so `lamboot-fs-tests` can include it verbatim via `#[path]`.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::string::String;

/// `LayoutLength`, `Guid`, `LayoutDescriptorStringOffset`, `DescriptorCount`.
const HEADER: usize = 2 + 16 + 4 + 1;
/// Longer than any BCP 47 tag a keyboard layout has
const MAX_TAG: usize = 35;

/// The first language tag of the layout's description strings, such as
/// `de-DE`, which each string starts with and ends with a space.
pub fn layout_language(layout: &[u8]) -> Option<String> {
    let header = layout.get(..HEADER)?;
    if usize::from(u16::from_le_bytes([header[0], header[1]])) != layout.len() {
        return None;
    }
    let offset = u32::from_le_bytes([header[18], header[19], header[20], header[21]]);
    let bundle = layout.get(usize::try_from(offset).ok()?..)?;
    let (count, strings) = bundle.split_first_chunk::<2>()?;
    if u16::from_le_bytes(*count) == 0 {
        return None;
    }
    let mut tag = String::new();
    for unit in strings.as_chunks::<2>().0 {
        let c = char::from_u32(u32::from(u16::from_le_bytes(*unit)))?;
        match c {
            ' ' => return (!tag.is_empty()).then_some(tag),
            c if (c.is_ascii_alphanumeric() || c == '-') && tag.len() < MAX_TAG => tag.push(c),
            _ => return None,
        }
    }
    None
}
