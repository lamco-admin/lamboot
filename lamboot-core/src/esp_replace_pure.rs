//! Layer: 2 (pure)
//!
//! Replace a file on the ESP so that a power cut at any step leaves a whole old
//! version or a whole new one.
//!
//! FAT has no journal, and the UEFI file protocol can't rename over an existing
//! name. So the new content goes to `<name>.tmp`, is flushed, and is renamed to
//! `<name>.new`, which from then on marks a complete file. Only then is the old
//! file deleted and `<name>.new` renamed into its place. A cut between those two
//! leaves `<name>.new` alone, and the next replace puts it back first. A `.tmp`
//! file is never trusted.
//!
//! U-Boot before 2025.07 refuses every rename. There the old file is deleted and
//! the new one written in its place, and a cut in between can lose both. Only
//! reports and logs are replaced this way, so that beats never writing them.
//!
//! The steps are behind a trait so the host tests can stop after each one.

use alloc::format;

/// The file operations a replace needs. Paths are whole; `rename` stays in the
/// same directory and fails if the target exists, as `SetInfo` does.
pub(crate) trait ReplaceOps {
    type Error;
    fn exists(&mut self, path: &str) -> bool;
    /// Create `path`, which doesn't exist, write all of `data` and flush it.
    fn write_new(&mut self, path: &str, data: &[u8]) -> Result<(), Self::Error>;
    fn delete(&mut self, path: &str) -> Result<(), Self::Error>;
    fn rename(&mut self, from: &str, to: &str) -> Result<(), Self::Error>;
}

/// Finish a replace that was cut after the old file was deleted.
pub(crate) fn recover_replace<D: ReplaceOps>(dir: &mut D, path: &str) -> Result<(), D::Error> {
    let ready = format!("{path}.new");
    if !dir.exists(path) && dir.exists(&ready) {
        dir.rename(&ready, path)?;
    }
    Ok(())
}

/// Give `path` the content `data`. On an error (a full or read-only volume, say)
/// the previous content is still there, under `path` or under `<path>.new`,
/// unless the firmware can't rename.
pub(crate) fn replace_file<D: ReplaceOps>(
    dir: &mut D,
    path: &str,
    data: &[u8],
) -> Result<(), D::Error> {
    let staged = format!("{path}.tmp");
    let ready = format!("{path}.new");
    recover_replace(dir, path)?;
    for leftover in [&staged, &ready] {
        if dir.exists(leftover) {
            dir.delete(leftover)?;
        }
    }
    if let Err(e) = dir.write_new(&staged, data) {
        // Best effort: it only takes up space, and the next replace removes it.
        let _ = dir.delete(&staged);
        return Err(e);
    }
    if dir.rename(&staged, &ready).is_err() {
        return replace_without_rename(dir, path, &staged, data);
    }
    if dir.exists(path) {
        dir.delete(path)?;
    }
    dir.rename(&ready, path)
}

/// `staged` was written whole, so `data` fits once `staged` is gone.
fn replace_without_rename<D: ReplaceOps>(
    dir: &mut D,
    path: &str,
    staged: &str,
    data: &[u8],
) -> Result<(), D::Error> {
    dir.delete(staged)?;
    if dir.exists(path) {
        dir.delete(path)?;
    }
    dir.write_new(path, data)
}
