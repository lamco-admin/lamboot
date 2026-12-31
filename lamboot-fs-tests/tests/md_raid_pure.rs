//! Dual contract for `md_raid_pure`, which reads the superblock of an md RAID1
//! member.
//!
//! flexibility: every metadata format that keeps a superblock of version 1 is
//!   read at its place, and a mirror starts from any half that's current.
//! security: a damaged superblock, one at another place, another RAID level, and
//!   a half that's behind, spare or being rebuilt are never taken for the data.

use lamboot_fs_tests::md_raid_pure::{
    is_current, is_old_raid1, old_superblock_place, raid1_member, superblock_places, Member,
};

const PARTITION: u64 = 1024 * 1024 * 1024;
const ROLES: usize = 128;

struct Superblock {
    place: u64,
    level: u32,
    features: u32,
    data_offset: u64,
    size: u64,
    events: u64,
    number: u32,
    roles: Vec<u16>,
}

/// A member of a clean two-disk mirror with metadata 1.2, as `mdadm` makes it.
fn mirror() -> Superblock {
    Superblock {
        place: 4096,
        level: 1,
        features: 1,
        data_offset: 2048,
        size: 2_093_056,
        events: 17,
        number: 0,
        roles: vec![0, 1],
    }
}

impl Superblock {
    fn bytes(&self) -> Vec<u8> {
        let mut b = vec![0u8; 4096];
        let mut put = |at: usize, value: &[u8]| b[at..at + value.len()].copy_from_slice(value);
        put(0, &0xa92b_4efcu32.to_le_bytes());
        put(4, &1u32.to_le_bytes());
        put(8, &self.features.to_le_bytes());
        put(16, &[7; 16]);
        put(72, &self.level.to_le_bytes());
        put(80, &self.size.to_le_bytes());
        put(92, &2u32.to_le_bytes());
        put(128, &self.data_offset.to_le_bytes());
        put(136, &self.size.to_le_bytes());
        put(144, &(self.place / 512).to_le_bytes());
        put(160, &self.number.to_le_bytes());
        put(200, &self.events.to_le_bytes());
        put(220, &(ROLES as u32).to_le_bytes());
        for slot in 0..ROLES {
            let role = self.roles.get(slot).copied().unwrap_or(0xffff);
            put(256 + slot * 2, &role.to_le_bytes());
        }
        let sum: u64 = b[..256 + ROLES * 2]
            .as_chunks::<4>()
            .0
            .iter()
            .map(|word| u64::from(u32::from_le_bytes(*word)))
            .sum();
        let folded = ((sum & 0xffff_ffff) + (sum >> 32)) as u32;
        b[216..220].copy_from_slice(&folded.to_le_bytes());
        b
    }

    fn read(&self) -> Option<Member> {
        raid1_member(&self.bytes(), self.place, PARTITION)
    }
}

#[test]
fn the_superblock_says_where_the_filesystem_is() {
    let member = mirror().read().unwrap();
    assert_eq!(member.data_start, 2048 * 512);
    assert_eq!(member.data_len, 2_093_056 * 512);
    assert_eq!((member.events, member.active), (17, true));
}

#[test]
fn each_metadata_format_is_found_at_its_place() {
    let places = superblock_places(PARTITION);
    assert_eq!(places, [4096, 0, PARTITION - 8192]);
    for place in places {
        let member = Superblock { place, ..mirror() }.read();
        assert!(member.is_some_and(|m| m.active), "at {place}");
    }
    // Sizes that aren't a multiple of 4 KiB, and one too small for metadata 1.0.
    assert_eq!(
        superblock_places(1_000_000 * 512).last(),
        Some(&(999_984 * 512))
    );
    assert_eq!(
        superblock_places(1_000_007 * 512).last(),
        Some(&(999_984 * 512))
    );
    assert_eq!(superblock_places(4096), [4096, 0]);
}

#[test]
fn a_damaged_or_foreign_superblock_is_no_member() {
    let good = mirror().bytes();
    for at in [0, 4, 72, 80, 128, 144, 160, 200, 216, 256] {
        let mut bad = good.clone();
        bad[at] ^= 1;
        assert_eq!(raid1_member(&bad, 4096, PARTITION), None, "byte {at}");
    }
    assert_eq!(raid1_member(&good, 0, PARTITION), None, "at another place");
    assert_eq!(raid1_member(&good[..200], 4096, PARTITION), None);
    assert_eq!(raid1_member(&[], 4096, PARTITION), None);
    for level in [0, 5, 6, 10, u32::MAX] {
        assert_eq!(
            Superblock { level, ..mirror() }.read(),
            None,
            "level {level}"
        );
    }
}

#[test]
fn data_past_the_partitions_end_is_refused() {
    for (data_offset, size) in [
        (2048, PARTITION / 512),
        (u64::MAX, 8),
        (u64::MAX / 512, 8),
        (2048, u64::MAX),
        (2048, 0),
    ] {
        let superblock = Superblock {
            data_offset,
            size,
            ..mirror()
        };
        assert_eq!(superblock.read(), None, "{data_offset} {size}");
    }
}

#[test]
fn a_spare_a_failed_and_a_half_built_member_hold_no_data() {
    for (number, roles) in [
        (2, vec![0, 1, 0xffff]),
        (1, vec![0, 0xfffe]),
        (1, vec![0, 0xfffd]),
        (500, vec![0, 1]),
    ] {
        let superblock = Superblock {
            number,
            roles,
            ..mirror()
        };
        assert!(superblock.read().is_some_and(|m| !m.active), "{number}");
    }
    for features in [2, 4, 16, 64, 512, 1 | 2] {
        let superblock = Superblock {
            features,
            ..mirror()
        };
        assert!(superblock.read().is_some_and(|m| !m.active), "{features}");
    }
    // A bitmap and a list of bad blocks change nothing about the data.
    let superblock = Superblock {
        features: 1 | 8,
        ..mirror()
    };
    assert!(superblock.read().is_some_and(|m| m.active));
}

#[test]
fn a_half_that_fell_behind_is_left_out_while_a_newer_one_is_there() {
    let current = mirror().read().unwrap();
    let same = Superblock {
        number: 1,
        ..mirror()
    }
    .read()
    .unwrap();
    let one_behind = Member {
        events: current.events - 1,
        ..current
    };
    let stale = Member {
        events: current.events - 2,
        ..current
    };
    let rebuilding = Member {
        events: current.events + 5,
        active: false,
        ..current
    };
    let other_array = Member {
        array: [9; 16],
        events: 900,
        ..current
    };
    let found = [current, same, one_behind, stale, rebuilding, other_array];
    assert!(is_current(&current, &found));
    assert!(is_current(&same, &found));
    assert!(is_current(&one_behind, &found));
    assert!(!is_current(&stale, &found));
    assert!(!is_current(&rebuilding, &found));
    assert!(is_current(&other_array, &found));
    // With the other disk gone it's the best there is.
    assert!(is_current(&stale, &[stale]));
}

#[test]
fn a_mirror_of_the_old_format_is_recognized() {
    assert_eq!(old_superblock_place(PARTITION), Some(PARTITION - 65536));
    assert_eq!(
        old_superblock_place(PARTITION + 65535),
        Some(PARTITION - 65536)
    );
    assert_eq!(old_superblock_place(65535), None);
    let mut block = vec![0u8; 4096];
    for (at, value) in [(0, 0xa92b_4efcu32), (8, 90), (28, 1)] {
        block[at..at + 4].copy_from_slice(&value.to_le_bytes());
    }
    assert!(is_old_raid1(&block));
    block[28] = 5;
    assert!(!is_old_raid1(&block));
    assert!(!is_old_raid1(&mirror().bytes()));
    assert!(!is_old_raid1(&[]));
}

/// Superblocks Fedora 45's installer had mdadm write: both halves of `/boot`
/// (1 GiB, metadata 1.2) and one of the ESP (600 MiB, metadata 1.0).
#[test]
fn real_superblocks_are_read() {
    let first = include_bytes!("../fixtures/md/boot-1.2-a.bin");
    let second = include_bytes!("../fixtures/md/boot-1.2-b.bin");
    let esp = include_bytes!("../fixtures/md/esp-1.0.bin");
    let boot_bytes = 2_097_152 * 512;
    let a = raid1_member(first, 4096, boot_bytes).unwrap();
    let b = raid1_member(second, 4096, boot_bytes).unwrap();
    assert_eq!(a.data_start, 4096 * 512);
    assert_eq!(a.array, b.array);
    assert!(is_current(&a, &[a, b]) && is_current(&b, &[a, b]));
    let esp_bytes = 1_228_800 * 512;
    let place = *superblock_places(esp_bytes).last().unwrap();
    assert_eq!(place, 1_228_784 * 512);
    let e = raid1_member(esp, place, esp_bytes).unwrap();
    assert_eq!((e.data_start, e.active), (0, true));
}
