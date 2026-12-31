//! Layer: 3 — Hand a UKI's stub what a `.conf` entry names with `extra`, and
//! record what lies beside the UKI for the stub to find by itself.
//!
//! Add-ons are offered through LoadFile2, one handle each. The stub loads them
//! with `LoadImage`, so firmware or shim verifies them, and measures what it
//! takes from them. Credentials and extensions reach it as an initrd, which it
//! passes on without measuring, so they're measured here.

use alloc::{format, string::String, vec::Vec};

use uefi::{
    proto::media::{fs::SimpleFileSystem, partition::PartitionInfo},
    Handle,
};

use crate::{
    fs::Volume,
    initrd::InitrdHandle,
    secure::SecureBootState,
    tpm::TpmContext,
    trust_log::{TrustEvent, TrustLog},
    uki_extras_pure::{
        self as pure, ExtraKind, ADDON_MISSING, STUB_ENTRY_ADDONS, STUB_ENTRY_RESOURCES,
        STUB_TOO_OLD,
    },
};

/// What systemd-boot takes of one `extra` data file.
const MAX_EXTRA_SIZE: usize = 1536 * 1024 * 1024;
const MAX_LISTED_NAMES: usize = 32;

/// The registered handles; dropping them takes them away again, for an image
/// that comes back.
#[derive(Default)]
pub(crate) struct EntryExtras {
    _handles: Vec<InitrdHandle>,
}

/// The handle with the firmware's own file system for `volume`, which is what
/// the stub reads. LamBoot mounts an XBOOTLDR partition with its own FAT
/// reader, so for that one it's found by the partition, and the firmware's
/// driver is connected to it first: It hasn't looked at a partition nothing
/// was loaded from.
pub(crate) fn firmware_volume(volume: &Volume) -> Option<Handle> {
    volume.fat_handle().or_else(|| {
        let partition = volume.partition_guid()?;
        let handle = uefi::boot::find_handles::<PartitionInfo>()
            .ok()?
            .into_iter()
            .find(|&handle| crate::fs::partition_guid_for(handle) == Some(partition))?;
        // An error here means it was connected already, or has no driver.
        let _ = uefi::boot::connect_controller(handle, &[], None, true);
        uefi::boot::find_handles::<SimpleFileSystem>()
            .ok()?
            .contains(&handle)
            .then_some(handle)
    })
}

/// Register the entry's `extra` files for the stub of `uki`. `Err` names why
/// an add-on can't reach it: Without it the entry would start with another
/// command line. A data file that can't be passed is left out, as
/// systemd-boot leaves it out.
pub(crate) fn attach(
    volume: &mut Volume,
    extra: &[String],
    uki: &[u8],
    tpm: &TpmContext,
    sb_state: SecureBootState,
    path: &str,
    trust_log: &mut TrustLog,
) -> Result<EntryExtras, &'static str> {
    let stub = crate::uki::section_bytes(uki, b".sdmagic").and_then(crate::uki::stub_version);
    let secure_boot = sb_state != SecureBootState::Disabled;
    let mut handles = Vec::new();
    let mut data: Vec<(ExtraKind, &str, Vec<u8>)> = Vec::new();
    let skipped = |file: &str, why: &str, trust_log: &mut TrustLog| {
        log::warn!("Extra file {file} is left out: {why}");
        trust_log.record(
            TrustEvent::new("uki_extra_skipped")
                .with_path(path)
                .with_note(&format!("file={file} reason={why}")),
        );
    };
    for file in extra {
        let Some(kind) = ExtraKind::of(file) else {
            skipped(file, "unrecognized_name", trust_log);
            continue;
        };
        if kind == ExtraKind::Addon {
            if stub.is_none_or(|version| version < STUB_ENTRY_ADDONS) {
                return Err(STUB_TOO_OLD);
            }
            let bytes = volume.read_str(file).map_err(|_| ADDON_MISSING)?;
            if let Some(why) = pure::addon_defect(&bytes, uki, secure_boot) {
                return Err(why);
            }
            let name = pure::file_name(file);
            let device_path = pure::addon_device_path(name).ok_or(ADDON_MISSING)?;
            handles.push(
                InitrdHandle::register_at(device_path, bytes, None)
                    .map_err(|_| "an add-on can't be offered to the stub")?,
            );
            trust_log.record(
                TrustEvent::new("uki_addon_offered")
                    .with_path(path)
                    .with_note(&format!("file={file} verification=left_to_stub")),
            );
        } else if stub.is_none_or(|version| version < STUB_ENTRY_RESOURCES) {
            skipped(file, "stub_older_than_261", trust_log);
        } else {
            match volume.read_str(file) {
                Ok(bytes) if !bytes.is_empty() && bytes.len() <= MAX_EXTRA_SIZE => {
                    data.push((kind, pure::file_name(file), bytes));
                }
                _ => skipped(file, "missing_empty_or_too_large", trust_log),
            }
        }
    }

    let files: Vec<_> = data
        .iter()
        .map(|(kind, name, bytes)| (*kind, *name, bytes.as_slice()))
        .collect();
    let mut initrd = Vec::new();
    for archive in pure::archives(&files) {
        let pcr = archive.kind.pcr();
        // Passing on what isn't measured would leave the PCR looking as if
        // nothing had been added.
        if !tpm.measures() {
        } else if tpm.measure_initrd(pcr, &archive.bytes, archive.kind.event()) {
            trust_log.record(
                TrustEvent::new("uki_extra_measured")
                    .with_path(path)
                    .with_note(&format!("pcr={pcr} what={}", archive.kind.event())),
            );
        } else {
            skipped(archive.kind.event(), "tpm_measurement_failed", trust_log);
            continue;
        }
        initrd.extend_from_slice(&archive.bytes);
    }
    if !initrd.is_empty() {
        match InitrdHandle::register(initrd, None) {
            Ok(handle) => handles.push(handle),
            Err(_) => skipped("initrd", "cannot_register", trust_log),
        }
    }
    Ok(EntryExtras { _handles: handles })
}

/// Record which files lie where the stub of `uki` looks. LamBoot neither
/// reads nor verifies them: The stub does. `device` is the volume's firmware
/// file system, without which the stub can't see files next to the UKI.
pub(crate) fn record_companions(
    volume: &mut Volume,
    uki: &str,
    device: Option<Handle>,
    trust_log: &mut TrustLog,
) {
    let mut directories = pure::own_directories(uki);
    directories.extend(
        [
            "\\loader\\addons",
            "\\loader\\credentials",
            "\\loader\\extensions",
        ]
        .map(String::from),
    );
    let mut found = Vec::new();
    for directory in directories {
        let Ok(names) = volume.read_dir_str(&directory) else {
            continue;
        };
        found.extend(
            names
                .iter()
                .filter(|name| pure::is_companion(name))
                .map(|name| format!("{directory}\\{name}")),
        );
    }
    if found.is_empty() {
        return;
    }
    let count = found.len();
    found.truncate(MAX_LISTED_NAMES);
    let left = if device.is_some() {
        "left_to=stub verification=by_stub_unseen"
    } else {
        "left_to=nobody reason=stub_cannot_read_this_volume"
    };
    log::info!(
        "{count} files beside the UKI ({left}): {}",
        found.join(", ")
    );
    trust_log.record(
        TrustEvent::new("uki_companions")
            .with_path(uki)
            .with_note(&format!("count={count} {left} files={}", found.join(","))),
    );
}
