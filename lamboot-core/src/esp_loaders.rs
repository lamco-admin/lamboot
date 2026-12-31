//! Layer: 7 — boot loaders on every ESP, and the XBOOTLDR partition beside
//! LamBoot's own.
//!
//! The decisions are in `other_esp_pure.rs`, where the host tests reach them.

use alloc::{
    format,
    string::{String, ToString},
    vec::Vec,
};

use uefi::{
    proto::{
        device_path::DevicePath,
        media::partition::{PartitionInfo, PartitionType},
    },
    Guid, Handle,
};

use crate::{
    boot_types::{BootEntry, EntryKind, Icon},
    discovery_pure::{same_esp_path, NATIVE_LOADER_FILES},
    fs::Volume,
    fs_types::{FileKind, PathBuf},
    other_esp_pure::{
        disk_and_partition, entry_id, find_loaders, is_esp, is_lamboot, told_apart,
        without_volume_serials, Dir, Fingerprint, Found, Loader, Place, TableType, MAX_DIRS,
        MAX_ENTRIES, MAX_VOLUMES, WINDOWS_DIR,
    },
    partitions::{ESP_PARTITION_TYPE, XBOOTLDR_PARTITION_TYPE},
    pe_loader_pure::sha256_of,
    policy::Policy,
};

/// Loaders are a few megabytes; a file far beyond that isn't read.
const MAX_LOADER_BYTES: u64 = 64 * 1024 * 1024;

fn device_path(handle: Handle) -> Option<Vec<u8>> {
    let path = uefi::boot::open_protocol_exclusive::<DevicePath>(handle).ok()?;
    Some(path.as_bytes().to_vec())
}

/// The partition table's type and, on GPT, the partition's name.
fn table_entry(handle: Handle) -> (TableType, Option<String>) {
    let Ok(info) = uefi::boot::open_protocol_exclusive::<PartitionInfo>(handle) else {
        return (TableType::None, None);
    };
    // Copied out of the packed structs, so nothing borrows an unaligned field.
    let partition_type = info.partition_type;
    if partition_type == PartitionType::GPT {
        let Some(entry) = info.gpt_partition_entry() else {
            return (TableType::None, None);
        };
        let type_guid: Guid = { entry.partition_type_guid }.0;
        let name = { entry.partition_name };
        let name: Vec<u16> = name
            .iter()
            .map(|c| u16::from(*c))
            .take_while(|c| *c != 0)
            .collect();
        let table = if type_guid == ESP_PARTITION_TYPE {
            TableType::GptEsp
        } else if type_guid == XBOOTLDR_PARTITION_TYPE {
            TableType::GptXbootldr
        } else {
            TableType::GptOther
        };
        return (table, Some(String::from_utf16_lossy(&name)));
    }
    match info.mbr_partition_record() {
        Some(record) if partition_type == PartitionType::MBR => {
            (TableType::Mbr({ record.os_type }.0), None)
        }
        _ => (TableType::None, None),
    }
}

/// The volumes on XBOOTLDR partitions of the disk LamBoot's ESP is on, which
/// the Boot Loader Specification reads together with the ESP.
pub(crate) fn xbootldr_volumes(volumes: &[Volume]) -> Vec<usize> {
    let Some(own) = volumes
        .first()
        .and_then(Volume::fat_handle)
        .and_then(device_path)
    else {
        return Vec::new();
    };
    let Some((disk, _)) = disk_and_partition(&own) else {
        return Vec::new();
    };
    let Ok(handles) = uefi::boot::find_handles::<PartitionInfo>() else {
        return Vec::new();
    };
    handles
        .into_iter()
        .filter(|handle| {
            device_path(*handle)
                .is_some_and(|p| disk_and_partition(&p).is_some_and(|d| d.0 == disk))
                && table_entry(*handle).0 == TableType::GptXbootldr
        })
        .filter_map(crate::fs::partition_guid_for)
        // The first volume of the partition: The firmware's, which can be
        // written for boot counting, comes before LamBoot's read-only one.
        .filter_map(|guid| {
            volumes
                .iter()
                .position(|v| v.identity().partition_guid == Some(guid))
        })
        .collect()
}

/// An ESP with what tells it from the others.
struct Esp {
    volume: usize,
    path: Vec<u8>,
    name: Option<String>,
}

/// The ESPs other than LamBoot's own, in device path order, which stays the
/// same from one boot to the next. A volume that can't be opened, as with a
/// drive without a medium, never becomes one (`fs::enumerate_volumes`).
fn other_esps(volumes: &mut [Volume]) -> Vec<Esp> {
    let own_handle = volumes.first().and_then(Volume::fat_handle);
    let own_guid = volumes.first().and_then(|v| v.identity().partition_guid);
    let mut seen: Vec<Guid> = own_guid.into_iter().collect();
    let mut esps = Vec::new();
    for (index, volume) in volumes.iter_mut().enumerate().skip(1) {
        let Some(handle) = volume.fat_handle() else {
            continue;
        };
        if Some(handle) == own_handle {
            continue;
        }
        let guid = volume.identity().partition_guid;
        if guid.is_some_and(|g| seen.contains(&g)) {
            continue;
        }
        let (table, name) = table_entry(handle);
        if !is_esp(table, volume.read_dir_str("\\EFI").is_ok()) {
            continue;
        }
        let Some(path) = device_path(handle) else {
            continue;
        };
        seen.extend(guid);
        esps.push(Esp {
            volume: index,
            path,
            name,
        });
    }
    esps.sort_by(|a, b| a.path.cmp(&b.path));
    esps.truncate(MAX_VOLUMES);
    esps
}

fn listing(volume: &mut Volume, dir: &str) -> Vec<(String, bool, u64)> {
    let Ok(path) = PathBuf::from_str(dir) else {
        return Vec::new();
    };
    let Ok(entries) = volume.read_dir(path.as_path()) else {
        return Vec::new();
    };
    entries
        .into_iter()
        .map(|e| {
            let directory = matches!(e.kind, FileKind::Directory);
            (e.name, directory, e.size)
        })
        .collect()
}

fn efi_dirs(volume: &mut Volume) -> Vec<Dir> {
    let Ok(mut names) = volume.read_dir_str("\\EFI") else {
        return Vec::new();
    };
    names.sort_by_key(|n| n.to_ascii_lowercase());
    names
        .into_iter()
        .filter(|n| n != "." && n != "..")
        .take(MAX_DIRS)
        .chain(core::iter::once(String::from(WINDOWS_DIR)))
        .map(|name| {
            let files = listing(volume, &format!("/EFI/{}", name.replace('\\', "/")))
                .into_iter()
                .filter(|(_, directory, size)| !directory && *size <= MAX_LOADER_BYTES)
                .map(|(file, ..)| file)
                .collect();
            Dir { name, files }
        })
        .collect()
}

/// What `found` is on `volume`; `None` for a loader that's gone or unreadable,
/// or is a LamBoot.
fn fingerprint(volume: &mut Volume, found: &Found) -> Option<Fingerprint> {
    let image = volume.read_str(&found.image).ok()?;
    if is_lamboot(&image)
        || (found.start != found.image && is_lamboot(&volume.read_str(&found.start).ok()?))
    {
        return None;
    }
    let mut config = Vec::new();
    for path in &found.config {
        if let Ok(bytes) = volume.read_str(path) {
            config.extend_from_slice(path.to_ascii_lowercase().as_bytes());
            config.extend(without_volume_serials(&bytes));
        }
    }
    if found.loader == Loader::SystemdBoot {
        // Its menu is mostly files it finds, so their names are part of it.
        for dir in ["/loader/entries", "/EFI/Linux"] {
            let mut names: Vec<String> = listing(volume, dir).into_iter().map(|e| e.0).collect();
            names.sort_unstable();
            config.extend(names.join("\n").into_bytes());
        }
    }
    Some(Fingerprint::new(
        &found.start,
        sha256_of(&without_volume_serials(&image)),
        sha256_of(&config),
    ))
}

fn entry(found: &Found, volume: usize, tag: &'static str) -> BootEntry {
    BootEntry {
        id: found.loader.id(),
        name: found.loader.title(),
        listed: String::new(),
        needs_addon: false,
        kind: EntryKind::Chainload {
            path: found.start.clone(),
        },
        icon: if found.loader == Loader::Windows {
            Icon::Windows
        } else {
            Icon::Efi
        },
        kernel: None,
        bls_filename: None,
        preflight: None,
        source_volume_index: volume,
        source_backend_tag: tag,
    }
}

fn starts(entry: &BootEntry, file: &str) -> bool {
    matches!(&entry.kind, EntryKind::Chainload { path } if same_esp_path(path, file))
}

/// Add the loaders of LamBoot's ESP that the other scanners don't list, then
/// those of every other ESP, last in the menu.
pub(crate) fn add_loaders(
    entries: &mut Vec<BootEntry>,
    volumes: &mut [Volume],
    policy: &Policy,
    secure_boot: bool,
) {
    let others = if policy.other_disks {
        other_esps(volumes)
    } else {
        Vec::new()
    };
    let Some(esp) = volumes.first_mut() else {
        return;
    };

    // systemd-boot beside LamBoot reads the entries already listed.
    let own_kernels = entries.iter().any(|e| {
        e.source_volume_index == 0
            && matches!(
                e.kind,
                EntryKind::Uki { .. } | EntryKind::LinuxLegacy { .. }
            )
    });
    let dirs = efi_dirs(esp);
    let mut seen = Vec::new();
    for found in find_loaders(NATIVE_LOADER_FILES, &dirs, secure_boot) {
        let Some(print) = fingerprint(esp, &found) else {
            continue;
        };
        seen.push(print);
        let offered = match found.loader {
            Loader::Limine => true,
            Loader::SystemdBoot => !own_kernels,
            _ => false,
        };
        if offered
            && policy.allowed(&found.start)
            && !entries.iter().any(|e| starts(e, &found.start))
        {
            log::info!("Found {} at {}", found.loader.title(), found.start);
            entries.push(entry(&found, 0, esp.backend_tag()));
        }
    }

    let mut new: Vec<(String, BootEntry)> = Vec::new();
    for other in &others {
        let volume = &mut volumes[other.volume];
        let dirs = efi_dirs(volume);
        for found in find_loaders(NATIVE_LOADER_FILES, &dirs, secure_boot) {
            if new.len() == MAX_ENTRIES
                || !policy.allowed(&found.start)
                || !policy.allowed(&found.image)
            {
                continue;
            }
            let Some(print) = fingerprint(volume, &found) else {
                continue;
            };
            // A fallback is a copy of a loader, under whatever name.
            let listed_already = seen.contains(&print)
                || (found.loader == Loader::Fallback
                    && seen.iter().any(|s| s.image == print.image));
            if listed_already {
                log::info!(
                    "{} on {} is the same as one listed already",
                    found.loader.title(),
                    volume.identity().describe()
                );
                continue;
            }
            seen.push(print);
            log::info!(
                "Found {} on {}",
                found.loader.title(),
                volume.identity().describe()
            );
            new.push((
                found.loader.id(),
                entry(&found, other.volume, volume.backend_tag()),
            ));
        }
    }
    name_and_add(entries, volumes, &others, new);
}

/// Where each volume is, for names and ids. Disks count from LamBoot's own.
fn places(volumes: &[Volume], others: &[Esp]) -> Vec<(usize, Option<String>, usize, u32)> {
    let own = volumes.first().and_then(Volume::fat_handle);
    let own_path = own.and_then(device_path).unwrap_or_default();
    let own_name = own.and_then(|h| table_entry(h).1);
    let all = core::iter::once((0, own_path.as_slice(), own_name)).chain(
        others
            .iter()
            .map(|e| (e.volume, &e.path[..], e.name.clone())),
    );
    let mut disks: Vec<Vec<u8>> = Vec::new();
    all.map(|(volume, path, name)| {
        let (disk, partition) = disk_and_partition(path).unwrap_or((path, 0));
        let number = disks.iter().position(|d| d == disk).unwrap_or_else(|| {
            disks.push(disk.to_vec());
            disks.len() - 1
        });
        (volume, name, number + 1, partition)
    })
    .collect()
}

/// Settle the ids of the entries from other disks, and the names of those and
/// of the loaders they'd be taken for.
fn name_and_add(
    entries: &mut Vec<BootEntry>,
    volumes: &[Volume],
    others: &[Esp],
    new: Vec<(String, BootEntry)>,
) {
    if new.is_empty() {
        return;
    }
    let places = places(volumes, others);
    let place = |volume: usize| {
        let found = places.iter().find(|p| p.0 == volume);
        Place {
            partition_name: found.and_then(|p| p.1.as_deref()),
            filesystem_label: volumes
                .get(volume)
                .and_then(|v| v.identity().label.as_deref()),
            disk: found.map_or(1, |p| p.2),
            partition: found.map_or(0, |p| p.3),
        }
    };
    let first_new = entries.len();
    let plain: Vec<String> = new.iter().map(|(id, _)| id.clone()).collect();
    for (id, mut entry) in new {
        let at = place(entry.source_volume_index);
        let suffix = volumes[entry.source_volume_index]
            .identity()
            .partition_guid
            .map_or_else(
                || format!("disk{}p{}", at.disk, at.partition),
                |guid| guid.to_string().chars().take(8).collect(),
            );
        let wanted_by = plain.iter().filter(|p| **p == id).count();
        let taken = entries[..first_new].iter().any(|e| e.id == id);
        entry.id = entry_id(&id, wanted_by, taken, &suffix);
        entries.push(entry);
    }

    let loaders: Vec<usize> = (0..entries.len())
        .filter(|&i| {
            matches!(entries[i].kind, EntryKind::Chainload { .. })
                && entries[i].icon != Icon::Tools
                && entries[i].bls_filename.is_none()
        })
        .collect();
    let at: Vec<Place<'_>> = loaders
        .iter()
        .map(|&i| place(entries[i].source_volume_index))
        .collect();
    let titles: Vec<(&str, &Place<'_>)> = loaders
        .iter()
        .zip(&at)
        .map(|(&i, place)| (entries[i].name.as_str(), place))
        .collect();
    let names = told_apart(&titles);
    for (i, name) in loaders.into_iter().zip(names) {
        entries[i].name = name;
    }
}
