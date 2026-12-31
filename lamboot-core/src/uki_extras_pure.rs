//! Layer: 3 (pure) — What a UKI's stub is handed besides the image: the files
//! a `.conf` entry names with `extra`, as systemd-boot passes them on.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::{string::String, vec::Vec};

/// The first systemd-stub that picks up an initrd its loader registered. An
/// older one fails to start its kernel when one is there.
pub const STUB_ENTRY_RESOURCES: u32 = 261;
/// The first systemd-stub that takes add-ons from its loader.
pub const STUB_ENTRY_ADDONS: u32 = 263;

/// The vendor media GUID an add-on is offered under (Boot Loader Interface,
/// "Passing Addons to the Stub").
pub const ADDON_MEDIA_GUID: [u8; 16] = [
    0xc9, 0x30, 0x34, 0x70, 0x7f, 0x7b, 0xda, 0x4a, 0xb6, 0x47, 0x6c, 0x0e, 0xeb, 0x8b, 0xa4, 0x8f,
];

pub const NEEDS_UKI: &str = "add-ons need an entry with a uki key";
pub const STUB_TOO_OLD: &str =
    "the UKI's stub takes no add-ons from a loader (systemd 263 or later)";
pub const ADDON_MISSING: &str = "an add-on is missing or can't be read";

/// What `extra` can name, by the file name's suffix.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExtraKind {
    Addon,
    Credential,
    Sysext,
    Confext,
}

impl ExtraKind {
    /// `None` for a name systemd-boot ignores: no known suffix, not ASCII, or
    /// too long for Linux.
    pub fn of(path: &str) -> Option<Self> {
        let name = file_name(path);
        if !name.is_ascii() || name.len() > 255 {
            return None;
        }
        let name = name.to_ascii_lowercase();
        [
            (".addon.efi", Self::Addon),
            (".cred", Self::Credential),
            (".sysext.raw", Self::Sysext),
            (".confext.raw", Self::Confext),
        ]
        .into_iter()
        .find_map(|(suffix, kind)| name.ends_with(suffix).then_some(kind))
    }

    /// The PCR systemd-boot measures the archive of this kind into.
    pub fn pcr(self) -> u32 {
        match self {
            Self::Sysext => 13,
            _ => 12,
        }
    }

    /// The TPM event's description, as systemd-boot words it.
    pub fn event(self) -> &'static str {
        match self {
            Self::Credential => "Entry credentials initrd",
            Self::Sysext => "Entry system extension initrd",
            Self::Confext => "Entry configuration extension initrd",
            Self::Addon => "",
        }
    }

    /// Where the archive puts its files, the directory's mode and the files'.
    fn target(self) -> Option<(&'static str, u32, u32)> {
        match self {
            Self::Credential => Some((".extra/credentials", 0o500, 0o400)),
            Self::Sysext => Some((".extra/sysext", 0o555, 0o444)),
            Self::Confext => Some((".extra/confext", 0o555, 0o444)),
            Self::Addon => None,
        }
    }
}

pub fn file_name(path: &str) -> &str {
    path.rsplit(['\\', '/']).next().unwrap_or(path)
}

/// Why the add-ons an entry names can't all reach the stub, judged before
/// the files are read. `present` answers whether a file is there.
pub fn addon_problem(
    extra: &[String],
    stub: Option<u32>,
    mut present: impl FnMut(&str) -> bool,
) -> Option<&'static str> {
    let mut addons = extra
        .iter()
        .filter(|path| ExtraKind::of(path) == Some(ExtraKind::Addon))
        .peekable();
    addons.peek()?;
    if stub.is_none_or(|version| version < STUB_ENTRY_ADDONS) {
        return Some(STUB_TOO_OLD);
    }
    addons.any(|path| !present(path)).then_some(ADDON_MISSING)
}

/// Why the stub would leave `addon` out, as far as that shows without
/// checking a signature, which is the stub's to do. An add-on the stub skips
/// would start the entry without the options it's there for.
pub fn addon_defect(addon: &[u8], uki: &[u8], secure_boot: bool) -> Option<&'static str> {
    let Some(signed) = is_signed(addon) else {
        return Some("an add-on isn't a PE file");
    };
    if crate::uki::section_bytes(addon, b".linux").is_some() {
        return Some("an add-on carries a kernel, so it isn't one");
    }
    if let (Some(wanted), Some(have)) = (
        crate::uki::section_bytes(addon, b".uname"),
        crate::uki::section_bytes(uki, b".uname"),
    ) {
        if !have.starts_with(wanted) && !wanted.starts_with(have) {
            return Some("an add-on is for another kernel (.uname differs)");
        }
    }
    (secure_boot && !signed).then_some("an add-on isn't signed, and Secure Boot is on")
}

/// Whether a PE file carries an Authenticode signature, `None` for a file
/// that isn't a PE.
pub fn is_signed(image: &[u8]) -> Option<bool> {
    let u16_at = |at: usize| {
        image
            .get(at..at.checked_add(2)?)
            .and_then(|b| b.try_into().ok())
            .map(u16::from_le_bytes)
    };
    let u32_at = |at: usize| {
        image
            .get(at..at.checked_add(4)?)
            .and_then(|b| b.try_into().ok())
            .map(u32::from_le_bytes)
    };
    if image.get(..2)? != b"MZ" {
        return None;
    }
    let pe = u32_at(0x3C)? as usize;
    if image.get(pe..pe.checked_add(4)?)? != b"PE\0\0" {
        return None;
    }
    let optional = pe + 24;
    let (count_at, directories) = match u16_at(optional)? {
        0x20B => (optional + 108, optional + 112),
        0x10B => (optional + 92, optional + 96),
        _ => return None,
    };
    // The certificate table is the fifth data directory.
    let size = if u32_at(count_at)? > 4 {
        u32_at(directories + 4 * 8 + 4)?
    } else {
        0
    };
    Some(size > 0)
}

/// The initrd archive of one kind, and what it goes into.
#[derive(Debug, PartialEq, Eq)]
pub struct Archive {
    pub kind: ExtraKind,
    pub bytes: Vec<u8>,
}

/// The archives systemd-boot builds of the data files, byte for byte so that
/// PCR 12 and 13 come out the same, in the order it measures and passes them.
/// `files` are in the entry's order, which numbers the inodes across kinds.
pub fn archives(files: &[(ExtraKind, &str, &[u8])]) -> Vec<Archive> {
    let mut inode = 1;
    let kinds = [ExtraKind::Credential, ExtraKind::Sysext, ExtraKind::Confext];
    let mut archives: [Vec<u8>; 3] = Default::default();
    for &(kind, name, content) in files {
        let (Some(at), Some((directory, dir_mode, mode))) =
            (kinds.iter().position(|k| *k == kind), kind.target())
        else {
            continue;
        };
        let out = &mut archives[at];
        record(out, &mut inode, ".extra", 0o040_555, &[]);
        record(out, &mut inode, directory, 0o040_000 | dir_mode, &[]);
        let mut path = String::from(directory);
        path.push('/');
        path.push_str(name);
        record(out, &mut inode, &path, 0o100_000 | mode, content);
    }
    kinds
        .into_iter()
        .zip(archives)
        .filter(|(_, bytes)| !bytes.is_empty())
        .map(|(kind, mut bytes)| {
            bytes.extend_from_slice(TRAILER);
            Archive { kind, bytes }
        })
        .collect()
}

/// The closing record, as systemd spells it: with a capital `B` in the name
/// size, where its other numbers are lower case. The PCR sees the difference.
const TRAILER: &[u8; 124] = b"070701\
    00000000000000000000000000000000000000010000000000000000\
    00000000000000000000000000000000\
    0000000B00000000TRAILER!!!\0\0\0\0";

/// One `newc` record. Owner, times and device numbers are zero, so that the
/// same files measure the same on every boot.
fn record(out: &mut Vec<u8>, inode: &mut u32, name: &str, mode: u32, content: &[u8]) {
    let size = u32::try_from(content.len()).unwrap_or(u32::MAX);
    let name_size = u32::try_from(name.len() + 1).unwrap_or(u32::MAX);
    out.extend_from_slice(b"070701");
    for word in [*inode, mode, 0, 0, 1, 0, size, 0, 0, 0, 0, name_size, 0] {
        for shift in (0..8).rev() {
            out.push(b"0123456789abcdef"[(word >> (shift * 4)) as usize & 0xF]);
        }
    }
    *inode += 1;
    out.extend_from_slice(name.as_bytes());
    out.push(0);
    out.resize(out.len().next_multiple_of(4), 0);
    out.extend_from_slice(content);
    out.resize(out.len().next_multiple_of(4), 0);
}

/// The device path an add-on is offered under: the vendor media node, then
/// its file name, then the end node. `None` for a name a node can't hold.
pub fn addon_device_path(name: &str) -> Option<Vec<u8>> {
    let mut wide: Vec<u8> = name.encode_utf16().flat_map(u16::to_le_bytes).collect();
    wide.extend_from_slice(&[0, 0]);
    let [low, high] = u16::try_from(wide.len() + 4).ok()?.to_le_bytes();
    let mut out = Vec::from([0x04, 0x03, 20, 0]);
    out.extend_from_slice(&ADDON_MEDIA_GUID);
    out.extend_from_slice(&[0x04, 0x04, low, high]);
    out.append(&mut wide);
    out.extend_from_slice(&[0x7F, 0xFF, 4, 0]);
    Some(out)
}

/// Whether a file in one of the stub's directories is one it picks up.
pub fn is_companion(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    [".addon.efi", ".cred", ".raw"]
        .iter()
        .any(|suffix| name.ends_with(suffix))
}

/// The directories systemd-stub looks in for a UKI's own files. Newer stubs
/// take the boot counter out of the name (`a+2-1.efi` reads `a.efi.extra.d`),
/// older ones don't, so both are named.
pub fn own_directories(uki: &str) -> Vec<String> {
    let mut out = Vec::from([String::from(uki) + ".extra.d"]);
    let (directory, name) = uki.split_at(uki.len() - file_name(uki).len());
    if let Some((stem, rest)) = name.split_once('+') {
        if let Some(dot) = rest.rfind('.') {
            if rest[..dot].chars().all(|c| c.is_ascii_digit() || c == '-') {
                let mut plain = String::from(directory);
                plain.push_str(stem);
                plain.push_str(&rest[dot..]);
                plain.push_str(".extra.d");
                out.push(plain);
            }
        }
    }
    out
}
