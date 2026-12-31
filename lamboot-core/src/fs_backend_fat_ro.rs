//! Layer: 2 — Storage & Filesystems.
//!
//! Native read-only FAT backend (`FatRo`).
//!
//! Implements `FsBackend` over the `fatfs` crate (rafalh/rust-fatfs, 0.4.0
//! git line — the only version with a `no_std` `IoBase`/`Read`/`Write`/`Seek`
//! surface; crates.io 0.3.6 is `std`/`core_io`-based). LamBoot feeds it disk
//! bytes through `BlockIoFatAdapter`, which (like every other BlockIO reader)
//! reuses `block_source::compute_aligned_read` for the block-alignment maths.
//!
//! # Why this exists
//!
//! FAT is *usually* served by the firmware's own `SimpleFileSystem` driver, so
//! LamBoot leans on the firmware for FAT and reads ext4/btrfs/xfs/f2fs/lvm
//! natively. But that firmware dependency is not unconditional: OVMF on i440FX
//! exposes an SFS handle for a *secondary* FAT partition (a separate `vfat`
//! `/boot`, typical of a BIOS→UEFI-migrated Linux box) yet returns
//! `EFI_UNSUPPORTED` from `open_volume()`, and `connect_controller` does not
//! repair it (root cause: memory obs `4d6f6a9a`). A separate vfat `/boot` the
//! firmware declines is then unreadable. `FatRo` closes that last firmware
//! dependency in the `/boot`-read path.
//!
//! # Read-only by construction
//!
//! `fatfs::FileSystem::new` is bounded on `IO: Read + Write + Seek`, so the IO
//! adapter must *implement* `Write` — but it is a stub that errors, and fatfs
//! never calls it on a pure-read workload. Two invariants keep the volume
//! untouched (verified against the fatfs source):
//!   1. `update_accessed_date(false)` — otherwise `File::read` would stamp the
//!      access date into the dir entry and dirty it, forcing a flush-write.
//!   2. We only ever call read/open methods (never create/write/truncate), so
//!      `set_dirty_flag(true)` is never reached; `FileSystem`/`File` `Drop`
//!      both short-circuit before writing because nothing was dirtied.
//!
//! The backend exposes only the read surface of `FsBackend`. Its distinct
//! `BackendTag` (`FAT_RO_BACKEND_TAG`) is *not* `FatBackend::TAG`, so
//! `fs_writer::EspWriter::new` rejects it — the native FAT path has no
//! constructible write surface, making the no-modify guarantee a type property.
//!
//! # Read cost
//!
//! fatfs reads a file one cluster at a time and reads each next cluster's link
//! out of the FAT with a separate 4-byte read, so a 12 MiB file on a volume with
//! 512-byte clusters made about 74,000 BlockIO calls (about 40 seconds under
//! OVMF). `WindowedFatAdapter` answers those from two 64 KiB windows instead.
//!
//! # BlockIO open mode — shared, never exclusive
//!
//! A FAT partition's BlockIO is held `BY_DRIVER` by the firmware FAT driver.
//! Opening it exclusively cascades a disconnect of that agent and destabilizes
//! the in-flight boot (memory obs `cf2d8fc9`). The adapter therefore opens
//! BlockIO with `GetProtocol` (non-exclusive, shared) and holds it for the
//! backend's lifetime — the same discipline as
//! `partitions::scan_block_io_partitions_for_lvm`.

use alloc::{boxed::Box, string::String, vec, vec::Vec};

use embedded_io::{Read as EioRead, Seek as EioSeek, SeekFrom as EioSeekFrom};
use fatfs::{
    Error as FatError, FileAttributes as FatFileAttributes, FileSystem, FsOptions, IoBase,
    IoError as FatIoError, Read as FatRead, Seek as FatSeek, SeekFrom as FatSeekFrom,
    Write as FatWrite,
};
use uefi::{
    boot::{self, OpenProtocolAttributes, OpenProtocolParams, ScopedProtocol},
    proto::media::block::BlockIO,
    Handle,
};

use crate::{
    block_source::{compute_aligned_read, BlockSource},
    fs_backend::{
        checked_full_read_len, BackendTag, DirEntry, FileKind, FsBackend, FsError, Metadata, Path,
        Uuid,
    },
    read_limit_pure::check_read_matches_size,
};

/// Backend tag surfaced via `FsBackend::tag()` and trust-log events. The
/// `@version` suffix follows the ext4/lvm convention so audits can reproduce
/// which reader produced a given read. **Deliberately distinct from
/// `FatBackend::TAG`** so `EspWriter::new` rejects this backend (see module
/// docs — RO-by-type).
pub(crate) const FAT_RO_BACKEND_TAG: BackendTag = concat!("lamfat-ro@", env!("LAMBOOT_DEP_LAMFAT"));

/// A mounted read-only FAT volume read natively over an arbitrary fatfs IO
/// source `A`. Two byte sources are wired:
///   * `BlockIoFatAdapter` — a raw GPT partition's BlockIO (the
///     firmware-independent `/boot` path; see `partitions::mount_xbootldr`).
///   * `fs_backend_lvm_fat::LvFatAdapter` — FAT on a logical volume (the
///     uniform LVM-FS dispatch; see `fs_backend_lvm_dispatch`).
///
/// Read-only by construction regardless of source (see module docs).
pub(crate) struct FatRoBackend<A>
where
    A: FatRead + FatWrite + FatSeek + IoBase<Error = FatRoIoError>,
{
    fs: FileSystem<A>,
    fs_uuid: Option<Uuid>,
    label: Option<String>,
    /// Backend tag — varies by byte source (`lamfat-ro@…` for BlockIO,
    /// `lvm+lamfat-ro@…` for an LV) so trust-log attribution names the source.
    tag: BackendTag,
}

impl FatRoBackend<BlockIoFatAdapter> {
    /// Mount a FAT volume from a partition's block-device handle using the
    /// native reader. The handle must carry `BlockIO` (every partition handle
    /// does). Returns an error if the bytes are not a readable FAT volume.
    pub(crate) fn open(handle: Handle) -> Result<Self, FsError> {
        let adapter = BlockIoFatAdapter::open(handle)?;
        Self::from_adapter(adapter, FAT_RO_BACKEND_TAG)
    }
}

impl<A> FatRoBackend<A>
where
    A: FatRead + FatWrite + FatSeek + IoBase<Error = FatRoIoError>,
{
    /// Construct from any fatfs IO source — the shared path behind the BlockIO
    /// and LV constructors. Applies the RO-correctness mount options (module
    /// docs): never update the accessed date; parse leniently (we only reach
    /// this on a fallback / LV path, and cluster walks still validate per
    /// read).
    pub(crate) fn from_adapter(adapter: A, tag: BackendTag) -> Result<Self, FsError> {
        let options = FsOptions::new().update_accessed_date(false).strict(false);
        let fs = FileSystem::new(adapter, options).map_err(translate_fatfs_error)?;

        let fs_uuid = Some(Uuid::from_fat_serial(fs.volume_id()));
        let label = {
            let l = fs.volume_label();
            if l.is_empty() {
                None
            } else {
                Some(l)
            }
        };

        Ok(Self {
            fs,
            fs_uuid,
            label,
            tag,
        })
    }

    /// The error for a failed open of `path` as a file, or as a directory when
    /// `want_dir`. fatfs answers InvalidInput when the path names the other
    /// kind, which says nothing a caller can use, so ask whether it does.
    fn open_error(&self, path: &Path, e: FatError<FatRoIoError>, want_dir: bool) -> FsError {
        if matches!(e, FatError::InvalidInput) {
            let root = self.fs.root_dir();
            if want_dir && root.open_file(path.as_str()).is_ok() {
                return FsError::NotDirectory;
            }
            if !want_dir && root.open_dir(path.as_str()).is_ok() {
                return FsError::IsDirectory;
            }
        }
        translate_fatfs_error(e)
    }

    /// Look up a single entry by absolute path, returning its kind/size/RO
    /// attribute. Used by `exists` and `metadata`. `Ok(None)` means "not
    /// present" (including a missing parent directory), distinct from an I/O
    /// error.
    fn find_entry(&self, path: &Path) -> Result<Option<EntryInfo>, FsError> {
        let name = path.file_name();
        if name.is_empty() {
            // The root directory itself.
            return Ok(Some(EntryInfo {
                kind: FileKind::Directory,
                size: 0,
                read_only: false,
            }));
        }

        let root = self.fs.root_dir();
        let parent = path.parent();
        let dir = if parent.as_str() == "/" {
            root
        } else {
            match root.open_dir(parent.as_str()) {
                Ok(d) => d,
                Err(FatError::NotFound) => return Ok(None),
                Err(e) => return Err(translate_fatfs_error(e)),
            }
        };

        for r in dir.iter() {
            let e = r.map_err(translate_fatfs_error)?;
            // FAT is case-insensitive; match the canonical path component
            // ignoring ASCII case (kernel/initrd names are ASCII).
            if e.file_name().eq_ignore_ascii_case(name) {
                return Ok(Some(EntryInfo {
                    kind: if e.is_dir() {
                        FileKind::Directory
                    } else {
                        FileKind::Regular
                    },
                    size: e.len(),
                    read_only: e.attributes().contains(FatFileAttributes::READ_ONLY),
                }));
            }
        }
        Ok(None)
    }
}

/// Minimal per-entry facts needed by `exists`/`metadata`.
struct EntryInfo {
    kind: FileKind,
    size: u64,
    read_only: bool,
}

impl<A> FsBackend for FatRoBackend<A>
where
    A: FatRead + FatWrite + FatSeek + IoBase<Error = FatRoIoError> + 'static,
{
    fn tag(&self) -> BackendTag {
        self.tag
    }

    fn uuid(&self) -> Option<Uuid> {
        self.fs_uuid
    }

    fn label(&self) -> Option<&str> {
        self.label.as_deref()
    }

    fn read(&mut self, path: &Path) -> Result<Vec<u8>, FsError> {
        let root = self.fs.root_dir();
        let mut file = match root.open_file(path.as_str()) {
            Ok(file) => file,
            Err(e) => return Err(self.open_error(path, e, false)),
        };

        // Seek to EOF to learn the size (fatfs reports it from the dir entry),
        // then rewind. Clamp the allocation to the read-contract cap so a
        // hostile size field cannot drive an OOM denial-of-boot.
        let size = file
            .seek(FatSeekFrom::End(0))
            .map_err(translate_fatfs_error)?;
        file.seek(FatSeekFrom::Start(0))
            .map_err(translate_fatfs_error)?;
        read_whole(&mut file, size)
    }

    fn read_at(&mut self, path: &Path, offset: u64, len: usize) -> Result<Vec<u8>, FsError> {
        let root = self.fs.root_dir();
        let mut file = match root.open_file(path.as_str()) {
            Ok(file) => file,
            Err(e) => return Err(self.open_error(path, e, false)),
        };
        file.seek(FatSeekFrom::Start(offset))
            .map_err(translate_fatfs_error)?;

        let mut out = vec![0u8; len];
        let got = fill_from_file(&mut file, &mut out)?;
        out.truncate(got);
        Ok(out)
    }

    fn exists(&mut self, path: &Path) -> Result<bool, FsError> {
        Ok(self.find_entry(path)?.is_some())
    }

    fn metadata(&mut self, path: &Path) -> Result<Metadata, FsError> {
        let info = self.find_entry(path)?.ok_or(FsError::NotFound)?;
        let mode = match info.kind {
            FileKind::Directory => 0o755,
            FileKind::Regular if info.read_only => 0o444,
            FileKind::Regular => 0o644,
            _ => 0o000,
        };
        Ok(Metadata {
            kind: info.kind,
            size: info.size,
            mode,
            read_only: info.read_only,
            source_backend: self.tag,
        })
    }

    fn read_dir(&mut self, path: &Path) -> Result<Vec<DirEntry>, FsError> {
        let root = self.fs.root_dir();
        let dir = if path.as_str() == "/" {
            root
        } else {
            match root.open_dir(path.as_str()) {
                Ok(dir) => dir,
                Err(e) => return Err(self.open_error(path, e, true)),
            }
        };

        let mut out = Vec::new();
        for r in dir.iter() {
            let e = r.map_err(translate_fatfs_error)?;
            let name = e.file_name();
            if name == "." || name == ".." {
                continue;
            }
            out.push(DirEntry {
                name,
                kind: if e.is_dir() {
                    FileKind::Directory
                } else {
                    FileKind::Regular
                },
                size: e.len(),
            });
        }
        Ok(out)
    }
}

/// Read a whole file of `size` bytes, which is what its directory entry says,
/// and refuse a read that comes back with any other count. lamfat 0.5.0 already
/// errors where a chain can't hold the size; this is the second check, so a
/// reader that stops early for any reason can't hand the boot path a shorter
/// kernel or initrd as if it were whole.
pub(crate) fn read_whole<R>(file: &mut R, size: u64) -> Result<Vec<u8>, FsError>
where
    R: FatRead + IoBase<Error = FatError<FatRoIoError>>,
{
    let cap = checked_full_read_len(size)?;
    let mut out = vec![0u8; cap];
    let got = fill_from_file(file, &mut out)?;
    check_read_matches_size(size, got)
        .map_err(|_| FsError::Corrupt("fatfs: read returned fewer bytes than the entry's size"))?;
    Ok(out)
}

/// Fill `dst` from a fatfs reader, looping over the short reads fatfs returns
/// at cluster boundaries. Returns the number of bytes filled (may be `<
/// dst.len()` at EOF). Generic over `fatfs::Read` so the concrete
/// `File<'_, IO, TP, OCC>` provider types never have to be named.
fn fill_from_file<R>(file: &mut R, dst: &mut [u8]) -> Result<usize, FsError>
where
    R: FatRead + IoBase<Error = FatError<FatRoIoError>>,
{
    let mut filled = 0;
    while filled < dst.len() {
        let n = file
            .read(&mut dst[filled..])
            .map_err(translate_fatfs_error)?;
        if n == 0 {
            break;
        }
        filled += n;
    }
    Ok(filled)
}

// ---------------------------------------------------------------------------
// BlockIO → fatfs IO adapter
// ---------------------------------------------------------------------------

/// Bytes one cached window covers. fatfs reads a file one cluster at a time and
/// looks each next cluster up in the FAT with a 4-byte read, so on a volume with
/// 512-byte clusters a 12 MiB file is about 74,000 tiny reads. Each is one
/// BlockIO call, and the firmware's disk stack takes about half a millisecond a
/// call. 64 KiB turns that into a few hundred calls and stays small enough for
/// the boot heap.
const READ_WINDOW_BYTES: usize = 64 * 1024;

/// A file's data and the FAT it is walking sit far apart and are read in turn,
/// so one window would be evicted on every step. Two keep each walk sequential.
const READ_WINDOWS: usize = 2;

/// The firmware call underneath `WindowedFatAdapter`: fill `dst`, a whole number
/// of blocks, from block `lba`. A trait rather than a closure so the adapter has
/// a nameable type, and so the host tests can count the calls.
pub(crate) trait BlockReads {
    fn read_blocks(&mut self, lba: u64, dst: &mut [u8]) -> Result<(), FatRoIoError>;
}

/// `BlockReads` over a partition's BlockIO.
pub(crate) struct UefiBlockReads {
    block_io: ScopedProtocol<BlockIO>,
    media_id: u32,
}

impl BlockReads for UefiBlockReads {
    fn read_blocks(&mut self, lba: u64, dst: &mut [u8]) -> Result<(), FatRoIoError> {
        self.block_io
            .read_blocks(self.media_id, lba, dst)
            .map_err(|_| FatRoIoError::Block("read_blocks failed"))
    }
}

/// `BlockReads` over any byte source: A logical volume, or a partition that a
/// reader other than fatfs is using. 512 is the smallest block a disk has, so
/// every source is a whole number of them or ends in a short one that no
/// window covers.
pub(crate) struct SourceBlocks<S>(pub(crate) S);

pub(crate) const SOURCE_BLOCK: u64 = 512;

impl<S: BlockSource> BlockReads for SourceBlocks<S> {
    fn read_blocks(&mut self, lba: u64, dst: &mut [u8]) -> Result<(), FatRoIoError> {
        self.0
            .seek(EioSeekFrom::Start(lba * SOURCE_BLOCK))
            .map_err(|_| FatRoIoError::Block("seek failed"))?;
        self.0
            .read_exact(dst)
            .map_err(|_| FatRoIoError::Block("read failed"))
    }
}

/// One block-aligned span of the volume held in memory. Empty until first used.
struct ReadWindow {
    first_lba: u64,
    data: Vec<u8>,
    last_used: u64,
}

/// Streaming `fatfs::Read + Seek` over a block device. Maintains a virtual byte
/// cursor and serves reads from two block-aligned windows of `READ_WINDOW_BYTES`
/// each, loaded on a miss and evicted least recently used. The volume is only
/// read, so a window can never go stale. A read of a window's size or more, or
/// a window the firmware refuses, takes the exact block-aligned read instead
/// (`compute_aligned_read`, shared with the ext4 backend), so it fails or
/// succeeds as it always did. `Write` is a stub that errors: fatfs never
/// invokes it on the read-only workload (see module docs).
pub(crate) struct WindowedFatAdapter<R: BlockReads> {
    reads: R,
    block_size: u64,
    position: u64,
    /// Total media byte count, for `SeekFrom::End` and read clamping.
    media_len: u64,
    windows: [ReadWindow; READ_WINDOWS],
    clock: u64,
}

pub(crate) type BlockIoFatAdapter = WindowedFatAdapter<UefiBlockReads>;

impl<R: BlockReads> WindowedFatAdapter<R> {
    pub(crate) fn new(reads: R, block_size: u64, media_len: u64) -> Self {
        let idle = || ReadWindow {
            first_lba: 0,
            data: Vec::new(),
            last_used: 0,
        };
        Self {
            reads,
            block_size,
            position: 0,
            media_len,
            windows: [idle(), idle()],
            clock: 0,
        }
    }

    fn window_blocks(&self) -> u64 {
        READ_WINDOW_BYTES as u64 / self.block_size
    }

    /// Read exactly the blocks covering `dst` from byte `start`, bypassing the
    /// windows.
    fn read_exact_range(&mut self, start: u64, dst: &mut [u8]) -> Result<(), FatRoIoError> {
        let (first_lba, aligned_len, intra) =
            compute_aligned_read(start, dst.len(), self.block_size)
                .ok_or(FatRoIoError::Block("alignment-compute overflow"))?;

        let mut buf = vec![0u8; aligned_len];
        self.reads.read_blocks(first_lba, &mut buf)?;

        dst.copy_from_slice(&buf[intra..intra + dst.len()]);
        Ok(())
    }

    fn window_holding(&self, lba: u64) -> Option<usize> {
        self.windows.iter().position(|w| {
            let blocks = w.data.len() as u64 / self.block_size;
            lba >= w.first_lba && lba - w.first_lba < blocks
        })
    }

    /// Load the window around `lba` into the least recently used slot. `None`
    /// when the firmware refuses the whole window, which can be a bad block the
    /// caller never asked for.
    fn load_window(&mut self, lba: u64) -> Option<usize> {
        let slot = usize::from(self.windows[0].last_used > self.windows[1].last_used);
        let window_blocks = self.window_blocks();
        let first_lba = lba - lba % window_blocks;
        let total_blocks = self.media_len.div_ceil(self.block_size);
        let blocks = window_blocks.min(total_blocks.saturating_sub(first_lba));
        let bytes = usize::try_from(blocks.checked_mul(self.block_size)?).ok()?;
        if bytes == 0 {
            return None;
        }

        let window = &mut self.windows[slot];
        window.data.clear();
        window.data.resize(bytes, 0);
        if self.reads.read_blocks(first_lba, &mut window.data).is_err() {
            window.data.clear();
            return None;
        }
        window.first_lba = first_lba;
        Some(slot)
    }

    /// Copy from the window holding `start` into the front of `dst`, returning
    /// how many bytes that gave. A window the firmware refuses is answered with
    /// the exact read of all of `dst`.
    fn copy_from_window(&mut self, start: u64, dst: &mut [u8]) -> Result<usize, FatRoIoError> {
        let lba = start / self.block_size;
        let held = self.window_holding(lba).or_else(|| self.load_window(lba));
        let Some(slot) = held else {
            self.read_exact_range(start, dst)?;
            return Ok(dst.len());
        };

        self.clock += 1;
        let window = &mut self.windows[slot];
        window.last_used = self.clock;
        let from = (start - window.first_lba * self.block_size) as usize;
        let n = dst.len().min(window.data.len() - from);
        dst[..n].copy_from_slice(&window.data[from..from + n]);
        Ok(n)
    }
}

impl BlockIoFatAdapter {
    fn open(handle: Handle) -> Result<Self, FsError> {
        // Non-exclusive GetProtocol open: the firmware FAT driver holds this
        // BlockIO BY_DRIVER, and an exclusive open would disconnect it
        // (memory obs cf2d8fc9). Held for the adapter's lifetime.
        let params = OpenProtocolParams {
            handle,
            agent: boot::image_handle(),
            controller: None,
        };
        // SAFETY: GetProtocol is non-exclusive and does not invalidate other
        // agents (the firmware FAT driver's BY_DRIVER hold stays intact). The
        // returned `ScopedProtocol` is owned by this adapter and closes the
        // protocol on drop; we never alias the inner pointer past that drop.
        let block_io =
            unsafe { boot::open_protocol::<BlockIO>(params, OpenProtocolAttributes::GetProtocol) }
                .map_err(FsError::from)?;

        let media = block_io.media();
        let media_id = media.media_id();
        let block_size = u64::from(media.block_size());
        if block_size == 0 {
            return Err(FsError::Unsupported("block_size=0"));
        }
        // last_block is the highest valid LBA, so byte count is
        // (last_block + 1) * block_size. Saturating math guards pathological
        // firmware values.
        let media_len = media
            .last_block()
            .saturating_add(1)
            .saturating_mul(block_size);

        Ok(Self::new(
            UefiBlockReads { block_io, media_id },
            block_size,
            media_len,
        ))
    }
}

/// IO error for the fatfs adapters. Must implement `fatfs::IoError` so fatfs
/// can synthesize its own EOF / write-zero sentinels. Shared by
/// `BlockIoFatAdapter` here and `fs_backend_lvm_fat::LvFatAdapter` so a single
/// `fatfs::Error<FatRoIoError>` translation serves both byte sources.
#[derive(Debug)]
pub(crate) enum FatRoIoError {
    /// A BlockIO sector read failed, or alignment arithmetic overflowed.
    Block(&'static str),
    /// fatfs hit EOF mid-`read_exact`.
    UnexpectedEof,
    /// fatfs `write_all` saw a zero-length write (write path is unused here).
    WriteZero,
    /// A write was attempted on the read-only adapter (should never happen).
    WriteAttempted,
}

impl core::fmt::Display for FatRoIoError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            FatRoIoError::Block(m) => write!(f, "FatRo BlockIO error: {m}"),
            FatRoIoError::UnexpectedEof => f.write_str("FatRo: unexpected end of file"),
            FatRoIoError::WriteZero => f.write_str("FatRo: write zero"),
            FatRoIoError::WriteAttempted => {
                f.write_str("FatRo: write attempted on read-only volume")
            }
        }
    }
}

impl core::error::Error for FatRoIoError {}

impl FatIoError for FatRoIoError {
    fn is_interrupted(&self) -> bool {
        false
    }
    fn new_unexpected_eof_error() -> Self {
        FatRoIoError::UnexpectedEof
    }
    fn new_write_zero_error() -> Self {
        FatRoIoError::WriteZero
    }
}

impl<R: BlockReads> IoBase for WindowedFatAdapter<R> {
    type Error = FatRoIoError;
}

impl<R: BlockReads> FatRead for WindowedFatAdapter<R> {
    fn read(&mut self, dst: &mut [u8]) -> Result<usize, Self::Error> {
        if dst.is_empty() {
            return Ok(0);
        }
        // Clamp against media length so a seek past EOF then read returns
        // Ok(0) rather than underflowing.
        let remaining = self.media_len.saturating_sub(self.position);
        if remaining == 0 {
            return Ok(0);
        }
        let want = (dst.len() as u64).min(remaining) as usize;
        let dst = &mut dst[..want];

        if self.window_blocks() == 0 || dst.len() >= READ_WINDOW_BYTES {
            self.read_exact_range(self.position, dst)?;
        } else {
            let mut done = 0;
            while done < dst.len() {
                let start = self.position.saturating_add(done as u64);
                done += self.copy_from_window(start, &mut dst[done..])?;
            }
        }
        self.position = self.position.saturating_add(dst.len() as u64);
        Ok(dst.len())
    }
}

impl<R: BlockReads> FatWrite for WindowedFatAdapter<R> {
    fn write(&mut self, _buf: &[u8]) -> Result<usize, Self::Error> {
        // Read-only by construction. fatfs never reaches this on the read
        // workload; erroring (rather than panicking) keeps an unexpected
        // write from corrupting the volume.
        Err(FatRoIoError::WriteAttempted)
    }

    fn flush(&mut self) -> Result<(), Self::Error> {
        Ok(())
    }
}

impl<R: BlockReads> FatSeek for WindowedFatAdapter<R> {
    fn seek(&mut self, pos: FatSeekFrom) -> Result<u64, Self::Error> {
        let new = match pos {
            FatSeekFrom::Start(x) => x,
            FatSeekFrom::End(x) => {
                let signed =
                    i64::try_from(self.media_len).map_err(|_| FatRoIoError::Block("len > i64"))?;
                let t = signed
                    .checked_add(x)
                    .ok_or(FatRoIoError::Block("seek-end overflow"))?;
                u64::try_from(t).map_err(|_| FatRoIoError::Block("seek-end negative"))?
            }
            FatSeekFrom::Current(x) => {
                let signed =
                    i64::try_from(self.position).map_err(|_| FatRoIoError::Block("pos > i64"))?;
                let t = signed
                    .checked_add(x)
                    .ok_or(FatRoIoError::Block("seek-cur overflow"))?;
                u64::try_from(t).map_err(|_| FatRoIoError::Block("seek-cur negative"))?
            }
        };
        // Allow seeking past EOF (std::io::Seek semantics); a later read
        // returns Ok(0).
        self.position = new;
        Ok(new)
    }
}

/// The same windows as a byte source, for a reader that isn't fatfs
/// (lamexfat): Every driver that reads a cluster at a time pays one firmware
/// call for each. A type of its own, so the adapter doesn't answer to both
/// traits' `read` and `seek`.
#[cfg_attr(
    not(feature = "exfat"),
    expect(
        dead_code,
        reason = "lamexfat is its only reader, and this build is without it"
    )
)]
pub(crate) struct WindowedSource<S: BlockSource>(WindowedFatAdapter<SourceBlocks<S>>);

#[cfg_attr(
    not(feature = "exfat"),
    expect(
        dead_code,
        reason = "lamexfat is its only reader, and this build is without it"
    )
)]
impl<S: BlockSource> WindowedSource<S> {
    pub(crate) fn new(source: S) -> Self {
        Self(WindowedFatAdapter::over(source))
    }
}

impl embedded_io::Error for FatRoIoError {
    fn kind(&self) -> embedded_io::ErrorKind {
        embedded_io::ErrorKind::Other
    }
}

impl<S: BlockSource> embedded_io::ErrorType for WindowedSource<S> {
    type Error = FatRoIoError;
}

impl<S: BlockSource> EioRead for WindowedSource<S> {
    fn read(&mut self, dst: &mut [u8]) -> Result<usize, FatRoIoError> {
        FatRead::read(&mut self.0, dst)
    }
}

impl<S: BlockSource> EioSeek for WindowedSource<S> {
    fn seek(&mut self, pos: EioSeekFrom) -> Result<u64, FatRoIoError> {
        FatSeek::seek(
            &mut self.0,
            match pos {
                EioSeekFrom::Start(x) => FatSeekFrom::Start(x),
                EioSeekFrom::End(x) => FatSeekFrom::End(x),
                EioSeekFrom::Current(x) => FatSeekFrom::Current(x),
            },
        )
    }
}

impl<S: BlockSource> BlockSource for WindowedSource<S> {
    fn byte_len(&self) -> u64 {
        self.0.media_len
    }
}

impl<S: BlockSource> WindowedFatAdapter<SourceBlocks<S>> {
    /// Windows over a byte source.
    pub(crate) fn over(source: S) -> Self {
        let len = source.byte_len();
        Self::new(SourceBlocks(source), SOURCE_BLOCK, len)
    }
}

// ---------------------------------------------------------------------------
// Error translation
// ---------------------------------------------------------------------------

/// Map a `fatfs::Error<FatRoIoError>` into LamBoot's `FsError`. fatfs `Error`
/// is `#[non_exhaustive]`, hence the catch-all arm.
fn translate_fatfs_error(e: FatError<FatRoIoError>) -> FsError {
    match e {
        FatError::NotFound => FsError::NotFound,
        FatError::Io(inner) => FsError::BackendOther(Box::new(inner)),
        FatError::CorruptedFileSystem => FsError::Corrupt("fatfs: corrupted volume"),
        FatError::UnexpectedEof => FsError::Corrupt("fatfs: unexpected eof"),
        FatError::InvalidInput => FsError::InvalidPath("fatfs: invalid input"),
        FatError::AlreadyExists => FsError::Unsupported("fatfs: already exists"),
        FatError::DirectoryIsNotEmpty => FsError::Unsupported("fatfs: directory not empty"),
        FatError::NotEnoughSpace => FsError::Unsupported("fatfs: not enough space"),
        FatError::WriteZero => FsError::Unsupported("fatfs: write zero"),
        FatError::InvalidFileNameLength => FsError::InvalidPath("fatfs: invalid name length"),
        FatError::UnsupportedFileNameCharacter => {
            FsError::InvalidPath("fatfs: unsupported name character")
        }
        _ => FsError::Corrupt("fatfs: unexpected error variant"),
    }
}
