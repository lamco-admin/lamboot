//! Layer: 4 (pure) — the superblock of a Linux md RAID1 member.
//!
//! Each half of an md mirror holds the whole filesystem, so one half is enough
//! to start from. With metadata 1.0 the superblock is at the partition's end and
//! the filesystem at its start, where the mounts look anyway. With 1.1 and 1.2,
//! `mdadm`'s default, the superblock is at the start and says where the
//! filesystem begins.
//!
//! A half that dropped out of its array still looks whole and holds what was
//! there on that day. The superblocks' event counts tell it from the current one.
//!
//! Layout and checksum: `struct mdp_superblock_1` and `calc_sb_1_csum` in the
//! kernel's `include/uapi/linux/raid/md_p.h` and `drivers/md/md.c`.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::vec::Vec;

const MAGIC: u32 = 0xa92b_4efc;
const SECTOR: u64 = 512;

/// The superblock's fixed part, before the member roles.
const FIXED: usize = 256;

/// How much of the partition is read at each place a superblock may be.
pub const SUPERBLOCK_BYTES: usize = 4096;

/// What rules a member out: It's being rebuilt, the array is being reshaped or
/// has a write journal, or a device is being replaced. The kernel knows how far
/// that got; reading around it is guesswork.
const FEATURE_RECOVERY: u32 = 2;
const FEATURE_RESHAPE: u32 = 4;
const FEATURE_REPLACEMENT: u32 = 16;
const FEATURE_NEW_OFFSET: u32 = 64;
const FEATURE_JOURNAL: u32 = 512;
const UNREADABLE_FEATURES: u32 =
    FEATURE_RECOVERY | FEATURE_RESHAPE | FEATURE_REPLACEMENT | FEATURE_NEW_OFFSET | FEATURE_JOURNAL;

/// Roles from here on are spares, failed members and journals.
const FIRST_SPECIAL_ROLE: u16 = 0xff00;

/// One RAID1 member whose superblock is whole.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Member {
    pub array: [u8; 16],
    /// Counts the array's changes of state; the current members agree on it.
    pub events: u64,
    /// Where the filesystem starts, in bytes from the partition's start.
    pub data_start: u64,
    pub data_len: u64,
    /// The member holds the array's data, as far as it knows itself.
    pub active: bool,
}

/// Where a partition of `bytes` may hold a superblock: metadata 1.2, 1.1, 1.0.
pub fn superblock_places(bytes: u64) -> Vec<u64> {
    let mut places = Vec::with_capacity(3);
    places.push(4096);
    places.push(0);
    // At least 8 KiB from the end, on a 4 KiB boundary.
    let sectors = bytes / SECTOR;
    if let Some(at) = sectors.checked_sub(16) {
        places.push((at & !7) * SECTOR);
    }
    places
}

/// The RAID1 member whose superblock `block`, read at byte `place` of a
/// partition of `bytes`, holds. `None` for anything else, a damaged superblock
/// and other RAID levels included.
pub fn raid1_member(block: &[u8], place: u64, bytes: u64) -> Option<Member> {
    if le32(block, 0)? != MAGIC || le32(block, 4)? != 1 {
        return None;
    }
    let roles = usize::try_from(le32(block, 220)?).ok()?;
    let used = roles.checked_mul(2)?.checked_add(FIXED)?;
    if checksum(block.get(..used)?) != le32(block, 216)? {
        return None;
    }
    // A superblock says where it is, so a copy inside a file isn't taken for one.
    if le64(block, 144)?.checked_mul(SECTOR)? != place || le32(block, 72)? != 1 {
        return None;
    }
    let data_start = le64(block, 128)?.checked_mul(SECTOR)?;
    let data_len = le64(block, 80)?.checked_mul(SECTOR)?;
    if data_len == 0 || data_start.checked_add(data_len)? > bytes {
        return None;
    }
    let number = usize::try_from(le32(block, 160)?).ok()?;
    let role = if number < roles {
        le16(block, FIXED + number * 2)?
    } else {
        FIRST_SPECIAL_ROLE
    };
    Some(Member {
        array: block.get(16..32)?.try_into().ok()?,
        events: le64(block, 200)?,
        data_start,
        data_len,
        active: role < FIRST_SPECIAL_ROLE && le32(block, 8)? & UNREADABLE_FEATURES == 0,
    })
}

/// Where a partition of `bytes` may hold a superblock of the old format 0.90: In
/// the last whole 64 KiB but one.
pub fn old_superblock_place(bytes: u64) -> Option<u64> {
    (bytes & !0xffff).checked_sub(0x1_0000)
}

/// Whether `block` is a RAID1 superblock of format 0.90. The filesystem starts
/// with the partition there.
pub fn is_old_raid1(block: &[u8]) -> bool {
    [(0, MAGIC), (4, 0), (8, 90), (28, 1)]
        .iter()
        .all(|&(at, value)| le32(block, at) == Some(value))
}

/// Whether `member` holds the array's current data, given all members found. The
/// kernel, too, takes members one event apart for equal: The count is written to
/// one disk after the other.
pub fn is_current(member: &Member, found: &[Member]) -> bool {
    let newest = found
        .iter()
        .filter(|other| other.array == member.array && other.active)
        .map(|other| other.events)
        .max();
    member.active && newest.is_some_and(|newest| member.events.saturating_add(1) >= newest)
}

fn checksum(superblock: &[u8]) -> u32 {
    let (words, rest) = superblock.as_chunks::<4>();
    let mut sum = 0u64;
    for (index, word) in words.iter().enumerate() {
        // The field itself counts as zero.
        if index != 216 / 4 {
            sum += u64::from(u32::from_le_bytes(*word));
        }
    }
    if let [low, high] = rest {
        sum += u64::from(u16::from_le_bytes([*low, *high]));
    }
    ((sum & 0xffff_ffff) + (sum >> 32)) as u32
}

fn le16(bytes: &[u8], at: usize) -> Option<u16> {
    Some(u16::from_le_bytes(bytes.get(at..at + 2)?.try_into().ok()?))
}

fn le32(bytes: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_le_bytes(bytes.get(at..at + 4)?.try_into().ok()?))
}

fn le64(bytes: &[u8], at: usize) -> Option<u64> {
    Some(u64::from_le_bytes(bytes.get(at..at + 8)?.try_into().ok()?))
}
