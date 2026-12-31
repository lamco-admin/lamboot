//! Layer: 3 (pure) — Parsers & Shared Types.
//!
//! Pure helpers for discovery — host-testable, no UEFI dependencies.
//!
//! Lives split from `discovery.rs` so it can be `#[path]`-included into
//! `lamboot-fs-tests` for unit testing without dragging in `Volume`,
//! `Policy`, `TrustLog`, or `BackendTag`. Same authoritative-source
//! pattern as `bls_parse.rs`, `pe_loader_pure.rs`, `trust_log_pure.rs`.
//!
//! This module is `no_std`-clean. It depends only on `alloc::string::*`.

// `unreachable_pub` and `dead_code` are allowed: this module is `#[path]`-included
// into both lamboot-core (a UEFI binary with no public API, where these pub items are
// unreachable) and lamboot-fs-tests (whose host tests reach them as an external
// consumer, so they must stay `pub`, and `#[expect]` would go unfulfilled there).
// `allow` is the only annotation that suits both consumers; matches pe_loader_pure.rs.
#![allow(dead_code)]
#![allow(unreachable_pub)]

extern crate alloc;
use alloc::{
    string::{String, ToString},
    vec::Vec,
};

/// Whether an image is shim: Its SBAT data has shim's own row, or, for one from
/// before SBAT (15.3), the file has shim's name.
pub fn is_shim(path: &str, image: &[u8]) -> bool {
    const SBAT_ROW: &[u8] = b"\nshim,";
    let name = path.rsplit(['\\', '/']).next().unwrap_or(path);
    let named = name
        .get(..4)
        .is_some_and(|start| start.eq_ignore_ascii_case("shim"));
    named || image.windows(SBAT_ROW.len()).any(|w| w == SBAT_ROW)
}

/// What the menu can tell two entries with one title apart by.
#[derive(Debug, Clone, Default)]
pub struct TitleFacts {
    pub title: String,
    pub version: Option<String>,
    pub machine_id: Option<String>,
    pub id: String,
}

/// The titles with those that occur twice made different, as systemd-boot does
/// it: the kernel's version, then the start of the machine ID, then the entry's
/// own identifier, each only where titles are still the same. kernel-install
/// gives every kernel of a distribution one title.
pub fn distinct_titles(entries: &[TitleFacts]) -> Vec<String> {
    const MACHINE_ID_SHOWN: usize = 8;
    let mut titles: Vec<String> = entries.iter().map(|e| e.title.clone()).collect();
    let facts: [fn(&TitleFacts) -> Option<&str>; 3] = [
        |e| e.version.as_deref(),
        |e| {
            e.machine_id
                .as_deref()
                .and_then(|m| m.get(..MACHINE_ID_SHOWN))
        },
        |e| Some(e.id.as_str()),
    ];
    for fact in facts {
        let same: Vec<bool> = titles
            .iter()
            .map(|title| titles.iter().filter(|other| *other == title).count() > 1)
            .collect();
        for ((title, entry), same) in titles.iter_mut().zip(entries).zip(same) {
            match fact(entry) {
                Some(text) if same && !text.is_empty() && !title.contains(text) => {
                    title.push_str(" (");
                    title.push_str(text);
                    title.push(')');
                }
                _ => {}
            }
        }
    }
    titles
}

/// Recognize directory names of the shape `<distro>-<uuid-ish>` used by
/// the systemd-boot discoverable-EFI pattern (Pop!_OS kernelstub layout
/// + Pop!_OS Recovery + Garuda variants + custom systemd-boot installs).
///
/// `Pop_OS-fc9ac3db-cac4-48bd-b437-cd47301f1c7f` → true
/// `Recovery-79EB-58C6` → true
/// `Linux` / `BOOT` / `fedora` / `systemd` → false (no dash)
/// `LamBoot` / `Microsoft` → false (no dash)
/// `foo-bar` → false (suffix not hex-shaped)
/// `-prefix-only` → false (empty distro name)
/// `name-zzz` → false (suffix not hex)
pub fn looks_like_distro_uuid_dir(dirname: &str) -> bool {
    let Some(dash_pos) = dirname.find('-') else {
        return false;
    };
    if dash_pos == 0 {
        return false;
    }
    let (name, suffix) = (&dirname[..dash_pos], &dirname[dash_pos + 1..]);
    if name.is_empty() || suffix.len() < 4 {
        return false;
    }
    let Some(first) = name.chars().next() else {
        return false;
    };
    if !first.is_ascii_alphabetic() {
        return false;
    }
    if !name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
        return false;
    }
    // Suffix: hex digits + dashes only. At least 4 hex digits total.
    if !suffix.chars().all(|c| c.is_ascii_hexdigit() || c == '-') {
        return false;
    }
    suffix.chars().filter(char::is_ascii_hexdigit).count() >= 4
}

/// Render a user-facing display name from a distro-UUID directory.
///
/// `Pop_OS-fc9ac3db-…` → `Pop!_OS` (System76 escapes the `!` as `_`)
/// `Recovery-79EB-58C6` → `Recovery`
/// `Garuda-aabbccdd-…` → `Garuda`
/// `name-only-no-dash` → `name-only-no-dash` (degenerate; caller should
///   only invoke after `looks_like_distro_uuid_dir` returns true)
pub fn pretty_name_from_distro_uuid_dir(dirname: &str) -> String {
    let prefix = dirname.find('-').map_or(dirname, |i| &dirname[..i]);
    if prefix == "Pop_OS" {
        return String::from("Pop!_OS");
    }
    prefix.to_string()
}

/// Convert forward-slash path to UEFI backslash path. Used when emitting
/// `EntryKind` paths (which are firmware-style backslashes everywhere
/// else in the bootloader's discovery layer).
pub fn forward_to_backslash(path: &str) -> String {
    path.replace('/', "\\")
}

/// The ESP paths of the loaders LamBoot offers to chainload, spelled the way
/// one firmware architecture names them (backslash paths from the ESP root).
///
/// File names carry the architecture: the UEFI specification's default
/// removable-media names (`BOOTX64.EFI`, `BOOTAA64.EFI`) and the suffix GRUB's
/// `grub-install`, shim and rEFInd append (`x64`, `aa64`). LamBoot builds for
/// these two only.
pub struct LoaderFiles {
    pub grub: &'static str,
    pub refind: &'static str,
    pub removable_fallback: &'static str,
    pub systemd_boot: &'static str,
    /// Limine's own name, and the removable one it takes in its own directory.
    pub limine: [&'static str; 2],
    /// The file shim loads next when shim is the removable fallback itself
    /// (`DEFAULT_LOADER` in shim's Make.defaults: `grub<suffix>.efi`).
    pub fallback_shim_next: &'static str,
    /// GRUB's and shim's names in a distribution's own directory. openSUSE's
    /// shim is `shim.efi` and loads `grub.efi`.
    pub vendor_grub: [&'static str; 2],
    pub vendor_shim: [&'static str; 2],
}

pub const X64_LOADER_FILES: LoaderFiles = LoaderFiles {
    grub: "\\EFI\\grub\\grubx64.efi",
    refind: "\\EFI\\refind\\refind_x64.efi",
    removable_fallback: "\\EFI\\BOOT\\BOOTX64.EFI",
    systemd_boot: "\\EFI\\systemd\\systemd-bootx64.efi",
    limine: ["limine_x64.efi", "BOOTX64.EFI"],
    fallback_shim_next: "\\EFI\\BOOT\\grubx64.efi",
    vendor_grub: ["grubx64.efi", "grub.efi"],
    vendor_shim: ["shimx64.efi", "shim.efi"],
};

pub const AA64_LOADER_FILES: LoaderFiles = LoaderFiles {
    grub: "\\EFI\\grub\\grubaa64.efi",
    refind: "\\EFI\\refind\\refind_aa64.efi",
    removable_fallback: "\\EFI\\BOOT\\BOOTAA64.EFI",
    systemd_boot: "\\EFI\\systemd\\systemd-bootaa64.efi",
    limine: ["limine_aa64.efi", "BOOTAA64.EFI"],
    fallback_shim_next: "\\EFI\\BOOT\\grubaa64.efi",
    vendor_grub: ["grubaa64.efi", "grub.efi"],
    vendor_shim: ["shimaa64.efi", "shim.efi"],
};

#[cfg(target_arch = "aarch64")]
pub const NATIVE_LOADER_FILES: &LoaderFiles = &AA64_LOADER_FILES;
#[cfg(not(target_arch = "aarch64"))]
pub const NATIVE_LOADER_FILES: &LoaderFiles = &X64_LOADER_FILES;

/// Whether `path` ends with the ESP path `file`, ignoring case (FAT is case
/// insensitive) and the separator (some firmware reports `/`-style nodes).
pub fn path_ends_with_file(path: &str, file: &str) -> bool {
    let norm = |s: &str| s.replace('/', "\\").to_ascii_uppercase();
    norm(path).ends_with(&norm(file))
}

/// Directories under `\EFI` that are never a distribution's own: the removable
/// path, LamBoot, what other scanners list, and Windows.
const NOT_VENDOR_DIRS: [&str; 6] = ["boot", "lamboot", "grub", "refind", "linux", "microsoft"];

/// What to start for the GRUB in the vendor directory `dir`, which holds the
/// files `names`: `(file to start, GRUB's file)`. Under Secure Boot that's the
/// directory's shim when there is one. `None` without a GRUB.
pub fn vendor_loader<'a>(
    files: &LoaderFiles,
    dir: &str,
    names: &[&'a str],
    secure_boot: bool,
) -> Option<(&'a str, &'a str)> {
    if NOT_VENDOR_DIRS.iter().any(|n| dir.eq_ignore_ascii_case(n)) {
        return None;
    }
    let find = |wanted: &[&str]| {
        wanted
            .iter()
            .find_map(|w| names.iter().find(|n| n.eq_ignore_ascii_case(w)).copied())
    };
    let grub = find(&files.vendor_grub)?;
    let shim = secure_boot.then(|| find(&files.vendor_shim)).flatten();
    Some((shim.unwrap_or(grub), grub))
}

/// The menu title for a vendor directory's GRUB.
pub fn vendor_title(dir: &str) -> String {
    let lower = dir.to_ascii_lowercase();
    let vendor = match lower.as_str() {
        "almalinux" => "AlmaLinux",
        "centos" => "CentOS",
        "opensuse" => "openSUSE",
        "redhat" => "Red Hat",
        "rocky" => "Rocky Linux",
        "sles" => "SLES",
        _ => {
            let mut title = String::from(dir);
            if let Some(first) = title.get_mut(..1) {
                first.make_ascii_uppercase();
            }
            title.push_str(" GRUB");
            return title;
        }
    };
    let mut title = String::from(vendor);
    title.push_str(" GRUB");
    title
}

/// Whether two ESP paths name one file.
pub fn same_esp_path(a: &str, b: &str) -> bool {
    let norm = |s: &str| {
        s.replace('/', "\\")
            .trim_start_matches('\\')
            .to_ascii_lowercase()
    };
    norm(a) == norm(b)
}
