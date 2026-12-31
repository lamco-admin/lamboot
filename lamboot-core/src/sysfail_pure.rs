//! Layer: 0 (pure) — Whether the last system firmware update failed, from the
//! EFI System Resource Table. Split out so `lamboot-fs-tests` can include it
//! verbatim via `#[path]`.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

/// `FwResourceCount`, `FwResourceCountMax`, `FwResourceVersion`.
pub const ESRT_HEADER: usize = 16;
/// One `EFI_SYSTEM_RESOURCE_ENTRY`
pub const ESRT_ENTRY: usize = 40;
/// Far more than any machine lists; bounds what a broken table makes us read
pub const ESRT_MAX_ENTRIES: u32 = 128;

const SYSTEM_FIRMWARE: u32 = 1;
const SUCCESS: u32 = 0;

/// What `LoaderSysFailReason` says after a failed firmware update, spelled as
/// systemd-boot spells it, so that a tool can compare the two.
pub const FIRMWARE_UPDATE_REASON: &str = "firmware-updare-failure";

/// Length in bytes of the table whose header is given.
pub fn esrt_length(header: &[u8; ESRT_HEADER]) -> usize {
    let count = u32::from_le_bytes([header[0], header[1], header[2], header[3]]);
    ESRT_HEADER + count.min(ESRT_MAX_ENTRIES) as usize * ESRT_ENTRY
}

/// Whether the system firmware's last update attempt failed: the status of the
/// first system firmware entry, as systemd-boot reads it.
pub fn firmware_update_failed(esrt: &[u8]) -> bool {
    let Some(entries) = esrt.get(ESRT_HEADER..) else {
        return false;
    };
    let word = |e: &[u8], at: usize| u32::from_le_bytes([e[at], e[at + 1], e[at + 2], e[at + 3]]);
    entries
        .as_chunks::<ESRT_ENTRY>()
        .0
        .iter()
        .find(|e| word(e.as_slice(), 16) == SYSTEM_FIRMWARE)
        .is_some_and(|e| word(e.as_slice(), 36) != SUCCESS)
}
