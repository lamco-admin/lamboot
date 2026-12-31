//! Layer: 2 (pure) — Why a logical volume failed to open, as a trust-log code.
//!
//! `FsError::as_log_token` maps every `FsError::Unsupported(_)` to
//! `unsupported` and drops the message, so a thin root (`segment is not
//! linear`), a lamlvm refusal, and a candidate name that isn't in the volume
//! group all looked the same in the audit record. The boot loop tries five LV
//! names, so on a normal boot most of its `lvm_lv_open_failed` events are the
//! absent kind, and a thin `root` hid among them. [`unsupported_reason`] turns
//! the message into a fixed code for a `reason=` key that follows `error_token=`
//! in the event note.
//!
//! The trust log uses stable tokens, never free text, so the output is always
//! one of the codes below. Each message lamboot builds is a constant here, and
//! the code that builds the error uses the same constant, so the mapping and
//! the producer can't drift. The messages lamlvm builds are `&'static str`
//! inside that crate and matched by their exact text; the host tests build each
//! one through lamlvm 0.2.0, so a reworded message fails there.
//!
//! Codes: `no_such_lv`, `not_linear`, `other_pv`, `refused_cache_origin`,
//! `refused_snapshot_store`, `refused_merge_pending`, `refused_segments`,
//! `unknown_layout` (an error variant this build doesn't know), `unknown_fs`
//! (the LV opened but holds no filesystem lamboot reads), and
//! `unsupported_other` (any other `Unsupported` message, including ones a later
//! lamlvm adds).

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

pub const NO_SUCH_LV: &str = "no LV with that name in this VG";
pub const CACHE_ORIGIN: &str =
    "LV is a cache origin: the cache device holds blocks newer than its bytes";
pub const SNAPSHOT_STORE: &str = "LV is a snapshot's copy-on-write store, not its contents";
pub const MERGE_PENDING: &str = "LV is part of a snapshot merge that hasn't finished";
pub const SEGMENT_COUNT_MISMATCH: &str = "LV has segments the metadata parse dropped";
pub const SEGMENTS_NOT_CONTIGUOUS: &str = "LV segments leave a gap or overlap";
pub const UNKNOWN_LAYOUT: &str = "LV unsupported layout";
pub const UNKNOWN_PV_ERROR: &str = "LVM PV: unknown error";
pub const UNKNOWN_REFUSAL: &str = "LV refused by lamlvm";
pub const NO_KNOWN_FILESYSTEM: &str =
    "LV superblock did not match any supported filesystem (ext2/3/4, btrfs, xfs, or FAT)";

const LAMLVM_NOT_LINEAR: &str = "segment is not linear";
const LAMLVM_OTHER_PV: &str = "segment data is on a different PV than the one opened";
const LAMLVM_NO_LEG_ON_PV: &str = "no RAID1 leg is on the PV opened";

/// The `reason=` code for the message inside an `FsError::Unsupported`.
pub fn unsupported_reason(message: &str) -> &'static str {
    match message {
        NO_SUCH_LV => "no_such_lv",
        LAMLVM_NOT_LINEAR => "not_linear",
        LAMLVM_OTHER_PV | LAMLVM_NO_LEG_ON_PV => "other_pv",
        CACHE_ORIGIN => "refused_cache_origin",
        SNAPSHOT_STORE => "refused_snapshot_store",
        MERGE_PENDING => "refused_merge_pending",
        SEGMENT_COUNT_MISMATCH | SEGMENTS_NOT_CONTIGUOUS => "refused_segments",
        UNKNOWN_LAYOUT | UNKNOWN_PV_ERROR | UNKNOWN_REFUSAL => "unknown_layout",
        NO_KNOWN_FILESYSTEM => "unknown_fs",
        _ => "unsupported_other",
    }
}
