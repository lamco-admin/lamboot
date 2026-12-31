//! Regression tests for the ext4 superblock claim gate.
//!
//! The `ext4_load` fuzz campaign found 3,606 inputs, each 4 KiB, that made
//! `Ext4::load` request tens of gigabytes: the group-descriptor vector sized
//! from the block and group counts, and the block cache sized from
//! `s_log_block_size`. These tests load those shapes through the same sequence
//! the bootloader's `load_checked` runs (gate, then `Ext4::load`) under an
//! allocator that aborts the process on any single request over
//! [`ALLOCATION_LIMIT`], so a regression fails without depending on the wall
//! clock or the machine's memory.
//!
//!     cargo test -p lamboot-fs-tests --test ext4_claims_pure

use std::{
    alloc::{GlobalAlloc, Layout, System},
    io::{Read, Write},
};

use ext4_view::Ext4;
use lamboot_fs_tests::ext4_claims_pure::{
    check_ext4_claims, ClaimRefusal, MAX_BLOCK_GROUPS, SUPERBLOCK_LEN, SUPERBLOCK_OFFSET,
};

/// Above the 64 MiB fixture image and far below the 256 MiB and 64 GiB
/// requests the fuzzer found.
const ALLOCATION_LIMIT: usize = 128 * 1024 * 1024;

struct LimitedAllocator;

// SAFETY: every method forwards to `System` unchanged; the only addition is
// a size comparison that aborts before forwarding an over-limit request.
unsafe impl GlobalAlloc for LimitedAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if layout.size() > ALLOCATION_LIMIT {
            let _ =
                std::io::stderr().write_all(b"ext4 claims test: allocation request over 128 MiB\n");
            std::process::abort();
        }
        // SAFETY: `layout` is the caller's, passed through untouched.
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        // SAFETY: `ptr` and `layout` come from a prior `alloc` on this allocator,
        // which forwarded to `System`.
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        if layout.size() > ALLOCATION_LIMIT {
            let _ =
                std::io::stderr().write_all(b"ext4 claims test: allocation request over 128 MiB\n");
            std::process::abort();
        }
        // SAFETY: `layout` is the caller's, passed through untouched.
        unsafe { System.alloc_zeroed(layout) }
    }
}

#[global_allocator]
static ALLOCATOR: LimitedAllocator = LimitedAllocator;

#[derive(Debug)]
enum LoadOutcome {
    Refused(ClaimRefusal),
    Rejected,
    Loaded(Box<Ext4>),
}

fn load_checked(image: Vec<u8>) -> LoadOutcome {
    let len = image.len() as u64;
    let start = SUPERBLOCK_OFFSET as usize;
    let Some(superblock) = image.get(start..start + SUPERBLOCK_LEN) else {
        return LoadOutcome::Refused(ClaimRefusal::ShortSuperblock);
    };
    if let Err(refusal) = check_ext4_claims(superblock, len) {
        return LoadOutcome::Refused(refusal);
    }
    match Ext4::load(Box::new(image)) {
        Ok(fs) => LoadOutcome::Loaded(Box::new(fs)),
        Err(_) => LoadOutcome::Rejected,
    }
}

fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(format!("fixtures/ext4-claims/{name}")).expect("claims fixture")
}

fn valid_image() -> Vec<u8> {
    let compressed = std::fs::read("fixtures/ext4/test_disk1.bin.zst").expect("ext4 fixture");
    let mut image = Vec::new();
    zstd::Decoder::new(compressed.as_slice())
        .expect("zstd header")
        .read_to_end(&mut image)
        .expect("zstd body");
    image
}

fn put_u32(image: &mut [u8], superblock_field: usize, value: u32) {
    let at = SUPERBLOCK_OFFSET as usize + superblock_field;
    image[at..at + 4].copy_from_slice(&value.to_le_bytes());
}

#[test]
fn huge_group_count_fixture_is_refused_without_allocating() {
    match load_checked(fixture("huge-group-count.bin")) {
        LoadOutcome::Refused(ClaimRefusal::TooManyGroups) => {}
        other => panic!("expected TooManyGroups, got {other:?}"),
    }
}

#[test]
fn huge_block_size_fixture_is_refused_without_allocating() {
    match load_checked(fixture("huge-block-size.bin")) {
        LoadOutcome::Refused(ClaimRefusal::BlockSize) => {}
        other => panic!("expected BlockSize, got {other:?}"),
    }
}

#[test]
fn valid_image_passes_the_gate_and_loads() {
    let image = valid_image();
    assert_eq!(
        check_ext4_claims(&image[1024..2048], image.len() as u64),
        Ok(())
    );
    match load_checked(image) {
        LoadOutcome::Loaded(fs) => assert!(fs.exists("/").unwrap()),
        other => panic!("valid fixture must load, got {other:?}"),
    }
}

#[test]
fn patched_valid_image_is_refused_by_each_claim() {
    let cases: [(&str, usize, u32, ClaimRefusal); 4] = [
        ("log block size 7", 0x18, 7, ClaimRefusal::BlockSize),
        (
            "block count high word beyond u32 groups",
            0x150,
            0x0001_0000,
            ClaimRefusal::TooManyGroups,
        ),
        (
            "zero blocks per group",
            0x20,
            0,
            ClaimRefusal::BlocksPerGroup,
        ),
        (
            "first data block past the block count",
            0x14,
            u32::MAX,
            ClaimRefusal::FirstDataBlock,
        ),
    ];
    for (what, field, value, expected) in cases {
        let mut image = valid_image();
        put_u32(&mut image, field, value);
        match load_checked(image) {
            LoadOutcome::Refused(got) => assert_eq!(got, expected, "{what}"),
            other => panic!("{what}: expected {expected:?}, got {other:?}"),
        }
    }
}

#[test]
fn descriptor_table_larger_than_the_volume_is_refused() {
    let mut image = valid_image();
    // One block per group over four million blocks is four million 32-byte
    // descriptors: about 128 MB, more than the 64 MiB image holds.
    put_u32(&mut image, 0x20, 1);
    put_u32(&mut image, 0x4, 4_000_000);
    match load_checked(image) {
        LoadOutcome::Refused(ClaimRefusal::DescriptorTableBeyondSource) => {}
        other => panic!("expected DescriptorTableBeyondSource, got {other:?}"),
    }
}

/// A superblock with just the fields the gate reads, for boundary cases.
fn superblock(
    log_block_size: u32,
    blocks: u32,
    first_data_block: u32,
    blocks_per_group: u32,
) -> Vec<u8> {
    let mut sb = vec![0u8; SUPERBLOCK_LEN];
    sb[0x4..0x8].copy_from_slice(&blocks.to_le_bytes());
    sb[0x14..0x18].copy_from_slice(&first_data_block.to_le_bytes());
    sb[0x18..0x1c].copy_from_slice(&log_block_size.to_le_bytes());
    sb[0x20..0x24].copy_from_slice(&blocks_per_group.to_le_bytes());
    sb[0x38..0x3a].copy_from_slice(&0xef53u16.to_le_bytes());
    sb
}

#[test]
fn descriptor_table_exact_fit_passes_and_one_byte_short_is_refused() {
    // 1 KiB blocks put the table at byte 2048; 100 groups of 32 bytes end at 5248.
    let sb = superblock(0, 100, 0, 1);
    assert_eq!(check_ext4_claims(&sb, 5248), Ok(()));
    assert_eq!(
        check_ext4_claims(&sb, 5247),
        Err(ClaimRefusal::DescriptorTableBeyondSource)
    );
    // 4 KiB blocks put the table at byte 4096.
    let sb = superblock(2, 100, 0, 1);
    assert_eq!(check_ext4_claims(&sb, 4096 + 3200), Ok(()));
    assert_eq!(
        check_ext4_claims(&sb, 4096 + 3199),
        Err(ClaimRefusal::DescriptorTableBeyondSource)
    );
}

#[test]
fn group_count_cap_is_inclusive() {
    let at_cap = superblock(2, MAX_BLOCK_GROUPS, 0, 1);
    assert_eq!(check_ext4_claims(&at_cap, u64::MAX), Ok(()));
    let over = superblock(2, MAX_BLOCK_GROUPS + 1, 0, 1);
    assert_eq!(
        check_ext4_claims(&over, u64::MAX),
        Err(ClaimRefusal::TooManyGroups)
    );
}

#[test]
fn block_size_range_is_one_to_sixty_four_kib() {
    for log in 0..=6 {
        assert_eq!(
            check_ext4_claims(&superblock(log, 8, 0, 8), u64::MAX),
            Ok(()),
            "log {log}"
        );
    }
    assert_eq!(
        check_ext4_claims(&superblock(7, 8, 0, 8), u64::MAX),
        Err(ClaimRefusal::BlockSize)
    );
    assert_eq!(
        check_ext4_claims(&superblock(u32::MAX, 8, 0, 8), u64::MAX),
        Err(ClaimRefusal::BlockSize)
    );
}

#[test]
fn sixty_four_bit_descriptor_size_follows_the_crate_rules() {
    let mut sb = superblock(2, 8, 0, 8);
    sb[0x60..0x64].copy_from_slice(&0x80u32.to_le_bytes());
    sb[0xfe..0x100].copy_from_slice(&63u16.to_le_bytes());
    assert_eq!(
        check_ext4_claims(&sb, u64::MAX),
        Err(ClaimRefusal::DescriptorSize)
    );
    sb[0xfe..0x100].copy_from_slice(&64u16.to_le_bytes());
    assert_eq!(check_ext4_claims(&sb, u64::MAX), Ok(()));
    // A descriptor wider than the block can't be indexed by the crate.
    let mut small = superblock(0, 8, 0, 8);
    small[0x60..0x64].copy_from_slice(&0x80u32.to_le_bytes());
    small[0xfe..0x100].copy_from_slice(&2048u16.to_le_bytes());
    assert_eq!(
        check_ext4_claims(&small, u64::MAX),
        Err(ClaimRefusal::DescriptorSize)
    );
}

#[test]
fn wrong_magic_and_short_input_are_refused() {
    let mut sb = superblock(2, 8, 0, 8);
    sb[0x38] = 0;
    assert_eq!(check_ext4_claims(&sb, u64::MAX), Err(ClaimRefusal::Magic));
    assert_eq!(
        check_ext4_claims(&sb[..SUPERBLOCK_LEN - 1], u64::MAX),
        Err(ClaimRefusal::ShortSuperblock)
    );
}

#[test]
fn gate_never_panics_on_arbitrary_superblocks() {
    let mut state = 0x9e37_79b9_7f4a_7c15u64;
    let mut sb = vec![0u8; SUPERBLOCK_LEN];
    for _ in 0..20_000 {
        for byte in sb.iter_mut() {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            *byte = state as u8;
        }
        sb[0x38..0x3a].copy_from_slice(&0xef53u16.to_le_bytes());
        let _ = check_ext4_claims(&sb, state);
    }
}
