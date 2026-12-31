//! Layer: 2 — Storage & Filesystems.
//!
//! Native read-only btrfs backend.
//!
//! Implements `FsBackend` over the [`lambutter`] crate — a Lamco-authored
//! `no_std` read-only btrfs reader. Mirror of `fs_backend_ext4.rs`:
//! same architectural position, same protocol choice (BlockIO not DiskIo),
//! same error-translation discipline.
//!
//! # Why this exists
//!
//! Replaces the third-party EfiFs `btrfs_x64.efi` driver (GRUB-derived,
//! GPLv3, can't be Microsoft-signed under Path D). Loading EfiFs through
//! `BS->LoadImage` + `StartImage` also triggers shim 15.8's `ShimLock`
//! uninstall — same failure mode that motivated SDS-2. A native Rust
//! reader embedded in the LamBoot binary sidesteps both problems.
//!
//! # Architectural position
//!
//! * `partitions.rs::probe_superblock` identifies btrfs volumes by
//!   superblock magic at offset 0x10000. SDS-1 landed the unified probe;
//!   this module consumes its `FsInfo { fs_type: Btrfs, .. }` output.
//! * `fs.rs::Volume::from_backend` is the generic constructor for every
//!   non-FAT backend.
//!
//! Call site: `main.rs` Phase 6.5 discoverable-partition scan, immediately
//! after the ext4 dispatch loop. When the unified probe returns
//! `FsType::Btrfs`, `BtrfsBackend::new` is called and the resulting
//! `Volume` is pushed onto `extra_volumes`.
//!
//! # Lambutter version pinning
//!
//! Currently a path dep on `~/lambutter-dev` while lambutter is pre-publish.
//! When lambutter v0.3.x publishes to crates.io, this dep flips to
//! `lambutter = { version = "=0.3.x", ... }` — exact-pin, lockstep bump on
//! lambutter releases (same discipline as SDS-2 §11 for ext4-view).
//!
//! # Protocol choice — BlockIO, not DiskIo
//!
//! Identical reasoning to `fs_backend_ext4.rs`: `DiskIo` is not installed
//! on partition handles in plain OVMF; `BlockIO` is. The BlockIO adapter
//! delegates block-alignment to `fs_backend_ext4::compute_aligned_read`,
//! which is the same maths regardless of upper-layer parser.
//!
//! # Security
//!
//! No `unsafe` blocks in this module. lambutter itself denies `unsafe_code`
//! at the crate level — every byte read goes through validated tree-walk
//! + metadata-CRC32C verification before being returned.

use alloc::{boxed::Box, rc::Rc, string::String, vec::Vec};
use core::cell::RefCell;

use lambutter::{BlockRead as _, Btrfs, Error as LbErr, SuperblockReason};
use uefi::Handle;

use crate::{
    block_source::{BlockIoSource, BlockSource, SourceReader},
    btrfs_root_pure::Subvolume,
    fs_backend::{
        BackendTag, DirEntry, FileKind, FsBackend, FsError, Metadata, Path, PathBuf, Uuid,
    },
    partitions::FsInfo,
};

/// Max symlink-resolution depth before we conclude the chain is a loop or
/// pathologically nested. POSIX `SYMLOOP_MAX` is 8 minimum, Linux uses 40.
/// Pick the more permissive Linux value so legitimate distro layouts
/// (Tumbleweed's /boot/vmlinuz → /boot/vmlinuz-X-Y →
/// /usr/lib/modules/X-Y/vmlinuz is only 2 hops) never trip the limit.
const MAX_SYMLINK_DEPTH: u8 = 40;

/// Backend tag surfaced via `FsBackend::tag()`. Update lockstep with the
/// Cargo dep version per the same discipline as `EXT4_BACKEND_TAG`.
pub(crate) const BTRFS_BACKEND_TAG: BackendTag =
    concat!("lambutter@", env!("LAMBOOT_DEP_LAMBUTTER"));

/// Byte offset of the primary btrfs superblock.
const SUPERBLOCK_OFFSET: u64 = 0x1_0000;
/// Offset of `total_bytes` inside the superblock. lambutter 0.5 keeps the field
/// private, so the wrapper peeks it from the bytes.
const SUPERBLOCK_TOTAL_BYTES_OFFSET: u64 = 0x70;

/// A btrfs volume whose superblock claims more bytes than the source holds,
/// which is what a truncated partition looks like. Linux refuses to mount
/// such a volume; LamBoot keeps reading what exists and reports the shortfall
/// so a later `Corrupt(extent_read)` has an explanation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ShortVolume {
    pub(crate) total_bytes: u64,
    pub(crate) source_bytes: u64,
}

impl ShortVolume {
    fn from_sizes(total_bytes: u64, source_bytes: u64) -> Option<Self> {
        (total_bytes > source_bytes).then_some(Self {
            total_bytes,
            source_bytes,
        })
    }
}

/// Compare the superblock's `total_bytes` with the source length and, when the
/// volume is cut short, write the boot-log warning. The caller carries the
/// result to `main.rs`, which records the trust-log event. A source too small
/// to hold a superblock, or a failed read, reports nothing: `Btrfs::open`
/// rejects those with its own error.
pub(crate) fn peek_short_volume<S: BlockSource>(
    reader: &mut SourceReader<S>,
    backend: BackendTag,
) -> Option<ShortVolume> {
    let source_bytes = reader.byte_len();
    let field_end = SUPERBLOCK_OFFSET
        .checked_add(SUPERBLOCK_TOTAL_BYTES_OFFSET)?
        .checked_add(8)?;
    if source_bytes < field_end {
        return None;
    }
    let mut raw = [0u8; 8];
    reader
        .read_at(SUPERBLOCK_OFFSET + SUPERBLOCK_TOTAL_BYTES_OFFSET, &mut raw)
        .ok()?;
    let short = ShortVolume::from_sizes(u64::from_le_bytes(raw), source_bytes)?;
    log::warn!(
        "btrfs volume is shorter than its filesystem ({backend}): superblock total_bytes={} \
         but the source holds {} bytes; reads past the cut will fail as corrupt",
        short.total_bytes,
        short.source_bytes,
    );
    Some(short)
}

/// The filesystem UUID, at 0x20 of the superblock at 64 KiB.
fn superblock_uuid<S: BlockSource>(reader: &mut SourceReader<S>) -> Option<Uuid> {
    let mut bytes = [0u8; 16];
    lambutter::BlockRead::read_at(reader, 0x1_0020, &mut bytes).ok()?;
    Some(Uuid(bytes))
}

/// The one reader of a volume, shared by the backends over its subvolumes: A
/// UEFI protocol can't be opened twice, and an LV's reader can't be copied.
struct SharedReader<S: BlockSource>(Rc<RefCell<SourceReader<S>>>);

impl<S: BlockSource> Clone for SharedReader<S> {
    fn clone(&self) -> Self {
        Self(Rc::clone(&self.0))
    }
}

impl<S: BlockSource> lambutter::BlockRead for SharedReader<S> {
    type Error = <SourceReader<S> as lambutter::BlockRead>::Error;

    fn read_at(&mut self, offset_bytes: u64, buf: &mut [u8]) -> Result<(), Self::Error> {
        self.0.borrow_mut().read_at(offset_bytes, buf)
    }
}

/// A mounted btrfs volume. Owns the lambutter reader plus probe-time
/// identification metadata.
///
/// Generic over the [`BlockSource`] beneath it: `BlockIoSource` for a whole
/// partition, or (via the Seam-C dispatcher) a logical volume or an `.iso`
/// loopback region. lambutter's `Btrfs<R>` holds the reader directly rather
/// than boxing it, so the source type stays in `BtrfsBackend`'s signature —
/// callers box the whole backend into `Box<dyn FsBackend>`.
pub(crate) struct BtrfsBackend<S: BlockSource> {
    fs: Btrfs<SharedReader<S>>,
    reader: SharedReader<S>,
    device_size_bytes: u64,
    tag: BackendTag,
    fs_uuid: Option<Uuid>,
    short_volume: Option<ShortVolume>,
}

impl BtrfsBackend<BlockIoSource> {
    /// Construct a btrfs backend over a whole partition identified as btrfs by
    /// the unified `probe_superblock`. Ownership of the BlockIO protocol
    /// transfers into the backend for its lifetime — tree walks are
    /// read-frequent and per-call open would be wasteful.
    pub(crate) fn new(handle: Handle, info: &FsInfo) -> Result<Self, FsError> {
        // lambutter does not expose a superblock UUID accessor (intentional
        // minimal v0.3.x API). Reuse the UUID the partition prober already
        // extracted from byte offset 0x20 of the superblock; both readers
        // looked at the same bytes so consistency is structural.
        let fs_uuid = info.uuid.as_deref().and_then(parse_btrfs_uuid_string);
        Self::from_source(BlockIoSource::open(handle)?, fs_uuid)
    }
}

impl<S: BlockSource + 'static> BtrfsBackend<S> {
    /// Construct a btrfs backend over any [`BlockSource`]. The source is
    /// wrapped in the shared [`SourceReader`]; its byte length (the device
    /// size lambutter needs for end-of-volume bounds checks) is read straight
    /// off the source. `fs_uuid` is supplied by the caller (the partition
    /// prober for whole partitions; `None` for sources whose superblock bytes
    /// weren't pre-peeked).
    pub(crate) fn from_source(source: S, fs_uuid: Option<Uuid>) -> Result<Self, FsError> {
        Self::mount(source, fs_uuid, BTRFS_BACKEND_TAG)
    }

    /// As [`Self::from_source`], under the tag of the layers `source` sits on.
    pub(crate) fn mount(
        source: S,
        fs_uuid: Option<Uuid>,
        tag: BackendTag,
    ) -> Result<Self, FsError> {
        let mut reader = SourceReader::new(source);
        let device_size_bytes = reader.byte_len();
        let short_volume = peek_short_volume(&mut reader, tag);
        let fs_uuid = fs_uuid.or_else(|| superblock_uuid(&mut reader));
        let reader = SharedReader(Rc::new(RefCell::new(reader)));
        // `open` mounts the default subvolume, as Linux does without `subvol=`. On
        // a SUSE snapshot layout the default moves to the snapshot a rollback
        // booted, so this follows rollbacks. An entry that names a subvolume
        // gets it through `open_subvolume`.
        let fs = Btrfs::open(reader.clone(), device_size_bytes).map_err(translate_lb_error)?;
        Ok(Self {
            fs,
            reader,
            device_size_bytes,
            tag,
            fs_uuid,
            short_volume,
        })
    }

    /// The shortfall found at mount, for the caller to record in the trust log.
    pub(crate) fn short_volume(&self) -> Option<ShortVolume> {
        self.short_volume
    }
}

/// A path with no symlink left in it, and the inode it names.
pub(crate) struct Resolved {
    path: PathBuf,
    pub(crate) inode: lambutter::Inode,
}

fn join_components(components: &[String]) -> Result<PathBuf, FsError> {
    let mut joined = String::new();
    for component in components {
        joined.push('/');
        joined.push_str(component);
    }
    if joined.is_empty() {
        joined.push('/');
    }
    Path::try_from_str(&joined).map_err(FsError::from)
}

/// Resolve `path` to an inode, following every symlink in it: directories in
/// the middle of the path and, when `follow_leaf` is set, the final component
/// too, up to `MAX_SYMLINK_DEPTH` links in all.
///
/// lambutter doesn't follow symlinks during resolution, so this bridges to the
/// POSIX-like `FsBackend` contract. ostree and bootc boot partitions need the
/// middle of the path: `/loader` is a link to the generation directory
/// `/loader.1`, and the BLS entries sit under it.
///
/// This and [`list_dir`] are free functions over the reader type because the
/// plain-partition and LVM backends hold the same `Btrfs<R>` and share them.
///
/// The common path has no link in it, and one lambutter `resolve` finds that
/// out. It can't tell a link in the middle of a path from a missing name, since
/// both are a directory lookup that finds nothing, so a miss runs the component
/// walk below, which costs one resolve per component.
pub(crate) fn resolve_following<R: lambutter::BlockRead>(
    fs: &mut Btrfs<R>,
    path: &Path,
    follow_leaf: bool,
) -> Result<Resolved, FsError> {
    match fs.resolve(lb_path(path)?) {
        Ok(inode) if !follow_leaf => {
            return Ok(Resolved {
                path: Path::try_from_str(path.as_str())?,
                inode,
            });
        }
        Ok(inode) => {
            let md = fs.metadata(&inode).map_err(translate_lb_error)?;
            if !md.is_symlink() {
                return Ok(Resolved {
                    path: Path::try_from_str(path.as_str())?,
                    inode,
                });
            }
        }
        Err(LbErr::NotFound) => {}
        Err(other) => return Err(translate_lb_error(other)),
    }
    walk_components(fs, path, follow_leaf)
}

/// Resolve one component at a time, replacing a symlink with its target in the
/// work list. `walked` only ever holds real directory names, so `..` pops the
/// directory a link led into, not the one the link sits in.
///
/// An absolute target restarts from the filesystem root: the mount point of the
/// volume isn't known here (ostree's `/boot` is its own partition, so a link
/// written as `/boot/loader.1` can't be honored either way). A target that
/// climbs above the root is refused, not clamped, so a crafted link can't
/// quietly land on a different file.
fn walk_components<R: lambutter::BlockRead>(
    fs: &mut Btrfs<R>,
    path: &Path,
    follow_leaf: bool,
) -> Result<Resolved, FsError> {
    let mut pending: Vec<String> = path
        .as_str()
        .rsplit('/')
        .filter(|c| !c.is_empty())
        .map(String::from)
        .collect();
    let mut walked: Vec<String> = Vec::new();
    let mut links_followed: u8 = 0;
    while let Some(name) = pending.pop() {
        match name.as_str() {
            "." => continue,
            ".." => {
                if walked.is_empty() {
                    return Err(FsError::InvalidPath("above root"));
                }
                let here = join_components(&walked)?;
                let inode = fs.resolve(lb_path(&here)?).map_err(translate_lb_error)?;
                let md = fs.metadata(&inode).map_err(translate_lb_error)?;
                if !md.is_dir() {
                    return Err(FsError::NotDirectory);
                }
                walked.pop();
                continue;
            }
            _ => {}
        }
        let is_leaf = pending.is_empty();
        walked.push(name);
        if is_leaf && !follow_leaf {
            break;
        }
        let here = join_components(&walked)?;
        let inode = fs.resolve(lb_path(&here)?).map_err(translate_lb_error)?;
        let md = fs.metadata(&inode).map_err(translate_lb_error)?;
        if !md.is_symlink() {
            continue;
        }
        links_followed += 1;
        if links_followed > MAX_SYMLINK_DEPTH {
            return Err(FsError::Unsupported("symlink_chain_too_deep"));
        }
        let target_bytes = fs.read_link(lb_path(&here)?).map_err(translate_lb_error)?;
        let target = core::str::from_utf8(&target_bytes)
            .map_err(|_| FsError::InvalidPath("non-utf8 symlink target"))?;
        walked.pop();
        if target.starts_with('/') {
            walked.clear();
        }
        pending.extend(
            target
                .rsplit('/')
                .filter(|c| !c.is_empty())
                .map(String::from),
        );
    }
    let path = join_components(&walked)?;
    let inode = fs.resolve(lb_path(&path)?).map_err(translate_lb_error)?;
    Ok(Resolved { path, inode })
}

/// List the directory `path` names, following links as [`resolve_following`]
/// does. A name that isn't UTF-8 is left out and logged.
pub(crate) fn list_dir<R: lambutter::BlockRead>(
    fs: &mut Btrfs<R>,
    path: &Path,
    backend: BackendTag,
) -> Result<Vec<DirEntry>, FsError> {
    let dir = resolve_following(fs, path, true)?;
    let dir_md = fs.metadata(&dir.inode).map_err(translate_lb_error)?;
    if !dir_md.is_dir() {
        return Err(FsError::NotDirectory);
    }
    // lambutter lists by path and follows no link, so it gets the path with
    // every link already replaced by what it points at.
    let entries = fs
        .read_dir(lb_path(&dir.path)?)
        .map_err(translate_lb_error)?;
    let mut out = Vec::with_capacity(entries.len());
    let mut skipped = 0usize;
    for entry in entries {
        // btrfs allows any byte but NUL and `/` in a name. One that isn't UTF-8
        // can't be a `DirEntry` name or a `Path`, and altering it would make two
        // names look alike, so the entry is left out and counted. One such name
        // must not fail the whole directory.
        let Ok(name) = core::str::from_utf8(&entry.name) else {
            skipped += 1;
            continue;
        };
        if name == "." || name == ".." {
            continue;
        }
        // The inode comes from the directory entry itself (lambutter crosses
        // into a subvolume the entry names), so this metadata is ADVISORY: it
        // reflects the name-to-inode binding the directory claims, not one
        // re-resolved by name. Callers must re-resolve via read() or metadata()
        // before any security decision. A metadata failure on one entry must not
        // abort the listing (a crafted bad entry could otherwise hide its
        // siblings), so the entry is surfaced with unknown kind and size.
        let (kind, size) = match fs.metadata(&entry.inode) {
            Ok(md) => (translate_metadata(&md).kind, md.size),
            Err(_) => (FileKind::Other, 0),
        };
        out.push(DirEntry {
            name: String::from(name),
            kind,
            size,
        });
    }
    if skipped > 0 {
        log::warn!(
            "btrfs_name_not_utf8: skipped {skipped} entr{} of {} ({backend})",
            if skipped == 1 { "y" } else { "ies" },
            dir.path.as_str(),
        );
    }
    Ok(out)
}

impl<S: BlockSource + 'static> FsBackend for BtrfsBackend<S> {
    fn tag(&self) -> BackendTag {
        self.tag
    }

    fn subvolume_id(&self) -> Option<u64> {
        Some(self.fs.subvolume())
    }

    fn open_subvolume(&mut self, subvolume: &Subvolume) -> Option<Box<dyn FsBackend>> {
        let reader = self.reader.clone();
        let size = self.device_size_bytes;
        let opened = match subvolume {
            Subvolume::Id(id) => Btrfs::open_subvol_id(reader, size, *id),
            Subvolume::Path(path) => {
                Btrfs::open_subvol_path(reader, size, lambutter::Path::new(path.as_bytes())?)
            }
        };
        match opened {
            Ok(fs) => Some(Box::new(Self {
                fs,
                reader: self.reader.clone(),
                device_size_bytes: size,
                tag: self.tag,
                fs_uuid: self.fs_uuid,
                short_volume: None,
            })),
            Err(LbErr::NotFound | LbErr::NotASubvolume) => None,
            Err(e) => {
                log::warn!("btrfs subvolume {subvolume:?}: {}", translate_lb_error(e));
                None
            }
        }
    }

    fn uuid(&self) -> Option<Uuid> {
        self.fs_uuid
    }

    fn label(&self) -> Option<&str> {
        // lambutter v0.1.x does not expose the btrfs superblock label
        // field. When lambutter adds a `label()` accessor (v0.2.x
        // candidate), surface it here. Returning None is correct — the
        // FsBackend trait documents this as optional cosmetic metadata.
        None
    }

    fn read(&mut self, path: &Path) -> Result<Vec<u8>, FsError> {
        // Follow symlinks (e.g. /boot/vmlinuz → /boot/vmlinuz-X-Y →
        // /usr/lib/modules/X-Y/vmlinuz on openSUSE), then full-file read
        // by inode via read_file_at to skip a redundant path resolution.
        let inode = resolve_following(&mut self.fs, path, true)?.inode;
        let md = self.fs.metadata(&inode).map_err(translate_lb_error)?;
        // A directory's size is the length of its names, 0 when it is empty, and a
        // read of 0 bytes never looks at the kind, so check it before the read.
        if md.is_dir() {
            return Err(FsError::IsDirectory);
        }
        // Clamp the up-front allocation to the read-contract cap: md.size is
        // read straight from the on-disk inode and is attacker-controlled, so a
        // crafted multi-GiB size must not drive an OOM-abort allocation.
        let size = crate::fs_backend::checked_full_read_len(md.size)?;
        let mut buf = alloc::vec![0u8; size];
        let n = self
            .fs
            .read_file_at(&inode, 0, &mut buf)
            .map_err(translate_lb_error)?;
        buf.truncate(n);
        Ok(buf)
    }

    fn read_at(&mut self, path: &Path, offset: u64, len: usize) -> Result<Vec<u8>, FsError> {
        let inode = resolve_following(&mut self.fs, path, true)?.inode;
        let mut buf = alloc::vec![0u8; len];
        let n = self
            .fs
            .read_file_at(&inode, offset, &mut buf)
            .map_err(translate_lb_error)?;
        buf.truncate(n);
        Ok(buf)
    }

    fn exists(&mut self, path: &Path) -> Result<bool, FsError> {
        // exists() does NOT follow symlinks at the final component — the
        // FsBackend contract treats "does this path resolve" as "is there
        // an entry here", consistent with `stat`/`lstat` distinction.
        // Callers that need symlink-follow can call metadata(). A symlinked
        // directory earlier in the path is followed, or no ostree entry would
        // be found.
        match resolve_following(&mut self.fs, path, false) {
            Ok(_) => Ok(true),
            Err(FsError::NotFound) => Ok(false),
            Err(other) => Err(other),
        }
    }

    fn metadata(&mut self, path: &Path) -> Result<Metadata, FsError> {
        // Follow symlinks (POSIX `stat` semantics, not `lstat`).
        let inode = resolve_following(&mut self.fs, path, true)?.inode;
        let md = self.fs.metadata(&inode).map_err(translate_lb_error)?;
        Ok(translate_metadata(&md))
    }

    fn read_dir(&mut self, path: &Path) -> Result<Vec<DirEntry>, FsError> {
        list_dir(&mut self.fs, path, self.tag)
    }
}

// The lambutter `BlockRead` adapter that used to live here is now the generic
// `block_source::SourceReader`, shared with the ext4 and LVM backends.

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Translate a LamBoot `&Path` to a `lambutter::Path`. Both types use
/// UTF-8 + forward-slash + absolute conventions; lambutter additionally
/// validates absolute-ness at construction.
pub(crate) fn lb_path(path: &Path) -> Result<lambutter::Path<'_>, FsError> {
    lambutter::Path::new(path.as_str().as_bytes()).ok_or(FsError::InvalidPath(
        "lambutter::Path rejected (not absolute?)",
    ))
}

/// Translate `lambutter::Error` into `FsError`. Stable tokens go through
/// FsError's `as_log_token()` for trust-log emission.
#[expect(
    clippy::needless_pass_by_value,
    reason = "called as a function pointer via .map_err; LbErr is a small enum \
              and the conversion semantically consumes it at the FsBackend boundary"
)]
pub(crate) fn translate_lb_error(err: LbErr) -> FsError {
    match err {
        LbErr::NotFound => FsError::NotFound,
        LbErr::NotARegularFile => FsError::IsDirectory,
        // lambutter returns this for read_dir on a file or a symlink. The adapter
        // follows links and checks the kind first, so it only shows if the path
        // changed kind under the reader.
        LbErr::NotADirectory => FsError::NotDirectory,
        LbErr::NotASymlink => FsError::Unsupported("not_a_symlink"),
        LbErr::NotASubvolume => FsError::Unsupported("not_a_subvolume"),
        LbErr::BadSuperblock(reason) => match reason {
            SuperblockReason::BadMagic => FsError::Corrupt("btrfs bad superblock magic"),
            SuperblockReason::BadCsum => FsError::Corrupt("btrfs superblock csum mismatch"),
            SuperblockReason::GenerationSkew => {
                FsError::Corrupt("btrfs superblock generation skew")
            }
            SuperblockReason::NoValidCopy => FsError::Corrupt("btrfs no valid superblock copy"),
            SuperblockReason::UnsupportedCsumType => FsError::UnsupportedFeature {
                feature: "btrfs_csum_type",
                backend: BTRFS_BACKEND_TAG,
            },
            SuperblockReason::UnsupportedIncompat => FsError::UnsupportedFeature {
                feature: "btrfs_incompat_flag",
                backend: BTRFS_BACKEND_TAG,
            },
            SuperblockReason::BadGeometry => FsError::Corrupt("btrfs bad nodesize/sectorsize"),
            // A reason a later lambutter adds is still a bad superblock.
            _ => FsError::Corrupt("btrfs_superblock_unknown"),
        },
        // EXTENT_TREE_V2 is refused by name: it is an experimental layout no
        // mkfs.btrfs makes, and "an incompat flag" would hide that.
        LbErr::UnsupportedFeature("feat_extent_tree_v2") => FsError::UnsupportedFeature {
            feature: "feat_extent_tree_v2",
            backend: BTRFS_BACKEND_TAG,
        },
        LbErr::UnsupportedFeature(_) => FsError::UnsupportedFeature {
            feature: "btrfs_incompat_flag",
            backend: BTRFS_BACKEND_TAG,
        },
        LbErr::UnsupportedProfile(_) => FsError::UnsupportedFeature {
            feature: "btrfs_raid_profile",
            backend: BTRFS_BACKEND_TAG,
        },
        LbErr::UnsupportedChecksum(_) => FsError::UnsupportedFeature {
            feature: "btrfs_csum_type",
            backend: BTRFS_BACKEND_TAG,
        },
        LbErr::CsumMismatch { .. } => FsError::Corrupt("btrfs metadata block csum mismatch"),
        LbErr::CorruptBtree { .. } => FsError::Corrupt("btrfs btree structural violation"),
        LbErr::BadCompression { .. } => FsError::Corrupt("btrfs decompression failed"),
        LbErr::OutOfMemory { .. } => FsError::Unsupported("out_of_memory"),
        // lambutter v0.1.x does not impl `core::error::Error` for its
        // `Error` type (its `std::error::Error` impl is gated on `std`,
        // which we don't have in this UEFI build). The Io variant
        // carries a stable `&'static str` token from lambutter; surface
        // it as `Corrupt` since a btrfs-volume read failure that
        // surfaced through lambutter is, from lamboot's perspective,
        // unreadable on-disk data regardless of root cause.
        LbErr::Io { token, .. } => FsError::Corrupt(token),
        // An error variant a later lambutter adds (the enum is non-exhaustive).
        _ => FsError::Unsupported("btrfs_unknown_error"),
    }
}

pub(crate) fn translate_metadata(md: &lambutter::Metadata) -> Metadata {
    let kind = if md.is_file() {
        FileKind::Regular
    } else if md.is_dir() {
        FileKind::Directory
    } else if md.is_symlink() {
        FileKind::Symlink
    } else {
        FileKind::Other
    };
    Metadata {
        kind,
        size: md.size,
        mode: md.mode,
        // Btrfs owner-write bit: mode & 0o200 set ⇒ writable by owner.
        // Matches the ext4 backend's interpretation; the backend itself
        // is read-only regardless of the underlying bits.
        read_only: (md.mode & 0o200) == 0,
        source_backend: BTRFS_BACKEND_TAG,
    }
}

/// Parse the partition prober's hex-formatted btrfs UUID string (16 bytes
/// rendered as the canonical 8-4-4-4-12 form) back to bytes. Returns
/// `None` on any format violation — we'd rather omit a UUID than report
/// a wrong one.
pub(crate) fn parse_btrfs_uuid_string(s: &str) -> Option<Uuid> {
    let mut bytes = [0u8; 16];
    let mut i = 0usize;
    for chunk in s.as_bytes().split(|&b| b == b'-') {
        for pair in chunk.chunks(2) {
            if pair.len() != 2 || i >= 16 {
                return None;
            }
            let hi = hex_nibble(pair[0])?;
            let lo = hex_nibble(pair[1])?;
            bytes[i] = (hi << 4) | lo;
            i += 1;
        }
    }
    if i != 16 {
        return None;
    }
    Some(Uuid::from_bytes(bytes))
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// Host-side tests live in `lamboot-fs-tests`. This module has no testable
// surface in isolation — every entry point requires a UEFI `BlockIO`
// handle. The pure helpers above (`parse_btrfs_uuid_string`, `hex_nibble`,
// `translate_lb_error`, `translate_metadata`) are candidates for
// host-side coverage in a follow-up; for v0.10.0 entry, the live VM-102
// validation we ran on `examples/inspect.rs` is the proof.
// ---------------------------------------------------------------------------
