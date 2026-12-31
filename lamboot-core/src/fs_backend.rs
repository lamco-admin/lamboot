//! Layer: 2 — Storage & Filesystems.
//!
//! Layer 2 — Filesystem abstraction.
//!
//! Defines the `FsBackend` trait that every filesystem backend in LamBoot
//! implements, plus the `FsError` enum and `FsStream` trait. The pure
//! value types (`Path`, `PathBuf`, `Uuid`, `Metadata`, `FileKind`,
//! `DirEntry`, `PathError`) live in `fs_types.rs` and are re-exported
//! from here.
//!
//! Backends are read-only by design — writes go through
//! `fs_writer::EspWriter` and are FAT-ESP-only by construction. See
//! `docs/specs/SPEC-FS-BACKEND-TRAIT.md` for the full rationale.
//!
//! Layering rules:
//!   * A backend MAY call Layer-1 UEFI protocols (`SimpleFileSystem`,
//!     `BlockIO`, `DiskIo`).
//!   * A backend MUST NOT call Layer-3 parsers (`bls`, `uki`, PE loader)
//!     or Layer-4 policy.
//!   * A backend MUST NOT emit trust-log events — callers do, with full
//!     context.

#![expect(
    dead_code,
    reason = "SDS-1 lays Layer-2 infrastructure — several items (FsStream, \
              FsError variants, optional trait methods) are deliberately \
              API-ready and consumed by SDS-2 (ext4 backend), SDS-3 (native \
              PE loader streaming), and SDS-7 (lamboot-migrate). Keeping the \
              contract locked means those SDSes land as in-place implementations \
              rather than breaking API additions."
)]

use alloc::{boxed::Box, vec::Vec};
use core::fmt;

use crate::btrfs_root_pure::Subvolume;
pub(crate) use crate::fs_types::{
    BackendTag, DirEntry, FileKind, Metadata, Path, PathBuf, PathError, Uuid,
};

// ---------------------------------------------------------------------------
// Read-contract chokepoint (the FsBackend hardening boundary)
// ---------------------------------------------------------------------------

/// Validate a metadata-reported file size for a full-file read allocation.
///
/// The single chokepoint every backend `read()` uses before `vec![0u8; n]`, so
/// a hostile inode/dir-entry size field can never drive an unbounded up-front
/// allocation (a denial-of-boot) and a 32-bit build fails loudly instead of
/// truncating an `as usize` cast. The cap value (`MAX_BOOT_FILE_BYTES`) and the
/// bounds math live in `read_limit_pure` so they are host-tested; this wrapper
/// only maps the pure `TooLarge` into the backend's `FsError::FileTooLarge`.
/// New backends inherit the contract by calling this rather than allocating
/// from a raw size field — see `docs/specs/SPEC-FS-BACKEND-TRAIT.md`.
pub(crate) fn checked_full_read_len(size: u64) -> Result<usize, FsError> {
    crate::read_limit_pure::checked_read_len(size).map_err(|e| FsError::FileTooLarge {
        size: e.size,
        max: e.max,
    })
}

// ---------------------------------------------------------------------------
// FsError
// ---------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) enum FsError {
    NotFound,
    PermissionDenied,
    IsDirectory,
    NotDirectory,
    InvalidPath(&'static str),
    Unsupported(&'static str),
    UnsupportedFeature {
        feature: &'static str,
        backend: BackendTag,
    },
    Corrupt(&'static str),
    /// Block-level integrity verification failed — the lamfold "shepherd" (a
    /// Merkle / fs-verity check) refused a block. Deliberately distinct from
    /// `Corrupt`: a verification refusal is a loud security status, never folded
    /// into a generic parse error. SPEC-LAMFOLD-INTEGRATION §3.
    IntegrityFailed(&'static str),
    /// A metadata-reported file size exceeded the read cap
    /// (`read_limit_pure::MAX_BOOT_FILE_BYTES`) or did not fit `usize`. Rejected
    /// before allocation so a hostile size field cannot trigger an OOM-abort
    /// denial-of-boot.
    FileTooLarge {
        size: u64,
        max: u64,
    },
    Io {
        source: uefi::Error,
    },
    /// Backend-specific fallback — used only when an adapter genuinely
    /// cannot classify the underlying error.
    BackendOther(Box<dyn core::error::Error + Send + Sync>),
}

impl FsError {
    /// Short stable string for trust-log `status` field and log emission.
    pub(crate) fn as_log_token(&self) -> &'static str {
        match self {
            FsError::NotFound => "not_found",
            FsError::PermissionDenied => "permission_denied",
            FsError::IsDirectory => "is_directory",
            FsError::NotDirectory => "not_directory",
            FsError::InvalidPath(_) => "invalid_path",
            FsError::Unsupported(_) => "unsupported",
            FsError::UnsupportedFeature { .. } => "unsupported_feature",
            FsError::Corrupt(_) => "fs_corrupt",
            FsError::IntegrityFailed(_) => "integrity_failed",
            FsError::FileTooLarge { .. } => "file_too_large",
            FsError::Io { .. } => "io_error",
            FsError::BackendOther(_) => "backend_other",
        }
    }

    /// The `reason=` code for an LV that failed to open. An `Unsupported`
    /// error gets the code for its message (see `lv_open_reason_pure`); every
    /// other class repeats its `as_log_token`, so the key is always present
    /// and a reader never has to special-case a missing one.
    pub(crate) fn as_lv_open_reason(&self) -> &'static str {
        match self {
            FsError::Unsupported(message) => {
                crate::lv_open_reason_pure::unsupported_reason(message)
            }
            other => other.as_log_token(),
        }
    }

    /// True iff this error should be treated as "file absent" rather than
    /// an I/O failure — used by callers that probe for optional files.
    pub(crate) fn is_not_found(&self) -> bool {
        matches!(self, FsError::NotFound)
    }

    /// Best-matching UEFI `Status` for call sites that still return
    /// `uefi::Result<T>`. Used by `From<FsError> for uefi::Error` and by
    /// explicit error-mapping call sites.
    pub(crate) fn to_uefi_status(&self) -> uefi::Status {
        use uefi::Status;
        match self {
            FsError::NotFound => Status::NOT_FOUND,
            FsError::PermissionDenied => Status::ACCESS_DENIED,
            FsError::IsDirectory | FsError::NotDirectory | FsError::InvalidPath(_) => {
                Status::INVALID_PARAMETER
            }
            FsError::Unsupported(_) | FsError::UnsupportedFeature { .. } => Status::UNSUPPORTED,
            FsError::Corrupt(_) => Status::VOLUME_CORRUPTED,
            FsError::IntegrityFailed(_) => Status::SECURITY_VIOLATION,
            FsError::FileTooLarge { .. } => Status::OUT_OF_RESOURCES,
            FsError::Io { source } => source.status(),
            FsError::BackendOther(_) => Status::DEVICE_ERROR,
        }
    }
}

impl fmt::Display for FsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FsError::NotFound => f.write_str("not found"),
            FsError::PermissionDenied => f.write_str("permission denied"),
            FsError::IsDirectory => f.write_str("is a directory"),
            FsError::NotDirectory => f.write_str("not a directory"),
            FsError::InvalidPath(reason) => write!(f, "invalid path: {reason}"),
            FsError::Unsupported(what) => write!(f, "unsupported: {what}"),
            FsError::UnsupportedFeature { feature, backend } => {
                write!(f, "unsupported feature {feature} on backend {backend}")
            }
            FsError::Corrupt(what) => write!(f, "filesystem corrupt: {what}"),
            FsError::IntegrityFailed(what) => write!(f, "integrity verification failed: {what}"),
            FsError::FileTooLarge { size, max } => {
                write!(f, "file too large: {size} bytes exceeds cap {max}")
            }
            FsError::Io { source } => write!(f, "I/O error: {source}"),
            FsError::BackendOther(err) => write!(f, "backend error: {err}"),
        }
    }
}

impl core::error::Error for FsError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            FsError::BackendOther(err) => Some(err.as_ref()),
            _ => None,
        }
    }
}

impl From<uefi::Error> for FsError {
    fn from(source: uefi::Error) -> Self {
        FsError::Io { source }
    }
}

impl From<PathError> for FsError {
    fn from(err: PathError) -> Self {
        match err {
            PathError::Empty => FsError::InvalidPath("empty"),
            PathError::NotAbsolute => FsError::InvalidPath("not absolute"),
            PathError::AboveRoot => FsError::InvalidPath("above root"),
            PathError::Nul => FsError::InvalidPath("nul byte"),
        }
    }
}

impl From<FsError> for uefi::Error {
    fn from(err: FsError) -> Self {
        uefi::Error::from(err.to_uefi_status())
    }
}

// ---------------------------------------------------------------------------
// FsBackend trait
// ---------------------------------------------------------------------------

/// The single trait every filesystem backend implements.
///
/// All methods take `&mut self` because backends may mutate caches, file
/// handles, or superblock state across calls. Methods never panic on
/// normal error paths — they return `FsError`.
///
/// Object-safe: no generics on any method, no `Self: Sized` bounds.
pub(crate) trait FsBackend {
    // -- identity --
    fn tag(&self) -> BackendTag;
    fn uuid(&self) -> Option<Uuid>;
    fn label(&self) -> Option<&str>;

    // -- read surface --
    fn read(&mut self, path: &Path) -> Result<Vec<u8>, FsError>;
    fn read_at(&mut self, path: &Path, offset: u64, len: usize) -> Result<Vec<u8>, FsError>;
    fn exists(&mut self, path: &Path) -> Result<bool, FsError>;
    fn metadata(&mut self, path: &Path) -> Result<Metadata, FsError>;
    fn read_dir(&mut self, path: &Path) -> Result<Vec<DirEntry>, FsError>;

    // -- capabilities --
    fn supports_streaming(&self) -> bool {
        false
    }

    /// The btrfs subvolume this backend reads, `None` on other filesystems.
    fn subvolume_id(&self) -> Option<u64> {
        None
    }

    /// Another backend over the same volume, rooted at `subvolume` as a mount
    /// of it would be. `None` when there is no such subvolume.
    #[expect(unused_variables, reason = "default impl; only btrfs has subvolumes")]
    fn open_subvolume(&mut self, subvolume: &Subvolume) -> Option<Box<dyn FsBackend>> {
        None
    }
    #[expect(
        unused_variables,
        reason = "default impl; backends that support streaming override"
    )]
    fn open_stream(&mut self, path: &Path) -> Result<Box<dyn FsStream>, FsError> {
        Err(FsError::Unsupported("open_stream"))
    }

    /// FAT-only: return a mutable reference to the cached
    /// `SimpleFileSystem` open held by this backend. Default is `None`
    /// — only `FatBackend` returns Some. Used by `EspWriter` to share
    /// a single SFS open across the whole boot path, avoiding the
    /// firmware FAT-driver hang that triggers after ~14 cumulative
    /// SFS exclusive opens on real Proxmox hosts.
    fn fat_sfs_mut(&mut self) -> Option<&mut uefi::proto::media::fs::SimpleFileSystem> {
        None
    }
}

/// Streaming read handle returned by `FsBackend::open_stream` on backends
/// that support it. Lets the PE loader (SDS-3) read multi-megabyte images
/// without buffering the whole file in RAM before validation.
pub(crate) trait FsStream {
    /// Total byte length of the stream, or `None` if unknown.
    fn len(&self) -> Option<u64>;

    /// Fill `buf` starting at the current position; advance position by
    /// the number of bytes actually read. Returns `Ok(0)` at EOF.
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, FsError>;

    /// Seek to absolute byte offset. Backends that cannot seek backward
    /// return `FsError::Unsupported("seek_backward")`.
    fn seek(&mut self, offset: u64) -> Result<(), FsError>;
}
