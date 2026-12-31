//! Layer: 2 — Storage & Filesystems.
//!
//! FAT adapter for `FsBackend`.
//!
//! Wraps UEFI's `SimpleFileSystem` + `File` protocols. Preserves v0.8.3
//! behavior exactly — same path resolution, same file-mode semantics —
//! but accessed through the uniform `FsBackend` interface.
//!
//! Design choices (see SPEC-FS-BACKEND-TRAIT §8):
//!   * Per-call protocol re-open. Keeps `FatBackend` free of borrow-lifetime
//!     plumbing at negligible runtime cost (open_protocol_exclusive is ~µs
//!     at boot time, called dozens of times across a whole boot).
//!   * Forward-slash to backslash translation happens at the I/O boundary
//!     only. Callers never see backslashes.
//!   * `supports_streaming() = true` — FAT is the reference streaming
//!     backend for the PE loader in SDS-3.

use alloc::{
    boxed::Box,
    string::{String, ToString},
    vec,
    vec::Vec,
};

use uefi::{
    proto::media::{
        file::{Directory, File as _, FileAttribute, FileInfo, FileMode, RegularFile},
        fs::SimpleFileSystem,
    },
    CString16, Handle, Status,
};

use crate::{
    esp_replace_pure::{replace_file, ReplaceOps},
    fs_backend::{
        BackendTag, DirEntry, FileKind, FsBackend, FsError, FsStream, Metadata, Path, PathBuf, Uuid,
    },
};

/// FAT filesystem backend.
pub(crate) struct FatBackend {
    handle: Handle,
    uuid: Option<Uuid>,
    label: Option<String>,
    /// Persistent `SimpleFileSystem` open. Lazily initialized on first
    /// `sfs_mut()` call and reused for all subsequent reads + writes.
    /// Avoids the per-call exclusive-open pattern that hit the
    /// firmware FAT-driver hang on real Proxmox hosts (ASUS G10AJ:
    /// ~14 cumulative exclusive SFS opens per boot freezes the
    /// driver). `ScopedProtocol` releases on `FatBackend::drop`
    /// (Volume drop = boot handoff or LamBoot exit).
    sfs: Option<uefi::boot::ScopedProtocol<SimpleFileSystem>>,
}

impl FatBackend {
    pub(crate) const TAG: BackendTag = "fat";

    /// Bind a FAT backend to a `SimpleFileSystem` handle. Queries the volume
    /// for label and serial at construction time so later calls don't need
    /// to re-open just to produce identity.
    ///
    /// The return type is `Result` even though the current implementation is
    /// infallible: future probes (volume-label UTF-16 decode, fsinfo serial
    /// extraction) may legitimately fail and must surface that failure
    /// without silently masking it. Callers today should treat `Err` as a
    /// reason to skip the volume.
    #[expect(
        clippy::unnecessary_wraps,
        reason = "fallible signature reserved for upcoming FAT serial + UTF-16 label probes; \
                  keeping it now prevents a breaking signature change when those land"
    )]
    pub(crate) fn new(handle: Handle) -> Result<Self, FsError> {
        let (uuid, label) = probe_identity(handle).unwrap_or((None, None));
        Ok(Self {
            handle,
            uuid,
            label,
            sfs: None,
        })
    }

    /// The underlying UEFI handle — exposed only for the write path
    /// (`fs_writer::EspWriter`), which also needs `SimpleFileSystem`.
    pub(crate) fn handle(&self) -> Handle {
        self.handle
    }

    /// Lazy-init + cache the persistent `SimpleFileSystem` open.
    /// Subsequent calls return the same reference.
    #[expect(
        clippy::expect_used,
        reason = "infallible: Some is set immediately above"
    )]
    fn sfs_mut(&mut self) -> Result<&mut SimpleFileSystem, FsError> {
        if self.sfs.is_none() {
            let sfs = uefi::boot::open_protocol_exclusive::<SimpleFileSystem>(self.handle)?;
            self.sfs = Some(sfs);
        }
        // unwrap is safe: just set Some above
        Ok(self.sfs.as_deref_mut().expect("just set"))
    }

    /// Open the FAT root directory using the cached SFS.
    fn open_root(&mut self) -> Result<uefi::proto::media::file::Directory, FsError> {
        let sfs = self.sfs_mut()?;
        let root = sfs.open_volume()?;
        Ok(root)
    }
}

/// Translate a canonical forward-slash path to a UEFI backslash CString16.
///
/// `/EFI/LamBoot/policy.toml` → `\EFI\LamBoot\policy.toml`
/// `/`                         → `\`
fn to_uefi_path(path: &Path) -> Result<CString16, FsError> {
    let s = path.as_str();
    if s == "/" {
        return CString16::try_from("\\").map_err(|_| FsError::InvalidPath("non-BMP codepoint"));
    }
    let translated: String = s.chars().map(|c| if c == '/' { '\\' } else { c }).collect();
    CString16::try_from(translated.as_str()).map_err(|_| FsError::InvalidPath("non-BMP codepoint"))
}

fn open_file_read(
    root: &mut uefi::proto::media::file::Directory,
    path: &Path,
) -> Result<RegularFile, FsError> {
    let cstr = to_uefi_path(path)?;
    let handle = root.open(&cstr, FileMode::Read, FileAttribute::empty())?;
    handle.into_regular_file().ok_or(FsError::IsDirectory)
}

fn stat_file(
    root: &mut uefi::proto::media::file::Directory,
    path: &Path,
) -> Result<Metadata, FsError> {
    let cstr = to_uefi_path(path)?;
    // Open with Read mode (works for both regular files and directories).
    let handle = root.open(&cstr, FileMode::Read, FileAttribute::empty())?;
    let mut buf = vec![0u8; 512];
    // Directory and RegularFile both have get_info via the File trait
    let kind = if handle.is_regular_file()? {
        FileKind::Regular
    } else if handle.is_directory()? {
        FileKind::Directory
    } else {
        FileKind::Other
    };

    // Narrow to a concrete handle type so we can call get_info reliably.
    let (size, read_only) = match kind {
        FileKind::Regular => {
            let mut regular = handle
                .into_regular_file()
                .ok_or(FsError::Corrupt("file kind mismatch after probe"))?;
            let info = regular
                .get_info::<FileInfo>(&mut buf)
                .map_err(|err| FsError::from(err.to_err_without_payload()))?;
            let ro = info.attribute().contains(FileAttribute::READ_ONLY);
            (info.file_size(), ro)
        }
        FileKind::Directory => {
            let mut dir = handle
                .into_directory()
                .ok_or(FsError::Corrupt("file kind mismatch after probe"))?;
            let info = dir
                .get_info::<FileInfo>(&mut buf)
                .map_err(|err| FsError::from(err.to_err_without_payload()))?;
            let ro = info.attribute().contains(FileAttribute::READ_ONLY);
            (0, ro)
        }
        _ => (0, false),
    };

    let mode = match kind {
        FileKind::Directory => 0o755,
        FileKind::Regular if read_only => 0o444,
        FileKind::Regular => 0o644,
        _ => 0o000,
    };

    Ok(Metadata {
        kind,
        size,
        mode,
        read_only,
        source_backend: FatBackend::TAG,
    })
}

fn probe_identity(handle: Handle) -> Option<(Option<Uuid>, Option<String>)> {
    let mut fs = uefi::boot::open_protocol_exclusive::<SimpleFileSystem>(handle).ok()?;
    let mut root = fs.open_volume().ok()?;
    let mut buf = vec![0u8; 512];
    let info = root
        .get_info::<uefi::proto::media::file::FileSystemVolumeLabel>(&mut buf)
        .ok()?;
    let label = info.volume_label().to_string();
    Some((None, if label.is_empty() { None } else { Some(label) }))
}

// ---------------------------------------------------------------------------
// FsBackend impl
// ---------------------------------------------------------------------------

impl FsBackend for FatBackend {
    fn tag(&self) -> BackendTag {
        FatBackend::TAG
    }

    fn uuid(&self) -> Option<Uuid> {
        self.uuid
    }

    fn label(&self) -> Option<&str> {
        self.label.as_deref()
    }

    fn fat_sfs_mut(&mut self) -> Option<&mut SimpleFileSystem> {
        // Initialize the cache via the same path open_root takes —
        // first-call opens exclusively; subsequent calls reuse.
        self.sfs_mut().ok()
    }

    fn read(&mut self, path: &Path) -> Result<Vec<u8>, FsError> {
        let mut root = self.open_root()?;
        let mut file = open_file_read(&mut root, path)?;
        let mut info_buf = vec![0u8; 512];
        let info = file
            .get_info::<FileInfo>(&mut info_buf)
            .map_err(|err| FsError::from(err.to_err_without_payload()))?;
        // Clamp the allocation to the read-contract cap. file_size() is the
        // firmware-reported FAT directory-entry size (attacker-controlled on a
        // probed volume); checked_full_read_len also rejects a >usize::MAX size
        // loudly rather than truncating via `as usize` on a 32-bit build.
        let size = crate::fs_backend::checked_full_read_len(info.file_size())?;
        let mut out = vec![0u8; size];
        let got = file.read(&mut out)?;
        out.truncate(got);
        Ok(out)
    }

    fn read_at(&mut self, path: &Path, offset: u64, len: usize) -> Result<Vec<u8>, FsError> {
        let mut root = self.open_root()?;
        let mut file = open_file_read(&mut root, path)?;
        file.set_position(offset)?;
        let mut out = vec![0u8; len];
        let got = file.read(&mut out)?;
        out.truncate(got);
        Ok(out)
    }

    fn exists(&mut self, path: &Path) -> Result<bool, FsError> {
        let mut root = self.open_root()?;
        let cstr = to_uefi_path(path)?;
        match root.open(&cstr, FileMode::Read, FileAttribute::empty()) {
            Ok(_) => Ok(true),
            Err(err) if err.status() == Status::NOT_FOUND => Ok(false),
            Err(err) => Err(FsError::from(err)),
        }
    }

    fn metadata(&mut self, path: &Path) -> Result<Metadata, FsError> {
        let mut root = self.open_root()?;
        stat_file(&mut root, path)
    }

    fn read_dir(&mut self, path: &Path) -> Result<Vec<DirEntry>, FsError> {
        let mut root = self.open_root()?;
        let cstr = to_uefi_path(path)?;

        let handle = root.open(&cstr, FileMode::Read, FileAttribute::DIRECTORY)?;
        let mut dir = handle.into_directory().ok_or(FsError::NotDirectory)?;

        let mut entries = Vec::new();
        let mut buf = vec![0u8; 1024];
        loop {
            let info = match dir.read_entry(&mut buf) {
                Ok(Some(info)) => info,
                Ok(None) => break,
                Err(err) => return Err(FsError::from(err.to_err_without_payload())),
            };
            let name = info.file_name().to_string();
            if name == "." || name == ".." {
                continue;
            }
            let kind = if info.attribute().contains(FileAttribute::DIRECTORY) {
                FileKind::Directory
            } else {
                FileKind::Regular
            };
            entries.push(DirEntry {
                name,
                kind,
                size: info.file_size(),
            });
        }
        Ok(entries)
    }

    fn supports_streaming(&self) -> bool {
        true
    }

    fn open_stream(&mut self, path: &Path) -> Result<Box<dyn FsStream>, FsError> {
        let mut root = self.open_root()?;
        let mut file = open_file_read(&mut root, path)?;
        let mut info_buf = vec![0u8; 512];
        let len = file
            .get_info::<FileInfo>(&mut info_buf)
            .map(|i| i.file_size())
            .ok();
        Ok(Box::new(FatStream {
            file,
            len,
            position: 0,
        }))
    }
}

// ---------------------------------------------------------------------------
// FatStream
// ---------------------------------------------------------------------------

pub(crate) struct FatStream {
    file: RegularFile,
    len: Option<u64>,
    position: u64,
}

impl FsStream for FatStream {
    fn len(&self) -> Option<u64> {
        self.len
    }

    fn read(&mut self, buf: &mut [u8]) -> Result<usize, FsError> {
        let got = self.file.read(buf)?;
        self.position += got as u64;
        Ok(got)
    }

    fn seek(&mut self, offset: u64) -> Result<(), FsError> {
        self.file.set_position(offset)?;
        self.position = offset;
        Ok(())
    }
}

/// Rename a regular file inside its directory with `SetInfo`, the way
/// systemd-boot bumps a boot counter. Nothing is copied, so a 90 MB UKI costs
/// one directory update, and a crash leaves the file under exactly one name.
/// A file with the read-only attribute is refused: systemd-boot reads that
/// attribute as an operator's "don't count this entry".
pub(crate) fn fat_rename_in_place(
    sfs: &mut SimpleFileSystem,
    dir_path: &Path,
    old_name: &str,
    new_name: &str,
) -> Result<(), FsError> {
    let old_full = dir_path.join(old_name)?;
    let old_cstr = to_uefi_path(old_full.as_path())?;

    let mut root = sfs.open_volume()?;
    let handle = root.open(&old_cstr, FileMode::ReadWrite, FileAttribute::empty())?;
    let mut file = handle.into_regular_file().ok_or(FsError::IsDirectory)?;
    set_file_name(&mut file, new_name)
}

fn set_file_name(file: &mut RegularFile, new_name: &str) -> Result<(), FsError> {
    let new_cstr = CString16::try_from(new_name)
        .map_err(|_| FsError::InvalidPath("non-BMP codepoint in the new name"))?;
    let mut old_buf = vec![0u8; 1024];
    let old_info = file
        .get_info::<FileInfo>(&mut old_buf)
        .map_err(|err| FsError::from(err.to_err_without_payload()))?;
    if old_info.attribute().contains(FileAttribute::READ_ONLY) {
        return Err(FsError::PermissionDenied);
    }

    let mut new_buf = vec![0u8; 1024];
    let new_info = FileInfo::new(
        &mut new_buf,
        old_info.file_size(),
        old_info.physical_size(),
        *old_info.create_time(),
        *old_info.last_access_time(),
        *old_info.modification_time(),
        old_info.attribute(),
        &new_cstr,
    )
    .map_err(|_| FsError::InvalidPath("new name too long"))?;
    file.set_info(new_info)?;
    file.flush()?;
    Ok(())
}

/// Give `path` the content `data` without a moment where a power cut loses both
/// the old and the new version: See `esp_replace_pure`.
pub(crate) fn fat_write(
    sfs: &mut SimpleFileSystem,
    path: &Path,
    data: &[u8],
) -> Result<(), FsError> {
    let mut steps = FatReplaceSteps {
        root: sfs.open_volume()?,
    };
    replace_file(&mut steps, path.as_str(), data)
}

/// The UEFI file protocol's side of `replace_file`.
struct FatReplaceSteps {
    root: Directory,
}

impl FatReplaceSteps {
    fn open(&mut self, path: &str, mode: FileMode) -> Result<RegularFile, FsError> {
        let path = PathBuf::from_str(path)?;
        let cstr = to_uefi_path(path.as_path())?;
        let handle = self.root.open(&cstr, mode, FileAttribute::empty())?;
        handle.into_regular_file().ok_or(FsError::IsDirectory)
    }
}

impl ReplaceOps for FatReplaceSteps {
    type Error = FsError;

    fn exists(&mut self, path: &str) -> bool {
        self.open(path, FileMode::Read).is_ok()
    }

    fn write_new(&mut self, path: &str, data: &[u8]) -> Result<(), FsError> {
        let mut file = self.open(path, FileMode::CreateReadWrite)?;
        file.write(data)
            .map_err(|err| FsError::from(err.to_err_without_payload()))?;
        // A full volume can first show here.
        file.flush()?;
        Ok(())
    }

    fn delete(&mut self, path: &str) -> Result<(), FsError> {
        // A delete the firmware refuses comes back as a warning status.
        self.open(path, FileMode::ReadWrite)?
            .delete()
            .map_err(|err| FsError::Io { source: err })
    }

    fn rename(&mut self, from: &str, to: &str) -> Result<(), FsError> {
        let (_, name) = to
            .rsplit_once('/')
            .ok_or(FsError::InvalidPath("a path without a directory"))?;
        let mut file = self.open(from, FileMode::ReadWrite)?;
        set_file_name(&mut file, name)
    }
}

/// End a line that a cut left open at the end of a log, so the next append
/// doesn't run into it. A missing or empty file needs nothing.
pub(crate) fn fat_end_torn_line(sfs: &mut SimpleFileSystem, path: &Path) -> Result<(), FsError> {
    let mut root = sfs.open_volume()?;
    let cstr = to_uefi_path(path)?;
    let Ok(handle) = root.open(&cstr, FileMode::ReadWrite, FileAttribute::empty()) else {
        return Ok(());
    };
    let mut file = handle.into_regular_file().ok_or(FsError::IsDirectory)?;
    file.set_position(u64::MAX)?;
    let size = file.get_position()?;
    if size == 0 {
        return Ok(());
    }
    file.set_position(size - 1)?;
    let mut last = [0u8; 1];
    if file.read(&mut last)? == 1 && last[0] != b'\n' {
        file.set_position(u64::MAX)?;
        file.write(b"\n")
            .map_err(|err| FsError::from(err.to_err_without_payload()))?;
    }
    Ok(())
}
/// Write `data` at the end of the file and nothing else, creating the file if
/// it's missing. `SetPosition(u64::MAX)` is the specification's "seek to end";
/// reading the size from `FileInfo` first went wrong on some OVMF builds.
///
/// Rewriting a whole log for each line also hung one firmware's FAT driver (an
/// ASUS G10AJ, at the 14th rewrite of a boot), besides risking the whole log at
/// every power cut.
pub(crate) fn fat_true_append(
    sfs: &mut SimpleFileSystem,
    path: &Path,
    data: &[u8],
) -> Result<(), FsError> {
    let mut root = sfs.open_volume()?;
    let cstr = to_uefi_path(path)?;

    // Open in CreateReadWrite so the file is created if missing —
    // matches the existing fat_write contract.
    let h = root.open(&cstr, FileMode::CreateReadWrite, FileAttribute::empty())?;
    let mut regular = h.into_regular_file().ok_or(FsError::IsDirectory)?;

    // u64::MAX is the UEFI spec sentinel for "seek to EOF".
    regular
        .set_position(u64::MAX)
        .map_err(|err| FsError::from(err.to_err_without_payload()))?;
    regular
        .write(data)
        .map_err(|err| FsError::from(err.to_err_without_payload()))?;
    Ok(())
}

pub(crate) fn fat_ensure_dir(sfs: &mut SimpleFileSystem, path: &Path) -> Result<(), FsError> {
    let mut root = sfs.open_volume()?;
    let cstr = to_uefi_path(path)?;
    let h = root.open(&cstr, FileMode::CreateReadWrite, FileAttribute::DIRECTORY)?;
    drop(h);
    Ok(())
}

/// FAT delete — used by `EspWriter::delete` for explicit file removal
/// (e.g. by SDS-7 `lamboot-migrate` when overwriting prior migration state).
pub(crate) fn fat_delete(sfs: &mut SimpleFileSystem, path: &Path) -> Result<(), FsError> {
    let mut root = sfs.open_volume()?;
    let cstr = to_uefi_path(path)?;
    let h = root.open(&cstr, FileMode::ReadWrite, FileAttribute::empty())?;
    match h.into_regular_file() {
        Some(reg) => reg.delete().map_err(|_| FsError::Io {
            source: uefi::Error::from(Status::DEVICE_ERROR),
        }),
        None => Err(FsError::IsDirectory),
    }
}
