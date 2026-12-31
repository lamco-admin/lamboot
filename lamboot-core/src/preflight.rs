//! Layer: 4 — Policy & State.
//!
//! Preflight validation engine.
//!
//! Validates boot entries before presenting them in the menu.
//! Checks file existence, PE headers, initrd sanity, Secure Boot
//! compatibility, and filesystem driver availability.
//!
//! Core principle: NEVER block boot. All results are advisory.

use alloc::{format, string::String, vec::Vec};

use crate::{
    boot_types::{CheckResult, EntryKind, Icon, IsoSource, PreflightResult, Severity},
    btrfs_root_pure::{root_filesystem_uuid, rootflags_subvolume, Subvolume, TOP_LEVEL_ID},
    fs::Volume,
    secure::SecureBootState,
    uki_extras_pure,
};

fn ok() -> CheckResult {
    CheckResult {
        severity: Severity::Ok,
        message: String::new(),
    }
}

fn warning(msg: &str) -> CheckResult {
    CheckResult {
        severity: Severity::Warning,
        message: String::from(msg),
    }
}

fn error(msg: &str) -> CheckResult {
    CheckResult {
        severity: Severity::Error,
        message: String::from(msg),
    }
}

/// Run all applicable preflight checks for a boot entry.
/// Searches ESP first, then extra volumes for file existence (targeted
/// lookups only — no directory enumeration on large filesystems).
pub(crate) fn run_preflight(
    kind: &EntryKind,
    _icon: Icon,
    esp: &mut Volume,
    extra_volumes: &mut [Volume],
    source_volume: usize,
    sb_state: SecureBootState,
    _driver_count: usize,
) -> PreflightResult {
    // `_icon` and `_driver_count` are retained in the signature to keep
    // call sites unchanged but are currently unused — former consumer
    // `check_fs_driver` was removed (see note below).
    let mut checks = Vec::new();

    match kind {
        // The UKI of a `.conf` entry is on the entry's own volume.
        EntryKind::Uki {
            path,
            conf: Some(conf),
            ..
        } => {
            if let Some(why) = &conf.broken {
                checks.push(error(why));
            } else {
                let vol = match source_volume.checked_sub(1) {
                    Some(extra) => extra_volumes.get_mut(extra).unwrap_or(esp),
                    None => esp,
                };
                checks.push(check_pe_header(vol, path));
                if sb_state != SecureBootState::Disabled {
                    checks.push(check_secure_boot(vol, path));
                }
            }
        }

        EntryKind::Chainload { path } | EntryKind::Uki { path, .. } => {
            // Another volume's file, never a file of the same name on the ESP.
            let (esp, extra_volumes) = match source_volume.checked_sub(1) {
                Some(extra) if extra < extra_volumes.len() => {
                    (&mut extra_volumes[extra], Default::default())
                }
                _ => (esp, extra_volumes),
            };
            // PE checks read the file where it was found, under the path it was
            // found by: An entry may leave the `\boot\` prefix out (Bug 21).
            match locate(esp, extra_volumes, path, EntryRoot::default()) {
                Some((_, vol, resolved)) => {
                    checks.push(ok());
                    checks.push(check_pe_header(vol, &resolved));
                    if sb_state != SecureBootState::Disabled {
                        checks.push(check_secure_boot(vol, &resolved));
                    }
                }
                None => checks.push(error(&format!("File not found: {path}"))),
            }
        }

        EntryKind::LinuxLegacy {
            kernel_path,
            initrd_paths,
            options,
            found_in,
            pinned,
        } => {
            let root = EntryRoot {
                options,
                found_in: found_in.as_ref(),
                pinned: *pinned,
            };
            match locate(esp, extra_volumes, kernel_path, root) {
                Some((_, vol, resolved)) => {
                    checks.push(ok());
                    checks.push(check_pe_header(vol, &resolved));
                    if sb_state != SecureBootState::Disabled {
                        checks.push(check_secure_boot(vol, &resolved));
                    }
                }
                None => checks.push(error(&format!("File not found: {kernel_path}"))),
            }

            for ipath in initrd_paths {
                if locate(esp, extra_volumes, ipath, root).is_none() {
                    checks.push(warning(&format!("Initrd not found: {ipath}")));
                }
            }

            // root= check
            checks.push(check_root_param(options));

            // check_fs_driver was removed in SDS-2+SDS-6 era — under native
            // ext4-view backend the `driver_count == 0` heuristic is a
            // false positive, and `locate` above already answers the
            // reachability question definitively.
        }

        EntryKind::Iso {
            source: IsoSource::File { iso_path },
        } => {
            // The `.iso` must exist on a readable volume. Deeper validation
            // (ISO9660 mount + loopback.cfg / El Torito) happens at boot
            // (M2 mount, M3/M4 method selection), not in preflight.
            checks.push(
                match locate(esp, extra_volumes, iso_path, EntryRoot::default()) {
                    Some(_) => ok(),
                    None => error(&format!("File not found: {iso_path}")),
                },
            );
        }
        EntryKind::Iso {
            source: IsoSource::Optical { .. },
        } => {
            // The disc's presence + ISO9660 PVD were confirmed at discovery
            // (scan_optical_handles probes the PVD); there is no file path to
            // re-check, and the mount itself happens at boot.
        }
    }

    PreflightResult::from_checks(checks)
}

/// What an entry says about where its files are, on a btrfs volume.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct EntryRoot<'a> {
    pub(crate) options: &'a str,
    pub(crate) found_in: Option<&'a Subvolume>,
    /// See `EntryKind::LinuxLegacy::pinned`
    pub(crate) pinned: Option<usize>,
}

/// Find an entry's file: On the ESP, then on the other volumes. On a btrfs it's
/// looked for in the subvolume `rootflags=` names, the one the entry was found
/// in, the default one and the top level, in that order. Returns the volume's
/// index (0 is the ESP), the view that holds the file and the path on it.
pub(crate) fn locate<'a>(
    esp: &'a mut Volume,
    extra_volumes: &'a mut [Volume],
    path: &str,
    root: EntryRoot<'_>,
) -> Option<(usize, &'a mut Volume, String)> {
    if let Some(index) = root.pinned {
        return locate_pinned(extra_volumes, index, root.found_in, path);
    }
    if let Some(resolved) = exists_with_boot_fallback(esp, path) {
        return Some((0, esp, resolved));
    }
    let named = rootflags_subvolume(root.options);
    let subvolumes = [
        named.as_ref(),
        root.found_in,
        None,
        Some(&Subvolume::Id(TOP_LEVEL_ID)),
    ];

    // The filesystem `root=` names comes first, so two installations with the
    // same kernel version each get their own. Only the path as written counts
    // here: A `\boot\` guess could find what a separate /boot's mount hides.
    let mut hit = None;
    if let Some(uuid) = root_filesystem_uuid(root.options) {
        for (i, volume) in extra_volumes.iter_mut().enumerate() {
            let matches = volume
                .fs_uuid()
                .is_some_and(|u| format!("{u}").eq_ignore_ascii_case(uuid));
            if matches && volume.subvolume_id().is_some() {
                hit = find_in_subvolumes(volume, &subvolumes, path, false)
                    .map(|(subvolume, resolved)| (i, subvolume, resolved));
            }
            if hit.is_some() {
                break;
            }
        }
    }
    if hit.is_none() {
        hit = extra_volumes
            .iter_mut()
            .enumerate()
            .find_map(|(i, volume)| {
                find_in_subvolumes(volume, &subvolumes, path, true)
                    .map(|(subvolume, resolved)| (i, subvolume, resolved))
            });
    }

    let (i, subvolume, resolved) = hit?;
    let volume = extra_volumes.get_mut(i)?;
    let volume = match subvolume {
        Some(subvolume) => volume.view(&subvolume)?,
        None => volume,
    };
    Some((i + 1, volume, resolved))
}

/// A snapshot's file: In that subvolume of that volume or nowhere, so a kernel
/// and initrd never come from the ESP or the running system beside it.
fn locate_pinned<'a>(
    extra_volumes: &'a mut [Volume],
    index: usize,
    subvolume: Option<&Subvolume>,
    path: &str,
) -> Option<(usize, &'a mut Volume, String)> {
    let volume = extra_volumes.get_mut(index.checked_sub(1)?)?;
    let (view, resolved) = resolve_in_subvolume(volume, Some(subvolume?), path, false)?;
    Some((index, view, resolved))
}

/// Whether `path` leads to something. `exists` says yes to a symlink whose
/// target is gone, as openSUSE's `/boot/vmlinuz-VERSION` is once the kernel's
/// modules are; `metadata` follows it.
fn is_there(volume: &mut Volume, path: &str) -> bool {
    volume.exists_str(path)
        && !matches!(
            volume.metadata_str(path),
            Err(crate::fs_backend::FsError::NotFound)
        )
}

/// Find a kernel or an initrd in one subvolume of `volume`, `None` for the
/// default one, and return the read-only view that holds it with the path on
/// it. Symlinks resolve inside the subvolume, as they do once it's mounted.
/// `guess_boot` also tries the path under `\boot\`.
pub(crate) fn resolve_in_subvolume<'a>(
    volume: &'a mut Volume,
    subvolume: Option<&Subvolume>,
    path: &str,
    guess_boot: bool,
) -> Option<(&'a mut Volume, String)> {
    let view = match subvolume {
        Some(subvolume) => volume.view(subvolume)?,
        None => volume,
    };
    let resolved = if guess_boot {
        exists_with_boot_fallback(view, path)?
    } else {
        is_there(view, path).then(|| alloc::string::ToString::to_string(path))?
    };
    Some((view, resolved))
}

/// The first of `subvolumes` of `volume` that holds `path`.
fn find_in_subvolumes(
    volume: &mut Volume,
    subvolumes: &[Option<&Subvolume>],
    path: &str,
    guess_boot: bool,
) -> Option<(Option<Subvolume>, String)> {
    subvolumes.iter().enumerate().find_map(|(at, subvolume)| {
        // The default is tried once, however many of these are unset.
        if subvolume.is_none() && subvolumes[..at].iter().any(Option::is_none) {
            return None;
        }
        resolve_in_subvolume(volume, *subvolume, path, guess_boot)
            .map(|(_, resolved)| (subvolume.cloned(), resolved))
    })
}

/// Check whether a volume has `path` either as-written OR under an implicit
/// `\boot\` prefix. Needed because Debian's kernel-install occasionally
/// generates BLS entries like `linux /vmlinuz-X` (no `/boot/` prefix) even
/// when the actual kernel file is at `/boot/vmlinuz-X` on the root
/// filesystem. The cross-distro layouts we target:
///
///   Debian / Ubuntu single-root:  kernel at `/boot/vmlinuz-X`
///   Fedora separate /boot (XBOOTLDR): kernel at `/vmlinuz-X` on /boot volume
///
/// Trying the path as-written covers the XBOOTLDR case; the `\boot\`
/// fallback covers the Debian-single-root misgeneration case without
/// affecting correctly-prefixed entries. First match wins.
pub(crate) fn exists_with_boot_fallback(
    vol: &mut Volume,
    path: &str,
) -> Option<alloc::string::String> {
    use alloc::string::ToString as _;
    if is_there(vol, path) {
        return Some(path.to_string());
    }
    // Only try the boot-prefixed fallback if the path doesn't already
    // have one — avoid turning `\boot\vmlinuz` into `\boot\boot\vmlinuz`.
    let lower = path.to_lowercase();
    if lower.starts_with("\\boot\\") || lower.starts_with("/boot/") {
        return None;
    }
    // Build the \boot\-prefixed form. Path always starts with \ after
    // bls_parse::normalize_path, but be defensive.
    let prefixed = if path.starts_with('\\') || path.starts_with('/') {
        format!("\\boot{path}")
    } else {
        format!("\\boot\\{path}")
    };
    if is_there(vol, &prefixed) {
        return Some(prefixed);
    }
    None
}

fn check_pe_header(esp: &mut Volume, path: &str) -> CheckResult {
    // Only read the first 256 bytes — enough for MZ magic, PE offset, and signature
    let Ok(data) = esp.read_at_str(path, 0, 256) else {
        return warning("Cannot read file for PE validation");
    };

    if data.len() < 64 {
        return warning("File too small for PE binary");
    }

    if data[0..2] != [0x4D, 0x5A] {
        return warning("Invalid PE header (no MZ signature)");
    }

    let pe_offset = u32::from_le_bytes([data[0x3C], data[0x3D], data[0x3E], data[0x3F]]) as usize;
    if pe_offset + 4 > data.len() {
        return warning("PE header offset out of bounds");
    }

    if data[pe_offset..pe_offset + 4] != [0x50, 0x45, 0x00, 0x00] {
        return warning("Invalid PE signature");
    }

    // Architecture check
    let machine = u16::from_le_bytes([data[pe_offset + 4], data[pe_offset + 5]]);

    #[cfg(target_arch = "x86_64")]
    const NATIVE: u16 = 0x8664;
    #[cfg(target_arch = "aarch64")]
    const NATIVE: u16 = 0xAA64;

    if machine != NATIVE {
        let found = match machine {
            0x8664 => "x86_64",
            0xAA64 => "aarch64",
            _ => "unknown",
        };
        return warning(&format!("Architecture mismatch: found {found}"));
    }

    ok()
}

/// Enough for the headers of any kernel, UKI or loader.
const PE_HEADERS: usize = 4096;

/// Whether the image carries a signature at all. Whether it's a trusted one
/// shows when the entry is started: shim measures every image it's asked about
/// into PCR 4, so asking here made that PCR depend on each installed kernel,
/// and a disk sealed to it stopped unlocking at the next kernel update.
fn check_secure_boot(vol: &mut Volume, path: &str) -> CheckResult {
    let Ok(headers) = vol.read_at_str(path, 0, PE_HEADERS) else {
        return warning("Cannot read file for Secure Boot check");
    };
    match uki_extras_pure::is_signed(&headers) {
        Some(false) => warning("Not signed for Secure Boot"),
        // What isn't a PE image is check_pe_header's to report.
        Some(true) | None => ok(),
    }
}

fn check_root_param(options: &str) -> CheckResult {
    // Extract root= value
    let root = options
        .split_whitespace()
        .find(|t| t.starts_with("root="))
        .map(|t| &t[5..]);

    let Some(root_spec) = root else {
        // No root= is acceptable (discoverable partitions, or embedded in initrd)
        return ok();
    };

    // Basic format validation for UUID
    if let Some(uuid) = root_spec.strip_prefix("UUID=") {
        let parts: Vec<&str> = uuid.split('-').collect();
        if parts.len() != 5 {
            return warning(&format!("Malformed UUID in root=: {uuid}"));
        }
    }

    ok()
}

// check_fs_driver was removed. Historical rationale: under v0.8.3 this
// warned "you probably forgot --with-drivers" when `driver_count == 0`
// and the kernel path wasn't on the ESP. Under v0.9.x SDS-2 compiles the
// native ext4-view backend in unconditionally, and SDS-6 Auto mode
// deliberately skips loading the legacy `ext4_x64.efi` driver — so
// `driver_count == 0` is the *expected* state on any ext4-rooted distro,
// not a problem. The reachability question is already answered correctly
// by `check_file_exists_any` (which probes the mounted volumes,
// including native backends). Keeping this check would have fired a
// warning ! on every Ubuntu/Debian/Fedora BLS entry under v0.9.x.
