//! Layer: 2 — Storage & Filesystems.
//!
//! FAT-on-LVM read backend — bridges lamlvm's `OwnedLvReader` into the native
//! FAT reader (`fs_backend_fat_ro::FatRoBackend`) via fatfs.
//!
//! Architecture:
//!
//! ```text
//!  UEFI BlockIO
//!    │  (block-granular sector reads)
//!    ▼
//!  BlockIoSource  ── embedded_io::Read + Seek over the partition's bytes (block_source)
//!    │  (shared with the ext4/btrfs LVM backends — same PV adapter)
//!    ▼
//!  lamlvm::Lvm2::open  ── parses PV label + VG metadata
//!    │
//!    ▼
//!  lamlvm::OwnedLvReader  ── embedded_io::Read + Seek over LV bytes
//!    │
//!    ▼
//!  LvFatAdapter  ── fatfs::Read + Write(stub) + Seek over the LV
//!    │
//!    ▼
//!  FatRoBackend<LvFatAdapter>  ── filesystem reads (RO)
//! ```
//!
//! This is the LVM-on-FAT companion to `fs_backend_lvm::LvmExt4Backend` and
//! `fs_backend_lvm_btrfs::LvmBtrfsBackend` — it completes the set of LamBoot's
//! *native* read drivers (ext4, btrfs, FAT) behind the uniform LVM-FS dispatch
//! (`fs_backend_lvm_dispatch`). Identical PV/LV layers; differs only in the
//! LV → filesystem adapter and the filesystem object at the top.
//!
//! ## One adapter for both FAT sources
//!
//! `fs_backend_fat_ro::WindowedFatAdapter` answers fatfs from two 64 KiB
//! windows; here they sit over the logical volume instead of the partition. It
//! refuses writes, and the distinct `FAT_RO_BACKEND_TAG`/
//! `LVM_FAT_RO_BACKEND_TAG` keeps `EspWriter` from ever constructing over
//! either FAT-RO backend.
//!
//! No `unsafe` blocks.

use crate::{
    block_source::BlockSource,
    fs_backend::{BackendTag, FsError},
    fs_backend_fat_ro::{FatRoBackend, SourceBlocks, WindowedFatAdapter},
};

/// Backend tag — surfaces in trust-log events. The `lvm+` prefix mirrors
/// `LVM_EXT4_BACKEND_TAG`/`LVM_BTRFS_BACKEND_TAG` so an audit sees at a glance
/// that the FAT bytes came off a logical volume rather than a raw partition.
pub(crate) const LVM_FAT_RO_BACKEND_TAG: BackendTag =
    concat!("lvm+lamfat-ro@", env!("LAMBOOT_DEP_LAMFAT"));

/// The logical volume behind the FAT backend's read windows. fatfs reads a
/// cluster at a time, and each of those reads would otherwise go through the
/// volume map to its own BlockIO call.
pub(crate) type LvFatAdapter<S> = WindowedFatAdapter<SourceBlocks<lamlvm::OwnedLvReader<S>>>;

/// Construct a FAT-on-LVM backend from a pre-opened `OwnedLvReader` positioned
/// at byte 0 of the LV. Called by `fs_backend_lvm_dispatch::open_lvm_lv_backend`
/// after `probe_source_superblock` has identified the LV as FAT. fatfs re-validates
/// the boot sector, so a misidentified LV fails here cleanly.
pub(crate) fn from_lv_parts<S: BlockSource>(
    reader: lamlvm::OwnedLvReader<S>,
) -> Result<FatRoBackend<LvFatAdapter<S>>, FsError> {
    // OwnedLvReader is a `Read + Seek`; its length is where seeking to the end
    // lands.
    FatRoBackend::from_adapter(WindowedFatAdapter::over(reader), LVM_FAT_RO_BACKEND_TAG)
}
