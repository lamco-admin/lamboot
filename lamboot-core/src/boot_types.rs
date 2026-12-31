//! Layer: 3 (types) — shared boot-entry and preflight data types.
//!
//! Pure data types with no I/O and no firmware calls, shared across the
//! discovery, preflight, presentation, and boot layers. Extracted from
//! `discovery.rs` and `preflight.rs` so that lower layers (`partitions`,
//! `report`) and the presentation layer (`console`, `gui`) can name a
//! `BootEntry` without importing the Layer-7 aggregation logic — the type
//! definitions were the only thing those modules needed, and depending
//! upward on `discovery` for them violated the layer contract.
//!
//! Layer rationale: these types sit at the parser tier (3) because they are
//! the structured output of discovery/parsing — bytes-in, struct-out — and
//! carry no behavior beyond pure constructors. Every higher layer may name
//! them; this module names nothing above `fs_types` (Layer 2).

use alloc::{string::String, vec::Vec};

use crate::{
    btrfs_root_pure::Subvolume,
    default_pick_pure::{Candidate, KernelFacts},
    fs_types::BackendTag,
    uki_entries_pure::{ConfUki, UkiProfileEntry},
};

/// A bootable entry discovered on some volume — the unit the menu presents
/// and the boot layer consumes.
#[derive(Debug, Clone)]
pub(crate) struct BootEntry {
    pub id: String,
    pub name: String,
    /// The identifier `LoaderEntries` publishes; set once discovery is done
    pub listed: String,
    pub kind: EntryKind,
    /// The entry can't start without an add-on (`BlsEntry::needs_addon`)
    pub needs_addon: bool,
    pub icon: Icon,
    /// Set for entries that start a Linux kernel, read at discovery, before
    /// `root=` is added to options that lack one
    pub kernel: Option<KernelFacts>,
    /// BLS source info for boot counting (None for non-BLS entries)
    pub bls_filename: Option<String>,
    /// Preflight validation results (None if not yet run)
    pub preflight: Option<PreflightResult>,
    /// SDS-5: back-reference into the `volumes` slice passed to
    /// `discover_all_entries`. Consumed by the boot layer (SDS-3+) to
    /// pick the correct `Volume` as byte source for the kernel read.
    /// For pre-SDS-3 boot paths that still read from ESP, a non-zero
    /// value surfaces as a "kernel not on ESP" preflight warning.
    pub source_volume_index: usize,
    /// SDS-5: backend identifier of the volume this entry came from,
    /// used for trust-log annotation + menu UI grouping.
    pub source_backend_tag: BackendTag,
}

/// What kind of thing a `BootEntry` boots, with its kind-specific payload.
#[derive(Debug, Clone)]
pub(crate) enum EntryKind {
    Chainload {
        path: String,
    },
    /// A UKI, or one profile of a multi-profile UKI. Its load options are read
    /// from the bytes `boot_uki` verifies, not from discovery.
    Uki {
        path: String,
        /// Set for each entry of a UKI with two or more profiles
        profile: Option<UkiProfileEntry>,
        /// Other names that select this entry: its UUID id, a short form of it,
        /// and the UKI's file name (see `uki_entries_pure`)
        aliases: Vec<String>,
        /// Set when a `.conf` entry names the UKI with its `uki` key
        conf: Option<ConfUki>,
        /// The UAPI.1 boot counter in the file name (`name+3-1.efi`), shared by
        /// every profile entry of the file
        tries_left: Option<u32>,
        tries_done: Option<u32>,
    },
    LinuxLegacy {
        kernel_path: String,
        initrd_paths: Vec<String>,
        options: String,
        /// The btrfs subvolume the entry's own file was found in, when it
        /// isn't the volume's default one.
        found_in: Option<Subvolume>,
        /// Set for a snapshot: The volume, counted as `source_volume_index`,
        /// whose `found_in` subvolume is the only place the files come from.
        pinned: Option<usize>,
    },
    /// Boot an OS from an ISO9660 medium (SPEC-BOOT-FROM-ISO). The source —
    /// either an `.iso` file on a mounted volume or a physical optical drive —
    /// is carried by [`IsoSource`]; the loopback/optical mount + Path-A
    /// resolution happen at boot time.
    Iso {
        source: IsoSource,
    },
}

impl BootEntry {
    /// What the default pick needs to know about this entry.
    pub(crate) fn candidate(&self, usable: bool) -> Candidate<'_> {
        Candidate {
            id: &self.id,
            listed: &self.listed,
            aliases: match &self.kind {
                EntryKind::Uki { aliases, .. } => aliases,
                _ => &[],
            },
            kernel: self.kernel.as_ref(),
            usable: usable && !self.needs_addon,
            refused: self.needs_addon,
            tool: self.icon == Icon::Tools,
        }
    }

    /// Whether preflight found that the entry can't start, such as a kernel
    /// file that's gone.
    pub(crate) fn preflight_failed(&self) -> bool {
        matches!(
            self.preflight.as_ref().map(|pf| pf.status),
            Some(PreflightStatus::Error)
        )
    }

    /// Whether `wanted` names this entry by an alias rather than by its id.
    pub(crate) fn has_alias(&self, wanted: &str) -> bool {
        match &self.kind {
            EntryKind::Uki { aliases, .. } => aliases.iter().any(|alias| alias == wanted),
            _ => false,
        }
    }

    /// A loader that was found on another disk's ESP. None starts by itself
    /// for want of anything else.
    pub(crate) fn found_on_other_disk(&self) -> bool {
        matches!(self.kind, EntryKind::Chainload { .. })
            && self.bls_filename.is_none()
            && self.source_volume_index != 0
    }

    /// Whether the entry's file name says it has no tries left, so that it
    /// sorts last and `LoaderEntryPreferred` skips it, as with a `.conf` entry.
    pub(crate) fn uki_tries_exhausted(&self) -> bool {
        matches!(
            self.kind,
            EntryKind::Uki {
                tries_left: Some(0),
                ..
            }
        )
    }

    /// The path of a UKI entry whose file name still has tries to spend.
    pub(crate) fn uki_path_with_tries(&self) -> Option<&str> {
        match &self.kind {
            EntryKind::Uki {
                path,
                tries_left: Some(left),
                ..
            } if *left > 0 => Some(path),
            _ => None,
        }
    }

    /// Follow a boot-counting rename of the UKI file: every entry of that file
    /// (one per profile) takes the new path and the counter in the new name.
    pub(crate) fn follow_uki_rename(&mut self, old_path: &str, new_path: &str) {
        let EntryKind::Uki {
            path,
            tries_left,
            tries_done,
            conf,
            ..
        } = &mut self.kind
        else {
            return;
        };
        if path != old_path {
            return;
        }
        *path = String::from(new_path);
        // A `.conf` entry counts its own boots, on its own file name.
        if conf.is_some() {
            return;
        }
        let counter = crate::uki_entries_pure::path_counter(new_path);
        *tries_left = counter.map(|(left, _)| left);
        *tries_done = counter.map(|(_, done)| done);
    }

    /// The confirmation message this entry asks for before it boots.
    pub(crate) fn confirm_message(&self) -> Option<&str> {
        match &self.kind {
            EntryKind::Uki {
                profile: Some(profile),
                ..
            } => profile.confirm.as_deref(),
            EntryKind::Uki {
                conf: Some(conf), ..
            } => conf.confirm.as_deref(),
            _ => None,
        }
    }
}

/// Where the ISO9660 bytes for an [`EntryKind::Iso`] come from.
#[derive(Debug, Clone)]
pub(crate) enum IsoSource {
    /// An `.iso` file on the volume named by `BootEntry::source_volume_index`.
    /// Booted via `FileBlockSource` (Path A1 `loopback.cfg`, else A2 file form).
    File { iso_path: String },
    /// A physical optical drive — the `BlockIO` handle *is* the byte source.
    /// `handle` is an opaque firmware token (Copy, valid for the firmware's
    /// boot-services lifetime), not a firmware call, so it is layer-legal here.
    /// `label` is the ISO9660 PVD volume label, read once at discovery and used
    /// to render the Path-A2 direct-media command line (`CDLABEL=`/`archisolabel=`).
    Optical { handle: uefi::Handle, label: String },
}

/// Menu icon hint for a `BootEntry`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Icon {
    Windows,
    Linux,
    Efi,
    Tools,
}

/// Why an entry whose `extra` names an add-on doesn't start.
pub(crate) const ADDON_REFUSAL: &str = "Needs an add-on that can't be passed on";

/// Aggregate preflight result for a boot entry. Advisory only — preflight
/// never blocks boot; the result annotates the menu entry.
#[derive(Debug, Clone)]
pub(crate) struct PreflightResult {
    pub status: PreflightStatus,
    pub checks: Vec<CheckResult>,
}

impl PreflightResult {
    pub(crate) fn from_checks(checks: Vec<CheckResult>) -> Self {
        let status = if checks.iter().any(|c| c.severity == Severity::Error) {
            PreflightStatus::Error
        } else if checks.iter().any(|c| c.severity == Severity::Warning) {
            PreflightStatus::Warning
        } else {
            PreflightStatus::Ok
        };
        Self { status, checks }
    }

    /// The one line the menu shows for an entry whose add-on isn't loaded.
    pub(crate) fn addon_missing() -> Self {
        Self::from_checks(alloc::vec![CheckResult {
            severity: Severity::Error,
            message: String::from(ADDON_REFUSAL),
        }])
    }

    pub(crate) fn first_issue(&self) -> Option<&CheckResult> {
        self.checks.iter().find(|c| c.severity != Severity::Ok)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum PreflightStatus {
    Ok,
    Warning,
    Error,
}

#[derive(Debug, Clone)]
pub(crate) struct CheckResult {
    pub severity: Severity,
    pub message: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Severity {
    Ok,
    Warning,
    Error,
}
