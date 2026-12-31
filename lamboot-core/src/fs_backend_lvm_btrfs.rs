//! Layer: 2 — Storage & Filesystems.
//!
//! LVM2 read backend — bridges lamlvm's `OwnedLvReader` into LamBoot's
//! `FsBackend` trait via lambutter (btrfs).
//!
//! Architecture:
//!
//! ```text
//!  UEFI BlockIO
//!    │  (block-granular sector reads)
//!    ▼
//!  BlockIoSource  ── embedded_io::Read + Seek over the partition's bytes (block_source)
//!    │  (shared with fs_backend_lvm::LvmExt4Backend — same PV adapter,
//!    │   different filesystem at the bottom of the chain)
//!    ▼
//!  lamlvm::Lvm2::open  ── parses PV label + VG metadata
//!    │
//!    ▼
//!  lamlvm::OwnedLvReader  ── embedded_io::Read + Seek over LV bytes
//!    │
//!    ▼
//!  block_source::SourceReader  ── lambutter::BlockRead (random-access) over the LV
//!    │
//!    ▼
//!  lambutter::Btrfs  ── filesystem reads (RO)
//! ```
//!
//! This is the LVM-on-btrfs companion to `fs_backend_lvm::LvmExt4Backend`.
//! Identical PV layer and identical LV → filesystem adapter (the shared
//! `SourceReader`); differs only in the filesystem object at the top.
//!
//! ## Why this exists (the v0.11.13 LVM-lambutter oversight)
//!
//! v0.11.0 landed `LvmExt4Backend` (LVM → ext4-view) but hardcoded the
//! chain to ext4. v0.10.0 landed `BtrfsBackend` (native lambutter on
//! plain partitions). The two were never composed: LVM-on-btrfs roots
//! (real-world layouts on openSUSE with LVM, Fedora-Server-with-LVM,
//! and some Arch installs) could NOT boot via LamBoot even though both
//! halves of the stack — lamlvm and lambutter — were individually
//! known-good.
//!
//! This module closes that gap.
//!
//! ## Scope (matches LvmExt4Backend)
//!
//! Linear LV on single PV — the only layout covered by `lamlvm` today.
//! Multi-PV / striped / mirrored / thin LVs error cleanly at LV-open
//! time with `OpenLvError::Unsupported`. Same v1.x roadmap item gates
//! both LVM backends in lockstep.
//!
//! ## Adapter layer
//!
//! The LV → filesystem bridge is `block_source::SourceReader`, shared with
//! the ext4-on-LV backend. It satisfies both `lambutter::BlockRead::read_at`
//! (used here) and ext4-view's `Ext4Read::read` from a single seek-then-
//! read-exact implementation, so this module no longer carries its own
//! adapter. See `docs/specs/SPEC-FS-BACKEND-TRAIT.md` §5.2.
//!
//! No `unsafe` blocks. Each byte read goes through validated tree-walk
//! and metadata-CRC32C verification inside lambutter before being
//! returned (same security guarantee as `BtrfsBackend`).

use crate::{
    block_source::BlockSource,
    fs_backend::{BackendTag, FsError},
    fs_backend_btrfs::BtrfsBackend,
};

pub(crate) const LVM_BTRFS_BACKEND_TAG: BackendTag =
    concat!("lvm+lambutter@", env!("LAMBOOT_DEP_LAMBUTTER"));

/// The btrfs backend over an LV's reader, so it reads subvolumes as the one
/// over a partition does.
pub(crate) type LvmBtrfsBackend<S> = BtrfsBackend<lamlvm::OwnedLvReader<S>>;

impl<S> BtrfsBackend<lamlvm::OwnedLvReader<S>>
where
    lamlvm::OwnedLvReader<S>: BlockSource + 'static,
{
    pub(crate) fn from_lv_parts(
        owned: lamlvm::OwnedLvReader<S>,
        vg_lv: &str,
    ) -> Result<Self, FsError> {
        let backend = Self::mount(owned, None, LVM_BTRFS_BACKEND_TAG)?;
        log::info!("LVM+btrfs mounted: {vg_lv}");
        Ok(backend)
    }
}
