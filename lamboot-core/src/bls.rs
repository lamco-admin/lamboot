//! Layer: 4 — Policy & State.
//!
//! Boot Loader Specification (BLS) Type 1 discovery — volume side.
//!
//! The pure byte-level parser lives in `bls_parse.rs` so host tests
//! can include it verbatim (SDS-5 §9.1). This file holds the
//! Volume-dependent code:
//!
//!   * `scan_volume_for_bls` — walks a `Volume`'s `/loader/entries/`
//!     directory via the `FsBackend` trait, parses each `.conf` via
//!     `BlsEntry::parse`, emits per-volume trust events, returns the
//!     sorted `Vec<BlsEntry>` (SDS-5 §4.1).
//!   * `to_boot_entry` — converts a parsed `BlsEntry` into the
//!     menu-system `BootEntry`, preserving `source_volume_index` and
//!     `source_backend_tag` for downstream use.
//!   * `decrement_boot_count` — renames the `.conf` file on FAT
//!     (`entry+3.conf` → `entry+2-1.conf`) via `EspWriter`. Skips
//!     silently on non-FAT backends; SDS-5 PR-3 wires the
//!     `boot_counter_skipped_ro` event.

use alloc::{format, string::String, vec::Vec};

// Re-export the pure parser types so other modules in lamboot-core keep
// `use crate::bls::{BlsEntry, version_compare};` working. `BootCountState`
// is not currently used outside `bls_parse` itself but stays exported
// from there for host tests.
pub(crate) use crate::bls_parse::{version_compare, BlsEntry};
use crate::{
    bls_parse::{
        bls_sort_compare, bump_boot_counter, has_extension_ignore_case, is_native_architecture,
    },
    boot_types::{BootEntry, EntryKind, Icon},
    btrfs_root_pure::{Subvolume, ROOT_SUBVOLUME_NAMES},
    default_pick_pure::KernelFacts,
    fs::Volume,
    lvm_label_probe_pure::root_logical_volume,
    policy::Policy,
    trust_log::{TrustEvent, TrustLog},
};

/// Convert a parsed `BlsEntry` into the menu's `BootEntry`. Preserves
/// source fields so the boot layer can pick the correct volume.
pub(crate) fn to_boot_entry(entry: &BlsEntry) -> BootEntry {
    let name = entry.title.clone().unwrap_or_else(|| {
        if let Some(ref ver) = entry.version {
            format!("Linux {ver}")
        } else {
            entry.id.clone()
        }
    });

    let kind = if let Some(ref efi_path) = entry.efi {
        EntryKind::Chainload {
            path: efi_path.clone(),
        }
    } else if let Some(ref linux_path) = entry.linux {
        EntryKind::LinuxLegacy {
            kernel_path: linux_path.clone(),
            initrd_paths: entry.cleaned_initrd(),
            options: entry.combined_options(),
            found_in: entry.found_in.clone(),
            pinned: None,
        }
    } else {
        // A `uki` entry: discovery puts the kind in once it has read the image.
        EntryKind::Chainload {
            path: String::new(),
        }
    };

    BootEntry {
        id: format!("bls-{}", entry.id),
        name,
        listed: String::new(),
        needs_addon: entry.needs_addon(),
        kind,
        icon: Icon::Linux,
        kernel: KernelFacts::from_bls(entry),
        bls_filename: Some(entry.filename.clone()),
        preflight: None,
        source_volume_index: entry.source_volume_index,
        source_backend_tag: entry.source_backend_tag,
    }
}

/// Scan a single volume for BLS Type 1 entries at `/loader/entries/`.
///
/// SDS-5 §4.1 per-volume scanner. Uses `Volume`'s FsBackend-uniform
/// API — works identically on FAT (ESP / XBOOTLDR) and ext4 (Fedora
/// /boot). Emits per-volume trust events for operator visibility:
///
///   * `bls_entry_read_failed` — a `.conf` file's bytes could not be read
///   * `bls_entry_invalid` — parse failure (malformed `.conf`)
///   * `bls_entries_found` — terminal event with count + backend tag
///
/// Volumes without `/loader/entries/` return an empty `Vec` silently —
/// that's the common case (most disk volumes have nothing to offer).
pub(crate) fn scan_volume_for_bls(
    volume: &mut Volume,
    volume_index: usize,
    policy: &Policy,
    trust_log: &mut TrustLog,
) -> Vec<BlsEntry> {
    scan_directory(volume, "/loader/entries", volume_index, policy, trust_log)
}

/// The entries a btrfs root keeps in its own `/boot/loader/entries`: In the
/// default subvolume and in those distributions install the root into. Only
/// kernels are taken from them, as nothing else is read from a subvolume.
pub(crate) fn scan_root_subvolumes(
    volume: &mut Volume,
    volume_index: usize,
    policy: &Policy,
    trust_log: &mut TrustLog,
) -> Vec<BlsEntry> {
    const DIRECTORY: &str = "/boot/loader/entries";
    let Some(default) = volume.subvolume_id() else {
        return Vec::new();
    };
    let mut entries = scan_directory(volume, DIRECTORY, volume_index, policy, trust_log);
    for name in ROOT_SUBVOLUME_NAMES {
        let Some(subvolume) = Subvolume::from_path(name) else {
            continue;
        };
        let Some(view) = volume.view(&subvolume) else {
            continue;
        };
        if view.subvolume_id() == Some(default) {
            continue;
        }
        let found = scan_directory(view, DIRECTORY, volume_index, policy, trust_log);
        entries.extend(found.into_iter().map(|mut entry| {
            entry.found_in = Some(subvolume.clone());
            entry
        }));
    }
    entries.retain(|entry| entry.linux.is_some());
    entries
}

/// Each name costs a parse of the volume group's metadata.
const MAX_NAMED_VOLUMES: usize = 8;

fn scan_directory(
    volume: &mut Volume,
    entries_dir: &str,
    volume_index: usize,
    policy: &Policy,
    trust_log: &mut TrustLog,
) -> Vec<BlsEntry> {
    let backend_tag = volume.backend_tag();

    // `/loader/entries/` not present on this volume — silent: most
    // volumes legitimately have no BLS directory. Genuine I/O errors
    // (as opposed to NotFound) surface as Err too; distinguishing
    // them requires an `exists()` probe first, which we skip on the
    // common-empty path for perf (§10 budget).
    let Ok(filenames) = volume.read_dir_str(entries_dir) else {
        return Vec::new();
    };

    let mut entries: Vec<BlsEntry> = Vec::new();

    for filename in &filenames {
        // Must end with `.conf`.
        if !has_extension_ignore_case(filename, "conf") {
            continue;
        }
        // Reject hidden (`.`) + auto-generated (`auto-*`) filenames.
        if filename.starts_with('.') || filename.starts_with("auto-") {
            continue;
        }

        let path = format!("{entries_dir}/{filename}");

        let content = match volume.read_to_string_str(&path) {
            Ok(s) => s,
            Err(e) => {
                trust_log.record(
                    TrustEvent::new("bls_entry_read_failed")
                        .with_path(&path)
                        .with_note(&format!(
                            "volume_index={volume_index} backend={backend_tag} err={e}"
                        )),
                );
                continue;
            }
        };

        match BlsEntry::parse(filename, &content) {
            Some(mut entry) => {
                // Tag the source so downstream (boot layer, trust log,
                // menu UI) can pick the correct volume / group entries.
                entry.source_volume_index = volume_index;
                entry.source_backend_tag = backend_tag;

                // Filter by architecture — accept entries matching our target.
                if let Some(ref arch) = entry.architecture {
                    if !is_native_architecture(arch) {
                        continue;
                    }
                }

                // Check policy allowlist/denylist.
                if let Some(linux_path) = entry.linux.as_ref().or(entry.uki.as_ref()) {
                    if !policy.allowed(linux_path) {
                        continue;
                    }
                }

                // Auto-discover initrd if entry has none. Pre-SDS-5 this
                // always probed the ESP; now we probe the SAME volume the
                // entry came from (Fedora's initramfs lives next to its
                // kernel on ext4, not on ESP).
                if entry.initrd.is_empty() {
                    if let Some(ref linux_path) = entry.linux {
                        let discovered = crate::autodiscovery::find_initrd(linux_path, volume);
                        if !discovered.is_empty() {
                            log::info!(
                                "Auto-discovered {} initrd(s) for {}",
                                discovered.len(),
                                entry.id
                            );
                            entry.initrd = discovered;
                        }
                    }
                }

                entries.push(entry);
            }
            None if BlsEntry::is_remote_only(&content) => {
                trust_log.record(
                    TrustEvent::new("bls_entry_unsupported")
                        .with_path(&path)
                        .with_note("key=uki-url"),
                );
            }
            None => {
                trust_log.record(
                    TrustEvent::new("bls_entry_invalid")
                        .with_path(&path)
                        .with_note(&format!(
                            "volume_index={volume_index} backend={backend_tag} \
                             parse=no_single_linux_efi_or_uki"
                        )),
                );
            }
        }
    }

    // Terminal trust event: count + backend identity so an operator
    // reading the log knows which backend produced which entries.
    trust_log.record(TrustEvent::new("bls_entries_found").with_note(&format!(
        "volume_index={volume_index} backend={backend_tag} count={}",
        entries.len()
    )));

    // Sort entries per BLS spec. When the operator has set
    // `bls_ignore_sort_key = true` in policy.toml (the Fedora bootupd
    // model — see lamboot-install/TROUBLESHOOTING.md §3.0 Bug 22), the
    // comparator skips the sort-key presence test and value compare,
    // collapsing both BLS cohorts into a single version-descending
    // bucket. Default (false) preserves the spec-faithful sort.
    let ignore_sort_key = policy.bls_ignore_sort_key;
    entries.sort_by(|a, b| bls_sort_compare(a, b, ignore_sort_key));

    entries
}

/// Provide the `.to_boot_entry()` method on `BlsEntry` used by the
/// discovery pipeline. Delegates to the free function so `bls_parse`
/// stays free of `BootEntry` / UEFI dependencies.
impl BlsEntry {
    pub(crate) fn to_boot_entry(&self) -> BootEntry {
        to_boot_entry(self)
    }
}

/// Take one try off a UKI's file name (`x+3.efi` to `x+2-1.efi`, per UAPI.1)
/// and publish the new path in `LoaderBootCountPath` for systemd-bless-boot.
/// Returns the UKI's new path. The rename is a `SetInfo` on the file, not a
/// copy: a UKI is tens of megabytes. A volume that refuses it, or a file
/// marked read-only (systemd-boot's "don't count this entry"), leaves the
/// file as it was and the boot goes on.
pub(crate) fn decrement_uki_boot_count(esp: &mut crate::fs::Volume, path: &str) -> Option<String> {
    let name_at = path.rfind(['/', '\\'])? + 1;
    let (dir, filename) = path.split_at(name_at);
    let Ok(dir_path) = crate::fs_backend::PathBuf::from_str(dir.trim_end_matches(['/', '\\']))
    else {
        log::warn!("decrement_uki_boot_count: directory path canonicalization failed");
        return None;
    };
    let Some(mut writer) = crate::fs_writer::EspWriter::new(esp) else {
        log::warn!("decrement_uki_boot_count skipped: the volume is not FAT");
        return None;
    };
    let new_filename = bump_boot_counter(filename, |old, new| {
        writer
            .rename_in_place(dir_path.as_path(), old, new)
            .inspect_err(|e| log::warn!("Failed to rename {old} → {new}: {e}"))
    })?;
    log::info!("Boot count: {filename} → {new_filename}");
    let new_path = format!("{dir}{new_filename}");
    let _ = crate::health::set_boot_count_path(&new_path.replace('/', "\\"));
    Some(new_path)
}

/// Take one try off a BLS entry's file name (`+3` to `+2-1`, per UAPI.1) and
/// publish the new path in `LoaderBootCountPath` for systemd-bless-boot.
/// A rename the volume refuses leaves the entry as it was and the boot goes on.
pub(crate) fn decrement_boot_count(
    esp: &mut crate::fs::Volume,
    entry: &BlsEntry,
) -> Option<String> {
    entry.tries_left.filter(|&left| left > 0)?;

    let Ok(entries_dir) = crate::fs_backend::PathBuf::from_str("/loader/entries") else {
        log::warn!("decrement_boot_count: entries_dir path canonicalization failed");
        return None;
    };
    let Some(mut writer) = crate::fs_writer::EspWriter::new(esp) else {
        log::warn!(
            "decrement_boot_count skipped: target volume is not FAT (boot-count \
             rename cannot be performed on non-FAT backends per SDS-1)"
        );
        return None;
    };
    let new_filename = bump_boot_counter(&entry.filename, |old, new| {
        writer
            .rename_in_place(entries_dir.as_path(), old, new)
            .inspect_err(|e| log::warn!("Failed to rename {old} → {new}: {e}"))
    })?;
    log::info!("Boot count: {} → {}", entry.filename, new_filename);
    // The variable is read by systemd-bless-boot, which expects UEFI-style paths.
    let boot_count_path = format!("\\loader\\entries\\{new_filename}");
    let _ = crate::health::set_boot_count_path(&boot_count_path);
    Some(new_filename)
}

/// The logical volumes the entries on `volume` name by path as their root, so
/// that volumes of any name are opened. Only the ESP is asked: A volume is never
/// opened because of something written on another volume, which on a
/// hypervisor host can be a guest's disk.
pub(crate) fn root_logical_volumes(volume: &mut Volume) -> Vec<(String, String)> {
    let mut named = Vec::new();
    let Ok(filenames) = volume.read_dir_str("/loader/entries") else {
        return named;
    };
    for filename in &filenames {
        if named.len() == MAX_NAMED_VOLUMES {
            break;
        }
        if !has_extension_ignore_case(filename, "conf") || filename.starts_with('.') {
            continue;
        }
        let root = volume
            .read_to_string_str(&format!("/loader/entries/{filename}"))
            .ok()
            .and_then(|content| BlsEntry::parse(filename, &content))
            .and_then(|entry| root_logical_volume(&entry.combined_options()));
        if let Some(root) = root {
            if !named.contains(&root) {
                named.push(root);
            }
        }
    }
    named
}
