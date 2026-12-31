//! Layer: 2 — Storage & Filesystems. (pure)
//!
//! Which btrfs subvolume an entry's kernel and initrd are in.
//!
//! Ubuntu, Mint, Debian, Calamares and Fedora install the system into a
//! subvolume of its own (`@`, `@rootfs`, `root`) and leave the filesystem's
//! default subvolume at the top level, so the default alone doesn't find
//! `/boot`. The entry says where its root is, in the words the kernel reads.

// `unreachable_pub` and `dead_code` are allowed as in `bls_parse`: The module
// is `#[path]`-included into the host tests, which need the items `pub`.
#![allow(dead_code)]
#![allow(unreachable_pub)]

use alloc::string::String;

/// The subvolume id of the top level of every btrfs.
pub const TOP_LEVEL_ID: u64 = 5;

/// Root subvolumes searched for BLS entries, besides the default one. No
/// snapshot is among them, and none is enumerated.
pub const ROOT_SUBVOLUME_NAMES: &[&str] = &["@", "@rootfs", "root"];

/// Linux's `PATH_MAX`, so a long command line can't ask for an unbounded walk.
const MAX_SUBVOLUME_PATH: usize = 4096;

/// A subvolume as a mount option names it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Subvolume {
    /// From the top level, with a leading slash and no trailing one.
    Path(String),
    Id(u64),
}

impl Subvolume {
    /// `subvol=`'s value. `None` for a value the kernel couldn't mount.
    pub fn from_path(value: &str) -> Option<Self> {
        if value.len() > MAX_SUBVOLUME_PATH {
            return None;
        }
        let mut path = String::new();
        for component in value.split('/').filter(|c| !c.is_empty()) {
            if component == "." || component == ".." {
                return None;
            }
            path.push('/');
            path.push_str(component);
        }
        if path.is_empty() {
            return (!value.is_empty()).then_some(Self::Id(TOP_LEVEL_ID));
        }
        Some(Self::Path(path))
    }
}

/// The last value of the command-line parameter `name`, as the kernel takes it.
/// Nothing after `--` is the kernel's.
fn parameter<'a>(options: &'a str, name: &str) -> Option<&'a str> {
    options
        .split_ascii_whitespace()
        .take_while(|word| *word != "--")
        .filter_map(|word| word.strip_prefix(name)?.strip_prefix('='))
        .last()
        .map(|value| value.trim_matches('"'))
}

/// The subvolume `rootflags=` names with `subvol=` or `subvolid=`. With both,
/// the kernel insists they agree, so the path is taken.
pub fn rootflags_subvolume(options: &str) -> Option<Subvolume> {
    let flags = parameter(options, "rootflags")?;
    let last = |name: &str| flags.split(',').rev().find_map(|f| f.strip_prefix(name));
    if let Some(path) = last("subvol=") {
        return Subvolume::from_path(path);
    }
    last("subvolid=")?
        .parse()
        .ok()
        .filter(|&id| id != 0)
        .map(Subvolume::Id)
}

/// The filesystem UUID of a `root=UUID=` parameter.
pub fn root_filesystem_uuid(options: &str) -> Option<&str> {
    parameter(options, "root")?.strip_prefix("UUID=")
}
