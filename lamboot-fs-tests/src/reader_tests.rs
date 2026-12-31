//! LamBoot-side tests for the filesystem readers.
//!
//! The reader crates test their own parsing. These test what LamBoot adds on top
//! and runs at boot: the `FsBackend` wrapper, its error mapping, and reads over
//! the `BlockSource` seam. Each image in `fixtures/readers/` is built by
//! `regenerate.sh` from one source tree, and `MANIFEST.tsv` is taken from that
//! tree, not from any reader, so a reader that misreads a file can't also write
//! the expectation it is checked against.

use alloc::{boxed::Box, collections::BTreeMap, string::String, vec::Vec};
use std::{
    fs,
    path::{Path as StdPath, PathBuf as StdPathBuf},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, Mutex,
    },
};

use embedded_io::{ErrorKind, ErrorType, Read as EioRead, Seek as EioSeek, SeekFrom};
use sha2::{Digest, Sha256};

use crate::{
    block_source::BlockSource,
    fs_backend::{FsBackend, FsError},
    fs_types::{BackendTag, FileKind, Path},
};

// --- an in-memory source ----------------------------------------------------

const CHUNK: usize = 1 << 16;

type Chunks = Arc<Vec<Option<Box<[u8]>>>>;

/// A volume held in memory, read the way `BlockIoSource` reads a partition.
/// Zero chunks aren't stored: the XFS images are 320 MiB raw and nearly all zero,
/// and every test would otherwise hold its own copy.
struct MemSource {
    chunks: Chunks,
    len: u64,
    pos: u64,
    /// How many `read` calls this source (and every clone of its handle) served.
    reads: Arc<AtomicUsize>,
}

impl MemSource {
    fn new(data: Vec<u8>) -> Self {
        let len = data.len() as u64;
        let chunks = data.chunks(CHUNK).map(Self::keep).collect();
        Self {
            chunks: Arc::new(chunks),
            len,
            pos: 0,
            reads: Arc::default(),
        }
    }

    fn padded_with_zeros(mut self, extra: u64) -> Self {
        self.len += extra;
        self
    }

    fn keep(chunk: &[u8]) -> Option<Box<[u8]>> {
        chunk
            .iter()
            .any(|&b| b != 0)
            .then(|| chunk.to_vec().into_boxed_slice())
    }

    /// Decompresses a fixture a chunk at a time, so the raw image never exists
    /// whole. Each image is decoded once per test run and shared, since four
    /// tests read most of them.
    fn from_zstd(name: &str) -> Self {
        Self::from_zstd_file(&fixture_path(name))
    }

    /// The same, for an image that isn't in this crate's `fixtures/`.
    fn from_zstd_file(path: &StdPath) -> Self {
        static DECODED: Mutex<BTreeMap<String, (Chunks, u64)>> = Mutex::new(BTreeMap::new());
        let mut decoded = DECODED.lock().unwrap_or_else(|e| e.into_inner());
        let (chunks, len) = decoded
            .entry(path.display().to_string())
            .or_insert_with(|| Self::decode(path))
            .clone();
        Self {
            chunks,
            len,
            pos: 0,
            reads: Arc::default(),
        }
    }

    fn decode(path: &StdPath) -> (Chunks, u64) {
        let name = path.display();
        let file = fs::File::open(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
        let mut decoder = zstd::stream::Decoder::new(file).expect("fixture is zstd");
        let (mut chunks, mut len) = (Vec::new(), 0u64);
        let mut buf = alloc::vec![0u8; CHUNK];
        loop {
            let mut filled = 0;
            while filled < CHUNK {
                match std::io::Read::read(&mut decoder, &mut buf[filled..]) {
                    Ok(0) => break,
                    Ok(n) => filled += n,
                    Err(e) => panic!("{name}: {e}"),
                }
            }
            if filled == 0 {
                break;
            }
            chunks.push(Self::keep(&buf[..filled]));
            len += filled as u64;
            if filled < CHUNK {
                break;
            }
        }
        (Arc::new(chunks), len)
    }
}

impl ErrorType for MemSource {
    type Error = ErrorKind;
}

impl EioRead for MemSource {
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, ErrorKind> {
        self.reads.fetch_add(1, Ordering::Relaxed);
        let want = u64::try_from(buf.len()).map_err(|_| ErrorKind::InvalidInput)?;
        let n = self.len.saturating_sub(self.pos).min(want) as usize;
        let mut done = 0;
        while done < n {
            let at = self.pos as usize + done;
            let (index, within) = (at / CHUNK, at % CHUNK);
            let take = (CHUNK - within).min(n - done);
            // Past the stored chunks, or past a short last chunk, is zeros: that
            // is what a source padded beyond its image reads as.
            match self.chunks.get(index).and_then(Option::as_ref) {
                Some(chunk) => {
                    let have = chunk.len().saturating_sub(within).min(take);
                    buf[done..done + have].copy_from_slice(&chunk[within..within + have]);
                    buf[done + have..done + take].fill(0);
                }
                None => buf[done..done + take].fill(0),
            }
            done += take;
        }
        self.pos += n as u64;
        Ok(n)
    }
}

impl EioSeek for MemSource {
    fn seek(&mut self, pos: SeekFrom) -> Result<u64, ErrorKind> {
        let target = match pos {
            SeekFrom::Start(n) => i128::from(n),
            SeekFrom::End(n) => i128::from(self.byte_len()) + i128::from(n),
            SeekFrom::Current(n) => i128::from(self.pos) + i128::from(n),
        };
        self.pos = u64::try_from(target).map_err(|_| ErrorKind::InvalidInput)?;
        Ok(self.pos)
    }
}

impl BlockSource for MemSource {
    fn byte_len(&self) -> u64 {
        self.len
    }
}

// --- fixtures and the manifest ----------------------------------------------

fn fixture_path(name: &str) -> StdPathBuf {
    let root = StdPathBuf::from(env!("CARGO_MANIFEST_DIR")).join("fixtures");
    // The ext4 disk the other host tests use sits in its own directory.
    match name.strip_prefix("ext4/") {
        Some(disk) => root.join("ext4").join(format!("{disk}.bin.zst")),
        None => root.join("readers").join(format!("{name}.img.zst")),
    }
}

fn fixture(name: &str) -> Vec<u8> {
    let path = fixture_path(name);
    let compressed = fs::read(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    zstd::stream::decode_all(compressed.as_slice()).expect("fixture decompresses")
}

#[derive(Debug)]
struct Expected {
    kind: char,
    /// `None` where the manifest has "-": a file's hash covers its whole length.
    size: Option<u64>,
    /// SHA-256 for a file, link target for a symlink.
    detail: String,
}

fn manifest(name: &str) -> BTreeMap<String, Expected> {
    let path = StdPathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("fixtures/readers")
        .join(format!("{name}.tsv"));
    fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("{}: {e}", path.display()))
        .lines()
        .filter(|line| !line.starts_with('#') && !line.is_empty())
        .map(|line| {
            let mut fields = line.split('\t');
            let kind = fields.next().unwrap().chars().next().unwrap();
            let path = fields.next().unwrap().to_string();
            let size = fields.next().unwrap().parse().ok();
            let detail = fields.next().unwrap().to_string();
            (path, Expected { kind, size, detail })
        })
        .collect()
}

fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn path(s: &str) -> crate::fs_types::PathBuf {
    Path::try_from_str(s).unwrap_or_else(|e| panic!("{s}: {e:?}"))
}

// --- mounting, through the dispatcher the boot path uses -----------------------

use crate::fs_backend_lvm_dispatch::{dispatch_fs_over_source, probe_source_superblock, ProbedFs};

fn try_dispatch(image: &str) -> Result<Box<dyn FsBackend>, FsError> {
    dispatch_fs_over_source(MemSource::from_zstd(image), None)
}

fn dispatch(image: &str) -> Box<dyn FsBackend> {
    try_dispatch(image).unwrap_or_else(|e| panic!("mount {image}: {}", e.as_log_token()))
}

fn mount_btrfs(image: &str) -> Box<dyn FsBackend> {
    dispatch(&format!("btrfs-{image}"))
}

// --- what every reader must satisfy -----------------------------------------

/// The whole tree, as (path, kind, size) pairs, by listing from the root.
fn walk(backend: &mut dyn FsBackend) -> BTreeMap<String, (FileKind, u64)> {
    let mut found = BTreeMap::new();
    let mut pending = alloc::vec![String::from("/")];
    while let Some(dir) = pending.pop() {
        let entries = backend
            .read_dir(&path(&dir))
            .unwrap_or_else(|e| panic!("read_dir {dir}: {}", e.as_log_token()));
        for entry in entries {
            let full = if dir == "/" {
                format!("/{}", entry.name)
            } else {
                format!("{dir}/{}", entry.name)
            };
            if entry.kind == FileKind::Directory {
                pending.push(full.clone());
            }
            found.insert(full, (entry.kind, entry.size));
        }
    }
    found
}

fn check_against_manifest(backend: &mut dyn FsBackend, expected_tag: BackendTag, tree: &str) {
    assert_eq!(backend.tag(), expected_tag);
    let expected = manifest(tree);
    let found = walk(backend);

    // The listing has exactly the entries the source tree has.
    let found_paths: Vec<_> = found.keys().collect();
    let expected_paths: Vec<_> = expected.keys().collect();
    assert_eq!(found_paths, expected_paths, "directory tree");

    for (p, want) in &expected {
        let (kind, _) = found[p];
        let want_kind = match want.kind {
            'd' => FileKind::Directory,
            'l' => FileKind::Symlink,
            'o' => FileKind::Other,
            _ => FileKind::Regular,
        };
        assert_eq!(kind, want_kind, "{p}: kind");

        if want.kind == 'f' {
            let bytes = backend
                .read(&path(p))
                .unwrap_or_else(|e| panic!("read {p}: {}", e.as_log_token()));
            if let Some(size) = want.size {
                assert_eq!(bytes.len() as u64, size, "{p}: length");
            }
            assert_eq!(sha256_hex(&bytes), want.detail, "{p}: contents");
            let md = backend.metadata(&path(p)).unwrap();
            assert_eq!(md.size, bytes.len() as u64, "{p}: metadata size");
        }
    }
}

/// Reading a window of a file at odd offsets and lengths returns exactly that
/// window of the contents, and nothing past the end.
fn manifest_files(tree: &str) -> Vec<String> {
    manifest(tree)
        .into_iter()
        .filter(|(_, e)| e.kind == 'f')
        .map(|(p, _)| p)
        .collect()
}

fn check_windowed_reads(backend: &mut dyn FsBackend, tree: &str) {
    check_windowed_reads_of(backend, &manifest_files(tree));
}

fn check_windowed_reads_of(backend: &mut dyn FsBackend, files: &[String]) {
    for p in files {
        let whole = backend.read(&path(p)).unwrap();
        let size = whole.len() as u64;
        if size == 0 {
            continue;
        }
        for offset in [
            0,
            1,
            511,
            4095,
            4096,
            size / 2,
            size.saturating_sub(1),
            size,
        ] {
            for len in [1usize, 7, 4096, 65_537] {
                let got = backend.read_at(&path(p), offset, len).unwrap_or_else(|e| {
                    panic!("read_at {p} @{offset}+{len}: {}", e.as_log_token())
                });
                let start = usize::try_from(offset.min(size)).unwrap();
                let end = (start + len).min(whole.len());
                assert_eq!(got, &whole[start..end], "{p} @{offset}+{len}");
            }
        }
        // Past the end is empty, not an error and not stale bytes.
        assert!(
            backend.read_at(&path(p), size + 10, 16).unwrap().is_empty(),
            "{p}: past the end"
        );
    }
}

/// A symlink is followed by `read`, so the boot path resolves `/boot/vmlinuz`.
fn check_symlinks_resolve(backend: &mut dyn FsBackend, tree: &str, follows_links: bool) {
    let expected = manifest(tree);
    for (link, want) in expected.iter().filter(|(_, e)| e.kind == 'l') {
        let dir = link.rsplit_once('/').map_or("", |(d, _)| d);
        if !follows_links {
            assert!(
                backend.read(&path(link)).is_err(),
                "{link}: this reader doesn't follow links, so reading one must fail"
            );
            continue;
        }
        let target = format!("{dir}/{}", want.detail);
        let Some(file) = expected.get(&target).filter(|e| e.kind == 'f') else {
            // A link to nothing: some images carry one on purpose, to force a
            // symlink target stored in its own extent.
            assert!(
                matches!(backend.read(&path(link)), Err(FsError::NotFound)),
                "{link} -> {target}: a dangling link must read as not found"
            );
            continue;
        };
        let through_link = backend
            .read(&path(link))
            .unwrap_or_else(|e| panic!("read {link}: {}", e.as_log_token()));
        assert_eq!(sha256_hex(&through_link), file.detail, "{link} -> {target}");
    }
}

/// The error each mistake maps to, since the trust log records these tokens.
/// Reads at and past the end of a file give nothing, and an offset near the top
/// of the u64 range is an empty read or an error, never a wrapped offset that
/// returns bytes from the start. Boot code supplies these offsets.
fn check_reads_past_the_end(backend: &mut dyn FsBackend, tree: &str) {
    check_reads_past_the_end_of(backend, &manifest_files(tree));
}

fn check_reads_past_the_end_of(backend: &mut dyn FsBackend, files: &[String]) {
    let Some(file) = files.first() else {
        return;
    };
    let size = backend.read(&path(file)).unwrap().len() as u64;
    assert!(size > 0 || backend.read_at(&path(file), 0, 16).unwrap().is_empty());
    for (offset, len) in [
        (size, 16),
        (size + 1000, 16),
        (size + (1 << 32), 16),
        (u64::MAX - 3, 16),
        (u64::MAX, 1),
        (0, 0),
    ] {
        if let Ok(bytes) = backend.read_at(&path(file), offset, len) {
            assert!(
                bytes.is_empty(),
                "{file} at {offset} for {len}: got {} bytes",
                bytes.len()
            );
        }
    }
}

/// What a reader says when asked to read a directory as a file.
type ReadingADir = fn(&Result<Vec<u8>, FsError>) -> bool;

fn reading_a_dir_is_refused(result: &Result<Vec<u8>, FsError>) -> bool {
    matches!(result, Err(FsError::IsDirectory))
}

fn check_error_mapping(
    backend: &mut dyn FsBackend,
    tree: &str,
    listing_a_file_is: fn(&FsError) -> bool,
    reading_a_dir_is: ReadingADir,
) {
    let expected = manifest(tree);
    let first = |kind| {
        expected
            .iter()
            .find(|(_, e)| e.kind == kind)
            .map(|(p, _)| p.as_str())
    };
    let (dir, file) = (first('d'), first('f').expect("a manifest with a file"));
    assert!(matches!(
        backend.read(&path("/does-not-exist")),
        Err(FsError::NotFound)
    ));
    assert!(matches!(
        backend.metadata(&path("/does-not-exist")),
        Err(FsError::NotFound)
    ));
    assert!(matches!(
        backend.read_dir(&path("/does-not-exist")),
        Err(FsError::NotFound)
    ));
    if let Some(dir) = dir {
        assert!(
            reading_a_dir_is(&backend.read(&path(dir))),
            "reading the directory {dir}"
        );
        assert!(backend.exists(&path(dir)).unwrap());
    }
    assert!(
        backend
            .read_dir(&path(file))
            .is_err_and(|e| listing_a_file_is(&e)),
        "listing a file"
    );
    assert!(!backend.exists(&path("/does-not-exist")).unwrap());
    assert!(backend.exists(&path(file)).unwrap());
}

macro_rules! reader_suite {
    ($name:ident, $mount:expr, $tag:expr, $tree:expr) => {
        reader_suite!($name, $mount, $tag, $tree, FsError::NotDirectory, true);
    };
    ($name:ident, $mount:expr, $tag:expr, $tree:expr, $listing_a_file:pat) => {
        reader_suite!($name, $mount, $tag, $tree, $listing_a_file, true);
    };
    ($name:ident, $mount:expr, $tag:expr, $tree:expr, $listing_a_file:pat, $follows_links:expr) => {
        reader_suite!(
            $name,
            $mount,
            $tag,
            $tree,
            $listing_a_file,
            $follows_links,
            reading_a_dir_is_refused
        );
    };
    ($name:ident, $mount:expr, $tag:expr, $tree:expr, $listing_a_file:pat, $follows_links:expr, $reading_a_dir:expr) => {
        mod $name {
            use super::*;

            fn mounted() -> Box<dyn FsBackend> {
                ($mount)()
            }

            #[test]
            fn tree_and_contents_match_the_source_tree() {
                check_against_manifest(&mut *mounted(), $tag, $tree);
            }

            #[test]
            fn windowed_reads_return_exactly_the_window() {
                check_windowed_reads(&mut *mounted(), $tree);
            }

            #[test]
            fn reads_past_the_end_return_nothing() {
                check_reads_past_the_end(&mut *mounted(), $tree);
            }

            #[test]
            fn symlinks_resolve() {
                check_symlinks_resolve(&mut *mounted(), $tree, $follows_links);
            }

            #[test]
            fn mistakes_map_to_the_expected_errors() {
                check_error_mapping(
                    &mut *mounted(),
                    $tree,
                    |e| matches!(e, $listing_a_file),
                    $reading_a_dir,
                );
            }
        }
    };
}

#[cfg(feature = "media")]
reader_suite!(
    erofs_lz4hc,
    || dispatch("erofs-lz4hc"),
    concat!("lamfold-erofs@", env!("LAMBOOT_DEP_LAMFOLD_EROFS")),
    "tree-full"
);

#[cfg(feature = "media")]
reader_suite!(
    squash_gzip,
    || dispatch("squash-gzip"),
    concat!("lamfold-squash@", env!("LAMBOOT_DEP_LAMFOLD_SQUASH")),
    "tree-full"
);

#[cfg(feature = "media")]
reader_suite!(
    squash_zstd,
    || dispatch("squash-zstd"),
    concat!("lamfold-squash@", env!("LAMBOOT_DEP_LAMFOLD_SQUASH")),
    "tree-full"
);

#[cfg(feature = "media")]
reader_suite!(
    iso9660_rock_ridge,
    || dispatch("iso9660-rr"),
    concat!("lamfold-iso@", env!("LAMBOOT_DEP_LAMFOLD_ISO")),
    "tree-full"
);

#[cfg(feature = "media")]
reader_suite!(
    cramfs,
    || dispatch("cramfs"),
    concat!("lamfold-cramfs@", env!("LAMBOOT_DEP_LAMFOLD_CRAMFS")),
    "cramfs"
);

#[cfg(feature = "media")]
reader_suite!(
    romfs,
    || dispatch("romfs"),
    concat!("lamfold-romfs@", env!("LAMBOOT_DEP_LAMFOLD_ROMFS")),
    "romfs"
);

#[cfg(feature = "media")]
reader_suite!(
    udf_1_02,
    || dispatch("udf102"),
    concat!("lamfold-udf@", env!("LAMBOOT_DEP_LAMFOLD_UDF")),
    "udf102"
);

#[cfg(feature = "media")]
reader_suite!(
    udf_2_01,
    || dispatch("udf201"),
    concat!("lamfold-udf@", env!("LAMBOOT_DEP_LAMFOLD_UDF")),
    "udf201"
);

// ISO 9660 and UDF on one disc. `sources` is hidden from the ISO 9660 tree, so
// only the UDF one satisfies the manifest.
#[cfg(feature = "media")]
reader_suite!(
    udf_bridge,
    || dispatch("udf-bridge"),
    concat!("lamfold-udf@", env!("LAMBOOT_DEP_LAMFOLD_UDF")),
    "udf-bridge"
);

// EROFS fragments, the 48-bit layout and the metadata box were refused by the
// lamfold-erofs releases before these features were implemented, and the images
// keep the names they had then. There's no manifest for them, so the check is
// that each mounts and every regular file reads at the length its metadata says.
#[cfg(feature = "media")]
mod later_erofs_features {
    use super::*;

    fn every_file_reads(image: &str) {
        let mut backend = dispatch(image);
        let found = walk(&mut *backend);
        let mut files = 0;
        for (p, (kind, size)) in &found {
            if *kind == FileKind::Regular {
                let bytes = backend
                    .read(&path(p))
                    .unwrap_or_else(|e| panic!("read {p}: {}", e.as_log_token()));
                assert_eq!(bytes.len() as u64, *size, "{p}: length");
                files += 1;
            }
        }
        assert!(files > 0, "{image}: no regular file");
    }

    #[test]
    fn erofs_fragments_read() {
        every_file_reads("refuse-erofs-fragments");
    }

    #[test]
    fn erofs_48bit_layout_reads() {
        every_file_reads("refuse-erofs-48bit");
    }

    #[test]
    fn erofs_metabox_reads() {
        every_file_reads("refuse-erofs-metabox");
    }
}

// --- btrfs --------------------------------------------------------------------
//
// One tree under each compression, a directory spanning several leaves, LZO
// segment padding, and subvolumes (one nested). The multi-leaf, LZO and
// subvolume cases are the three that read wrong bytes silently in lambutter
// before 0.4.

macro_rules! btrfs_suite {
    ($name:ident, $image:expr) => {
        reader_suite!(
            $name,
            || mount_btrfs($image),
            crate::fs_backend_btrfs::BTRFS_BACKEND_TAG,
            concat!("btrfs-", $image)
        );
    };
}

btrfs_suite!(btrfs_uncompressed, "f1_single_uncompressed");
btrfs_suite!(btrfs_zstd, "f2_single_zstd");
btrfs_suite!(btrfs_zlib, "f3_single_zlib");
btrfs_suite!(btrfs_lzo, "f4_single_lzo");
btrfs_suite!(btrfs_directory_over_several_leaves, "f10_multi_leaf");
btrfs_suite!(btrfs_lzo_segments, "f11_lzo_segments");
btrfs_suite!(btrfs_subvolumes, "f12_subvolumes");

// A 32 MiB file on a 141 MiB filesystem, laid over five 8 MiB data chunks: the
// size and layout of an arm64 kernel on a small /boot. No other image has a file
// whose extents cross a chunk boundary.
btrfs_suite!(btrfs_file_across_data_chunks, "large_multichunk");

// mkfs.btrfs grows an image to fit its tree, so the same filesystem cut to the
// 128 MiB it was sized for keeps its superblock total (141 MiB) but loses the
// tail of the kernel. Mounting works and the lost extents fail at read time with
// the lambutter token for a failed device read, which boot maps to
// VOLUME_CORRUPTED. This is the failure the CI btrfs-boot scenario hit; the
// reader is right to refuse, and must never return zeros or a short file.
mod btrfs_volume_shorter_than_its_filesystem {
    use super::*;

    const KERNEL: &str = "/vmlinuz";

    fn mounted() -> Box<dyn FsBackend> {
        mount_btrfs("large_cut")
    }

    /// The kernel's bytes at `start`, from the counting pattern the fixture is
    /// built with.
    fn kernel_bytes(start: u64, len: usize) -> Vec<u8> {
        (0..len as u64)
            .map(|i| (((start + i) * 7 + 3) % 251) as u8)
            .collect()
    }

    fn kernel_size() -> u64 {
        manifest("btrfs-large_cut")[KERNEL].size.unwrap()
    }

    #[test]
    fn the_whole_tree_still_lists() {
        let found: Vec<_> = walk(&mut *mounted()).into_keys().collect();
        let expected: Vec<_> = manifest("btrfs-large_cut").into_keys().collect();
        assert_eq!(found, expected);
    }

    #[test]
    fn the_size_comes_from_the_inode_not_from_what_is_readable() {
        assert_eq!(
            mounted().metadata(&path(KERNEL)).unwrap().size,
            kernel_size()
        );
    }

    #[test]
    fn a_file_inside_the_volume_reads_whole() {
        let a_conf = "/loader/entries/a.conf";
        let bytes = mounted().read(&path(a_conf)).unwrap();
        assert_eq!(
            sha256_hex(&bytes),
            manifest("btrfs-large_cut")[a_conf].detail
        );
    }

    #[test]
    fn the_kernel_reads_up_to_the_end_of_the_volume() {
        let mut backend = mounted();
        for offset in [0, 4096, kernel_size() / 2] {
            let got = backend.read_at(&path(KERNEL), offset, 1 << 20).unwrap();
            assert_eq!(got, kernel_bytes(offset, 1 << 20), "@{offset}");
        }
    }

    #[test]
    fn the_extents_past_the_end_of_the_volume_are_corrupt() {
        let mut backend = mounted();
        let tail = kernel_size() - 4096;
        assert!(
            matches!(
                backend.read_at(&path(KERNEL), tail, 4096),
                Err(FsError::Corrupt("extent_read"))
            ),
            "a window in the lost tail"
        );
        assert!(
            matches!(
                backend.read(&path(KERNEL)),
                Err(FsError::Corrupt("extent_read"))
            ),
            "the whole file"
        );
    }

    #[test]
    fn a_window_that_runs_into_the_lost_tail_is_corrupt_not_short() {
        let result = mounted().read_at(&path(KERNEL), kernel_size() - (4 << 20), 4 << 20);
        assert!(
            matches!(result, Err(FsError::Corrupt("extent_read"))),
            "{result:?}"
        );
    }
}

// The superblock's total_bytes against the source it is read from. A volume cut
// short mounts and reads what exists (Linux would refuse it), and the mount
// reports the shortfall so the trust log explains the read failure that follows.
mod btrfs_short_volume_warning {
    use super::*;
    use crate::{
        fs_backend_btrfs::{BtrfsBackend, ShortVolume, BTRFS_BACKEND_TAG},
        trust_log_pure::{serialize_events, TrustEvent},
    };

    const CUT_TOTAL_BYTES: u64 = 147_849_216;
    const CUT_SOURCE_BYTES: u64 = 128 << 20;

    fn mount(image: &str, source_padding: u64) -> BtrfsBackend<MemSource> {
        let source =
            MemSource::from_zstd(&format!("btrfs-{image}")).padded_with_zeros(source_padding);
        BtrfsBackend::from_source(source, None)
            .unwrap_or_else(|e| panic!("mount {image}: {}", e.as_log_token()))
    }

    #[test]
    fn a_volume_cut_short_reports_both_sizes() {
        assert_eq!(
            mount("large_cut", 0).short_volume(),
            Some(ShortVolume {
                total_bytes: CUT_TOTAL_BYTES,
                source_bytes: CUT_SOURCE_BYTES,
            })
        );
    }

    #[test]
    fn the_event_names_the_backend_and_both_sizes() {
        let short = mount("large_cut", 0).short_volume().unwrap();
        let event = TrustEvent::volume_shorter_than_filesystem(
            BTRFS_BACKEND_TAG,
            short.total_bytes,
            short.source_bytes,
        );
        let line = serialize_events(&[event], 0);
        assert!(
            line.contains(r#""event":"volume_shorter_than_filesystem""#),
            "{line}"
        );
        let note = format!(
            "backend={BTRFS_BACKEND_TAG} total_bytes={CUT_TOTAL_BYTES} source_bytes={CUT_SOURCE_BYTES}"
        );
        assert!(line.contains(&note), "{line}");
    }

    #[test]
    fn a_volume_cut_short_still_mounts_lists_and_reads_up_to_the_cut() {
        let mut backend = mount("large_cut", 0);
        assert!(
            backend.short_volume().is_some(),
            "the warning doesn't refuse the mount"
        );
        let listed: Vec<_> = walk(&mut backend).into_keys().collect();
        let expected: Vec<_> = manifest("btrfs-large_cut").into_keys().collect();
        assert_eq!(listed, expected);
        let head = backend.read_at(&path("/vmlinuz"), 0, 4096).unwrap();
        assert_eq!(head.len(), 4096);
        let tail = backend.read(&path("/vmlinuz"));
        assert!(
            matches!(tail, Err(FsError::Corrupt("extent_read"))),
            "{tail:?}"
        );
    }

    #[test]
    fn a_volume_that_fills_its_source_reports_nothing() {
        assert_eq!(mount("f1_single_uncompressed", 0).short_volume(), None);
        assert_eq!(mount("large_multichunk", 0).short_volume(), None);
    }

    #[test]
    fn a_source_longer_than_the_filesystem_reports_nothing() {
        assert_eq!(
            mount("f1_single_uncompressed", 1 << 20).short_volume(),
            None
        );
        let padded_cut = mount("large_cut", CUT_TOTAL_BYTES - CUT_SOURCE_BYTES + 4096);
        assert_eq!(padded_cut.short_volume(), None);
    }
}

mod btrfs_encryption {
    use super::*;

    // An image with fscrypt markers on disk: one file's extent and one file's
    // directory entry are marked encrypted. Reading them must be refused, never
    // returned as ciphertext, and an ordinary file beside them still reads.
    #[test]
    fn encrypted_entries_are_refused_and_plain_files_still_read() {
        let mut backend = mount_btrfs("f15_fscrypt_markers");
        let plain = &manifest("btrfs-f15_fscrypt_markers")["/plain.txt"];
        let bytes = backend.read(&path("/plain.txt")).unwrap();
        assert_eq!(sha256_hex(&bytes), plain.detail);

        for secret in ["/secret-extent.bin", "/secret-name.txt"] {
            let err = backend.read(&path(secret)).unwrap_err();
            assert_eq!(err.as_log_token(), "unsupported_feature", "{secret}");
        }
        // Listing a directory that holds an encrypted name is refused too.
        let err = backend.read_dir(&path("/")).unwrap_err();
        assert_eq!(err.as_log_token(), "unsupported_feature");
    }
}

// What `read_only` reports differs by wrapper, on purpose. btrfs (like ext4 and
// XFS) reports the file's own owner-write bit, and the lamfold formats are
// read-only media, so they report true for every node.
mod read_only_flag {
    use super::*;

    #[cfg(feature = "media")]
    #[test]
    fn lamfold_reports_every_file_read_only() {
        let mut backend = dispatch("squash-gzip");
        for (p, _) in manifest("tree-full").iter().filter(|(_, e)| e.kind == 'f') {
            assert!(backend.metadata(&path(p)).unwrap().read_only, "{p}");
        }
    }

    #[test]
    fn btrfs_opens_a_subvolume_as_a_mount_of_it_would() {
        use crate::btrfs_root_pure::{Subvolume, TOP_LEVEL_ID};

        let mut backend = mount_btrfs("f12_subvolumes");
        let mut top = backend
            .open_subvolume(&Subvolume::Id(TOP_LEVEL_ID))
            .unwrap();
        assert_eq!(top.subvolume_id(), Some(TOP_LEVEL_ID));
        let tree = walk(top.as_mut());
        let mut found = Vec::new();
        for (dir, _) in tree
            .iter()
            .filter(|(_, (kind, _))| *kind == FileKind::Directory)
        {
            let subvolume = Subvolume::from_path(dir).unwrap();
            let Some(mut view) = backend.open_subvolume(&subvolume) else {
                continue;
            };
            found.push(dir.as_str());
            let id = view.subvolume_id().unwrap();
            assert_ne!(id, TOP_LEVEL_ID, "{dir}");
            let by_id = view.open_subvolume(&Subvolume::Id(id)).unwrap();
            assert_eq!(by_id.subvolume_id(), Some(id), "{dir}");
            for (inside, _) in walk(view.as_mut()) {
                let whole = format!("{dir}{inside}");
                assert!(top.exists(&path(&whole)).unwrap(), "{dir}: {inside}");
            }
        }
        assert!(
            found.contains(&"/@") && found.contains(&"/@snap"),
            "{found:?}"
        );
        for missing in ["/@rootfs", "/@/etc/os-release"] {
            let subvolume = Subvolume::from_path(missing).unwrap();
            assert!(backend.open_subvolume(&subvolume).is_none(), "{missing}");
        }
        assert!(backend.open_subvolume(&Subvolume::Id(999_999)).is_none());
    }

    #[test]
    fn btrfs_reports_the_owner_write_bit() {
        let mut backend = mount_btrfs("f12_subvolumes");
        for (p, _) in manifest("btrfs-f12_subvolumes")
            .iter()
            .filter(|(_, e)| e.kind == 'f')
        {
            let md = backend.metadata(&path(p)).unwrap();
            assert_eq!(
                md.read_only,
                md.mode & 0o200 == 0,
                "{p}: mode {:o}",
                md.mode
            );
        }
    }
}

// --- XFS ----------------------------------------------------------------------
//
// The clean images are one tree under different mkfs settings: v4 and v5, 32 and
// 64 bit extent counts, 8 KiB sectors, 64 KiB blocks, the metadata directory,
// and a log whose head has wrapped. The dirty ones were shut down with
// transactions only in the log, and the manifest is Linux's listing of each
// after replaying a copy, so passing means the reader's in-memory replay agrees
// with the kernel.

#[cfg(feature = "xfs")]
fn try_mount_xfs(image: &str) -> Result<Box<dyn FsBackend>, FsError> {
    try_dispatch(&format!("xfs-{image}"))
}

#[cfg(feature = "xfs")]
fn mount_xfs(image: &str) -> Box<dyn FsBackend> {
    try_mount_xfs(image).unwrap_or_else(|e| panic!("mount xfs-{image}: {}", e.as_log_token()))
}

#[cfg(feature = "xfs")]
macro_rules! xfs_suite {
    ($name:ident, $image:expr) => {
        reader_suite!(
            $name,
            || mount_xfs($image),
            crate::fs_backend_xfs::XFS_BACKEND_TAG,
            concat!("xfs-", $image)
        );
    };
}

#[cfg(feature = "xfs")]
mod xfs_images {
    use super::*;

    xfs_suite!(v5_modern, "v5_modern");
    xfs_suite!(v5_nonrext64, "v5_nonrext64");
    xfs_suite!(v4_legacy, "v4_legacy");
    xfs_suite!(v5_lts618, "v5_lts618");
    xfs_suite!(v5_metadir, "v5_metadir");
    xfs_suite!(v5_bs64k, "v5_bs64k");
    xfs_suite!(v5_sect8k, "v5_sect8k");
    xfs_suite!(v5_nrext64_upgraded, "v5_nrext64_upgraded");
    xfs_suite!(v5_wrapped_log, "v5_wrapped_log");
    xfs_suite!(v5_dirty_log, "v5_dirty_log");
    xfs_suite!(v5_dirty_churn, "v5_dirty_churn");
    xfs_suite!(v5_dirty_idle, "v5_dirty_idle");
    xfs_suite!(v5_dirty_kernel_update, "v5_dirty_kernel_update");
    xfs_suite!(v5_dirty_wrapped, "v5_dirty_wrapped");
    xfs_suite!(v5_dirty_torn, "v5_dirty_torn");
    xfs_suite!(v5_dirty_parent, "v5_dirty_parent");
}

#[cfg(feature = "xfs")]
mod xfs_refusals {
    use super::*;

    fn refused_feature(image: &str) -> &'static str {
        match try_mount_xfs(image) {
            Err(FsError::UnsupportedFeature { feature, backend }) => {
                assert_eq!(backend, crate::fs_backend_xfs::XFS_BACKEND_TAG);
                feature
            }
            Err(other) => panic!("{image}: {}", other.as_log_token()),
            Ok(_) => panic!("{image}: mounted"),
        }
    }

    // Name folding the reader doesn't do: mounting would make names look missing.
    #[test]
    fn ascii_case_folding_is_unsupported() {
        assert_eq!(refused_feature("v5_asciici_reject"), "feat_ascii_ci");
        assert_eq!(refused_feature("v4_asciici_reject"), "feat_ascii_ci");
    }

    #[test]
    fn realtime_layouts_are_unsupported() {
        assert_eq!(refused_feature("v5_rtgroups_reject"), "feat_rtgroups");
        assert_eq!(refused_feature("v5_zoned_reject"), "feat_zoned");
    }

    // The kernel sets the bit only when `xfs_repair` is interrupted. Mounting
    // once under Linux, the advice for a dirty log, would not help: Linux refuses
    // the volume too, so the message has to name xfs_repair.
    #[test]
    fn a_volume_flagged_for_repair_says_to_run_xfs_repair() {
        match try_mount_xfs("v5_needsrepair") {
            Err(FsError::Corrupt(message)) => {
                assert!(message.starts_with("xfs_needsrepair:"), "{message}");
                assert!(message.contains("xfs_repair"), "{message}");
                assert!(!message.contains("mount once"), "{message}");
            }
            Err(other) => panic!("{}", other.as_log_token()),
            Ok(_) => panic!("mounted"),
        }
    }

    // The tokens lamxfs gives a refusal arrive unchanged, and a token a later
    // lamxfs adds is a refused feature under its own name, not a parse error.
    #[test]
    fn lamxfs_refusal_tokens_keep_their_names() {
        use lamxfs::Error as E;

        use crate::fs_backend_xfs::translate_xfs_error;

        for token in [
            "feat_unknown_incompat",
            "feat_ascii_ci",
            "feat_rtgroups",
            "feat_zoned",
            "feat_a_later_lamxfs_adds",
        ] {
            match translate_xfs_error(E::UnsupportedFeature(token)) {
                FsError::UnsupportedFeature { feature, backend } => {
                    assert_eq!(feature, token);
                    assert_eq!(backend, crate::fs_backend_xfs::XFS_BACKEND_TAG);
                }
                other => panic!("{token}: {}", other.as_log_token()),
            }
        }
        assert!(matches!(
            translate_xfs_error(E::UnsupportedFeature("feat_needsrepair")),
            FsError::Corrupt(message) if message.starts_with("xfs_needsrepair:")
        ));
        // A log that can't be replayed keeps the message it has always had.
        assert!(matches!(
            translate_xfs_error(E::BadSuperblock(lamxfs::SuperblockReason::DirtyLog)),
            FsError::Corrupt("xfs log needs replay or repair (mount once under Linux)")
        ));
    }

    // A symlink target over lamxfs's 1,024-byte cap is refused by lamxfs, and the
    // token reaches the trust log as it is.
    #[test]
    fn an_oversized_symlink_target_keeps_lamxfs_token() {
        use crate::fs_backend_xfs::translate_xfs_error;

        let err = lamxfs::Error::Inconsistent {
            token: "symlink_too_long",
            where_: lamxfs::Location::Symlink { ino: 128 },
        };
        assert!(matches!(
            translate_xfs_error(err),
            FsError::Corrupt("symlink_too_long")
        ));
    }

    // Only v5 logs are replayed; a v4 volume that wasn't unmounted cleanly is
    // reported as needing Linux, and nothing is read from it.
    #[test]
    fn a_v4_volume_with_a_dirty_log_is_not_read() {
        match try_mount_xfs("v4_dirty_log") {
            Err(FsError::Corrupt(token)) => assert!(token.contains("needs replay"), "{token}"),
            Err(other) => panic!("{}", other.as_log_token()),
            Ok(_) => panic!("mounted"),
        }
    }
}

// An ostree boot partition keeps its BLS entries in a generation directory and
// points `loader` at it. The images were written by the Linux kernel on a loop
// mount (`fixtures/readers/build-xfs-ostree.sh`, `build-btrfs-ostree.sh`), so
// every link and name in them is one Linux made. Each manifest is the tree minus
// the one entry whose name isn't UTF-8, which the adapter has to leave out and
// not fail the directory for. The same tree and the same expectations run
// against both readers.

mod log_capture {
    use std::sync::Mutex;

    static LINES: Mutex<Vec<String>> = Mutex::new(Vec::new());
    static LOGGER: Capture = Capture;

    struct Capture;

    impl log::Log for Capture {
        fn enabled(&self, _: &log::Metadata<'_>) -> bool {
            true
        }
        fn log(&self, record: &log::Record<'_>) {
            LINES
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .push(record.args().to_string());
        }
        fn flush(&self) {}
    }

    pub(super) fn install() {
        // Already set by another test of this process: the lines still reach
        // it only if it is this one, so a failure here shows up as a missing line.
        if log::set_logger(&LOGGER).is_ok() {
            log::set_max_level(log::LevelFilter::Warn);
        }
    }

    pub(super) fn lines() -> Vec<String> {
        LINES.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

macro_rules! ostree_suite {
    ($module:ident, $mount:expr, $tag:expr, $tree:expr, $log_line:expr) => {
        mod $module {
            use super::*;

            const TREE: &str = $tree;
            const ENTRY: &str = "ostree-1-fedora.conf";
            const KERNEL: &str = "/ostree/fedora-3f2a9c-1/vmlinuz-6.1.0-test";

            fn mounted() -> Box<dyn FsBackend> {
                ($mount)()
            }

            fn names(backend: &mut dyn FsBackend, dir: &str) -> Vec<String> {
                let mut names: Vec<_> = backend
                    .read_dir(&path(dir))
                    .unwrap_or_else(|e| panic!("read_dir {dir}: {}", e.as_log_token()))
                    .into_iter()
                    .map(|e| e.name)
                    .collect();
                names.sort();
                names
            }

            #[test]
            fn tree_and_contents_match_the_source_tree() {
                check_against_manifest(&mut *mounted(), $tag, TREE);
            }

            #[test]
            fn a_bls_entry_is_read_through_the_symlinked_loader_directory() {
                let mut fs = mounted();
                let direct = fs
                    .read(&path(&format!("/loader.1/entries/{ENTRY}")))
                    .unwrap();
                assert!(direct.starts_with(b"title Fedora"));
                assert_eq!(
                    fs.read(&path(&format!("/loader/entries/{ENTRY}"))).unwrap(),
                    direct
                );
                assert_eq!(
                    fs.read_at(&path(&format!("/loader/entries/{ENTRY}")), 6, 6)
                        .unwrap(),
                    &direct[6..12]
                );
                assert_eq!(
                    fs.metadata(&path(&format!("/loader/entries/{ENTRY}")))
                        .unwrap()
                        .size,
                    direct.len() as u64
                );
                assert!(fs
                    .exists(&path(&format!("/loader/entries/{ENTRY}")))
                    .unwrap());
                assert!(!fs.exists(&path("/loader/entries/missing.conf")).unwrap());
                assert!(!fs.exists(&path("/loader/missing/x")).unwrap());
            }

            #[test]
            fn a_symlinked_directory_lists_like_the_directory_it_points_at() {
                let mut fs = mounted();
                let want = names(&mut *fs, "/loader.1/entries");
                assert_eq!(want, ["ostree-1-fedora.conf", "ostree-2-fedora.conf"]);
                assert_eq!(names(&mut *fs, "/loader/entries"), want);
                assert_eq!(names(&mut *fs, "/loader"), ["entries"]);
                assert_eq!(
                    fs.metadata(&path("/loader")).unwrap().kind,
                    FileKind::Directory
                );
            }

            #[test]
            fn a_link_itself_is_still_an_entry_for_exists() {
                let mut fs = mounted();
                assert!(fs.exists(&path("/loader")).unwrap());
                assert!(fs.exists(&path("/dangling")).unwrap());
                assert!(fs.exists(&path("/loop-a")).unwrap());
            }

            #[test]
            fn every_form_of_link_reaches_the_same_files() {
                let mut fs = mounted();
                let kernel = fs.read(&path(KERNEL)).unwrap();
                let entries = names(&mut *fs, "/loader.1/entries");
                // Absolute, link to a link, and `..` in a target, each in front of the
                // directory.
                for dir in ["/absolute", "/link-to-link", "/ostree/up-and-over"] {
                    assert_eq!(names(&mut *fs, &format!("{dir}/entries")), entries, "{dir}");
                }
                // A link in the middle of a path inside another directory, a link at the
                // end whose target goes through a link, and a link to a file.
                for file in [
                    "/current/vmlinuz-6.1.0-test",
                    "/ostree/default/vmlinuz-6.1.0-test",
                    "/kernel-through-link",
                    "/a-file-link",
                ] {
                    assert_eq!(fs.read(&path(file)).unwrap(), kernel, "{file}");
                }
            }

            #[test]
            fn dot_dot_after_a_link_leaves_the_directory_the_link_led_into() {
                // `current/..` is /ostree (the parent of fedora-3f2a9c-1), not / (the
                // parent of the link).
                let mut fs = mounted();
                let want = names(&mut *fs, "/ostree");
                assert!(want.contains(&String::from("default")));
                assert_eq!(names(&mut *fs, "/parent-of-current"), want);
            }

            #[test]
            fn forty_links_resolve_and_forty_one_do_not() {
                let mut fs = mounted();
                let entry = format!("/entries/{ENTRY}");
                assert!(fs.read(&path(&format!("/hop40-0{entry}"))).is_ok());
                assert!(fs
                    .read(&path("/hop40-0"))
                    .is_err_and(|e| matches!(e, FsError::IsDirectory)));
                assert!(matches!(
                    fs.read(&path(&format!("/hop41-0{entry}"))),
                    Err(FsError::Unsupported("symlink_chain_too_deep"))
                ));
                assert!(matches!(
                    fs.read_dir(&path("/hop41-0")),
                    Err(FsError::Unsupported("symlink_chain_too_deep"))
                ));
            }

            #[test]
            fn a_loop_ends_in_a_typed_error_not_a_hang() {
                let mut fs = mounted();
                for p in ["/loop-a", "/loop-a/x", "/loop-b/entries/y"] {
                    assert!(
                        matches!(
                            fs.read(&path(p)),
                            Err(FsError::Unsupported("symlink_chain_too_deep"))
                        ),
                        "{p}"
                    );
                    assert!(
                        matches!(
                            fs.metadata(&path(p)),
                            Err(FsError::Unsupported("symlink_chain_too_deep"))
                        ),
                        "{p}"
                    );
                }
                assert!(matches!(
                    fs.exists(&path("/loop-a/x")),
                    Err(FsError::Unsupported("symlink_chain_too_deep"))
                ));
            }

            #[test]
            fn broken_links_and_odd_paths_map_to_the_expected_errors() {
                let mut fs = mounted();
                assert!(matches!(
                    fs.read(&path("/dangling")),
                    Err(FsError::NotFound)
                ));
                assert!(matches!(
                    fs.read(&path("/dangling/x")),
                    Err(FsError::NotFound)
                ));
                assert!(!fs.exists(&path("/dangling/x")).unwrap());
                // A target that climbs out of the volume is refused, not clamped to the
                // root, where it would name a different file.
                assert!(matches!(
                    fs.read(&path("/escape/passwd")),
                    Err(FsError::InvalidPath("above root"))
                ));
                // Something that isn't a directory in the middle of a path.
                assert!(matches!(
                    fs.read(&path(&format!("/loader/entries/{ENTRY}/x"))),
                    Err(FsError::NotFound)
                ));
                assert!(matches!(
                    fs.read(&path("/loader")),
                    Err(FsError::IsDirectory)
                ));
                assert!(matches!(
                    fs.read_dir(&path("/a-file-link")),
                    Err(FsError::NotDirectory)
                ));
                assert!(matches!(
                    fs.read_dir(&path(&format!("/loader/entries/{ENTRY}"))),
                    Err(FsError::NotDirectory)
                ));
            }

            #[test]
            fn a_name_that_isnt_utf8_is_skipped_and_logged_not_altered() {
                log_capture::install();
                let mut fs = mounted();
                // The directory holds three names; the listing has the two UTF-8 ones,
                // with nothing standing in for the third.
                let listed = names(&mut *fs, "/loader.1/entries");
                assert_eq!(listed.len(), 2);
                assert!(
                    listed
                        .iter()
                        .all(|n| n.is_ascii() && !n.contains('\u{FFFD}')),
                    "{listed:?}"
                );
                assert!(
                    log_capture::lines()
                        .iter()
                        .any(|l| l.starts_with($log_line)),
                    "{:?}",
                    log_capture::lines()
                );
                // The same listing through the link names the directory it resolved to.
                let _ = names(&mut *fs, "/loader/entries");
                assert!(
                    log_capture::lines()
                        .iter()
                        .filter(|l| l.starts_with($log_line))
                        .count()
                        >= 2
                );
            }
        }
    };
}

#[cfg(feature = "xfs")]
ostree_suite!(
    xfs_ostree,
    || mount_xfs("v5_ostree"),
    crate::fs_backend_xfs::XFS_BACKEND_TAG,
    "xfs-v5_ostree",
    "xfs_name_not_utf8: skipped 1 entry of /loader.1/entries in lbostree"
);

ostree_suite!(
    btrfs_ostree,
    || mount_btrfs("ostree"),
    crate::fs_backend_btrfs::BTRFS_BACKEND_TAG,
    "btrfs-ostree",
    "btrfs_name_not_utf8: skipped 1 entry of /loader.1/entries"
);

// What the btrfs adapter makes of each lambutter error. The log token and the
// inner string are what the trust log records, so they only ever get added to.
mod btrfs_error_translation {
    use lambutter::{Error as E, SuperblockReason as R};

    use super::*;
    use crate::fs_backend_btrfs::translate_lb_error;

    fn described(err: E) -> String {
        match translate_lb_error(err) {
            FsError::Corrupt(t) => format!("fs_corrupt:{t}"),
            FsError::Unsupported(t) => format!("unsupported:{t}"),
            FsError::UnsupportedFeature { feature, backend } => {
                assert_eq!(backend, crate::fs_backend_btrfs::BTRFS_BACKEND_TAG);
                format!("unsupported_feature:{feature}")
            }
            other => other.as_log_token().to_string(),
        }
    }

    #[test]
    fn new_in_lambutter_0_6() {
        // A followed path that turns out not to be a directory.
        assert_eq!(described(E::NotADirectory), "not_directory");
        // Refused by name, where every other unknown flag is "an incompat flag".
        assert_eq!(
            described(E::UnsupportedFeature("feat_extent_tree_v2")),
            "unsupported_feature:feat_extent_tree_v2"
        );
    }

    #[test]
    fn every_token_that_existed_keeps_its_name() {
        let table: Vec<(E, &str)> = alloc::vec![
            (E::NotFound, "not_found"),
            (E::NotARegularFile, "is_directory"),
            (E::NotASymlink, "unsupported:not_a_symlink"),
            (E::NotASubvolume, "unsupported:not_a_subvolume"),
            (
                E::UnsupportedFeature("feat_unknown_incompat"),
                "unsupported_feature:btrfs_incompat_flag"
            ),
            (
                E::UnsupportedProfile("raid5"),
                "unsupported_feature:btrfs_raid_profile"
            ),
            (
                E::UnsupportedChecksum("xxhash"),
                "unsupported_feature:btrfs_csum_type"
            ),
            (
                E::BadSuperblock(R::BadMagic),
                "fs_corrupt:btrfs bad superblock magic"
            ),
            (
                E::BadSuperblock(R::BadCsum),
                "fs_corrupt:btrfs superblock csum mismatch"
            ),
            (
                E::BadSuperblock(R::GenerationSkew),
                "fs_corrupt:btrfs superblock generation skew"
            ),
            (
                E::BadSuperblock(R::NoValidCopy),
                "fs_corrupt:btrfs no valid superblock copy"
            ),
            (
                E::BadSuperblock(R::UnsupportedCsumType),
                "unsupported_feature:btrfs_csum_type"
            ),
            (
                E::BadSuperblock(R::UnsupportedIncompat),
                "unsupported_feature:btrfs_incompat_flag"
            ),
            (
                E::BadSuperblock(R::BadGeometry),
                "fs_corrupt:btrfs bad nodesize/sectorsize"
            ),
            (
                E::Io {
                    token: "extent_read",
                    offset: 0
                },
                "fs_corrupt:extent_read"
            ),
        ];
        for (err, want) in table {
            let label = format!("{err:?}");
            assert_eq!(described(err), want, "{label}");
        }
    }
}

// Images the lambutter repository committed for its own tests, which this crate
// doesn't copy: an ostree-style /boot written by the kernel on a current
// `mkfs.btrfs` (7.1 defaults, block-group-tree), with the squota and 16 KiB
// sector variants. `LAMBUTTER_FIXTURES` names the tests/fixtures/data
// directory; without it a lambutter checkout beside this one is used. A test
// says it is skipped, and why, when an image isn't there.
mod btrfs_lambutter_checkout {
    use super::*;

    const ENTRY_SHA256: &str = "f42a09a575351f3f85a83420b55d62bc8d21c5258ed22337f5737cb47a2e2982";
    const KERNEL_SHA256: &str = "9949c9033a2e28f41c9e65aaf4d88be941c299c8af4fcf8f7e8e55cf8e6f5567";

    fn mounted(stem: &str) -> Option<Box<dyn FsBackend>> {
        let dir = std::env::var_os("LAMBUTTER_FIXTURES").map_or_else(
            || {
                StdPathBuf::from(env!("CARGO_MANIFEST_DIR"))
                    .join("../../lambutter/tests/fixtures/data")
            },
            StdPathBuf::from,
        );
        let image = dir.join(format!("{stem}.img.zst"));
        if !image.exists() {
            eprintln!(
                "skipped: {} isn't there; set LAMBUTTER_FIXTURES to tests/fixtures/data of a lambutter checkout at v0.6.0 or later",
                image.display()
            );
            return None;
        }
        let backend = dispatch_fs_over_source(MemSource::from_zstd_file(&image), None)
            .unwrap_or_else(|e| panic!("mount {stem}: {}", e.as_log_token()));
        Some(backend)
    }

    #[test]
    fn an_ostree_boot_is_read_through_its_symlinks_on_current_mkfs_images() {
        for stem in ["g1_default_bgt", "g2_squota", "g3_sector16k"] {
            let Some(mut fs) = mounted(stem) else {
                return;
            };
            // /boot/loader is a link to loader.1, /boot/current to ostree/deploy-1,
            // and /boot/vmlinuz to a file under that.
            let entries = fs.read_dir(&path("/boot/loader/entries")).unwrap();
            assert_eq!(
                entries.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
                ["a.conf"],
                "{stem}"
            );
            let entry = fs.read(&path("/boot/loader/entries/a.conf")).unwrap();
            assert_eq!(sha256_hex(&entry), ENTRY_SHA256, "{stem}");
            let kernel = fs.read(&path("/boot/vmlinuz")).unwrap();
            assert_eq!(sha256_hex(&kernel), KERNEL_SHA256, "{stem}");
            assert_eq!(
                fs.read(&path("/boot/current/vmlinuz-1")).unwrap(),
                kernel,
                "{stem}"
            );
            assert!(fs.exists(&path("/boot/loader/entries/a.conf")).unwrap());
            assert!(!fs.exists(&path("/boot/loader/entries/none.conf")).unwrap());
        }
    }
}

// A filesystem with EXTENT_TREE_V2 set is refused by name. No mkfs.btrfs makes
// one, so the bit is set in a copy of a real image, with the superblock checksum
// made right again.
mod btrfs_extent_tree_v2 {
    use super::*;

    const SUPERBLOCK: usize = 0x1_0000;
    const INCOMPAT_FLAGS: usize = 0xbc;
    const EXTENT_TREE_V2: u64 = 1 << 13;

    fn crc32c(data: &[u8]) -> u32 {
        let mut crc = !0u32;
        for byte in data {
            crc ^= u32::from(*byte);
            for _ in 0..8 {
                crc = (crc >> 1) ^ (0x82F6_3B78 & 0u32.wrapping_sub(crc & 1));
            }
        }
        !crc
    }

    #[test]
    fn a_volume_with_the_bit_set_is_refused_by_name() {
        let mut image = fixture("btrfs-f1_single_uncompressed");
        let at = SUPERBLOCK + INCOMPAT_FLAGS;
        let flags = u64::from_le_bytes(image[at..at + 8].try_into().unwrap());
        image[at..at + 8].copy_from_slice(&(flags | EXTENT_TREE_V2).to_le_bytes());
        let sum = crc32c(&image[SUPERBLOCK + 32..SUPERBLOCK + 4096]);
        image[SUPERBLOCK..SUPERBLOCK + 4].copy_from_slice(&sum.to_le_bytes());

        match dispatch_fs_over_source(MemSource::new(image), None) {
            Err(FsError::UnsupportedFeature { feature, backend }) => {
                assert_eq!(feature, "feat_extent_tree_v2");
                assert_eq!(backend, crate::fs_backend_btrfs::BTRFS_BACKEND_TAG);
            }
            Err(other) => panic!("{}", other.as_log_token()),
            Ok(_) => panic!("mounted"),
        }
    }
}

// Images the lamxfs repository added in v0.1.4 for what its fixes cover, which
// the vendored set above predates: a directory block that spans two filesystem
// blocks, and remote symlinks on 1 KiB blocks whose CRC runs across extents.
// The published crate excludes fixtures, so they aren't copied here.
// `LAMXFS_FIXTURES` names the tests/fixtures directory; without it a lamxfs
// checkout beside this one is used. A test says it is skipped, and why, when an
// image isn't there.
#[cfg(feature = "xfs")]
mod xfs_lamxfs_checkout {
    use super::*;

    fn mounted(stem: &str) -> Option<Box<dyn FsBackend>> {
        let dir = std::env::var_os("LAMXFS_FIXTURES").map_or_else(
            || StdPathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../lamxfs/tests/fixtures"),
            StdPathBuf::from,
        );
        let image = dir.join(format!("{stem}.img.zst"));
        if !image.exists() {
            eprintln!(
                "skipped: {} isn't there; set LAMXFS_FIXTURES to tests/fixtures of a lamxfs checkout at v0.1.4 or later",
                image.display()
            );
            return None;
        }
        let backend = dispatch_fs_over_source(MemSource::from_zstd_file(&image), None)
            .unwrap_or_else(|e| panic!("mount {stem}: {}", e.as_log_token()));
        Some(backend)
    }

    #[test]
    fn a_directory_block_spanning_two_filesystem_blocks_lists_every_name() {
        let Some(mut fs) = mounted("v5_dirblk8k") else {
            return;
        };
        let listed = fs.read_dir(&path("/d")).unwrap();
        assert_eq!(listed.len(), 400);
        // Its 582-byte remote link points at nothing, which is a missing file,
        // not a damaged block.
        assert!(matches!(
            fs.read(&path("/boot/remote.link")),
            Err(FsError::NotFound)
        ));
    }

    #[test]
    fn remote_symlinks_split_over_two_extents_are_not_refused() {
        let Some(mut fs) = mounted("v5_bs1k_symlinks") else {
            return;
        };
        let links: Vec<_> = walk(&mut *fs)
            .into_iter()
            .filter(|(_, (kind, _))| *kind == FileKind::Symlink)
            .map(|(p, _)| p)
            .collect();
        assert!(links.len() >= 25, "{} links", links.len());
        for link in links {
            // None of them has a target in the image, so each reads as missing.
            // A CRC check run per block instead of per extent made the long ones
            // `crc_symlink`.
            assert!(
                matches!(fs.read(&path(&link)), Err(FsError::NotFound)),
                "{link}: {:?}",
                fs.read(&path(&link))
                    .map(|b| b.len())
                    .map_err(|e| e.as_log_token())
            );
        }
    }
}

// --- exFAT --------------------------------------------------------------------
//
// `fix` is a populated volume the Linux driver wrote, with a subdirectory.
// `names` holds names outside ASCII, so a lookup in the other case has to go
// through the whole up-case table. The boot-region cases patch a copy in memory
// and reseal its checksum, the way the lamexfat tests do.

#[cfg(feature = "exfat")]
fn try_mount_exfat_image(data: Vec<u8>) -> Result<Box<dyn FsBackend>, FsError> {
    use crate::fs_backend_exfat::ExFatBackend;

    Ok(Box::new(ExFatBackend::from_source(MemSource::new(data))?))
}

#[cfg(feature = "exfat")]
fn mount_exfat(image: &str) -> Box<dyn FsBackend> {
    try_mount_exfat_image(fixture(&format!("exfat-{image}")))
        .unwrap_or_else(|e| panic!("mount exfat-{image}: {}", e.as_log_token()))
}

#[cfg(feature = "exfat")]
mod exfat_images {
    use super::*;

    reader_suite!(
        fix,
        || mount_exfat("fix"),
        crate::fs_backend_exfat::EXFAT_BACKEND_TAG,
        "exfat-fix"
    );
    reader_suite!(
        names,
        || mount_exfat("names"),
        crate::fs_backend_exfat::EXFAT_BACKEND_TAG,
        "exfat-names"
    );
}

#[cfg(feature = "exfat")]
mod exfat_volume {
    use super::*;

    const SECTOR: usize = 512;

    // A boot region is 12 sectors: 0 to 10 are summed (VolumeFlags and
    // PercentInUse skipped) and the sum fills sector 11.
    fn reseal(img: &mut [u8], start: usize) {
        let mut sum: u32 = 0;
        for (i, &b) in img[start..start + 11 * SECTOR].iter().enumerate() {
            if i == 106 || i == 107 || i == 112 {
                continue;
            }
            sum = sum.rotate_right(1).wrapping_add(u32::from(b));
        }
        for word in img[start + 11 * SECTOR..start + 12 * SECTOR]
            .as_chunks_mut::<4>()
            .0
        {
            *word = sum.to_le_bytes();
        }
    }

    fn patch_both_regions(img: &mut [u8], at: usize, value: u8) {
        for start in [0, 12 * SECTOR] {
            img[start + at] = value;
            reseal(img, start);
        }
    }

    fn mount_patched(patch: impl FnOnce(&mut [u8])) -> Result<Box<dyn FsBackend>, FsError> {
        let mut img = fixture("exfat-fix");
        patch(&mut img);
        try_mount_exfat_image(img)
    }

    fn refused_feature(result: Result<Box<dyn FsBackend>, FsError>) -> &'static str {
        match result {
            Err(FsError::UnsupportedFeature { feature, backend }) => {
                assert_eq!(backend, crate::fs_backend_exfat::EXFAT_BACKEND_TAG);
                feature
            }
            Err(other) => panic!("{}", other.as_log_token()),
            Ok(_) => panic!("mounted"),
        }
    }

    #[test]
    fn names_outside_ascii_are_found_in_the_other_case() {
        let mut backend = mount_exfat("names");
        for (name, want) in manifest("exfat-names") {
            let lower = name.to_lowercase();
            let through_lower = backend
                .read(&path(&lower))
                .unwrap_or_else(|e| panic!("read {lower}: {}", e.as_log_token()));
            assert_eq!(sha256_hex(&through_lower), want.detail, "{lower}");
            assert!(backend.exists(&path(&lower)).unwrap(), "{lower}");
        }
    }

    #[test]
    fn the_volume_label_is_reported() {
        assert_eq!(mount_exfat("names").label(), Some("LAMEXFAT"));
    }

    #[test]
    fn a_damaged_main_boot_region_falls_back_to_the_backup() {
        for patch in [
            (|img: &mut [u8]| img[3] = b'X') as fn(&mut [u8]),
            |img: &mut [u8]| img[11 * SECTOR] ^= 0xff,
        ] {
            let mut backend =
                mount_patched(patch).unwrap_or_else(|e| panic!("{}", e.as_log_token()));
            assert_eq!(
                sha256_hex(&backend.read(&path("/README.TXT")).unwrap()),
                manifest("exfat-fix")["/README.TXT"].detail
            );
        }
    }

    #[test]
    fn both_boot_regions_damaged_is_corrupt() {
        let result = mount_patched(|img| {
            img[3] = b'X';
            img[12 * SECTOR + 3] = b'X';
        });
        assert!(
            matches!(result, Err(FsError::Corrupt("exfat bad boot-sector magic"))),
            "{:?}",
            result.err().map(|e| e.as_log_token())
        );
    }

    #[test]
    fn a_major_revision_other_than_1_is_unsupported() {
        let result = mount_patched(|img| patch_both_regions(img, 105, 2));
        assert_eq!(refused_feature(result), "fs_revision");
    }

    #[test]
    fn two_fats_mean_texfat_and_are_unsupported() {
        let result = mount_patched(|img| patch_both_regions(img, 110, 2));
        assert_eq!(refused_feature(result), "texfat");
    }

    fn le32(img: &[u8], at: usize) -> usize {
        u32::from_le_bytes(img[at..at + 4].try_into().unwrap()) as usize
    }

    // lamexfat 0.2.0 reads the root's whole chain at mount, so a root that loops
    // is refused there, where a listing used to report it. The chain is only
    // followed past a cluster with no end-of-directory marker, so the root
    // cluster is filled with unused-entry bytes first.
    #[test]
    fn a_root_directory_whose_chain_loops_is_refused_at_mount() {
        let result = mount_patched(|img| {
            let sector = 1usize << img[108];
            let cluster = sector << img[109];
            let root = le32(img, 96);
            let at = le32(img, 88) * sector + (root - 2) * cluster;
            img[at..at + cluster].fill(0x05);
            let fat_at = le32(img, 80) * sector + 4 * root;
            img[fat_at..fat_at + 4].copy_from_slice(&(root as u32).to_le_bytes());
        });
        assert!(
            matches!(result, Err(FsError::Corrupt("dir_cycle"))),
            "{:?}",
            result.err().map(|e| e.to_string())
        );
    }

    // Reads the listing's reads, apart from the mount's, off the source's counter.
    fn reads_to_list(dir: &str, through_backend: bool) -> usize {
        let source = MemSource::new(fixture("exfat-fix"));
        let reads = source.reads.clone();
        if through_backend {
            let mut backend = crate::fs_backend_exfat::ExFatBackend::from_source(source).unwrap();
            let mounted = reads.load(Ordering::Relaxed);
            backend.read_dir(&path(dir)).unwrap();
            return reads.load(Ordering::Relaxed) - mounted;
        }
        let reader = crate::block_source::SourceReader::new(source);
        let len = reader.byte_len();
        let mut fs = lamexfat::ExFat::open(reader, len).unwrap();
        let mounted = reads.load(Ordering::Relaxed);
        fs.read_dir(lamexfat::Path::new(dir.as_bytes())).unwrap();
        reads.load(Ordering::Relaxed) - mounted
    }

    // `DirEntry::size` saves the `metadata` call per entry, which rescans the
    // directory each time, so the backend costs no more than the crate's own
    // listing does (less, where its windows already hold the blocks).
    #[test]
    fn a_listing_reads_no_more_than_lamexfat_does() {
        for dir in ["/", "/EFI"] {
            let direct = reads_to_list(dir, false);
            assert!(direct > 0, "{dir}: the counter saw nothing");
            assert!(reads_to_list(dir, true) <= direct, "{dir}");
        }
    }

    // lamexfat asks for one cluster at a time; the backend's windows turn those
    // into a few reads of the source.
    #[test]
    fn a_file_costs_a_few_source_reads_not_one_a_cluster() {
        let source = MemSource::new(fixture("exfat-fix"));
        let reads = source.reads.clone();
        let mut backend = crate::fs_backend_exfat::ExFatBackend::from_source(source).unwrap();
        let mounted = reads.load(Ordering::Relaxed);
        assert_eq!(backend.read(&path("/big.bin")).unwrap().len(), 70_000);
        let read = reads.load(Ordering::Relaxed) - mounted;
        assert!(read <= 4, "{read} reads");
    }

    // Directories report what `metadata` does for them, the length of their
    // entries on disk, so the listing changed where the size comes from and not
    // what it says.
    #[test]
    fn listed_sizes_and_kinds_are_what_metadata_reports() {
        let mut backend = mount_exfat("fix");
        for dir in ["/", "/EFI"] {
            let listing = backend.read_dir(&path(dir)).unwrap();
            assert!(!listing.is_empty(), "{dir}");
            for entry in listing {
                let child = format!("{}/{}", dir.trim_end_matches('/'), entry.name);
                let md = backend.metadata(&path(&child)).unwrap();
                assert_eq!((entry.kind, entry.size), (md.kind, md.size), "{child}");
            }
        }
        let efi = backend
            .read_dir(&path("/"))
            .unwrap()
            .into_iter()
            .find(|e| e.name == "EFI")
            .unwrap();
        assert_eq!(efi.kind, FileKind::Directory);
        assert!(efi.size > 0);
    }

    // Every lamexfat error and boot-sector reason, and the FsError it becomes.
    // The wildcard arms can't be reached from here: a variant a later lamexfat
    // adds can't be built until that release exists.
    mod error_translation {
        use lamexfat::{Error as E, VbrReason as R};

        use super::*;
        use crate::fs_backend_exfat::translate_exfat_error;

        fn shape(err: &FsError) -> String {
            match err {
                FsError::NotFound => "not_found".into(),
                FsError::IsDirectory => "is_directory".into(),
                FsError::Unsupported(t) => format!("unsupported:{t}"),
                FsError::UnsupportedFeature { feature, backend } => {
                    assert_eq!(*backend, crate::fs_backend_exfat::EXFAT_BACKEND_TAG);
                    format!("unsupported_feature:{feature}")
                }
                FsError::Corrupt(t) => format!("corrupt:{t}"),
                FsError::FileTooLarge { size, max } => format!("file_too_large:{size}:{max}"),
                other => panic!("unexpected {other}"),
            }
        }

        #[test]
        fn every_error_variant_maps_to_its_expected_error() {
            let table: Vec<(E, &str)> = alloc::vec![
                (
                    E::Io {
                        token: "io_read",
                        offset: 2
                    },
                    "corrupt:io_read"
                ),
                (
                    E::BadVbr(R::BadMagic),
                    "corrupt:exfat bad boot-sector magic"
                ),
                (E::BadUpcaseTable, "corrupt:exfat bad up-case table"),
                (E::BadEntrySet { token: "set_sum" }, "corrupt:set_sum"),
                (E::Inconsistent { token: "dir_cycle" }, "corrupt:dir_cycle"),
                (
                    E::UnsupportedFeature("texfat"),
                    "unsupported_feature:texfat"
                ),
                (E::NotFound { component: "x" }, "not_found"),
                (E::NotARegularFile, "is_directory"),
                (E::FileTooLarge { size: 9, max: 5 }, "file_too_large:9:5"),
                (
                    E::OutOfMemory { site: "oom_dir" },
                    "unsupported:out_of_memory"
                ),
            ];
            for (err, want) in table {
                let shown = format!("{err:?}");
                assert_eq!(shape(&translate_exfat_error(err)), want, "{shown}");
            }
        }

        #[test]
        fn every_boot_sector_reason_has_its_own_message() {
            let table = [
                (R::BadMagic, "corrupt:exfat bad boot-sector magic"),
                (R::BadBootSignature, "corrupt:exfat bad boot signature"),
                (R::BadGeometry, "corrupt:exfat bad boot-sector geometry"),
                (
                    R::BadBootChecksum,
                    "corrupt:exfat boot-region checksum mismatch",
                ),
            ];
            let mut seen = alloc::collections::BTreeSet::new();
            for (reason, want) in table {
                let got = shape(&translate_exfat_error(E::BadVbr(reason)));
                assert_eq!(got, want, "{reason:?}");
                assert!(seen.insert(got), "{reason:?} shares its message");
            }
        }
    }
}

// --- routing: which reader gets which volume ------------------------------------
//
// `probe_source_superblock` reads magic numbers and `dispatch_fs_over_source`
// picks the backend, so a wrong route hands a volume to a reader that misparses
// it, or to none. Every image the suites above mount is checked here, plus the
// precedence between magics and what happens to a volume nothing claims.

mod routing {
    use super::*;

    fn probed(source: &mut MemSource) -> ProbedFs {
        probe_source_superblock(source).unwrap_or_else(|e| panic!("probe: {}", e.as_log_token()))
    }

    fn zeros(len: usize) -> MemSource {
        MemSource::new(alloc::vec![0u8; len])
    }

    fn with_bytes(len: usize, patches: &[(usize, &[u8])]) -> MemSource {
        let mut data = alloc::vec![0u8; len];
        for (at, bytes) in patches {
            data[*at..*at + bytes.len()].copy_from_slice(bytes);
        }
        MemSource::new(data)
    }

    #[cfg(feature = "media")]
    #[test]
    fn media_images_are_routed_to_their_own_frontend() {
        for (image, want) in [
            ("erofs-lz4hc", ProbedFs::Erofs),
            ("squash-gzip", ProbedFs::Squashfs),
            ("squash-zstd", ProbedFs::Squashfs),
            ("iso9660-rr", ProbedFs::Iso9660),
            ("cramfs", ProbedFs::Cramfs),
            ("romfs", ProbedFs::Romfs),
            ("udf102", ProbedFs::Udf),
            ("udf201", ProbedFs::Udf),
            ("udf-bridge", ProbedFs::Udf),
            // Routed to UDF; only a lamfold-udf that reads 512-byte blocks can mount it.
            ("udf201-bs512", ProbedFs::Udf),
            ("refuse-erofs-fragments", ProbedFs::Erofs),
        ] {
            assert_eq!(probed(&mut MemSource::from_zstd(image)), want, "{image}");
        }
    }

    /// Volume recognition descriptors from byte 32768, `""` leaving a slot
    /// empty, with or without a UDF anchor at sector 256.
    fn optical(descriptors: &[&str], anchor: bool) -> ProbedFs {
        let tag = anchor_tag(256);
        let mut patches: alloc::vec::Vec<(usize, &[u8])> = descriptors
            .iter()
            .enumerate()
            .map(|(i, id)| (0x8001 + i * 2048, id.as_bytes()))
            .collect();
        if anchor {
            patches.push((256 * 2048, &tag));
        }
        probed(&mut with_bytes(257 * 2048, &patches))
    }

    #[cfg(feature = "media")]
    #[test]
    fn udf_is_preferred_to_iso9660_on_a_bridge_disc() {
        for nsr in [*b"NSR02", *b"NSR03"] {
            let mut image = fixture("udf-bridge");
            let at = image
                .windows(5)
                .position(|w| w == b"NSR02")
                .expect("the bridge image declares NSR02");
            assert!(at >= 0x8000, "{at}");
            image[at..at + 5].copy_from_slice(&nsr);
            assert_eq!(probed(&mut MemSource::new(image.clone())), ProbedFs::Udf);
            // With no anchor, the backups included, there's no UDF volume to open.
            let last = image.len() / 2048 - 1;
            for sector in [256, last - 256, last] {
                image[sector * 2048..sector * 2048 + 16].fill(0);
            }
            assert_eq!(probed(&mut MemSource::new(image)), ProbedFs::Iso9660);
        }
        // With 4096-byte sectors every other slot is empty; with no ISO 9660
        // side there's nothing to try first.
        let spread = ["BEA01", "", "NSR02", "", "TEA01"];
        assert_eq!(optical(&spread, true), ProbedFs::Udf);
    }

    /// A descriptor tag for an Anchor Volume Descriptor Pointer at `sector`.
    fn anchor_tag(sector: u32) -> [u8; 16] {
        let mut tag = [0u8; 16];
        tag[0] = 2;
        tag[2] = 3;
        tag[12..].copy_from_slice(&sector.to_le_bytes());
        tag[4] = tag.iter().fold(0u8, |sum, &b| sum.wrapping_add(b));
        tag
    }

    fn with_anchor(len: usize, size: usize, sector: usize) -> ProbedFs {
        let tag = anchor_tag(sector as u32);
        probed(&mut with_bytes(len, &[(sector * size, &tag)]))
    }

    #[test]
    fn udf_is_found_at_every_sector_size_and_anchor() {
        for size in [512, 1024, 2048, 4096] {
            let len = 4 << 20;
            let last = len / size - 1;
            for sector in [256, last - 256, last] {
                assert_eq!(
                    with_anchor(len, size, sector),
                    ProbedFs::Udf,
                    "{size} {sector}"
                );
            }
        }
    }

    #[test]
    fn an_anchor_that_isnt_one_is_not_udf() {
        let len = 1 << 20;
        // Written for another sector, so this is some other size's data.
        let wrong_sector = anchor_tag(255);
        let bad_checksum = {
            let mut tag = anchor_tag(256);
            tag[4] ^= 1;
            tag
        };
        for tag in [wrong_sector, bad_checksum] {
            assert_eq!(
                probed(&mut with_bytes(len, &[(256 * 512, &tag)])),
                ProbedFs::Unknown
            );
        }
        // Too short for any anchor but a tag the size of the source.
        assert_eq!(probed(&mut zeros(2048)), ProbedFs::Unknown);
    }

    #[test]
    fn iso9660_without_a_recognition_sequence_stays_iso9660() {
        assert_eq!(optical(&["CD001", "CD001"], true), ProbedFs::Iso9660);
        assert_eq!(
            optical(&["CD001", "BEA01", "TEA01"], true),
            ProbedFs::Iso9660
        );
        // The area ends at the first thing that isn't a descriptor.
        let past_the_end = ["CD001", "xxxxx", "NSR02"];
        assert_eq!(optical(&past_the_end, true), ProbedFs::Iso9660);
    }

    #[test]
    fn btrfs_images_are_routed_to_btrfs() {
        for image in [
            "btrfs-f1_single_uncompressed",
            "btrfs-f4_single_lzo",
            "btrfs-f12_subvolumes",
            "btrfs-f15_fscrypt_markers",
        ] {
            assert_eq!(
                probed(&mut MemSource::from_zstd(image)),
                ProbedFs::Btrfs,
                "{image}"
            );
        }
    }

    #[cfg(feature = "xfs")]
    #[test]
    fn xfs_images_are_routed_to_xfs_including_the_ones_it_refuses() {
        for image in [
            "xfs-v5_modern",
            "xfs-v4_legacy",
            "xfs-v5_dirty_log",
            "xfs-v5_asciici_reject",
            "xfs-v5_rtgroups_reject",
        ] {
            assert_eq!(
                probed(&mut MemSource::from_zstd(image)),
                ProbedFs::Xfs,
                "{image}"
            );
        }
    }

    #[test]
    fn ext4_is_routed_to_ext4() {
        let mut source = MemSource::from_zstd("ext4/test_disk1");
        assert_eq!(probed(&mut source), ProbedFs::Ext4);
        let backend = dispatch_fs_over_source(source, None).unwrap();
        assert_eq!(backend.tag(), crate::fs_backend_ext4::EXT4_BACKEND_TAG);
    }

    // exFAT has no probe variant: it is recognized from the partition table's
    // own scan on the whole-partition path, so a bare source holding one is
    // unclaimed here. If a variant is added, this and the route should follow.
    #[test]
    fn exfat_is_not_claimed_by_the_source_probe() {
        let mut source = MemSource::from_zstd("exfat-fix");
        assert_eq!(probed(&mut source), ProbedFs::Unknown);
        let err = dispatch_fs_over_source(source, None).err().unwrap();
        assert!(
            matches!(err, FsError::Unsupported(_)),
            "{}",
            err.as_log_token()
        );
    }

    #[test]
    fn a_volume_nothing_claims_is_unsupported_and_never_mounted() {
        for len in [0, 1, 511, 1024, 1024 + 58, 65_536, 65_536 + 4_096, 1 << 20] {
            let mut source = zeros(len);
            assert_eq!(probed(&mut source), ProbedFs::Unknown, "{len} bytes");
            let err = dispatch_fs_over_source(zeros(len), None).err().unwrap();
            assert!(
                matches!(err, FsError::Unsupported(_)),
                "{len} bytes: {}",
                err.as_log_token()
            );
        }
    }

    // A source shorter than a magic's offset must not be read past its end.
    #[test]
    fn a_source_cut_short_inside_a_magic_is_not_misrouted() {
        for (len, patches) in [
            (1024 + 56 + 1, &[(1024 + 56, &[0x53u8][..])][..]),
            (
                0x10000 + 0x40 + 7,
                &[(0x10000 + 0x40, b"_BHRfS_" as &[u8])][..],
            ),
            (3, &[(0, b"XFS" as &[u8])][..]),
            (0x8001 + 4, &[(0x8001, b"CD00" as &[u8])][..]),
        ] {
            assert_eq!(
                probed(&mut with_bytes(len, patches)),
                ProbedFs::Unknown,
                "{len}"
            );
        }
    }

    #[test]
    fn probing_leaves_the_source_at_the_start() {
        let mut source = MemSource::from_zstd("squash-gzip");
        probed(&mut source);
        let mut head = [0u8; 4];
        embedded_io::Read::read_exact(&mut source, &mut head).unwrap();
        assert_eq!(&head, b"hsqs");
    }

    // The order the probe tries magics in decides which reader a volume with two
    // of them goes to. These pin the order that ships.
    #[test]
    fn deeper_magics_take_precedence_over_byte_zero_ones() {
        const EXT4: (usize, &[u8]) = (1024 + 56, &[0x53, 0xEF]);
        const BTRFS: (usize, &[u8]) = (0x10000 + 0x40, b"_BHRfS_M");
        const XFS: (usize, &[u8]) = (0, b"XFSB");
        const EROFS: (usize, &[u8]) = (1024, &[0xE2, 0xE1, 0xF5, 0xE0]);
        const SQUASH: (usize, &[u8]) = (0, b"hsqs");
        let len = 0x10000 + 4096;
        assert_eq!(probed(&mut with_bytes(len, &[EXT4, BTRFS])), ProbedFs::Ext4);
        assert_eq!(probed(&mut with_bytes(len, &[BTRFS, XFS])), ProbedFs::Btrfs);
        assert_eq!(probed(&mut with_bytes(len, &[XFS, EROFS])), ProbedFs::Xfs);
        assert_eq!(
            probed(&mut with_bytes(len, &[EROFS, SQUASH])),
            ProbedFs::Erofs
        );
    }
}

// --- ZFS ----------------------------------------------------------------------
//
// Pools OpenZFS built, with the file hashes OpenZFS reported when it mounted
// them. `mount_pool` imports a pool from its member disks and gives back one
// backend per dataset that opens as a filesystem, so the tests pick the dataset
// the manifest names. The stripe pool has two top-level vdevs, which must be
// refused.

#[cfg(feature = "zfs")]
mod zfs_pools {
    use super::*;
    use crate::fs_backend_zfs::{ZfsBackend, ZFS_BACKEND_TAG};

    struct Pool {
        name: String,
        pool: String,
        dataset: String,
        expect: String,
        members: Vec<String>,
    }

    fn pool(name: &str) -> Pool {
        let path =
            StdPathBuf::from(env!("CARGO_MANIFEST_DIR")).join("fixtures/readers/zfs-index.tsv");
        let text = fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
        let row = text
            .lines()
            .filter(|l| !l.starts_with('#'))
            .map(|l| l.split('\t').collect::<Vec<_>>())
            .find(|f| f[0] == name)
            .unwrap_or_else(|| panic!("{name} isn't in zfs-index.tsv"));
        Pool {
            name: row[0].to_string(),
            pool: row[1].to_string(),
            dataset: row[2].to_string(),
            expect: row[3].to_string(),
            members: row[4].split(',').map(String::from).collect(),
        }
    }

    fn import(pool: &Pool) -> Result<Vec<ZfsBackend<MemSource>>, FsError> {
        import_without(pool, None)
    }

    // The pool's members in order, minus the one at `skip`: a disk that died or
    // wasn't found.
    fn import_without(
        pool: &Pool,
        skip: Option<usize>,
    ) -> Result<Vec<ZfsBackend<MemSource>>, FsError> {
        let members = pool
            .members
            .iter()
            .enumerate()
            .filter(|(i, _)| Some(*i) != skip)
            .map(|(_, stem)| {
                let source = MemSource::from_zstd(&format!("zfs-{stem}"));
                let bytes = source.byte_len();
                lamzfs::PoolMember::new(crate::block_source::SourceReader::new(source), bytes)
            })
            .collect();
        ZfsBackend::mount_pool(members)
    }

    // The label the wrapper gives a dataset: its path inside the pool, or the pool
    // name for the root dataset.
    fn label_of(pool: &Pool) -> String {
        pool.dataset
            .strip_prefix(&format!("{}/", pool.pool))
            .unwrap_or(&pool.dataset)
            .to_string()
    }

    fn mount_zfs(name: &'static str) -> Box<dyn FsBackend> {
        let pool = pool(name);
        let want = label_of(&pool);
        let backends =
            import(&pool).unwrap_or_else(|e| panic!("import {name}: {}", e.as_log_token()));
        let labels: Vec<_> = backends
            .iter()
            .map(|b| b.label().map(String::from))
            .collect();
        backends
            .into_iter()
            .find(|b| b.label() == Some(want.as_str()))
            .map(|b| Box::new(b) as Box<dyn FsBackend>)
            .unwrap_or_else(|| panic!("{name}: no dataset {want} among {labels:?}"))
    }

    macro_rules! zfs_suite {
        ($module:ident, $name:literal) => {
            mod $module {
                use super::*;

                // The wrapper follows a symlink in read, read_at, metadata and
                // read_dir through lamzfs's `read_link`, so `/vmlinuz` reads as the
                // kernel it points at.
                reader_suite!(
                    pool,
                    || mount_zfs($name),
                    ZFS_BACKEND_TAG,
                    concat!("zfs-", $name),
                    FsError::NotDirectory,
                    true
                );
            }
        };
    }

    zfs_suite!(single_gzip, "single_gzip");
    zfs_suite!(mirror_lz4, "mirror_lz4");
    zfs_suite!(proxmox_rpool, "proxmox_rpool");
    zfs_suite!(encrypted_sibling, "encrypted_sibling");

    #[test]
    fn two_top_level_vdevs_are_refused_as_unsupported() {
        let pool = pool("refuse_stripe");
        assert!(pool.expect.starts_with("refuse:"));
        match import(&pool) {
            Err(FsError::UnsupportedFeature { feature, backend }) => {
                assert_eq!(backend, ZFS_BACKEND_TAG);
                assert_eq!(feature, pool.expect.trim_start_matches("refuse:"));
            }
            Err(other) => panic!("{}", other.as_log_token()),
            Ok(_) => panic!("{}: imported", pool.name),
        }
    }

    // lamzfs reads a mirror from the members that are present, as ZFS does, and
    // every block still has to verify its checksum. Each side alone gives the
    // whole tree the pool's own manifest lists.
    macro_rules! degraded_mirror_suite {
        ($module:ident, $missing:literal) => {
            mod $module {
                use super::*;

                reader_suite!(
                    pool,
                    || {
                        let pool = pool("mirror_lz4");
                        let backends = import_without(&pool, Some($missing))
                            .unwrap_or_else(|e| panic!("degraded import: {}", e.as_log_token()));
                        let want = label_of(&pool);
                        backends
                            .into_iter()
                            .find(|b| b.label() == Some(want.as_str()))
                            .map(|b| Box::new(b) as Box<dyn FsBackend>)
                            .expect("the boot dataset")
                    },
                    ZFS_BACKEND_TAG,
                    "zfs-mirror_lz4",
                    FsError::NotDirectory,
                    true
                );
            }
        };
    }

    degraded_mirror_suite!(mirror_without_member_0, 0);
    degraded_mirror_suite!(mirror_without_member_1, 1);

    #[test]
    fn a_pool_without_bootfs_probes_its_datasets() {
        let pool = pool("mirror_lz4");
        let backends = import(&pool).unwrap_or_else(|e| panic!("{}", e.as_log_token()));
        let labels: Vec<_> = backends.iter().filter_map(|b| b.label()).collect();
        assert!(labels.contains(&label_of(&pool).as_str()), "{labels:?}");
        assert!(labels.len() >= 2, "only {labels:?} opened, so no probe ran");
    }

    // Pools OpenZFS 2.3.9 wrote, committed in the lamzfs repository from v0.2.0
    // on (the published crate excludes them, and they're tens of MB, so they
    // aren't copied here). `LAMZFS_FIXTURES` names the tests/fixtures directory;
    // without it a lamzfs checkout beside this one is used. A test says it is
    // skipped, and why, when an image isn't there.
    mod lamzfs_checkout {
        use super::*;
        use crate::zfs_label_probe_pure as probe;

        const LAB_NOTE_SHA256: &str =
            "0b2fc5988e3c9263930c000430f248121181b5b3dabd469564b35e8e73d6c600";

        fn image(stem: &str) -> Option<MemSource> {
            let dir = std::env::var_os("LAMZFS_FIXTURES").map_or_else(
                || StdPathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../lamzfs/tests/fixtures"),
                StdPathBuf::from,
            );
            let path = dir.join(format!("{stem}.img.zst"));
            if path.exists() {
                return Some(MemSource::from_zstd_file(&path));
            }
            eprintln!(
                "skipped: {} isn't there; set LAMZFS_FIXTURES to tests/fixtures of a lamzfs checkout at v0.2.0 or later",
                path.display()
            );
            None
        }

        struct Mounted {
            result: Result<Vec<ZfsBackend<MemSource>>, FsError>,
            reads: Vec<Arc<AtomicUsize>>,
        }

        impl Mounted {
            fn read_calls(&self) -> usize {
                self.reads.iter().map(|r| r.load(Ordering::Relaxed)).sum()
            }

            fn backends(self) -> Vec<ZfsBackend<MemSource>> {
                self.result
                    .unwrap_or_else(|e| panic!("{}: {e}", e.as_log_token()))
            }
        }

        fn mount(stems: &[&str]) -> Option<Mounted> {
            let sources: Vec<_> = stems.iter().map(|s| image(s)).collect::<Option<_>>()?;
            let reads = sources.iter().map(|s| Arc::clone(&s.reads)).collect();
            let members = sources
                .into_iter()
                .map(|source| {
                    let bytes = source.byte_len();
                    lamzfs::PoolMember::new(crate::block_source::SourceReader::new(source), bytes)
                })
                .collect();
            Some(Mounted {
                result: ZfsBackend::mount_pool(members),
                reads,
            })
        }

        fn labels_stems(variant: &str) -> Vec<String> {
            (0..3)
                .map(|i| format!("real_labels.{variant}.{i}"))
                .collect()
        }

        fn mount_labels(variant: &str) -> Option<Mounted> {
            let stems = labels_stems(variant);
            mount(&stems.iter().map(String::as_str).collect::<Vec<_>>())
        }

        fn sha256_hex(data: &[u8]) -> String {
            Sha256::digest(data)
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect()
        }

        #[test]
        fn bootfs_is_mounted_alone_and_costs_a_fraction_of_the_probe() {
            let Some(mounted) = mount(&["real_many_datasets.0"]) else {
                return;
            };
            let bootfs_reads = mounted.read_calls();
            let mut backends = mounted.backends();
            assert_eq!(backends.len(), 1, "bootfs names one dataset");
            assert_eq!(backends[0].label(), Some("ROOT/pve-1"));
            assert!(!backends[0]
                .read(&Path::try_from_str("/hello").unwrap())
                .unwrap()
                .is_empty());

            // What the fallback would cost on the same pool: List the datasets and
            // open every one, as the probe does.
            let source = image("real_many_datasets.0").unwrap();
            let probe_counter = Arc::clone(&source.reads);
            let bytes = source.byte_len();
            let mut zfs = lamzfs::Zfs::import(alloc::vec![lamzfs::PoolMember::new(
                crate::block_source::SourceReader::new(source),
                bytes
            )])
            .unwrap();
            let datasets = zfs.datasets().unwrap();
            assert!(datasets.len() >= 704, "{} datasets", datasets.len());
            let opened = datasets
                .iter()
                .filter(|ds| {
                    let ds: Vec<&str> = ds.iter().map(String::as_str).collect();
                    zfs.read_dir(&ds, &[]).is_ok()
                })
                .count();
            let probe_reads = probe_counter.load(Ordering::Relaxed);
            eprintln!(
                "bootfs mount: {bootfs_reads} reads; probing {} datasets ({opened} open): {probe_reads} reads",
                datasets.len()
            );
            assert!(opened >= 350, "{opened} datasets open");
            assert!(bootfs_reads * 10 < probe_reads);
        }

        #[test]
        fn a_raidz_pool_mounts_its_bootfs_dataset() {
            let Some(mounted) = mount_labels("clean") else {
                return;
            };
            let mut backends = mounted.backends();
            assert_eq!(backends.len(), 1);
            assert_eq!(backends[0].label(), Some("lab"));
            let note = backends[0]
                .read(&Path::try_from_str("/note.txt").unwrap())
                .unwrap();
            assert_eq!(sha256_hex(&note), LAB_NOTE_SHA256);
        }

        // What `partitions::probe_superblock` does with a member, over the same
        // pure offsets and scan, reading a whole ring at a time.
        fn probes_as_zfs(source: &mut MemSource) -> bool {
            let mut ring = alloc::vec![0u8; probe::RING_BYTES];
            probe::uberblock_ring_offsets(source.byte_len()).any(|offset| {
                EioSeek::seek(source, SeekFrom::Start(offset)).unwrap();
                embedded_io::Read::read_exact(source, &mut ring).unwrap();
                probe::ring_holds_uberblock(&ring)
            })
        }

        fn first_ring_only_probes_as_zfs(source: &mut MemSource) -> bool {
            let first = probe::uberblock_ring_offsets(source.byte_len())
                .next()
                .unwrap();
            let mut ring = alloc::vec![0u8; probe::RING_BYTES];
            EioSeek::seek(source, SeekFrom::Start(first)).unwrap();
            embedded_io::Read::read_exact(source, &mut ring).unwrap();
            probe::ring_holds_uberblock(&ring)
        }

        #[test]
        fn a_member_with_a_zeroed_first_label_is_still_recognized() {
            for (variant, first_label_survives) in
                [("clean", true), ("l0zeroed", false), ("l0l1zeroed", false)]
            {
                let Some(mut member) = image(&format!("real_labels.{variant}.0")) else {
                    return;
                };
                assert_eq!(
                    first_ring_only_probes_as_zfs(&mut member),
                    first_label_survives,
                    "{variant}: the old first-label probe"
                );
                assert!(
                    probes_as_zfs(&mut member),
                    "{variant}: the four-label probe"
                );

                // The import the probe hands the member to agrees.
                let bytes = member.byte_len();
                let mut as_member =
                    lamzfs::PoolMember::new(crate::block_source::SourceReader::new(member), bytes);
                let id = lamzfs::peek_pool_id(&mut as_member)
                    .unwrap_or_else(|e| panic!("{variant}: {}", e.token()));
                assert_eq!(id.name, "lamzr_labels", "{variant}");
            }
        }

        #[test]
        fn a_device_with_no_label_is_not_a_member() {
            let mut blank = MemSource::new(alloc::vec![0u8; 64 << 20]);
            assert!(!probes_as_zfs(&mut blank));
            let mut small = MemSource::new(alloc::vec![0u8; 300 << 10]);
            assert!(!probes_as_zfs(&mut small));
        }

        #[test]
        fn a_pool_whose_first_labels_are_zeroed_still_mounts_and_reads() {
            for variant in ["l0zeroed", "l0l1zeroed"] {
                let Some(mounted) = mount_labels(variant) else {
                    return;
                };
                let mut backends = mounted.backends();
                assert_eq!(backends[0].label(), Some("lab"), "{variant}");
                let note = backends[0]
                    .read(&Path::try_from_str("/note.txt").unwrap())
                    .unwrap();
                assert_eq!(sha256_hex(&note), LAB_NOTE_SHA256, "{variant}");
            }
        }

        #[test]
        fn a_destroyed_pool_is_probed_but_not_mounted() {
            let Some(mut member) = image("real_labels.destroyed.0") else {
                return;
            };
            assert!(probes_as_zfs(&mut member));
            let Some(mounted) = mount_labels("destroyed") else {
                return;
            };
            match mounted.result {
                Err(FsError::Unsupported("pool_destroyed")) => {}
                Err(other) => panic!("{other}"),
                Ok(_) => panic!("a destroyed pool mounted"),
            }
        }

        #[test]
        fn links_in_a_spill_block_and_a_pre_sa_dataset_go_through_read_link() {
            for (stem, label) in [("real_spill_links.0", "legacy"), ("real_pre_sa.0", "old")] {
                let Some(mounted) = mount(&[stem]) else {
                    return;
                };
                let mut backends = mounted.backends();
                let backend = backends
                    .iter_mut()
                    .find(|b| b.label() == Some(label))
                    .unwrap_or_else(|| panic!("{stem}: no dataset {label}"));
                let listing = backend.read_dir(&Path::try_from_str("/").unwrap()).unwrap();
                let links: Vec<_> = listing
                    .iter()
                    .filter(|e| e.kind == FileKind::Symlink)
                    .collect();
                assert!(links.len() >= 4, "{stem}: {} links", links.len());
                for link in links {
                    // The targets name files that were never created, so following
                    // one ends in NotFound. Any other error means the target
                    // couldn't be read.
                    let path = Path::try_from_str(&format!("/{}", link.name)).unwrap();
                    match backend.metadata(&path) {
                        Err(FsError::NotFound) => {}
                        other => panic!("{stem} {}: {other:?}", link.name),
                    }
                    assert!(backend.exists(&path).unwrap(), "{stem} {}", link.name);
                }
            }
        }
    }

    // Every lamzfs error and label reason, and the FsError it becomes. The label
    // tokens are the lamzfs ones with a `zfs_` prefix.
    mod error_translation {
        use lamzfs::{Error as E, LabelReason as R, Location};

        use super::*;
        use crate::fs_backend_zfs::translate_zfs_error;

        fn shape(err: &FsError) -> String {
            match err {
                FsError::NotFound => "not_found".into(),
                FsError::IsDirectory => "is_directory".into(),
                FsError::NotDirectory => "not_directory".into(),
                FsError::Unsupported(t) => format!("unsupported:{t}"),
                FsError::UnsupportedFeature { feature, backend } => {
                    assert_eq!(*backend, ZFS_BACKEND_TAG);
                    format!("unsupported_feature:{feature}")
                }
                FsError::Corrupt(t) => format!("corrupt:{t}"),
                FsError::IntegrityFailed(t) => format!("integrity_failed:{t}"),
                FsError::FileTooLarge { size, max } => format!("file_too_large:{size}:{max}"),
                other => panic!("unexpected {other}"),
            }
        }

        fn mapped(err: E) -> String {
            shape(&translate_zfs_error(err))
        }

        #[test]
        fn every_error_variant_maps_to_its_expected_error() {
            let at = Location::Uberblock;
            let table: Vec<(E, &str)> = alloc::vec![
                (
                    E::Io {
                        token: "io_read",
                        vdev: 1,
                        offset: 2
                    },
                    "corrupt:io_read"
                ),
                (E::NoValidUberblock, "corrupt:zfs_no_valid_uberblock"),
                (
                    E::UnsupportedFeature("encryption"),
                    "unsupported_feature:encryption"
                ),
                (
                    E::UnsupportedTopology("topo_draid"),
                    "unsupported_feature:topo_draid"
                ),
                (
                    E::Unsupported("pool_destroyed"),
                    "unsupported:pool_destroyed"
                ),
                (
                    E::ChecksumMismatch {
                        vdev: 1,
                        offset: 2,
                        what: "csum_fletcher4"
                    },
                    "integrity_failed:csum_fletcher4",
                ),
                (
                    E::Inconsistent {
                        token: "zap_micro",
                        where_: at
                    },
                    "corrupt:zap_micro"
                ),
                (
                    E::UnsupportedCompression { comp: 99 },
                    "unsupported_feature:zfs_compression"
                ),
                (
                    E::BadCompression {
                        comp: 15,
                        token: "comp_bad_data"
                    },
                    "corrupt:comp_bad_data"
                ),
                (E::NotFound { component: "x" }, "not_found"),
                (E::NotARegularFile, "is_directory"),
                (E::NotADirectory, "not_directory"),
                (E::NotASymlink, "unsupported:zfs_not_a_symlink"),
                (E::FileTooLarge { size: 9, max: 5 }, "file_too_large:9:5"),
                (
                    E::OutOfMemory {
                        site: "oom_dir_entries"
                    },
                    "unsupported:oom_dir_entries"
                ),
            ];
            for (err, want) in table {
                let shown = format!("{err:?}");
                assert_eq!(mapped(err), want, "{shown}");
            }
        }

        #[test]
        fn every_label_reason_has_its_own_token() {
            let table = [
                (R::BadMagic, "corrupt:zfs_label_bad_magic"),
                (R::BadChecksum, "corrupt:zfs_label_bad_checksum"),
                (R::NoLabels, "corrupt:zfs_label_none"),
                (R::PoolGuidMismatch, "corrupt:zfs_label_pool_guid_mismatch"),
                (R::NotAZfsMember, "corrupt:zfs_label_not_a_member"),
                (R::MemberMissing, "unsupported:zfs_label_member_missing"),
                (R::DuplicateMember, "unsupported:zfs_label_duplicate_member"),
            ];
            let mut seen = alloc::collections::BTreeSet::new();
            for (reason, want) in table {
                let got = mapped(E::BadLabel(reason));
                assert_eq!(got, want, "{reason:?}");
                assert!(seen.insert(got), "{reason:?} shares its token");
                // The suffix is lamzfs's own token, so the two vocabularies agree.
                let lamzfs_token = E::BadLabel(reason).token();
                assert!(want.ends_with(&format!("zfs_{lamzfs_token}")), "{reason:?}");
            }
        }

        // Tokens the next lamzfs release adds, as it names them: each reaches the
        // trust log unchanged and in the class that says what it is.
        #[test]
        fn the_new_typed_refusals_keep_their_tokens() {
            for token in ["tinyzap", "draid_failure_domains", "zap_micro_reserved"] {
                assert_eq!(
                    mapped(E::UnsupportedFeature(token)),
                    format!("unsupported_feature:{token}")
                );
            }
            for token in ["zap_name_utf8", "zap_blocks_cap"] {
                assert_eq!(
                    mapped(E::Inconsistent {
                        token,
                        where_: Location::Mos
                    }),
                    format!("corrupt:{token}")
                );
            }
        }
    }
}

// --- LVM ----------------------------------------------------------------------
//
// Each image is a real LVM2 physical volume with one logical volume, "boot", that
// holds a filesystem the Linux driver wrote and listed. The LVM wrappers take an
// already opened logical volume, so the tests open it the way the boot path's
// `OpenedLv::open` does, over the in-memory source. The same logical volume is
// probed and then handed to the plain dispatcher too.

mod lvm_volumes {
    use super::*;

    type Lv = lamlvm::OwnedLvReader<MemSource>;

    #[test]
    fn a_healthy_logical_volume_reports_nothing() {
        let lv = open_lv("btrfs");
        let backend =
            crate::fs_backend_lvm_btrfs::LvmBtrfsBackend::from_lv_parts(lv, "vg/boot").unwrap();
        assert_eq!(backend.short_volume(), None);
    }

    fn open_lv(kind: &str) -> Lv {
        let image = format!("lvm-{kind}");
        let lvm = lamlvm::Lvm2::open(MemSource::from_zstd(&image))
            .unwrap_or_else(|e| panic!("{image}: {e:?}"));
        lvm.open_lv_owned_by_name("boot", MemSource::from_zstd(&image))
            .unwrap_or_else(|e| panic!("{image}: {e:?}"))
            .unwrap_or_else(|| panic!("{image}: no LV named boot"))
    }

    fn mount_lvm(kind: &str) -> Box<dyn FsBackend> {
        let lv = open_lv(kind);
        let vg_lv = String::from("vg/boot");
        let backend: Result<Box<dyn FsBackend>, FsError> = match kind {
            "ext4" => crate::fs_backend_lvm::LvmExt4Backend::from_lv_parts(lv, vg_lv)
                .map(|b| Box::new(b) as Box<dyn FsBackend>),
            "btrfs" => crate::fs_backend_lvm_btrfs::LvmBtrfsBackend::from_lv_parts(lv, &vg_lv)
                .map(|b| Box::new(b) as Box<dyn FsBackend>),
            "fat" => crate::fs_backend_lvm_fat::from_lv_parts(lv)
                .map(|b| Box::new(b) as Box<dyn FsBackend>),
            other => panic!("{other}"),
        };
        backend.unwrap_or_else(|e| panic!("mount lvm-{kind}: {}", e.as_log_token()))
    }

    reader_suite!(
        ext4,
        || mount_lvm("ext4"),
        crate::fs_backend_lvm::LVM_EXT4_BACKEND_TAG,
        "lvm-ext4"
    );
    reader_suite!(
        btrfs,
        || mount_lvm("btrfs"),
        crate::fs_backend_lvm_btrfs::LVM_BTRFS_BACKEND_TAG,
        "lvm-btrfs"
    );
    reader_suite!(
        fat,
        || mount_lvm("fat"),
        crate::fs_backend_lvm_fat::LVM_FAT_RO_BACKEND_TAG,
        "lvm-fat"
    );

    // fatfs asks for a directory entry or a cluster at a time, and each request
    // used to reach the disk: 794 reads for these files.
    #[test]
    fn a_fat_logical_volume_is_read_through_windows() {
        let lvm = lamlvm::Lvm2::open(MemSource::from_zstd("lvm-fat")).unwrap();
        let source = MemSource::from_zstd("lvm-fat");
        let reads = source.reads.clone();
        let lv = lvm.open_lv_owned_by_name("boot", source).unwrap().unwrap();
        let mut backend = crate::fs_backend_lvm_fat::from_lv_parts(lv).unwrap();
        for file in [
            "/initrd.img-6.1.0-test",
            "/vmlinuz-6.1.0-test",
            "/os-release",
        ] {
            backend
                .read(&crate::fs_backend::PathBuf::from_str(file).unwrap())
                .unwrap();
        }
        let read = reads.load(Ordering::Relaxed);
        assert!(read <= 16, "{read} reads");
    }

    #[test]
    fn the_logical_volume_is_probed_as_the_filesystem_it_holds() {
        for (kind, want) in [
            ("ext4", ProbedFs::Ext4),
            ("btrfs", ProbedFs::Btrfs),
            ("fat", ProbedFs::Fat),
        ] {
            let mut lv = open_lv(kind);
            assert_eq!(
                probe_source_superblock(&mut lv).unwrap_or_else(|e| panic!("{}", e.as_log_token())),
                want,
                "{kind}"
            );
        }
    }

    // The plain dispatcher mounts ext4 and btrfs over any source, a logical volume
    // included. FAT over a generic source isn't wired, which the dispatcher says.
    #[test]
    fn the_plain_dispatcher_mounts_ext4_and_btrfs_over_a_logical_volume() {
        for (kind, tag_prefix) in [("ext4", "ext4-view@"), ("btrfs", "lambutter@")] {
            let backend = dispatch_fs_over_source(open_lv(kind), None)
                .unwrap_or_else(|e| panic!("{kind}: {}", e.as_log_token()));
            assert!(
                backend.tag().starts_with(tag_prefix),
                "{kind}: {}",
                backend.tag()
            );
        }
        let err = dispatch_fs_over_source(open_lv("fat"), None).err().unwrap();
        assert!(
            matches!(err, FsError::Unsupported(_)),
            "{}",
            err.as_log_token()
        );
    }

    #[test]
    fn a_volume_name_that_isnt_in_the_group_is_not_found() {
        let lvm = lamlvm::Lvm2::open(MemSource::from_zstd("lvm-ext4")).unwrap();
        let missing = lvm
            .open_lv_owned_by_name("nope", MemSource::from_zstd("lvm-ext4"))
            .unwrap_or_else(|e| panic!("{e:?}"));
        assert!(missing.is_none());
    }
}

mod lvm_images;

// The plain ext4 backend and the logical volume one share the window read. The
// LVM suites above cover the volume; this reads every file on the disk the other
// host ext4 tests use through the plain backend and checks windows against the
// whole file.
mod ext4_plain {
    use super::*;

    // The disk has an encrypted directory the reader declines to list, so this
    // walk skips directories that can't be read instead of failing on them.
    fn files_on_disk(backend: &mut dyn FsBackend) -> Vec<String> {
        let mut files = Vec::new();
        let mut pending = alloc::vec![String::from("/")];
        while let Some(dir) = pending.pop() {
            let Ok(entries) = backend.read_dir(&path(&dir)) else {
                continue;
            };
            for entry in entries {
                let full = format!("{}/{}", dir.trim_end_matches('/'), entry.name);
                match entry.kind {
                    FileKind::Directory => pending.push(full),
                    FileKind::Regular => files.push(full),
                    _ => {}
                }
            }
        }
        files
    }

    #[test]
    fn windows_are_filled_and_reads_past_the_end_return() {
        let mut backend = dispatch_fs_over_source(MemSource::from_zstd("ext4/test_disk1"), None)
            .unwrap_or_else(|e| panic!("{}", e.as_log_token()));
        let files = files_on_disk(&mut *backend);
        assert!(!files.is_empty());
        check_windowed_reads_of(&mut *backend, &files);
        check_reads_past_the_end_of(&mut *backend, &files);
    }
}

// --- FAT over the windowed block adapter ---------------------------------------
//
// The boot path reads a FAT partition through `WindowedFatAdapter` over a UEFI
// BlockIO. Here the same adapter runs over an image in memory that counts the
// block reads it is asked for, since each of those is a firmware call that takes
// the better part of a millisecond. fatfs reads a file a cluster at a time and
// looks every next cluster up in the FAT, so a volume with 512-byte clusters
// used to make about 6,000 reads for each MiB of a file.

mod fat_native {
    use std::{cell::RefCell, rc::Rc};

    use super::*;
    use crate::fs_backend_fat_ro::{BlockReads, FatRoBackend, FatRoIoError, WindowedFatAdapter};

    #[derive(Default)]
    struct Calls {
        reads: u64,
        bytes: u64,
        widest: usize,
    }

    /// `fail_wider_than`: refuse any read over that many bytes, as firmware
    /// refusing a window would. `fail_all`: refuse every read.
    struct CountedBlocks {
        image: Rc<Vec<u8>>,
        block_size: usize,
        calls: Rc<RefCell<Calls>>,
        fail_wider_than: usize,
        fail_all: Rc<RefCell<bool>>,
    }

    impl BlockReads for CountedBlocks {
        fn read_blocks(&mut self, lba: u64, dst: &mut [u8]) -> Result<(), FatRoIoError> {
            assert_eq!(dst.len() % self.block_size, 0, "a whole number of blocks");
            assert!(!dst.is_empty());
            let start = usize::try_from(lba).unwrap() * self.block_size;
            let Some(src) = self.image.get(start..start + dst.len()) else {
                return Err(FatRoIoError::Block("read_blocks failed"));
            };
            if *self.fail_all.borrow() || dst.len() > self.fail_wider_than {
                return Err(FatRoIoError::Block("read_blocks failed"));
            }
            let mut calls = self.calls.borrow_mut();
            calls.reads += 1;
            calls.bytes += dst.len() as u64;
            calls.widest = calls.widest.max(dst.len());
            dst.copy_from_slice(src);
            Ok(())
        }
    }

    struct Rig {
        calls: Rc<RefCell<Calls>>,
        fail_all: Rc<RefCell<bool>>,
    }

    impl Rig {
        fn reads(&self) -> u64 {
            self.calls.borrow().reads
        }
    }

    fn frag_image() -> Rc<Vec<u8>> {
        thread_local! {
            static IMAGE: Rc<Vec<u8>> = Rc::new(fixture("fat-frag"));
        }
        IMAGE.with(Rc::clone)
    }

    fn adapter_over(
        image: Rc<Vec<u8>>,
        block_size: usize,
        fail_wider_than: usize,
    ) -> (WindowedFatAdapter<CountedBlocks>, Rig) {
        let calls = Rc::new(RefCell::new(Calls::default()));
        let fail_all = Rc::new(RefCell::new(false));
        let media_len = image.len() as u64;
        let reads = CountedBlocks {
            image,
            block_size,
            calls: calls.clone(),
            fail_wider_than,
            fail_all: fail_all.clone(),
        };
        (
            WindowedFatAdapter::new(reads, block_size as u64, media_len),
            Rig { calls, fail_all },
        )
    }

    fn mount_with(
        image: Rc<Vec<u8>>,
        block_size: usize,
        fail_wider_than: usize,
    ) -> (FatRoBackend<WindowedFatAdapter<CountedBlocks>>, Rig) {
        let (adapter, rig) = adapter_over(image, block_size, fail_wider_than);
        let backend =
            FatRoBackend::from_adapter(adapter, crate::fs_backend_fat_ro::FAT_RO_BACKEND_TAG)
                .unwrap_or_else(|e| panic!("mount: {}", e.as_log_token()));
        (backend, rig)
    }

    fn mount_frag() -> Box<dyn FsBackend> {
        Box::new(mount_with(frag_image(), 512, usize::MAX).0)
    }

    reader_suite!(
        windowed,
        mount_frag,
        crate::fs_backend_fat_ro::FAT_RO_BACKEND_TAG,
        "fat-frag"
    );

    #[test]
    fn a_two_mib_file_takes_a_few_dozen_block_reads_not_thousands() {
        let (mut backend, rig) = mount_with(frag_image(), 512, usize::MAX);
        let before = rig.reads();
        let bytes = backend.read(&path("/BIG.BIN")).unwrap();
        let used = rig.reads() - before;

        assert_eq!(sha256_hex(&bytes), manifest("fat-frag")["/BIG.BIN"].detail);
        // 4,096 clusters: 32 windows of data, a window or two of FAT, and the
        // directory. The reader made over 12,000 reads for this file.
        assert!(used <= 64, "{used} block reads for 2 MiB");
        assert!(rig.calls.borrow().widest <= 64 * 1024, "reads stay bounded");
    }

    #[test]
    fn every_file_reads_the_same_at_both_common_block_sizes() {
        for block_size in [512, 4096] {
            let (mut backend, _) = mount_with(frag_image(), block_size, usize::MAX);
            check_against_manifest(
                &mut backend,
                crate::fs_backend_fat_ro::FAT_RO_BACKEND_TAG,
                "fat-frag",
            );
        }
    }

    #[test]
    fn a_fragmented_chain_reads_in_order() {
        let (mut backend, _) = mount_with(frag_image(), 512, usize::MAX);
        let want = &manifest("fat-frag")["/FRAG.BIN"];
        let whole = backend.read(&path("/FRAG.BIN")).unwrap();
        assert_eq!(sha256_hex(&whole), want.detail);
        // Windows that start inside one run of the chain and end in another.
        for offset in [8 * 1024 - 3, 8 * 1024, 100_000, 300_001, 655_000] {
            let got = backend.read_at(&path("/FRAG.BIN"), offset, 70_000).unwrap();
            let end = (offset as usize + 70_000).min(whole.len());
            assert_eq!(got, &whole[offset as usize..end], "@{offset}");
        }
    }

    #[test]
    fn a_window_the_firmware_refuses_falls_back_to_the_exact_read() {
        // Refusing anything wider than a cluster is the old reader's whole
        // repertoire: every read still has to come out right.
        let (mut backend, rig) = mount_with(frag_image(), 512, 512);
        check_against_manifest(
            &mut backend,
            crate::fs_backend_fat_ro::FAT_RO_BACKEND_TAG,
            "fat-frag",
        );
        assert!(rig.reads() > 10_000, "it did read cluster by cluster");
    }

    #[test]
    fn a_failing_device_is_a_backend_error_with_the_same_token_as_before() {
        let (mut backend, rig) = mount_with(frag_image(), 512, usize::MAX);
        *rig.fail_all.borrow_mut() = true;
        let err = backend.read(&path("/BIG.BIN")).unwrap_err();
        assert!(matches!(err, FsError::BackendOther(_)), "{err:?}");
        assert!(err.to_string().contains("read_blocks failed"), "{err}");
    }

    fn pattern(len: usize) -> Rc<Vec<u8>> {
        let mut state = 0x2545_F491_4F6C_DD1Du64;
        Rc::new(
            (0..len)
                .map(|_| {
                    state ^= state << 13;
                    state ^= state >> 7;
                    state ^= state << 17;
                    (state >> 32) as u8
                })
                .collect(),
        )
    }

    #[test]
    fn arbitrary_reads_and_seeks_return_the_bytes_under_the_cursor() {
        use fatfs::{Read as FatRead, Seek as FatSeek, SeekFrom as FatSeekFrom};

        // Not a multiple of the window, so the last window is short.
        for (block_size, len) in [(512usize, 1_003_520usize), (4096, 1_003_520), (512, 512)] {
            let image = pattern(len);
            let (mut adapter, _) = adapter_over(image.clone(), block_size, usize::MAX);
            let mut state = 0x9E37_79B9_7F4A_7C15u64;
            let mut next = move |bound: u64| {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                state % bound
            };
            for _ in 0..4000 {
                let at = next(len as u64 + 600);
                let want_len = match next(4) {
                    0 => 1 + next(8) as usize,
                    1 => 1 + next(600) as usize,
                    2 => 1 + next(70_000) as usize,
                    _ => 1 + next(200_000) as usize,
                };
                adapter.seek(FatSeekFrom::Start(at)).unwrap();
                let mut buf = alloc::vec![0xAAu8; want_len];
                let got = adapter.read(&mut buf).unwrap();
                let expect = (len as u64).saturating_sub(at).min(want_len as u64) as usize;
                assert_eq!(got, expect, "@{at}+{want_len}");
                if got > 0 {
                    let at = at as usize;
                    assert_eq!(&buf[..got], &image[at..at + got], "@{at}+{want_len}");
                }
            }
        }
    }

    #[test]
    fn two_far_apart_walks_do_not_evict_each_other() {
        use fatfs::{Read as FatRead, Seek as FatSeek, SeekFrom as FatSeekFrom};

        let image = pattern(8 << 20);
        let (mut adapter, rig) = adapter_over(image, 512, usize::MAX);
        let mut four = [0u8; 4];
        for step in 0..2000u64 {
            adapter.seek(FatSeekFrom::Start(4096 + 4 * step)).unwrap();
            adapter.read(&mut four).unwrap();
            adapter
                .seek(FatSeekFrom::Start(4 << 20 | (512 * step)))
                .unwrap();
            adapter.read(&mut four).unwrap();
        }
        // The second walk crosses 16 windows; the first stays in one.
        assert!(rig.reads() <= 20, "{} reads", rig.reads());
    }

    // A FAT32 volume's own bookkeeping, enough to cut one file's chain.
    struct Fat32Layout {
        bytes_per_sector: usize,
        sectors_per_cluster: usize,
        fat_start: usize,
        fat_len: usize,
        fat_count: usize,
        data_start: usize,
        root_cluster: u32,
    }

    impl Fat32Layout {
        fn of(image: &[u8]) -> Self {
            let u16_at = |at: usize| usize::from(u16::from_le_bytes([image[at], image[at + 1]]));
            let u32_at = |at: usize| u32::from_le_bytes(image[at..at + 4].try_into().unwrap());
            let bytes_per_sector = u16_at(11);
            let reserved = u16_at(14);
            let fat_count = usize::from(image[16]);
            let fat_sectors = u32_at(36) as usize;
            Self {
                bytes_per_sector,
                sectors_per_cluster: usize::from(image[13]),
                fat_start: reserved * bytes_per_sector,
                fat_len: fat_sectors * bytes_per_sector,
                fat_count,
                data_start: (reserved + fat_count * fat_sectors) * bytes_per_sector,
                root_cluster: u32_at(44),
            }
        }

        fn next(&self, image: &[u8], cluster: u32) -> u32 {
            let at = self.fat_start + 4 * cluster as usize;
            u32::from_le_bytes(image[at..at + 4].try_into().unwrap()) & 0x0FFF_FFFF
        }

        fn set_next(&self, image: &mut [u8], cluster: u32, value: u32) {
            for copy in 0..self.fat_count {
                let at = self.fat_start + copy * self.fat_len + 4 * cluster as usize;
                image[at..at + 4].copy_from_slice(&value.to_le_bytes());
            }
        }

        fn cluster_at(&self, cluster: u32) -> usize {
            self.data_start
                + (cluster as usize - 2) * self.sectors_per_cluster * self.bytes_per_sector
        }

        /// The offset of a root directory entry's 32 bytes, found by its 8.3 name.
        fn root_entry(&self, image: &[u8], short_name: &[u8; 11]) -> usize {
            let mut cluster = self.root_cluster;
            while (2..0x0FFF_FFF7).contains(&cluster) {
                let base = self.cluster_at(cluster);
                for entry in
                    (base..base + self.sectors_per_cluster * self.bytes_per_sector).step_by(32)
                {
                    if &image[entry..entry + 11] == short_name {
                        return entry;
                    }
                }
                cluster = self.next(image, cluster);
            }
            panic!(
                "{} isn't in the root directory",
                String::from_utf8_lossy(short_name)
            );
        }

        fn first_cluster(&self, image: &[u8], entry: usize) -> u32 {
            let high = u32::from(u16::from_le_bytes([image[entry + 20], image[entry + 21]]));
            let low = u32::from(u16::from_le_bytes([image[entry + 26], image[entry + 27]]));
            high << 16 | low
        }
    }

    /// FRAG.BIN with its chain cut after `keep` clusters: the FAT entry of the
    /// last one kept gets `link`. The directory entry still says 655,483 bytes.
    fn frag_with_chain_cut(keep: usize, link: u32) -> Rc<Vec<u8>> {
        let mut image = (*frag_image()).clone();
        let layout = Fat32Layout::of(&image);
        let entry = layout.root_entry(&image, b"FRAG    BIN");
        let mut cluster = layout.first_cluster(&image, entry);
        for _ in 1..keep {
            cluster = layout.next(&image, cluster);
        }
        layout.set_next(&mut image, cluster, link);
        Rc::new(image)
    }

    fn read_frag(image: Rc<Vec<u8>>) -> Result<Vec<u8>, FsError> {
        mount_with(image, 512, usize::MAX)
            .0
            .read(&path("/FRAG.BIN"))
    }

    #[test]
    fn a_whole_chain_still_reads_whole() {
        let bytes = read_frag(frag_image()).unwrap();
        assert_eq!(bytes.len(), 655_483);
    }

    #[test]
    fn a_chain_that_ends_before_the_entrys_size_is_an_error_not_a_short_file() {
        // Linux answers EIO here. lamfat 0.4.3 returned the clusters before the
        // break with Ok, so a kernel or initrd came back truncated.
        let err = read_frag(frag_with_chain_cut(100, 0x0FFF_FFFF)).unwrap_err();
        assert!(matches!(err, FsError::Corrupt(_)), "{err:?}");
        assert_eq!(err.as_log_token(), "fs_corrupt");
    }

    #[test]
    fn a_chain_that_runs_into_a_free_or_bad_cluster_is_an_error() {
        for link in [0u32, 0x0FFF_FFF7] {
            let err = read_frag(frag_with_chain_cut(100, link)).unwrap_err();
            assert!(
                matches!(err, FsError::Corrupt(_)),
                "link {link:#x}: {err:?}"
            );
        }
    }

    #[test]
    fn an_entry_that_claims_more_than_its_chain_holds_is_an_error() {
        let mut image = (*frag_image()).clone();
        let layout = Fat32Layout::of(&image);
        let entry = layout.root_entry(&image, b"A       BIN");
        // A.BIN is 64 KiB; say 4 MiB, far past the end of its chain.
        image[entry + 28..entry + 32].copy_from_slice(&(4u32 << 20).to_le_bytes());
        let (mut backend, _) = mount_with(Rc::new(image), 512, usize::MAX);
        let err = backend.read(&path("/A.BIN")).unwrap_err();
        assert!(matches!(err, FsError::Corrupt(_)), "{err:?}");
    }

    /// A reader that hands out `limit` bytes and then reports end of file, as
    /// one does that stops at a break nothing else noticed.
    struct StopsEarly {
        limit: usize,
        at: usize,
    }

    impl fatfs::IoBase for StopsEarly {
        type Error = fatfs::Error<FatRoIoError>;
    }

    impl fatfs::Read for StopsEarly {
        fn read(&mut self, buf: &mut [u8]) -> Result<usize, Self::Error> {
            let n = buf.len().min(self.limit - self.at).min(4096);
            buf[..n].fill(0x5A);
            self.at += n;
            Ok(n)
        }
    }

    #[test]
    fn a_reader_that_stops_short_of_the_entrys_size_is_an_error() {
        use crate::fs_backend_fat_ro::read_whole;

        let err = read_whole(
            &mut StopsEarly {
                limit: 10_000,
                at: 0,
            },
            655_483,
        )
        .unwrap_err();
        assert!(matches!(err, FsError::Corrupt(_)), "{err:?}");

        let bytes = read_whole(
            &mut StopsEarly {
                limit: 10_000,
                at: 0,
            },
            10_000,
        )
        .unwrap();
        assert_eq!(bytes.len(), 10_000);
        assert!(read_whole(&mut StopsEarly { limit: 0, at: 0 }, 0)
            .unwrap()
            .is_empty());
    }

    /// Mount and read every file, as the outcome a caller sees: the bytes, or
    /// the error's log token.
    fn read_everything(
        backend: &mut dyn FsBackend,
        files: &[String],
    ) -> Vec<(String, Result<Vec<u8>, String>)> {
        let mut out = Vec::new();
        for file in files {
            let result = backend
                .read(&path(file))
                .map_err(|e| e.as_log_token().to_string());
            out.push((file.clone(), result));
        }
        out
    }

    #[test]
    fn hostile_images_read_the_same_through_windows_as_cluster_by_cluster() {
        let clean = frag_image();
        let files: Vec<String> = manifest_files("fat-frag")
            .into_iter()
            .filter(|f| f != "/BIG.BIN")
            .collect();
        // The boot sector, the start of the FAT (which maps the first files) and
        // the root directory are the parts a hostile volume bends.
        let regions = [
            (0usize, 96usize),
            (32 * 512, 4096),
            (32 * 512 + 2 * 512 * 640, 2048),
        ];
        let mut state = 0xD1B5_4A32_D192_ED03u64;
        let mut next = move |bound: usize| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            (state % bound as u64) as usize
        };
        for round in 0..24 {
            let mut image = (*clean).clone();
            for _ in 0..1 + next(6) {
                let (base, span) = regions[next(regions.len())];
                image[base + next(span)] = next(256) as u8;
            }
            let image = Rc::new(image);

            // lamfat 0.4.3 overflows an unchecked multiply on some hostile boot
            // sectors, which panics in a debug build; both readers must meet the
            // same fate.
            let outcome = |fail_wider_than: usize| {
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    let (adapter, _) = adapter_over(image.clone(), 512, fail_wider_than);
                    FatRoBackend::from_adapter(
                        adapter,
                        crate::fs_backend_fat_ro::FAT_RO_BACKEND_TAG,
                    )
                    .map(|mut b| read_everything(&mut b, &files))
                    .map_err(|e| e.as_log_token().to_string())
                }))
                .map_err(|_| "panicked")
            };
            // Wider than a cluster refused: only exact reads, the old behavior.
            assert_eq!(outcome(usize::MAX), outcome(512), "round {round}");
        }
    }
}
