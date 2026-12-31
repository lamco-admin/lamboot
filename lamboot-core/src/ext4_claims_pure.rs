//! Layer: 2 (pure) — ext4 superblock claim gate.
//!
//! `ext4-view` sizes two allocations from superblock fields before it has read
//! a single other byte of the volume: the block cache from `s_log_block_size`
//! (nine blocks, and the field allows 2 GiB blocks), and the block-group
//! descriptor vector from the group count derived from `s_blocks_count`,
//! `s_first_data_block` and `s_blocks_per_group` (16 bytes per group, up to
//! 2^32 groups, so 64 GiB). A 4 KiB image can ask for either, and the
//! allocation aborts the boot before the crate's own validation could refuse
//! the image. The crate cannot be patched from here, so the backends call
//! [`check_ext4_claims`] on the raw superblock first and only hand the source to
//! `Ext4::load` when every claim is plausible against the source's length.
//!
//! The group arithmetic mirrors the crate's (`Superblock::from_bytes` and
//! `BlockGroupDescriptor::get_start_byte` in ext4-view 1.0.0), including that
//! `s_blocks_count_hi` is honored whether or not the 64bit feature is set, so
//! the gate refuses exactly the images the crate would fail to read plus the
//! ones whose descriptor vector would be absurd. It's deliberately silent about
//! everything else (feature flags, checksums, inode size): the crate reports
//! those with its own typed errors and no allocation proportional to them.
//!
//! Lives apart from the backends so `lamboot-fs-tests` and the `ext4_load` fuzz
//! target include it verbatim and exercise the same code the bootloader runs.

#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

/// Byte offset of the superblock within the volume.
pub const SUPERBLOCK_OFFSET: u64 = 1024;

/// Bytes of superblock the gate reads.
pub const SUPERBLOCK_LEN: usize = 1024;

/// Largest `s_log_block_size`: 1 KiB << 6 is 64 KiB, the largest block size
/// any ext4 implementation produces.
pub const MAX_LOG_BLOCK_SIZE: u32 = 6;

/// Cap on the group count, which bounds the descriptor vector the crate
/// allocates to 64 MiB. A 4M-group filesystem at 4 KiB blocks is 512 TiB,
/// well beyond anything the boot partition on a machine will be.
pub const MAX_BLOCK_GROUPS: u32 = 4 * 1024 * 1024;

const MAGIC: u16 = 0xef53;
const INCOMPAT_64BIT: u32 = 0x80;
const MIN_64BIT_DESCRIPTOR_SIZE: u16 = 64;
const LEGACY_DESCRIPTOR_SIZE: u16 = 32;

/// Why a superblock was refused. Each variant maps to the stable string
/// [`ClaimRefusal::reason`] for the backend's `FsError::Corrupt`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClaimRefusal {
    ShortSuperblock,
    Magic,
    BlockSize,
    FirstDataBlock,
    BlocksPerGroup,
    TooManyGroups,
    DescriptorSize,
    DescriptorTableBeyondSource,
}

impl ClaimRefusal {
    pub fn reason(self) -> &'static str {
        match self {
            Self::ShortSuperblock => "ext4 superblock truncated",
            Self::Magic => "ext4 superblock magic mismatch",
            Self::BlockSize => "ext4 block size out of range",
            Self::FirstDataBlock => "ext4 first data block exceeds block count",
            Self::BlocksPerGroup => "ext4 blocks per group is zero",
            Self::TooManyGroups => "ext4 block group count exceeds limit",
            Self::DescriptorSize => "ext4 group descriptor size invalid",
            Self::DescriptorTableBeyondSource => "ext4 group descriptor table exceeds volume",
        }
    }
}

fn le_u16(bytes: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([bytes[at], bytes[at + 1]])
}

fn le_u32(bytes: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]])
}

/// Check the superblock claims that size `ext4-view`'s up-front allocations.
///
/// `superblock` is the [`SUPERBLOCK_LEN`] bytes at [`SUPERBLOCK_OFFSET`];
/// `source_len` is the byte length of the volume being mounted.
pub fn check_ext4_claims(superblock: &[u8], source_len: u64) -> Result<(), ClaimRefusal> {
    if superblock.len() < SUPERBLOCK_LEN {
        return Err(ClaimRefusal::ShortSuperblock);
    }
    if le_u16(superblock, 0x38) != MAGIC {
        return Err(ClaimRefusal::Magic);
    }

    let log_block_size = le_u32(superblock, 0x18);
    if log_block_size > MAX_LOG_BLOCK_SIZE {
        return Err(ClaimRefusal::BlockSize);
    }
    let block_size = 1024u64 << log_block_size;

    let blocks_count =
        (u64::from(le_u32(superblock, 0x150)) << 32) | u64::from(le_u32(superblock, 0x4));
    let first_data_block = u64::from(le_u32(superblock, 0x14));
    let data_blocks = blocks_count
        .checked_sub(first_data_block)
        .ok_or(ClaimRefusal::FirstDataBlock)?;

    let blocks_per_group = u64::from(le_u32(superblock, 0x20));
    if blocks_per_group == 0 {
        return Err(ClaimRefusal::BlocksPerGroup);
    }
    let groups = u32::try_from(data_blocks.div_ceil(blocks_per_group))
        .map_err(|_| ClaimRefusal::TooManyGroups)?;
    if groups > MAX_BLOCK_GROUPS {
        return Err(ClaimRefusal::TooManyGroups);
    }

    let descriptor_size = if le_u32(superblock, 0x60) & INCOMPAT_64BIT != 0 {
        let size = le_u16(superblock, 0xfe);
        if size < MIN_64BIT_DESCRIPTOR_SIZE {
            return Err(ClaimRefusal::DescriptorSize);
        }
        size
    } else {
        LEGACY_DESCRIPTOR_SIZE
    };
    if u64::from(descriptor_size) > block_size {
        return Err(ClaimRefusal::DescriptorSize);
    }

    // The crate lays the table out right after the superblock's block.
    let table_start = if block_size == 1024 {
        2 * block_size
    } else {
        block_size
    };
    let table_end = u64::from(groups)
        .checked_mul(u64::from(descriptor_size))
        .and_then(|len| len.checked_add(table_start))
        .ok_or(ClaimRefusal::DescriptorTableBeyondSource)?;
    if table_end > source_len {
        return Err(ClaimRefusal::DescriptorTableBeyondSource);
    }
    Ok(())
}
