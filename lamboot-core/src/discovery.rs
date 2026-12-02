//! Layer: 7 — Orchestration.

use alloc::{
    format,
    string::{String, ToString},
    vec::Vec,
};
use core::cmp::Ordering;

use crate::{
    bls,
    bls_parse::BlsEntry,
    boot_types::{BootEntry, EntryKind, Icon, IsoSource},
    fs::Volume,
    fs_types::FileKind,
    policy::Policy,
    trust_log::{TrustEvent, TrustLog},
    uki,
};

/// Discover all bootable entries across all mounted volumes.
///
/// SDS-5 signature: takes the full volume slice (ESP at index 0 by
/// mount convention, extras 1..n), emits per-volume events into the
/// trust log.
///
/// Discovery priority:
///   1. BLS entries from `/loader/entries/*.conf` on **every** volume
///      that has that directory (spec §2: ESP, XBOOTLDR, ext4 /boot).
///   2. ESP-only scanners: Windows Boot Manager, UKIs under `\EFI\Linux\`,
///      chainloadable other loaders (GRUB, rEFInd, EFI Fallback),
///      diagnostic modules.
///
/// Removed in SDS-5: the v0.8.3 `discover_linux_legacy` heuristic
/// (`\EFI\fedora\vmlinuz*` and friends) — superseded by proper BLS
/// discovery on every volume. Tightens trust story (fewer ambiguous
/// paths) per spec §8.1.
/// Composite return from `discover_all_entries`. `entries` is the
/// scanned + ranked boot-entry vec (the original return value, kept
/// in a named field so callers don't have to update destructuring
/// patterns); `cohort_split` is `Some` when the v0.10 Bug 22
/// cohort-split heuristic fires during the discovery pass and is
/// `None` otherwise. The GUI / console menu render code reads
/// `cohort_split.notice` to surface a footer line; the trust log
/// also records the event, so headless fleet monitoring can see it.
pub(crate) struct DiscoveryResult {
    pub entries: Vec<BootEntry>,
    pub cohort_split: Option<CohortSplit>,
}

pub(crate) fn discover_all_entries(
    volumes: &mut [Volume],
    policy: &Policy,
    trust_log: &mut TrustLog,
    self_image_sha256: Option<[u8; 32]>,
) -> DiscoveryResult {
    let mut entries = Vec::new();

    // Phase 1: scan every volume for BLS entries at /loader/entries/.
    // Volume ordering by construction (SDS-1 mount order): index 0 = ESP,
    // 1..n = extras (XBOOTLDR, ext4 roots). The BLS spec allows entries
    // on ESP or XBOOTLDR; Fedora places them on ext4 /boot. We scan all
    // three uniformly via the FsBackend trait — same code path for FAT
    // and ext4.
    let mut all_bls: Vec<BlsEntry> = Vec::new();
    for (volume_index, volume) in volumes.iter_mut().enumerate() {
        let bls_entries = bls::scan_volume_for_bls(volume, volume_index, policy, trust_log);
        all_bls.extend(bls_entries);
    }

    // Phase 1.5: parsed-entry dedup. Spec §5 (v1.1 amendment):
    //   Rule 1: same filename AND same parsed content -> keep first
    //           (ESP wins by iteration order; silent dedup).
    //   Rule 2: same filename, different parsed content -> keep BOTH
    //           and emit `bls_duplicate_filename` so operators see
    //           the anomaly. Spec-compliant-location preference is
    //           a UI concern (menu ordering), not a dedup one.
    //   Rule 3: same machine-id, different filenames -> both kept
    //           (handled by default — no dedup on machine-id alone).
    all_bls = dedup_bls_entries(all_bls, trust_log);

    let bls_count = all_bls.len();
    if bls_count > 0 {
        log::info!("Found {bls_count} BLS entries across all volumes");
    }

    // v0.10 Bug 22 / Option I: cohort-split detection. Catches the
    // VM 100-class failure where a distro's kernel-install plugin
    // flipped sort-key emission mid-fleet (e.g. Debian forky/sid
    // ~1000-package upgrade leaves cohort A with sort-key debian +
    // /boot/-prefixed paths alongside cohort B without sort-key +
    // unprefixed paths). Emit a trust-log event so headless fleet
    // monitoring sees the anomaly; the menu render code reads
    // `DiscoveryResult.cohort_split` and surfaces a footer notice
    // with the policy.toml escape hatch hint.
    let cohort_split = detect_cohort_split(&all_bls);
    if let Some(ref split) = cohort_split {
        trust_log.record(TrustEvent::new("cohort_split_detected").with_note(&format!(
            "with_sort_key={} without_sort_key={} highest_in_without={}",
            split.with_sort_key,
            split.without_sort_key,
            split.highest_version_without.as_deref().unwrap_or("?"),
        )));
        log::info!("BLS cohort split detected — {}", split.notice);
    }
    for bls_entry in all_bls {
        entries.push(bls_entry.to_boot_entry());
    }

    // Phase 1.7: boot-from-ISO discovery (SPEC-BOOT-FROM-ISO §5). OFF by default
    // (`policy.iso_enabled`). When enabled, scan every volume's ISO directories
    // for `*.iso` and emit one loopback-mountable `Iso` candidate per file —
    // mounted at boot via a `FileBlockSource` (the M0/M1 path).
    if policy.iso_enabled {
        for (volume_index, volume) in volumes.iter_mut().enumerate() {
            let tag = volume.backend_tag();
            let mut iso_entries = discover_iso_files(volume);
            for e in &mut iso_entries {
                e.source_volume_index = volume_index;
                e.source_backend_tag = tag;
            }
            entries.extend(iso_entries);
        }
    }

    // Phase 1.8: optical-drive boot-from-ISO (SPEC-BOOT-FROM-ISO scenario d). OFF
    // by default (`policy.iso_optical_enabled`). A physical CD/DVD/BD is not a
    // GPT FS partition, so it never appears in `volumes`; scan `BlockIO` handles
    // directly. The 2048-byte-sector filter in `scan_optical_handles` keeps a
    // dd'd isohybrid USB out (it is surfaced as its ESP partition instead).
    if policy.iso_optical_enabled {
        entries.extend(discover_optical(trust_log));
    }

    // Phase 2: ESP-only scanners. These paths are UEFI conventions (Windows
    // boot manager, UKIs under \EFI\Linux\, chainload targets) that only
    // live on the FAT ESP by firmware contract. Tag each entry as
    // source_volume_index = 0 (ESP).
    if !volumes.is_empty() {
        let esp = &mut volumes[0];
        let esp_tag = esp.backend_tag();
        let mut push_esp = |mut new_entries: Vec<BootEntry>| {
            for e in &mut new_entries {
                e.source_volume_index = 0;
                e.source_backend_tag = esp_tag;
            }
            entries.extend(new_entries);
        };
        push_esp(discover_windows(esp, policy));
        push_esp(discover_linux_uki(esp, policy));
        push_esp(discover_systemd_boot_dir_style(esp, policy));
        push_esp(discover_other_loaders(esp, policy, self_image_sha256));
        push_esp(discover_tools(esp, policy));
    }

    // Deduplicate: same filename BLS-vs-UKI collisions, etc. SDS-5 spec
    // §5 (amendment: parsed-entry equality, not SHA-256 content).
    dedup_entries(&mut entries);

    DiscoveryResult {
        entries,
        cohort_split,
    }
}

/// Boot-from-ISO candidates on one volume: every `*.iso` under the conventional
/// ISO directories. One `EntryKind::Iso` per file — the loopback mount + boot
/// method (Path A/B) happen at boot time (M2 mount, M3/M4 selection), not here.
/// Gated by `policy.iso_enabled` at the call site; the caller stamps
/// `source_volume_index`/`source_backend_tag`.
fn discover_iso_files(volume: &mut Volume) -> Vec<BootEntry> {
    const ISO_DIRS: &[&str] = &["/isos", "/boot/isos"];
    let mut entries = Vec::new();
    for dir in ISO_DIRS {
        let Ok(pb) = crate::fs_types::PathBuf::from_str(dir) else {
            continue;
        };
        let Ok(listing) = volume.read_dir(pb.as_path()) else {
            continue; // directory absent on this volume — normal
        };
        for de in listing {
            if matches!(de.kind, FileKind::Directory) {
                continue;
            }
            if !de.name.to_ascii_lowercase().ends_with(".iso") {
                continue;
            }
            let iso_path = format!("{dir}/{}", de.name);
            entries.push(BootEntry {
                id: format!("iso-{}", de.name),
                name: format!("ISO: {}", de.name),
                kind: EntryKind::Iso {
                    source: IsoSource::File { iso_path },
                },
                icon: Icon::Linux,
                bls_filename: None,
                preflight: None,
                source_volume_index: 0,
                source_backend_tag: "",
            });
        }
    }
    entries
}

/// Boot-from-ISO candidates for physical optical drives (SPEC-BOOT-FROM-ISO
/// scenario d): one `EntryKind::Iso { source: Optical }` per inserted ISO9660
/// disc found by [`scan_optical_handles`](crate::partitions::scan_optical_handles).
/// The disc is mounted + the distro resolved (Path A2, by volume label) at boot,
/// not here. Gated by `policy.iso_optical_enabled` at the call site.
fn discover_optical(trust_log: &mut TrustLog) -> Vec<BootEntry> {
    let mut entries = Vec::new();
    for (handle, label) in crate::partitions::scan_optical_handles() {
        let shown = if label.is_empty() {
            String::from("optical disc")
        } else {
            label.clone()
        };
        log::info!("Optical disc discovered: [{shown}]");
        trust_log
            .record(TrustEvent::new("iso_optical_discovered").with_note(&format!("label={label}")));
        entries.push(BootEntry {
            id: format!("optical-{}", label.to_lowercase()),
            name: format!("Optical: {shown}"),
            kind: EntryKind::Iso {
                source: IsoSource::Optical { handle, label },
            },
            icon: Icon::Linux,
            bls_filename: None,
            preflight: None,
            source_volume_index: 0,
            source_backend_tag: "optical",
        });
    }
    entries
}

/// SDS-5 §5 dedup for BLS entries before they become `BootEntry`s.
///
/// Linear scan (O(n²) on ~10-20 entries — negligible). For each
/// incoming entry, look for an earlier-seen entry with the same
/// (case-insensitive) filename. If content matches, drop silently
/// (keep first occurrence). If content differs, keep both and emit
/// `bls_duplicate_filename` so the operator can see that multiple
/// conflicting .conf files exist under the same name.
fn dedup_bls_entries(entries: Vec<BlsEntry>, trust_log: &mut TrustLog) -> Vec<BlsEntry> {
    let mut deduped: Vec<BlsEntry> = Vec::with_capacity(entries.len());
    for entry in entries {
        let existing = deduped
            .iter()
            .find(|e| e.filename.eq_ignore_ascii_case(&entry.filename));
        match existing {
            Some(e) if *e == entry => {
                // Rule 1: same filename + same content -> silent dedup.
                log::debug!(
                    "bls dedup: {} on volume {} (backend={}) matches earlier copy on volume {} (backend={})",
                    entry.filename,
                    entry.source_volume_index,
                    entry.source_backend_tag,
                    e.source_volume_index,
                    e.source_backend_tag,
                );
            }
            Some(e) => {
                // Rule 2: same filename + different content -> keep both
                // AND log. Operator decides; LamBoot surfaces, doesn't hide.
                trust_log.record(
                    TrustEvent::new("bls_duplicate_filename")
                        .with_path(&entry.filename)
                        .with_note(&format!(
                            "volume_a={} backend_a={} volume_b={} backend_b={}",
                            e.source_volume_index,
                            e.source_backend_tag,
                            entry.source_volume_index,
                            entry.source_backend_tag,
                        )),
                );
                deduped.push(entry);
            }
            None => {
                deduped.push(entry);
            }
        }
    }
    deduped
}

/// Deduplicate entries — matches on kernel filename (not full path) so that
/// the same kernel discovered from ESP (`\EFI\Linux\vmlinuz-6.19.9...`) and
/// from /boot via ext4 driver (`\vmlinuz-6.19.9...`) is recognized as one entry.
/// BLS entries (prefixed "bls-") take precedence since they appear first.
///
/// Two BLS entries are never merged here, even when they name the same
/// kernel. Each is an entry someone wrote (a recovery entry with other
/// options, Arch's fallback-initramfs entry, a rollback entry), and copies of
/// one file across volumes were already settled by `dedup_bls_entries`.
/// Matching them on the kernel's name dropped all but one from the menu
/// without a word. What is merged is a kernel found by scanning against an
/// entry that already boots it.
fn dedup_entries(entries: &mut Vec<BootEntry>) {
    let mut seen: Vec<(String, bool)> = Vec::new();
    entries.retain(|entry| {
        let is_bls = entry.id.starts_with("bls-");
        let key = match &entry.kind {
            EntryKind::Chainload { path } | EntryKind::Uki { path, .. } => {
                extract_filename_lower(path)
            }
            EntryKind::LinuxLegacy {
                ref kernel_path, ..
            } => extract_filename_lower(kernel_path),
            EntryKind::Iso {
                source: IsoSource::File { iso_path },
            } => extract_filename_lower(iso_path),
            // Optical entries dedup on the volume label (no file path); two
            // discs are never the same medium, so the label key is sufficient.
            EntryKind::Iso {
                source: IsoSource::Optical { label, .. },
            } => format!("optical:{}", label.to_lowercase()),
        };
        let duplicate = seen
            .iter()
            .any(|(seen_key, seen_bls)| seen_key == &key && !(is_bls && *seen_bls));
        if !duplicate {
            seen.push((key, is_bls));
        }
        !duplicate
    });
}

fn extract_filename_lower(path: &str) -> String {
    path.rsplit('\\').next().unwrap_or(path).to_lowercase()
}

/// v0.10 — Bug 22 Option I: detect the BLS sort-key cohort split
/// failure mode. Returns `Some(notice)` if entries sharing a
/// `machine-id` mix sort-key presence (i.e., the user has a Cohort A
/// with sort-key alongside a Cohort B without, both from the same OS
/// install). Returns `None` otherwise.
///
/// The returned notice is a single human-readable line, ready to render
/// in the menu footer or write to the trust log. Callers can also
/// inspect the returned cohort counts to surface more detail if
/// desired (current callers just emit the one-liner).
///
/// Walks the parsed BLS entries from the discovery pass; pulls
/// `machine_id`, `sort_key.is_some()`, and `version` directly off the
/// `BlsEntry` source (via `bls_filename` lookup is too expensive at
/// menu-render time, so callers pass the pre-parsed `BlsEntry` slice).
pub(crate) fn detect_cohort_split(bls_entries: &[BlsEntry]) -> Option<CohortSplit> {
    // Group by machine-id. Within each group, count sort-key-having
    // vs sort-key-less entries and find the highest version in each.
    // If any group has BOTH sort-key-having AND sort-key-less entries,
    // surface that as a cohort split.
    let mut groups: alloc::collections::BTreeMap<&str, CohortGroup<'_>> =
        alloc::collections::BTreeMap::new();

    for entry in bls_entries {
        let mid = entry.machine_id.as_deref().unwrap_or("");
        if mid.is_empty() {
            continue;
        }
        let g = groups.entry(mid).or_insert(CohortGroup {
            with_sort_key: 0,
            without_sort_key: 0,
            highest_version_in_without: None,
            highest_version_in_with: None,
        });
        if entry.sort_key.is_some() {
            g.with_sort_key += 1;
            if let Some(v) = entry.version.as_deref() {
                let take = match g.highest_version_in_with {
                    None => true,
                    Some(cur) => crate::bls::version_compare(v, cur) == Ordering::Greater,
                };
                if take {
                    g.highest_version_in_with = Some(v);
                }
            }
        } else {
            g.without_sort_key += 1;
            if let Some(v) = entry.version.as_deref() {
                let take = match g.highest_version_in_without {
                    None => true,
                    Some(cur) => crate::bls::version_compare(v, cur) == Ordering::Greater,
                };
                if take {
                    g.highest_version_in_without = Some(v);
                }
            }
        }
    }

    for g in groups.values() {
        if g.with_sort_key > 0 && g.without_sort_key > 0 {
            let highest_in_without = g.highest_version_in_without.unwrap_or("?");
            let notice = alloc::format!(
                "cohort split: {} entries with sort-key, {} without; newest in sort-key-less is {} \
                 — set bls_ignore_sort_key=true or default_pattern in policy.toml to override",
                g.with_sort_key,
                g.without_sort_key,
                highest_in_without,
            );
            return Some(CohortSplit {
                notice,
                with_sort_key: g.with_sort_key,
                without_sort_key: g.without_sort_key,
                highest_version_without: g
                    .highest_version_in_without
                    .map(alloc::string::ToString::to_string),
            });
        }
    }

    None
}

/// Result of `detect_cohort_split`. The `notice` is a single human-
/// readable line suitable for the menu footer; the rest carries
/// structured data for trust-log emission or future heuristics.
pub(crate) struct CohortSplit {
    pub notice: String,
    pub with_sort_key: usize,
    pub without_sort_key: usize,
    pub highest_version_without: Option<String>,
}

struct CohortGroup<'a> {
    with_sort_key: usize,
    without_sort_key: usize,
    highest_version_in_without: Option<&'a str>,
    highest_version_in_with: Option<&'a str>,
}

/// Discover Windows Boot Manager
fn discover_windows(esp: &mut Volume, policy: &Policy) -> Vec<BootEntry> {
    let mut entries = Vec::new();
    let windows_path = "\\EFI\\Microsoft\\Boot\\bootmgfw.efi";
    if esp.exists_str(windows_path) && policy.allowed(windows_path) {
        log::info!("Found Windows Boot Manager");
        entries.push(BootEntry {
            id: String::from("windows"),
            name: String::from("Windows Boot Manager"),
            kind: EntryKind::Chainload {
                path: String::from(windows_path),
            },
            icon: Icon::Windows,
            bls_filename: None,
            preflight: None,
            source_volume_index: 0,
            source_backend_tag: "",
        });
    }
    entries
}

/// Discover Linux Unified Kernel Images (UKI)
/// Discover Linux Unified Kernel Images (UKI) with PE section parsing.
/// Extracts .osrel (OS name/version), .cmdline (embedded command line),
/// and .uname (kernel version) for rich menu entries.
fn discover_linux_uki(esp: &mut Volume, policy: &Policy) -> Vec<BootEntry> {
    let mut entries = Vec::new();
    let uki_paths = esp.glob("/EFI/Linux/*.efi");

    for path in uki_paths {
        if !policy.allowed(&path) {
            continue;
        }

        // Parse PE section headers with targeted seeks (avoids loading
        // the entire UKI binary, which can be 60-100MB on Fedora)
        let metadata = uki::read_uki_metadata(esp, &path);

        // Build display name from parsed metadata or fall back to filename
        let name = match &metadata {
            Some(m) if m.os_name.is_some() => {
                let os = m.os_name.as_deref().unwrap_or("Linux");
                match &m.kernel_version {
                    Some(kv) => format!("{os} ({kv})"),
                    None => String::from(os),
                }
            }
            _ => {
                let fname = extract_filename(&path).unwrap_or_else(|| String::from("Linux"));
                format!("Linux ({fname})")
            }
        };

        // Use embedded cmdline or empty (NOT hardcoded "quiet splash")
        let options = metadata
            .as_ref()
            .and_then(|m| m.cmdline.clone())
            .unwrap_or_default();

        log::info!("Found Linux UKI: {path} -> {name}");

        entries.push(BootEntry {
            id: format!("uki-{}", entries.len()),
            name,
            kind: EntryKind::Uki {
                path: path.clone(),
                options,
            },
            icon: Icon::Linux,
            bls_filename: None,
            preflight: None,
            source_volume_index: 0,
            source_backend_tag: "",
        });
    }

    // Sort UKIs by kernel version (newest first) using existing UAPI.10 comparison
    entries.sort_by(|a, b| {
        let av = extract_uki_version(a);
        let bv = extract_uki_version(b);
        bls::version_compare(&av, &bv).reverse()
    });

    entries
}

/// Extract a version string from a UKI BootEntry name for sorting.
/// Looks for the version in parentheses: "Fedora Linux 43 (6.12.0-200...)" → "6.12.0-200..."
fn extract_uki_version(entry: &BootEntry) -> String {
    if let Some(start) = entry.name.rfind('(') {
        if let Some(end) = entry.name.rfind(')') {
            if start < end {
                return String::from(&entry.name[start + 1..end]);
            }
        }
    }
    entry.id.clone()
}

// `discover_linux_legacy` removed in SDS-5 per spec §8.1.
// Rationale: the v0.8.3 distro-path heuristic (`\EFI\fedora\vmlinuz*`,
// `\EFI\ubuntu\vmlinuz*`, etc.) was a discovery hack predating proper
// BLS support. v0.9.x scans BLS entries on every mounted volume —
// including ext4 /boot/loader/entries/ where Fedora actually stores
// its kernels. The legacy heuristic is superseded and was a source of
// ambiguous trust decisions (same kernel potentially discovered via
// two paths). Removed for a tighter trust story.

/// Discover other bootloaders for chainloading.
///
/// `self_image_sha256` is the SHA-256 of the running LamBoot image
/// (computed by `main.rs` from `LoadedImageProtocol` of the current
/// image_handle). When `\EFI\BOOT\BOOTX64.EFI` exists and its hash
/// matches, the synthetic "EFI Fallback" entry is **skipped** —
/// otherwise chainloading the fallback path would self-loop back
/// into LamBoot. This case arises when operators use the toolkit's
/// belt-and-suspenders pattern (`repair.fallback.replace_with_lamboot`)
/// to write LamBoot's signed binary to BOOTX64.EFI.
/// Whether `\EFI\BOOT\BOOTX64.EFI`, or the `grubx64.efi` a shim there would
/// load, is byte for byte the file this LamBoot was started from. Read from
/// disk on both sides: the running image in memory has been relocated and
/// never hashes like its file.
fn fallback_leads_back_here(esp: &mut Volume) -> bool {
    let Some(own) = crate::boot_entry::running_image_file_path() else {
        return false;
    };
    let own = own.replace('\\', "/");
    let read_hash = |esp: &mut Volume, path: &str| -> Option<[u8; 32]> {
        let path = crate::fs_types::PathBuf::from_str(path).ok()?;
        let bytes = esp.read(path.as_path()).ok()?;
        Some(crate::pe_loader_pure::sha256_of(&bytes))
    };
    let Some(own_hash) = read_hash(esp, &own) else {
        return false;
    };
    ["/EFI/BOOT/BOOTX64.EFI", "/EFI/BOOT/grubx64.efi"]
        .iter()
        .any(|candidate| read_hash(esp, candidate) == Some(own_hash))
}

fn discover_other_loaders(
    esp: &mut Volume,
    policy: &Policy,
    self_image_sha256: Option<[u8; 32]>,
) -> Vec<BootEntry> {
    let mut entries = Vec::new();

    let loaders = [
        ("\\EFI\\grub\\grubx64.efi", "grub", "GRUB Bootloader"),
        (
            "\\EFI\\refind\\refind_x64.efi",
            "refind",
            "rEFInd Boot Manager",
        ),
        ("\\EFI\\BOOT\\BOOTX64.EFI", "fallback", "EFI Fallback"),
    ];

    for (path, id, name) in &loaders {
        if !(esp.exists_str(path) && policy.allowed(path)) {
            continue;
        }
        // Self-loop guard for the BOOTX64.EFI fallback synthetic.
        // Only meaningful for that one path; GRUB/rEFInd are different
        // binaries by definition.
        if *path == "\\EFI\\BOOT\\BOOTX64.EFI" {
            // Primary guard: did we boot FROM the removable fallback path? If so,
            // offering it back re-invokes LamBoot itself. This is the effective
            // check — the hash guard below compares the on-disk BOOTX64.EFI to
            // the in-memory, firmware-relocated running image, which never match
            // for a firmware-loaded fallback (the bug behind the observed RHEL
            // self-loop), so it cannot be relied on alone.
            if crate::boot_entry::booted_via_removable_fallback() {
                log::debug!(
                    "discover_other_loaders: skipping EFI Fallback synthetic — \
                     booted via removable fallback path \\EFI\\BOOT\\BOOTX64.EFI (self-loop guard)"
                );
                continue;
            }
            // Third guard: the fallback leads back here through shim. With
            // shim installed as BOOTX64.EFI and a copy of LamBoot beside it as
            // grubx64.efi (what `lamboot-install --fallback` writes under
            // Secure Boot), choosing "EFI Fallback" starts shim, which starts
            // LamBoot again; with nothing else bootable it's the default, and
            // Enter loops. Compare files on disk: the one LamBoot was loaded
            // from against BOOTX64.EFI and against the name shim loads.
            if fallback_leads_back_here(esp) {
                log::debug!(
                    "discover_other_loaders: skipping EFI Fallback synthetic — it is, or its shim \
                     loads, the file LamBoot was started from (self-loop guard)"
                );
                continue;
            }
            if let Some(self_hash) = self_image_sha256 {
                if let Ok(bootx_path) = crate::fs_types::PathBuf::from_str("/EFI/BOOT/BOOTX64.EFI")
                {
                    if let Ok(bytes) = esp.read(bootx_path.as_path()) {
                        let bootx_hash = crate::pe_loader_pure::sha256_of(&bytes);
                        if bootx_hash == self_hash {
                            log::debug!(
                                "discover_other_loaders: skipping EFI Fallback synthetic — \\EFI\\BOOT\\BOOTX64.EFI hash matches running image (self-loop guard)"
                            );
                            continue;
                        }
                    }
                }
            }
        }
        log::info!("Found {name}");
        entries.push(BootEntry {
            id: String::from(*id),
            name: String::from(*name),
            kind: EntryKind::Chainload {
                path: String::from(*path),
            },
            icon: Icon::Efi,
            bls_filename: None,
            preflight: None,
            source_volume_index: 0,
            source_backend_tag: "",
        });
    }
    entries
}

/// Discover Linux distros that lay out kernels using systemd-boot's
/// "discoverable EFI" directory pattern: `/EFI/<name>-<uuid>/vmlinuz.efi`
/// alongside sibling `cmdline` (text) and `initrd.img` files.
///
/// Pop!_OS (kernelstub-managed) is the canonical example —
/// `\EFI\Pop_OS-<root-uuid>\vmlinuz.efi`. Pop!_OS Recovery uses
/// `\EFI\Recovery-<short-uuid>\vmlinuz.efi`. Other distros adopting
/// the same pattern (Garuda variants, custom systemd-boot installs)
/// are picked up automatically.
///
/// Distinguishes itself from `discover_linux_uki` (which globs
/// `/EFI/Linux/*.efi` for unified kernel images with PE sections) and
/// from the v0.8.3 `discover_linux_legacy` heuristic (removed in
/// SDS-5) by requiring a UUID-shaped suffix on the directory name.
/// This avoids collision with bootloader vendor directories
/// (`/EFI/grub/`, `/EFI/systemd/`, `/EFI/fedora/`, etc.) which lack
/// the dash-suffix pattern.
fn discover_systemd_boot_dir_style(esp: &mut Volume, policy: &Policy) -> Vec<BootEntry> {
    let mut entries = Vec::new();

    let Ok(efi_dir) = crate::fs_types::PathBuf::from_str("/EFI") else {
        return entries;
    };

    let Ok(dirs) = esp.read_dir(efi_dir.as_path()) else {
        return entries;
    };

    for entry in dirs {
        // A directory whose per-entry metadata read failed is reported as
        // FileKind::Other (read_dir's metadata fetch is advisory/non-fatal since
        // the FS-backend hardening). Dropping every non-Directory here would
        // then silently skip a real distro boot directory and lose its entries.
        // Skip only KNOWN non-directories; for Other ("unknown"), proceed and
        // let the name check + sibling-file probes below reject it if it isn't
        // actually a directory.
        if matches!(entry.kind, FileKind::Regular | FileKind::Symlink) {
            continue;
        }
        if !crate::discovery_pure::looks_like_distro_uuid_dir(&entry.name) {
            continue;
        }

        // Three sibling files we care about: vmlinuz.efi, cmdline, initrd.img
        // Per Pop!_OS layout. `vmlinuz-previous.efi` exists for the
        // last-known-good kernel; we surface that as a separate entry.
        let dir_path = format!("/EFI/{}", entry.name);
        let kernel_path = format!("{dir_path}/vmlinuz.efi");
        let cmdline_path = format!("{dir_path}/cmdline");
        let initrd_path = format!("{dir_path}/initrd.img");
        let prev_kernel_path = format!("{dir_path}/vmlinuz-previous.efi");
        let prev_initrd_path = format!("{dir_path}/initrd.img-previous");

        if !esp.exists_str(&kernel_path) {
            continue;
        }
        // Convert forward slashes to backslashes for the EntryKind path
        // (UEFI-style paths used everywhere else in BootEntry).
        let kernel_efi = crate::discovery_pure::forward_to_backslash(&kernel_path);
        let initrd_efi = crate::discovery_pure::forward_to_backslash(&initrd_path);
        let prev_kernel_efi = crate::discovery_pure::forward_to_backslash(&prev_kernel_path);
        let prev_initrd_efi = crate::discovery_pure::forward_to_backslash(&prev_initrd_path);

        if !policy.allowed(&kernel_efi) {
            continue;
        }

        let cmdline = esp
            .read_to_string_str(&cmdline_path)
            .unwrap_or_default()
            .trim()
            .to_string();
        let initrd_paths = if esp.exists_str(&initrd_path) {
            alloc::vec![initrd_efi]
        } else {
            Vec::new()
        };

        // Bug 24 — skip directories that have vmlinuz.efi but neither a
        // cmdline file nor an initrd.img sibling. The canonical case is
        // Pop!_OS recovery (`/EFI/Recovery-<short>/`) which ships only
        // vmlinuz.efi + initrd.gz; emitting an entry for it produces a
        // boot with empty cmdline (no `root=`) which panics on
        // `unable to mount root fs on unknown-block(0,0)`. A genuine
        // discoverable-EFI install (Pop!_OS regular kernel, Garuda, etc.)
        // always carries at least one of these two sibling files.
        // See docs/lamboot-install/TROUBLESHOOTING.md §1.5 (Bug 24).
        if cmdline.is_empty() && initrd_paths.is_empty() {
            log::info!(
                "Skipping incomplete dir-style entry: {kernel_efi} \
                 (no cmdline + no initrd.img siblings)"
            );
            continue;
        }

        let display_name = crate::discovery_pure::pretty_name_from_distro_uuid_dir(&entry.name);
        let id = format!("sdboot-{}", entry.name);

        log::info!("Found systemd-boot-dir-style entry: {display_name} ({kernel_efi})");
        entries.push(BootEntry {
            id,
            name: display_name.clone(),
            kind: EntryKind::LinuxLegacy {
                kernel_path: kernel_efi,
                initrd_paths,
                options: cmdline.clone(),
            },
            icon: Icon::Linux,
            bls_filename: None,
            preflight: None,
            source_volume_index: 0,
            source_backend_tag: "",
        });

        // Surface vmlinuz-previous.efi as a sibling "last-known-good" entry
        // when present. Pop!_OS keeps this so users can recover from a bad
        // kernel update; LamBoot honors that semantic.
        if esp.exists_str(&prev_kernel_path) && policy.allowed(&prev_kernel_efi) {
            let prev_initrd = if esp.exists_str(&prev_initrd_path) {
                alloc::vec![prev_initrd_efi]
            } else {
                Vec::new()
            };
            entries.push(BootEntry {
                id: format!("sdboot-{}-previous", entry.name),
                name: format!("{display_name} (previous kernel)"),
                kind: EntryKind::LinuxLegacy {
                    kernel_path: prev_kernel_efi,
                    initrd_paths: prev_initrd,
                    options: cmdline,
                },
                icon: Icon::Linux,
                bls_filename: None,
                preflight: None,
                source_volume_index: 0,
                source_backend_tag: "",
            });
        }
    }

    // Bug 25 — sort discovered dir-style entries by id so menu order is
    // deterministic regardless of FAT directory-traversal order (which
    // returns entries in on-disk creation order). Without this, a
    // freshly-created Recovery- dir can appear before a Pop_OS- dir
    // simply because it was created first. Sorting by id also keeps the
    // current/previous pair adjacent (the `-previous` suffix sorts
    // immediately after the parent id).
    // See docs/lamboot-install/TROUBLESHOOTING.md §1.6 (Bug 25).
    entries.sort_by(|a, b| a.id.cmp(&b.id));

    entries
}

// Pure helpers `looks_like_distro_uuid_dir`,
// `pretty_name_from_distro_uuid_dir`, and `forward_to_backslash` live
// in `discovery_pure.rs` and are re-exported by lib.rs into the
// lamboot-fs-tests host-test crate via `#[path]` (matches the
// bls_parse / pe_loader_pure / trust_log_pure pattern). See
// `discovery_pure.rs` for behavior.

/// Discover diagnostic tools and recovery options.
/// Reads manifest.toml for module metadata if available.
/// Skipped entirely if `modules.enabled = false` in policy.
fn discover_tools(esp: &mut Volume, policy: &Policy) -> Vec<BootEntry> {
    let mut entries = Vec::new();

    if !policy.modules_enabled {
        return entries;
    }

    // Try to load module manifest for friendly names
    let manifest = load_module_manifest(esp);

    let module_paths = esp.glob("/EFI/LamBoot/modules/*.efi");

    for path in module_paths {
        if !policy.allowed(&path) {
            continue;
        }
        let filename = extract_filename(&path).unwrap_or_else(|| String::from("tool"));

        // Look up friendly name from manifest
        let display_name = manifest
            .iter()
            .find(|(id, _)| id == &filename)
            .map_or_else(|| format!("Tool: {filename}"), |(_, name)| name.clone());

        log::info!("Found diagnostic module: {display_name} ({path})");
        entries.push(BootEntry {
            id: format!("tool-{filename}"),
            name: display_name,
            kind: EntryKind::Chainload { path },
            icon: Icon::Tools,
            bls_filename: None,
            preflight: None,
            source_volume_index: 0,
            source_backend_tag: "",
        });
    }
    entries
}

/// Parse module manifest for friendly names.
/// Returns Vec<(module_id, display_name)>.
fn load_module_manifest(esp: &mut Volume) -> Vec<(String, String)> {
    let manifest_path = "\\EFI\\LamBoot\\modules\\manifest.toml";
    let Ok(content) = esp.read_to_string_str(manifest_path) else {
        return Vec::new();
    };

    let mut modules = Vec::new();
    let mut current_module_id: Option<String> = None;

    for line in content.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }

        // Parse [modules.xxx] section headers
        if line.starts_with("[modules.") {
            if let Some(end) = line.rfind(']') {
                let id = &line[9..end]; // skip "[modules."
                current_module_id = Some(String::from(id));
            }
            continue;
        }

        // Parse name = "..." within a module section
        if let Some(ref module_id) = current_module_id {
            if let Some((key, value)) = line.split_once('=') {
                if key.trim() == "name" {
                    let name = value.trim().trim_matches('"');
                    modules.push((module_id.clone(), String::from(name)));
                }
            }
        }
    }

    modules
}

fn extract_filename(path: &str) -> Option<String> {
    path.rsplit('\\')
        .next()
        .map(|s| s.trim_end_matches(".efi").to_string())
}

// `extract_distro_name` removed in SDS-5 along with `discover_linux_legacy`.
