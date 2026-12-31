//! Host unit tests for the full-file read-size guard.
//!
//! The module lives at `lamboot-core/src/read_limit_pure.rs` and is included
//! verbatim via `#[path]`. `fs_backend::checked_full_read_len` delegates here
//! and maps `TooLarge` into `FsError::FileTooLarge`, so this is the
//! authoritative test of the cap value and the over-read rejection that every
//! backend `read()` funnels through before `vec![0u8; n]`.
//!
//! Dual contract: flexibility — a legitimately empty file, a 1-byte read, and a
//! realistic ~400 MiB enterprise/HPC initrd (the regression the cap was raised
//! to 512 MiB for) must all be accepted, and the exact cap is inclusive;
//! security — cap+1, a multi-GiB hostile inode size, and `u64::MAX` must all be
//! rejected before allocation (and a 32-bit build must reject `u64::MAX` loudly
//! rather than truncate via `as usize`).

use lamboot_fs_tests::read_limit_pure::{
    check_read_matches_size, checked_read_len, SizeMismatch, TooLarge, MAX_BOOT_FILE_BYTES,
};

#[test]
fn cap_is_exactly_512_mib() {
    // The cap was deliberately raised from 256 MiB; pin the value so a refactor
    // tightening it back (and re-breaking large initrds) fails here.
    assert_eq!(MAX_BOOT_FILE_BYTES, 512 * 1024 * 1024);
    assert_eq!(MAX_BOOT_FILE_BYTES, 536_870_912);
}

#[test]
fn zero_bytes_ok() {
    assert_eq!(checked_read_len(0), Ok(0));
}

#[test]
fn one_byte_ok() {
    assert_eq!(checked_read_len(1), Ok(1));
}

#[test]
fn initrd_400_mib_ok() {
    let size = 400u64 * 1024 * 1024;
    assert_eq!(checked_read_len(size), Ok(size as usize));
}

#[test]
fn exact_cap_ok_inclusive() {
    let size = MAX_BOOT_FILE_BYTES;
    assert_eq!(checked_read_len(size), Ok(size as usize));
}

#[test]
fn cap_plus_one_too_large() {
    let size = MAX_BOOT_FILE_BYTES + 1;
    assert_eq!(
        checked_read_len(size),
        Err(TooLarge {
            size,
            max: MAX_BOOT_FILE_BYTES
        })
    );
}

#[test]
fn multi_gib_hostile_size_too_large() {
    let size = 8u64 * 1024 * 1024 * 1024; // 8 GiB crafted inode/dir-entry size
    assert_eq!(
        checked_read_len(size),
        Err(TooLarge {
            size,
            max: MAX_BOOT_FILE_BYTES
        })
    );
}

#[test]
fn u64_max_too_large_no_silent_truncation() {
    assert_eq!(
        checked_read_len(u64::MAX),
        Err(TooLarge {
            size: u64::MAX,
            max: MAX_BOOT_FILE_BYTES
        })
    );
}

#[test]
fn a_read_that_returns_the_entrys_size_is_accepted() {
    // (entry size, bytes read): equal, including the empty file.
    for (size, got) in [
        (0u64, 0usize),
        (1, 1),
        (655_483, 655_483),
        (MAX_BOOT_FILE_BYTES, MAX_BOOT_FILE_BYTES as usize),
    ] {
        assert_eq!(
            check_read_matches_size(size, got),
            Ok(()),
            "{size} vs {got}"
        );
    }
}

#[test]
fn a_read_that_returns_fewer_bytes_than_the_entry_says_is_refused() {
    // (entry size, bytes read): a truncated chain, an empty read of a sized
    // entry, and one byte short.
    for (size, got) in [(655_483u64, 4096usize), (1, 0), (512, 511)] {
        assert_eq!(
            check_read_matches_size(size, got),
            Err(SizeMismatch {
                size,
                got: got as u64
            }),
            "{size} vs {got}"
        );
    }
}

#[test]
fn a_read_that_returns_more_bytes_than_the_entry_says_is_refused() {
    // (entry size, bytes read): data for an entry that says it's empty, and
    // one byte over.
    for (size, got) in [(0u64, 1usize), (512, 513)] {
        assert_eq!(
            check_read_matches_size(size, got),
            Err(SizeMismatch {
                size,
                got: got as u64
            }),
            "{size} vs {got}"
        );
    }
}
