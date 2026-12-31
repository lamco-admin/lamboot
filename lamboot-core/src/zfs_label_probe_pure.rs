//! Layer: 4 (pure) — where a ZFS member's uberblock rings sit.
//!
//! The partition probe asks "does this partition look like a ZFS pool member"
//! before the pool is imported. Four identical vdev labels carry the answer, two
//! at the start of the device and two at the end, and `lamzfs` reads all four. A
//! probe that looks at the first label only drops a member whose first label was
//! damaged, which `lamzfs` would have read from another label. The offsets and
//! the magic scan live here so the host tests can run them against real pool
//! images.
//!
//! The probe stays a pre-filter. `lamzfs::peek_pool_id` still decides whether
//! the member imports, from the same four labels, once the partition is opened.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

/// Size of one vdev label (`VDEV_LABEL_SIZE`); the same constant `lamzfs` uses.
const LABEL_BYTES: u64 = 256 * 1024;

/// The uberblock ring starts 128 KiB into a label, after the blank space, the
/// boot header and the 112 KiB name-value list.
const RING_OFFSET_IN_LABEL: u64 = 128 * 1024;

/// Bytes in one uberblock ring, which runs to the end of the label.
pub const RING_BYTES: usize = 128 * 1024;

/// `ub_magic`, a `u64` in the pool's native byte order.
const UBERBLOCK_MAGIC: u64 = 0x0000_0000_00ba_b10c;

/// The smallest slot stride (`VDEV_UBERBLOCK_SHIFT` floor). Slots grow with the
/// pool's `ashift`, but every slot starts on a multiple of this.
const MIN_SLOT_BYTES: usize = 1024;

/// Byte offset of each label's uberblock ring on a device of `device_bytes`, in
/// the order L0, L1, L2, L3. The two tail labels sit at the last 256 KiB-aligned
/// boundary, as `lamzfs` places them, and exist only on a device that holds four
/// labels. A label the device can't hold in full is left out, so no read goes
/// past the end.
pub fn uberblock_ring_offsets(device_bytes: u64) -> impl Iterator<Item = u64> {
    let end = device_bytes - device_bytes % LABEL_BYTES;
    let labels = [
        Some(0),
        Some(LABEL_BYTES),
        (end >= 4 * LABEL_BYTES).then(|| end - 2 * LABEL_BYTES),
        (end >= 4 * LABEL_BYTES).then(|| end - LABEL_BYTES),
    ];
    labels
        .into_iter()
        .flatten()
        .filter(move |label| {
            label
                .checked_add(LABEL_BYTES)
                .is_some_and(|stop| stop <= device_bytes)
        })
        .map(|label| label + RING_OFFSET_IN_LABEL)
}

/// Does any slot of this ring start with the uberblock magic, in either byte
/// order? The active slot rotates with the transaction group and slot 0 is often
/// empty on a young pool, so every slot is checked.
pub fn ring_holds_uberblock(ring: &[u8]) -> bool {
    ring.chunks(MIN_SLOT_BYTES).any(|slot| {
        let Some(magic) = slot.first_chunk::<8>() else {
            return false;
        };
        u64::from_le_bytes(*magic) == UBERBLOCK_MAGIC
            || u64::from_be_bytes(*magic) == UBERBLOCK_MAGIC
    })
}
