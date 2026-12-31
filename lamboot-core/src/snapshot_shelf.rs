//! Layer: 4 — the btrfs snapshots of the installed system, for the menu's
//! submenu.
//!
//! Before the menu this only asks whether a snapshot directory is there, and
//! only on a btrfs that a Linux entry's root is on. Snapshots are read when the
//! submenu opens. Their entries are never part of the menu's list, so no
//! default, fallback, recovery pick or Boot Loader Interface list can name one.

use alloc::{format, string::String, vec::Vec};

use crate::{
    bls::BlsEntry,
    bls_parse::version_compare,
    boot_types::{BootEntry, EntryKind, Icon},
    btrfs_root_pure::{root_filesystem_uuid, rootflags_subvolume, Subvolume, TOP_LEVEL_ID},
    fs::Volume,
    fs_types::BackendTag,
    preflight::resolve_in_subvolume,
    snapshot_pure::{
        boot_files, boot_is_mounted, clean_title, names_encryption, parameters, parse_snapper_info,
        parse_timeshift_info, snapper_number, snapshot_options, timeshift_date, SnapshotInfo,
        Withheld, MAX_INFO_BYTES,
    },
    trust_log::{TrustEvent, TrustLog},
};

/// Snapshots listed in the submenu at most.
const MAX_OFFERED: usize = 20;
/// Newest snapshots of each directory that are looked into at most.
const MAX_PROBED: usize = 40;
const MAX_SNAPSHOT_ENTRIES: usize = 32;
const TIMESHIFT_DIRECTORY: &str = "/timeshift-btrfs/snapshots";
/// Where Snapper's snapshots are, from the top of the filesystem, besides
/// `.snapshots` under the subvolume the entry's `rootflags=` names.
const SNAPPER_DIRECTORIES: &[&str] = &[
    "/@/.snapshots",
    "/@rootfs/.snapshots",
    "/root/.snapshots",
    "/@snapshots",
    "/@.snapshots",
    "/.snapshots",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Tool {
    Snapper,
    Timeshift,
}

/// One btrfs with snapshot directories.
struct Root {
    /// The volume, counted as `BootEntry::source_volume_index` counts
    volume_index: usize,
    /// The command line of the entry that starts the installed system
    options: String,
    /// Snapper directories that hold something
    snapper: Vec<String>,
    timeshift: bool,
}

/// A snapshot that can start.
pub(crate) struct Snapshot {
    pub(crate) entry: BootEntry,
    /// The line the submenu shows
    pub(crate) row: String,
    /// Path of the snapshot's subvolume, for the trust log
    pub(crate) subvolume: String,
    /// The text of the entry inside the snapshot it came from, to be measured
    pub(crate) entry_text: Option<String>,
    tool: Tool,
}

/// What the submenu shows.
pub(crate) struct Listing {
    pub(crate) snapshots: Vec<Snapshot>,
    /// Lines under the list: how the snapshots start, and why some are missing
    pub(crate) notes: Vec<String>,
}

#[derive(Default)]
pub(crate) struct SnapshotShelf {
    roots: Vec<Root>,
    /// An entry's btrfs root that no volume holds
    root_unreadable: bool,
    /// Snapshot subvolumes the main menu's entries already start
    in_menu: Vec<String>,
    listing: Option<Listing>,
}

impl SnapshotShelf {
    /// Whether the menu has a "Snapshots" line.
    pub(crate) fn offered(&self) -> bool {
        !self.roots.is_empty() || self.root_unreadable
    }

    /// Ask which of the volumes hold snapshots of a system in `entries`.
    /// `preferred` is the entry the menu starts on.
    pub(crate) fn probe(
        entries: &[BootEntry],
        preferred: Option<usize>,
        extras: &mut [Volume],
        trust_log: &mut TrustLog,
    ) -> Self {
        let mut shelf = Self::default();
        let order: Vec<&BootEntry> = preferred
            .and_then(|i| entries.get(i))
            .into_iter()
            .chain(entries.iter())
            .collect();
        for entry in &order {
            if let EntryKind::LinuxLegacy { options, .. } = &entry.kind {
                if let Some(Subvolume::Path(path)) = rootflags_subvolume(options) {
                    if path.contains("snapshot") {
                        shelf.in_menu.push(path);
                    }
                }
            }
        }
        let btrfs: Vec<bool> = extras
            .iter_mut()
            .map(|v| v.subvolume_id().is_some())
            .collect();
        let btrfs_count = btrfs.iter().filter(|&&b| b).count();
        for entry in order {
            let EntryKind::LinuxLegacy { options, .. } = &entry.kind else {
                continue;
            };
            let holder = extras.iter().enumerate().position(|(i, volume)| {
                btrfs[i] && root_is_on(options, entry, i + 1, volume, btrfs_count)
            });
            let Some(i) = holder else {
                let says_btrfs = matches!(rootflags_subvolume(options), Some(Subvolume::Path(_)))
                    || parameters(options).contains(&"rootfstype=btrfs");
                // Only when the line names a filesystem or a mapping that isn't
                // there: A device name like `/dev/sda2` proves nothing.
                if says_btrfs
                    && (root_filesystem_uuid(options).is_some() || names_encryption(options))
                {
                    shelf.root_unreadable = true;
                }
                continue;
            };
            if shelf.roots.iter().any(|r| r.volume_index == i + 1) {
                continue;
            }
            if let Some(root) = Root::look(&mut extras[i], i + 1, options) {
                shelf.roots.push(root);
            }
        }
        if shelf.root_unreadable && shelf.roots.is_empty() {
            trust_log.record(
                TrustEvent::new("snapshots_unavailable")
                    .with_note(&format!("reason={}", Withheld::RootUnreadable.code())),
            );
        }
        shelf
    }

    /// The snapshots, read the first time the submenu opens.
    pub(crate) fn listing(&mut self, extras: &mut [Volume], trust_log: &mut TrustLog) -> &Listing {
        if self.listing.is_none() {
            self.listing = Some(self.read(extras, trust_log));
        }
        self.listing.get_or_insert_with(|| Listing {
            snapshots: Vec::new(),
            notes: Vec::new(),
        })
    }

    /// The `n`th snapshot listed.
    pub(crate) fn snapshot(&self, n: usize) -> Option<&Snapshot> {
        self.listing.as_ref()?.snapshots.get(n)
    }

    fn read(&self, extras: &mut [Volume], trust_log: &mut TrustLog) -> Listing {
        let mut snapshots = Vec::new();
        let mut withheld: Vec<Withheld> = Vec::new();
        for root in &self.roots {
            let Some(volume) = extras.get_mut(root.volume_index - 1) else {
                continue;
            };
            let found = root.found(volume);
            for found in found {
                if snapshots.len() == MAX_OFFERED {
                    break;
                }
                if self
                    .in_menu
                    .iter()
                    .any(|path| matches!(&found.subvolume, Subvolume::Path(p) if p == path))
                {
                    withheld.push(Withheld::InMainMenu);
                    continue;
                }
                match root.open(volume, &found) {
                    Ok(Some(snapshot)) => snapshots.push(snapshot),
                    // The running system itself
                    Ok(None) => {}
                    Err(why) => withheld.push(why),
                }
            }
        }
        if self.roots.is_empty() && self.root_unreadable {
            withheld.push(Withheld::RootUnreadable);
        }
        let notes = notes(&snapshots, &withheld);
        // An unreadable root was recorded when it was found.
        if !self.roots.is_empty() {
            record(trust_log, snapshots.len(), &withheld);
        }
        Listing { snapshots, notes }
    }
}

/// Whether the entry's `root=` is this volume.
fn root_is_on(
    options: &str,
    entry: &BootEntry,
    volume_index: usize,
    volume: &Volume,
    btrfs_count: usize,
) -> bool {
    if let Some(uuid) = root_filesystem_uuid(options) {
        return volume
            .fs_uuid()
            .is_some_and(|u| format!("{u}").eq_ignore_ascii_case(uuid));
    }
    let root = parameters(options)
        .iter()
        .find_map(|p| p.strip_prefix("root="));
    if let Some(guid) = root.and_then(|r| r.strip_prefix("PARTUUID=")) {
        return volume
            .partition_guid()
            .is_some_and(|g| format!("{g}").eq_ignore_ascii_case(guid));
    }
    // A label or a device name: Only where there is one btrfs to mean, or the
    // entry was read from this one.
    !names_encryption(options) && (btrfs_count == 1 || entry.source_volume_index == volume_index)
}

impl Root {
    fn look(volume: &mut Volume, volume_index: usize, options: &str) -> Option<Self> {
        let named = match rootflags_subvolume(options) {
            Some(Subvolume::Path(path)) => Some(path),
            _ => None,
        };
        let top = volume.view(&Subvolume::Id(TOP_LEVEL_ID))?;
        let mut directories: Vec<String> = named
            .iter()
            .filter(|path| !path.contains("snapshot"))
            .map(|path| format!("{path}/.snapshots"))
            .collect();
        for &directory in SNAPPER_DIRECTORIES {
            if !directories.iter().any(|d| d == directory) {
                directories.push(String::from(directory));
            }
        }
        directories.retain(|directory| {
            top.read_dir_str(directory)
                .is_ok_and(|names| names.iter().any(|n| snapper_number(n).is_some()))
        });
        let timeshift = top
            .read_dir_str(TIMESHIFT_DIRECTORY)
            .is_ok_and(|names| names.iter().any(|n| timeshift_date(n).is_some()));
        if directories.is_empty() && !timeshift {
            return None;
        }
        Some(Self {
            volume_index,
            options: String::from(options),
            snapper: directories,
            timeshift,
        })
    }

    /// The newest snapshots on the volume, newest first.
    fn found(&self, volume: &mut Volume) -> Vec<Found> {
        let mut found = Vec::new();
        let Some(top) = volume.view(&Subvolume::Id(TOP_LEVEL_ID)) else {
            return found;
        };
        for directory in &self.snapper {
            let Ok(names) = top.read_dir_str(directory) else {
                continue;
            };
            let mut numbers: Vec<u64> = names.iter().filter_map(|n| snapper_number(n)).collect();
            numbers.sort_unstable_by(|a, b| b.cmp(a));
            for number in numbers.into_iter().take(MAX_PROBED) {
                let Some(info) = read_info(top, &format!("{directory}/{number}/info.xml"))
                    .and_then(|bytes| parse_snapper_info(&bytes))
                else {
                    continue;
                };
                let path = format!("{directory}/{number}/snapshot");
                if let Some(subvolume) = Subvolume::from_path(&path) {
                    found.push(Found {
                        tool: Tool::Snapper,
                        name: format!("{number}"),
                        info,
                        subvolume,
                    });
                }
            }
        }
        if self.timeshift {
            let mut names = top.read_dir_str(TIMESHIFT_DIRECTORY).unwrap_or_default();
            names.retain(|n| timeshift_date(n).is_some());
            names.sort_unstable_by(|a, b| b.cmp(a));
            for name in names.into_iter().take(MAX_PROBED) {
                let directory = format!("{TIMESHIFT_DIRECTORY}/{name}");
                let Some(mut info) = read_info(top, &format!("{directory}/info.json"))
                    .and_then(|bytes| parse_timeshift_info(&bytes))
                else {
                    continue;
                };
                info.date = timeshift_date(&name).unwrap_or_default();
                if let Some(subvolume) = Subvolume::from_path(&format!("{directory}/@")) {
                    found.push(Found {
                        tool: Tool::Timeshift,
                        name,
                        info,
                        subvolume,
                    });
                }
            }
        }
        found.sort_by(|a, b| b.info.date.cmp(&a.info.date));
        found
    }

    /// The snapshot as an entry that starts from inside it. `Ok(None)` for the
    /// subvolume the installed system runs from.
    fn open(&self, volume: &mut Volume, found: &Found) -> Result<Option<Snapshot>, Withheld> {
        let running = match rootflags_subvolume(&self.options) {
            Some(named) => volume.view(&named).and_then(Volume::subvolume_id),
            None => volume.subvolume_id(),
        };
        let Subvolume::Path(path) = &found.subvolume else {
            return Err(Withheld::Unreadable);
        };
        let view = volume.view(&found.subvolume).ok_or(Withheld::Unreadable)?;
        if running.is_some() && view.subvolume_id() == running {
            return Ok(None);
        }
        let mounted = view
            .read_to_string_str("/etc/fstab")
            .is_ok_and(|fstab| boot_is_mounted(&fstab));
        if mounted {
            return Err(Withheld::BootOutside);
        }
        let start = self
            .own_entry(volume, &found.subvolume)
            .or_else(|| self.newest_in_boot(volume, &found.subvolume))
            .ok_or(Withheld::NoKernel)?;
        let backend = volume.backend_tag();
        Ok(Some(self.snapshot(found, path, backend, start)))
    }

    /// The newest entry in the snapshot's own `/boot/loader/entries` whose
    /// files are in the snapshot.
    fn own_entry(&self, volume: &mut Volume, subvolume: &Subvolume) -> Option<Start> {
        const DIRECTORY: &str = "/boot/loader/entries";
        let view = volume.view(subvolume)?;
        let mut names = view.read_dir_str(DIRECTORY).ok()?;
        names.retain(|n| crate::bls_parse::has_extension_ignore_case(n, "conf"));
        names.truncate(MAX_SNAPSHOT_ENTRIES);
        let mut entries: Vec<(BlsEntry, String)> = names
            .iter()
            .filter_map(|name| {
                let bytes = read_info(view, &format!("{DIRECTORY}/{name}"))?;
                let text = String::from_utf8(bytes).ok()?;
                let entry = BlsEntry::parse(name, &text)?;
                (entry.linux.is_some() && !entry.needs_addon()).then_some((entry, text))
            })
            .collect();
        entries.sort_by(|(a, _), (b, _)| {
            version_compare(
                b.version.as_deref().unwrap_or_default(),
                a.version.as_deref().unwrap_or_default(),
            )
        });
        entries.into_iter().find_map(|(entry, text)| {
            let kernel = inside(volume, subvolume, entry.linux.as_deref()?)?;
            let initrds = entry
                .cleaned_initrd()
                .iter()
                .map(|path| inside(volume, subvolume, path))
                .collect::<Option<Vec<_>>>()?;
            let own = entry.combined_options();
            // `$kernelopts` and the like are GRUB's, and a line without a root
            // can't start: The installed system's line serves instead.
            let options = if own.contains('$') || !own.contains("root=") {
                self.options.clone()
            } else {
                own
            };
            (!initrds.is_empty()).then(|| Start {
                version: entry.version.clone().unwrap_or_default(),
                kernel,
                initrds,
                options,
                entry_text: Some(text),
            })
        })
    }

    /// The newest kernel with an initrd in the snapshot's own `/boot`, with the
    /// installed system's command line.
    fn newest_in_boot(&self, volume: &mut Volume, subvolume: &Subvolume) -> Option<Start> {
        let names = volume.view(subvolume)?.read_dir_str("/boot").ok()?;
        let mut files = boot_files(&names);
        // An unversioned name sorts last.
        files.sort_by(|a, b| {
            (!b.version.is_empty())
                .cmp(&!a.version.is_empty())
                .then_with(|| version_compare(&b.version, &a.version))
        });
        files.into_iter().find_map(|files| {
            let kernel = inside(volume, subvolume, &format!("/boot/{}", files.kernel))?;
            let initrds = files
                .initrds
                .iter()
                .map(|name| inside(volume, subvolume, &format!("/boot/{name}")))
                .collect::<Option<Vec<_>>>()?;
            Some(Start {
                version: files.version,
                kernel,
                initrds,
                options: self.options.clone(),
                entry_text: None,
            })
        })
    }

    fn snapshot(&self, found: &Found, path: &str, backend: BackendTag, start: Start) -> Snapshot {
        let what = match found.tool {
            Tool::Snapper => format!("Snapper {}", found.name),
            Tool::Timeshift => String::from("Timeshift"),
        };
        let mut row = format!(
            "{}{}  {what}",
            found.info.date,
            match found.tool {
                Tool::Snapper if !found.info.date.is_empty() => " UTC",
                _ => "",
            }
        );
        if !found.info.description.is_empty() {
            row.push_str(": ");
            row.push_str(&found.info.description);
        }
        if !start.version.is_empty() {
            row.push_str("  [");
            row.push_str(&clean_title(&start.version));
            row.push(']');
        }
        let id = match found.tool {
            Tool::Snapper => format!("snapshot-snapper-{}", found.name),
            Tool::Timeshift => format!("snapshot-timeshift-{}", found.name),
        };
        let entry = BootEntry {
            id: id.clone(),
            name: format!("Snapshot {what} of {}", found.info.date),
            listed: id,
            needs_addon: false,
            icon: Icon::Linux,
            // No rule that picks an entry by itself ever sees this one.
            kernel: None,
            bls_filename: None,
            preflight: None,
            source_volume_index: self.volume_index,
            source_backend_tag: backend,
            kind: EntryKind::LinuxLegacy {
                kernel_path: start.kernel,
                initrd_paths: start.initrds,
                options: snapshot_options(&start.options, path),
                found_in: Some(found.subvolume.clone()),
                pinned: Some(self.volume_index),
            },
        };
        Snapshot {
            entry,
            row,
            subvolume: String::from(path),
            entry_text: start.entry_text,
            tool: found.tool,
        }
    }
}

struct Found {
    tool: Tool,
    name: String,
    info: SnapshotInfo,
    subvolume: Subvolume,
}

struct Start {
    version: String,
    kernel: String,
    initrds: Vec<String>,
    options: String,
    entry_text: Option<String>,
}

/// A file of the snapshot, as the path LamBoot reads it by.
fn inside(volume: &mut Volume, subvolume: &Subvolume, path: &str) -> Option<String> {
    resolve_in_subvolume(volume, Some(subvolume), path, true).map(|(_, resolved)| resolved)
}

/// A small file whole, or nothing when it's larger than such a file is.
fn read_info(view: &mut Volume, path: &str) -> Option<Vec<u8>> {
    let bytes = view.read_at_str(path, 0, MAX_INFO_BYTES + 1).ok()?;
    (bytes.len() <= MAX_INFO_BYTES).then_some(bytes)
}

fn notes(snapshots: &[Snapshot], withheld: &[Withheld]) -> Vec<String> {
    let mut notes = Vec::new();
    if snapshots.is_empty() {
        let worst = [
            Withheld::RootUnreadable,
            Withheld::BootOutside,
            // Ahead of the reasons for the rest: The person finds them there.
            Withheld::InMainMenu,
            Withheld::NoKernel,
            Withheld::Unreadable,
        ]
        .into_iter()
        .find(|why| withheld.contains(why));
        notes.push(String::from(
            worst.map_or("No snapshots were found.", Withheld::line),
        ));
        return notes;
    }
    if snapshots.iter().any(|s| s.tool == Tool::Snapper) {
        notes.push(String::from(
            "Snapper snapshots are usually read-only: Some systems can't start fully from one.",
        ));
    }
    if snapshots.iter().any(|s| s.tool == Tool::Timeshift) {
        notes.push(String::from(
            "Timeshift snapshots are writable: What you change stays in the snapshot.",
        ));
    }
    let missing = withheld
        .iter()
        .filter(|&&why| why != Withheld::InMainMenu)
        .count();
    if missing > 0 {
        notes.push(format!(
            "{missing} more can't start: Their kernel and initrd aren't inside them."
        ));
    }
    notes
}

fn record(trust_log: &mut TrustLog, offered: usize, withheld: &[Withheld]) {
    let mut reasons: Vec<String> = Vec::new();
    for why in [
        Withheld::RootUnreadable,
        Withheld::BootOutside,
        Withheld::NoKernel,
        Withheld::Unreadable,
        Withheld::InMainMenu,
    ] {
        let count = withheld.iter().filter(|&&w| w == why).count();
        if count > 0 {
            reasons.push(format!("{}={count}", why.code()));
        }
    }
    let note = format!("offered={offered} {}", reasons.join(" "));
    let event = if offered == 0 {
        TrustEvent::new("snapshots_unavailable")
    } else {
        TrustEvent::new("snapshots_listed")
    };
    trust_log.record(event.with_note(note.trim_end()));
}

/// The trust log's record of a snapshot that is about to start.
pub(crate) fn started_event(snapshot_id: &str, subvolume: &str) -> TrustEvent {
    TrustEvent::new("snapshot_boot")
        .with_path(subvolume)
        .with_note(&format!("entry_id={snapshot_id}"))
}
