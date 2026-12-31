//! Layer: 4 (pure) — which partitions hold boot loaders, which loaders a
//! volume holds, when two are one system and how they're told apart.
//!
//! No firmware access, so the host test crate includes this file verbatim.
//! Reading the volumes stays in `esp_loaders.rs`.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::{
    format,
    string::{String, ToString},
    vec::Vec,
};

use crate::discovery_pure::{vendor_loader, vendor_title, LoaderFiles};

/// Other disks' ESPs searched, and entries listed from them, at most.
pub const MAX_VOLUMES: usize = 16;
pub const MAX_ENTRIES: usize = 24;
/// Directories of `\EFI` looked into on one volume.
pub const MAX_DIRS: usize = 32;

const MBR_ESP: u8 = 0xEF;

/// What a partition table says about a volume.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TableType {
    GptEsp,
    GptXbootldr,
    GptOther,
    Mbr(u8),
    /// The firmware describes no partition table entry for it
    None,
}

/// Whether a FAT volume is an EFI System Partition. A GPT type decides; without
/// one, an `\EFI` directory does.
pub fn is_esp(table: TableType, has_efi_dir: bool) -> bool {
    match table {
        TableType::GptEsp => true,
        TableType::GptXbootldr | TableType::GptOther => false,
        TableType::Mbr(os_type) => os_type == MBR_ESP || has_efi_dir,
        TableType::None => has_efi_dir,
    }
}

const END_TYPE: u8 = 0x7F;
const MEDIA_TYPE: u8 = 0x04;
const MEDIA_HARD_DRIVE: u8 = 0x01;

/// The disk part of a partition's device path (the nodes before its hard drive
/// node) and the partition's number. `None` for a volume that's no partition.
pub fn disk_and_partition(path: &[u8]) -> Option<(&[u8], u32)> {
    let mut at = 0;
    loop {
        let header = path.get(at..at + 4)?;
        let len = usize::from(u16::from_le_bytes([header[2], header[3]]));
        if header[0] == END_TYPE || len < 4 {
            return None;
        }
        if (header[0], header[1]) == (MEDIA_TYPE, MEDIA_HARD_DRIVE) {
            let number = path.get(at + 4..at + 8)?;
            return Some((&path[..at], u32::from_le_bytes(number.try_into().ok()?)));
        }
        at += len;
    }
}

/// LamBoot's NVRAM vendor GUID as every build of it holds it in its image.
const LAMBOOT_VENDOR_BYTES: [u8; 16] = [
    0x42, 0x4D, 0x41, 0x4C, 0x4F, 0x4F, 0x00, 0x54, 0, 0, 0, 0, 0, 0, 0, 0x01,
];

/// Whether an image is a LamBoot, of any version. Starting one from another's
/// menu would offer the first one back, without end.
pub fn is_lamboot(image: &[u8]) -> bool {
    image
        .windows(LAMBOOT_VENDOR_BYTES.len())
        .any(|w| w == LAMBOOT_VENDOR_BYTES)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Loader {
    Windows,
    SystemdBoot,
    Grub,
    /// A distribution's own GRUB, by its directory under `\EFI`
    VendorGrub(String),
    Refind,
    Limine,
    Fallback,
}

impl Loader {
    pub fn id(&self) -> String {
        match self {
            Self::Windows => String::from("windows"),
            Self::SystemdBoot => String::from("systemd-boot"),
            Self::Grub => String::from("grub"),
            Self::VendorGrub(dir) => format!("grub-{}", dir.to_ascii_lowercase()),
            Self::Refind => String::from("refind"),
            Self::Limine => String::from("limine"),
            Self::Fallback => String::from("fallback"),
        }
    }

    pub fn title(&self) -> String {
        match self {
            Self::Windows => String::from("Windows Boot Manager"),
            Self::SystemdBoot => String::from("systemd-boot"),
            Self::Grub => String::from("GRUB Bootloader"),
            Self::VendorGrub(dir) => vendor_title(dir),
            Self::Refind => String::from("rEFInd Boot Manager"),
            Self::Limine => String::from("Limine"),
            Self::Fallback => String::from("EFI Fallback"),
        }
    }
}

/// Windows keeps its loader one directory further down than the others.
pub const WINDOWS_DIR: &str = "Microsoft\\Boot";

/// One directory under `\EFI`, or `WINDOWS_DIR`, with its files.
pub struct Dir {
    pub name: String,
    pub files: Vec<String>,
}

/// A loader a volume holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Found {
    pub loader: Loader,
    /// The file to start
    pub start: String,
    /// The loader itself, which differs from `start` behind a shim
    pub image: String,
    /// The files that tell two installations of one loader apart
    pub config: Vec<String>,
}

/// The path of `name` in `dirs`, spelled as the volume spells it.
fn file_in(dirs: &[Dir], path: &str) -> Option<String> {
    let under_efi = path.trim_start_matches('\\').split_once('\\')?.1;
    let (dir, file) = under_efi.rsplit_once('\\')?;
    let dir = dirs.iter().find(|d| d.name.eq_ignore_ascii_case(dir))?;
    let file = dir.files.iter().find(|f| f.eq_ignore_ascii_case(file))?;
    Some(format!("\\EFI\\{}\\{file}", dir.name))
}

/// The loaders in one volume's `\EFI`, in the order they're listed. The
/// removable fallback is in the list only when nothing else is: Beside another
/// loader it's a copy of it or leads to it.
pub fn find_loaders(files: &LoaderFiles, dirs: &[Dir], secure_boot: bool) -> Vec<Found> {
    let mut found = Vec::new();
    let mut add = |loader: Loader, start: String, image: String, config: &[&str]| {
        found.push(Found {
            loader,
            start,
            image,
            config: config.iter().map(|c| String::from(*c)).collect(),
        });
    };
    if let Some(path) = file_in(dirs, crate::boot_next_pure::WINDOWS_BOOT_MANAGER) {
        let config = ["\\EFI\\Microsoft\\Boot\\BCD"];
        add(Loader::Windows, path.clone(), path, &config);
    }
    if let Some(path) = file_in(dirs, files.systemd_boot) {
        let config = ["\\loader\\loader.conf"];
        add(Loader::SystemdBoot, path.clone(), path, &config);
    }
    if let Some(path) = file_in(dirs, files.grub) {
        let config = ["\\EFI\\grub\\grub.cfg", "\\grub\\grub.cfg"];
        add(Loader::Grub, path.clone(), path, &config);
    }
    for dir in dirs {
        let names: Vec<&str> = dir.files.iter().map(String::as_str).collect();
        let Some((start, grub)) = vendor_loader(files, &dir.name, &names, secure_boot) else {
            continue;
        };
        let at = |file: &str| format!("\\EFI\\{}\\{file}", dir.name);
        let config = [at("grub.cfg"), String::from("\\grub\\grub.cfg")];
        let config = [config[0].as_str(), config[1].as_str()];
        add(
            Loader::VendorGrub(dir.name.clone()),
            at(start),
            at(grub),
            &config,
        );
    }
    if let Some(path) = file_in(dirs, files.refind) {
        let config = ["\\EFI\\refind\\refind.conf"];
        add(Loader::Refind, path.clone(), path, &config);
    }
    if let Some(path) = limine_in(files, dirs) {
        let dir = path.rsplit_once('\\').map_or("", |(dir, _)| dir);
        let beside = format!("{dir}\\limine.conf");
        let config = [
            beside.as_str(),
            "\\limine.conf",
            "\\boot\\limine.conf",
            "\\boot\\limine\\limine.conf",
        ];
        add(Loader::Limine, path.clone(), path.clone(), &config);
    }
    if found.is_empty() {
        if let Some(start) = file_in(dirs, files.removable_fallback) {
            let image = file_in(dirs, files.fallback_shim_next).unwrap_or_else(|| start.clone());
            found.push(Found {
                loader: Loader::Fallback,
                start,
                image,
                config: Vec::new(),
            });
        }
    }
    found
}

/// Limine under its own name anywhere in `\EFI`, or under the removable name in
/// a directory named for it.
fn limine_in(files: &LoaderFiles, dirs: &[Dir]) -> Option<String> {
    let [own, removable] = files.limine;
    let named = |dir: &&Dir| dir.name.to_ascii_lowercase().contains("limine");
    dirs.iter()
        .find_map(|d| file_in(dirs, &format!("\\EFI\\{}\\{own}", d.name)))
        .or_else(|| {
            dirs.iter()
                .filter(named)
                .find_map(|d| file_in(dirs, &format!("\\EFI\\{}\\{removable}", d.name)))
        })
}

/// `bytes` with every FAT volume serial number (`1A2B-3C4D`) zeroed. Mirrored
/// ESPs differ only in theirs, where a loader or its configuration names it. A
/// longer run of hex digits, such as a root filesystem's UUID, stays.
pub fn without_volume_serials(bytes: &[u8]) -> Vec<u8> {
    let part = |b: Option<&u8>| b.is_some_and(|b| b.is_ascii_hexdigit() || *b == b'-');
    let mut out = bytes.to_vec();
    let mut at = 0;
    while at + 9 <= bytes.len() {
        let w = &bytes[at..at + 9];
        let serial = w[4] == b'-'
            && w[..4].iter().all(u8::is_ascii_hexdigit)
            && w[5..].iter().all(u8::is_ascii_hexdigit)
            && !part(at.checked_sub(1).and_then(|i| bytes.get(i)))
            && !part(bytes.get(at + 9));
        if serial {
            out[at..at + 9].fill(0);
            at += 9;
        } else {
            at += 1;
        }
    }
    out
}

/// What makes two loaders on two volumes one system.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Fingerprint {
    pub path: String,
    pub image: [u8; 32],
    pub config: [u8; 32],
}

impl Fingerprint {
    pub fn new(start: &str, image: [u8; 32], config: [u8; 32]) -> Self {
        Self {
            path: start.to_ascii_lowercase(),
            image,
            config,
        }
    }
}

/// Where a loader was found, as far as it names one.
pub struct Place<'a> {
    pub partition_name: Option<&'a str>,
    pub filesystem_label: Option<&'a str>,
    /// Counted from 1
    pub disk: usize,
    pub partition: u32,
}

/// Names that tools and installers give every ESP, which tell nothing apart.
const GENERIC_LABELS: [&str; 8] = [
    "efi system partition",
    "efi system",
    "efi",
    "esp",
    "system",
    "primary",
    "basic data partition",
    "no name",
];

impl Place<'_> {
    pub fn label(&self) -> String {
        [self.partition_name, self.filesystem_label]
            .into_iter()
            .flatten()
            .map(str::trim)
            .find(|l| {
                !l.is_empty()
                    && !GENERIC_LABELS
                        .iter()
                        .any(|generic| l.eq_ignore_ascii_case(generic))
            })
            .map_or_else(|| format!("disk {}", self.disk), ToString::to_string)
    }

    pub fn position(&self) -> String {
        format!("disk {}, partition {}", self.disk, self.partition)
    }
}

/// The menu names of `loaders`, each a title and its place: A title that two of
/// them share gets the label, and where the labels are the same too, the disk
/// and partition number.
pub fn told_apart(loaders: &[(&str, &Place<'_>)]) -> Vec<String> {
    loaders
        .iter()
        .map(|(title, place)| {
            let same: Vec<_> = loaders.iter().filter(|(t, _)| t == title).collect();
            if same.len() == 1 {
                return String::from(*title);
            }
            let label = place.label();
            let shared = same.iter().filter(|(_, p)| p.label() == label).count() > 1;
            if shared {
                format!("{title} ({})", place.position())
            } else {
                format!("{title} ({label})")
            }
        })
        .collect()
}

/// The id of a loader on another disk: the plain one while no other entry has
/// or wants it, so that `default_entry = "windows"` names the only Windows
/// there is, and otherwise one carrying `suffix`.
pub fn entry_id(plain: &str, wanted_by: usize, taken: bool, suffix: &str) -> String {
    if wanted_by <= 1 && !taken {
        String::from(plain)
    } else {
        format!("{plain}-{suffix}")
    }
}

/// Whether the menu has to wait: Everything that could start is a loader found
/// on another disk, and no setting names an entry. `elsewhere` has one item for
/// each entry that isn't a tool.
pub fn nothing_starts_itself(elsewhere: &[bool], named: bool) -> bool {
    !named && !elsewhere.is_empty() && elsewhere.iter().all(|e| *e)
}
