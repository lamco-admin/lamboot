//! Layer: 3 (pure) — Parsers & Shared Types.
//!
//! The menu entries of one UKI: one per visible profile of a multi-profile
//! UKI, their titles, ids and aliases, and the name-based UUID that identifies
//! an entry without its file name. Pure so the host tests cover it; discovery
//! feeds it the metadata `uki.rs` read and turns the result into `BootEntry`s.

use alloc::{format, string::String, vec::Vec};
use core::{cmp::Ordering, fmt::Write};

use crate::{
    bls_parse::{split_boot_counter, version_compare},
    uki::{ProfileConditions, UkiMetadata, UkiProfile},
};

/// Namespace of the name-based UUIDs. Never change it: every entry id derived
/// from it would change too.
const NAMESPACE: [u8; 16] = [
    0x80, 0xb3, 0x79, 0x4f, 0x47, 0x38, 0x46, 0x75, 0x98, 0xf3, 0xb8, 0x85, 0x45, 0x69, 0x43, 0xbb,
];
const IDENTITY_TAG: &[u8] = b"lamboot-uki-entry-v1\0";
const MIN_SHORT_HEX: usize = 8;

/// The profile of a multi-profile UKI that an entry boots.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct UkiProfileEntry {
    /// The profile number: `@N ` leads the load options
    pub selector: u32,
    /// `ID=` in lower case, or the number when the ID is missing or repeated
    pub label: String,
    /// `CONFIRM=`: shown, and typed back, before the profile starts
    pub confirm: Option<String>,
    /// The entry the UKI's file name and old `uki-N` id stand for
    pub is_default: bool,
    /// The id's short form for the menu, such as `uki-1a2b3c4d`
    pub short_id: String,
}

/// A UKI that a `.conf` entry starts with its `uki` key.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct ConfUki {
    /// `profile`, when it isn't the first: `@N ` leads the load options
    pub selector: Option<u32>,
    /// The entry's own `options`, which replace the image's command line
    pub options: Option<String>,
    /// The profile's `CONFIRM=`
    pub confirm: Option<String>,
    /// Why the entry can't start
    pub broken: Option<String>,
    /// The entry's `extra` files
    pub extra: Vec<String>,
    /// Why an add-on among them can't reach the stub
    pub addon_problem: Option<&'static str>,
}

/// What a `.conf` entry with `uki` starts. `metadata` is `None` when the file
/// is missing or isn't a UKI. A profile the UKI doesn't have breaks the entry:
/// the stub would start something else than what was asked for.
pub(crate) fn conf_uki(
    profile: Option<u32>,
    options: &str,
    metadata: Option<&UkiMetadata>,
) -> ConfUki {
    let number = profile.unwrap_or(0);
    let count = metadata.map_or(0, |m| m.profile_count);
    let broken = if metadata.is_none() {
        Some(String::from("The UKI is missing or can't be read"))
    } else if number > 0 && number as usize >= count {
        Some(format!("The UKI has no profile {number}"))
    } else {
        None
    };
    // A UKI with one `.profile` doesn't have its `CONFIRM=` applied, as when
    // it is listed by itself.
    let confirm = metadata
        .filter(|m| m.profile_count >= 2)
        .and_then(|m| m.profiles.get(number as usize))
        .and_then(|p| p.confirm.clone());
    ConfUki {
        selector: (number > 0).then_some(number),
        options: (!options.is_empty()).then(|| String::from(options)),
        confirm,
        broken,
        extra: Vec::new(),
        addon_problem: None,
    }
}

/// The load options for a UKI: only what there is to say beyond the image
/// itself, as systemd-boot builds them. `line` is a command line LamBoot has of
/// its own (edited, or a `.conf` entry's `options`), and a profile past the
/// first is named by a leading `@N`. With `None` the stub takes its `.cmdline`
/// section and measures nothing into PCR 12.
pub(crate) fn uki_load_options(selector: Option<u32>, line: Option<&str>) -> Option<String> {
    let line = line.filter(|line| !line.is_empty());
    match (selector.filter(|&n| n > 0), line) {
        (Some(n), Some(line)) => Some(format!("@{n} {line}")),
        (Some(n), None) => Some(format!("@{n}")),
        (None, line) => line.map(String::from),
    }
}

/// What the host can answer about a profile's `CONDITION_*` keys. LamBoot
/// can't tell a network boot or a confidential VM, and a condition it can't
/// evaluate counts as satisfied, as an unparseable one does in systemd-boot.
#[derive(Debug, Clone, Copy)]
pub(crate) struct HostFacts {
    pub tpm_present: bool,
    pub secure_boot: bool,
}

#[derive(Debug, Clone)]
pub(crate) struct PlannedEntry {
    pub id: String,
    pub name: String,
    pub profile: Option<UkiProfileEntry>,
    pub aliases: Vec<String>,
    /// The hyphenated name-based UUID, absent when the file had no metadata
    pub uuid: Option<String>,
    /// Whether `id` is `uki-<uuid>` rather than the old `uki-<position>`
    pub(crate) id_is_uuid: bool,
    pub(crate) short_id: Option<String>,
    /// UAPI.1 boot counter from the file name, shared by every profile entry
    /// of the file: tries left and tries done
    pub tries_left: Option<u32>,
    pub tries_done: Option<u32>,
}

#[derive(Debug, Default)]
pub(crate) struct UkiPlan {
    pub entries: Vec<PlannedEntry>,
    pub notes: Vec<String>,
}

/// The entries one UKI gives the menu.
///
/// `position` is the UKI's place among the UKIs found, which the old
/// `uki-<position>` id counts. `stem` is the file name without `.efi`, as it
/// is on the volume, with its boot counter if it has one. The file-name
/// aliases come in both forms, with and without the counter, so a request
/// still finds the entry after a boot-counting rename. Ids and UUIDs never
/// read the file name.
pub(crate) fn plan_uki(
    stem: &str,
    position: usize,
    base_name: &str,
    metadata: Option<&UkiMetadata>,
    host: HostFacts,
) -> UkiPlan {
    let old_id = format!("uki-{position}");
    let (plain, counter) = split_uki_stem(stem);
    let file = FileNames {
        plain,
        counted: stem,
        counter,
    };
    let Some(meta) = metadata else {
        return UkiPlan {
            entries: alloc::vec![single_entry(old_id, base_name, &file, None)],
            notes: Vec::new(),
        };
    };

    if meta.profile_count < 2 {
        let lone = meta.profiles.first();
        let identity = lone.map_or(meta.base_identity.as_slice(), |p| p.identity.as_slice());
        let key = lone.and_then(|p| p.id.as_deref());
        let uuid = entry_uuid(&meta.table_identity, identity, key.map(IdKey::Text));
        return UkiPlan {
            entries: alloc::vec![single_entry(old_id, base_name, &file, Some(uuid))],
            notes: Vec::new(),
        };
    }

    let labels = profile_labels(&meta.profiles);
    let mut notes = Vec::new();
    let mut visible = Vec::new();
    for (index, profile) in meta.profiles.iter().enumerate() {
        if conditions_hold(profile.conditions, host) {
            visible.push(index);
        } else {
            notes.push(format!(
                "profile @{index} of {stem} hidden: a CONDITION_ key is not met"
            ));
        }
    }
    // A profile that asks for confirmation never becomes the default while
    // another could, so an unattended boot doesn't stop at the prompt.
    let default = visible
        .iter()
        .copied()
        .find(|&i| meta.profiles[i].confirm.is_none())
        .or_else(|| visible.first().copied());
    if let Some(first) = default {
        visible.retain(|&i| i != first);
        visible.insert(0, first);
    }

    let unique_ids = unique_ids(&meta.profiles);
    let entries = visible
        .iter()
        .enumerate()
        .map(|(rank, &index)| {
            let profile = &meta.profiles[index];
            let key = if unique_ids[index] {
                profile.id.as_deref().map(IdKey::Text)
            } else {
                None
            }
            .unwrap_or(IdKey::Index(index as u32));
            let uuid = entry_uuid(&meta.table_identity, &profile.identity, Some(key));
            let is_default = rank == 0;
            let label = labels[index].clone();
            let title = profile
                .title
                .clone()
                .or_else(|| profile.id.clone())
                .unwrap_or_else(|| format!("profile {index}"));
            let mut name = format!(
                "{}: {title}",
                profile.os_name.as_deref().unwrap_or(base_name)
            );
            if profile.confirm.is_some() {
                name.push_str(" [asks to confirm]");
            }
            let aliases = file.aliases(Some(&label), is_default);
            PlannedEntry {
                id: if is_default {
                    old_id.clone()
                } else {
                    format!("uki-{uuid}")
                },
                name,
                profile: Some(UkiProfileEntry {
                    selector: index as u32,
                    label,
                    confirm: profile.confirm.clone(),
                    is_default,
                    short_id: String::new(),
                }),
                aliases,
                uuid: Some(uuid),
                id_is_uuid: !is_default,
                short_id: None,
                tries_left: counter.map(|(left, _)| left),
                tries_done: counter.map(|(_, done)| done),
            }
        })
        .collect();
    UkiPlan { entries, notes }
}

fn single_entry(
    id: String,
    base_name: &str,
    file: &FileNames<'_>,
    uuid: Option<String>,
) -> PlannedEntry {
    PlannedEntry {
        id,
        name: String::from(base_name),
        profile: None,
        aliases: file.aliases(None, true),
        uuid,
        id_is_uuid: false,
        short_id: None,
        tries_left: file.counter.map(|(left, _)| left),
        tries_done: file.counter.map(|(_, done)| done),
    }
}

/// A UKI's file name without `.efi`, in the two forms that select it.
struct FileNames<'a> {
    /// Without the boot counter: what `LoaderEntries` publishes
    plain: &'a str,
    /// As on the volume
    counted: &'a str,
    counter: Option<(u32, u32)>,
}

impl FileNames<'_> {
    /// The file-name aliases of an entry: `<file>@<label>` for a profile and
    /// the bare file name for the entry that stands for the file, each with
    /// and without the counter, so a request written before a boot-counting
    /// rename still finds the entry.
    fn aliases(&self, label: Option<&str>, stands_for_file: bool) -> Vec<String> {
        let mut aliases = Vec::new();
        for form in [self.plain, self.counted] {
            if let Some(label) = label {
                aliases.push(format!("{form}@{label}"));
            }
            if stands_for_file {
                aliases.push(String::from(form));
                // Also the name `bootctl` uses, for the entry that stands for
                // the file when its first profile is hidden.
                aliases.push(format!("{form}.efi"));
            }
            if self.counter.is_none() {
                break;
            }
        }
        aliases
    }
}

/// Split a UKI's file name (without `.efi`) into its name and its UAPI.1
/// boot counter, `+<left>[-<done>]`. A name that is nothing but a counter has
/// no counter: the id would be empty.
pub(crate) fn split_uki_stem(stem: &str) -> (&str, Option<(u32, u32)>) {
    match split_boot_counter(stem) {
        (plain, Some(counter)) if !plain.is_empty() => (plain, Some(counter)),
        _ => (stem, None),
    }
}

fn split_file_name(path: &str) -> (&str, &str) {
    let name = path.rsplit(['\\', '/']).next().unwrap_or(path);
    match name
        .len()
        .checked_sub(4)
        .and_then(|cut| name.split_at_checked(cut))
    {
        Some((stem, ext)) if ext.eq_ignore_ascii_case(".efi") => (stem, ext),
        _ => (name, ""),
    }
}

/// The boot counter in a UKI path's file name, as tries left and tries done.
pub(crate) fn path_counter(path: &str) -> Option<(u32, u32)> {
    split_uki_stem(split_file_name(path).0).1
}

/// What the menu calls a UKI that has no `.osrel`: `Linux (<name>)`, the name
/// with `.efi` and the boot counter cut off, so the same file reads the same
/// through every boot-counting rename.
pub(crate) fn fallback_name(path: &str) -> String {
    let name = path.rsplit('\\').next().unwrap_or(path);
    let name = name.trim_end_matches(".efi");
    format!("Linux ({})", split_uki_stem(name).0)
}

/// The order the UKI files are numbered in, which the `uki-<position>` id
/// counts. The firmware lists a directory in the order its entries sit on the
/// disk, and a boot-counting rename moves the file's directory entry, so the
/// listing can't be the order. By name without the counter, a rename never
/// moves a file.
pub(crate) fn position_order(a_path: &str, b_path: &str) -> Ordering {
    let key = |path: &str| {
        let (stem, ext) = split_file_name(path);
        (
            split_uki_stem(stem).0.to_ascii_lowercase(),
            String::from(ext),
        )
    };
    key(a_path)
        .cmp(&key(b_path))
        .then_with(|| a_path.cmp(b_path))
}

/// Menu order of two UKI entries: a UKI with no tries left sorts after every
/// one that has some, as a `.conf` entry does in `bls_sort_compare`, and
/// otherwise the newer kernel version comes first.
pub(crate) fn menu_order(
    a_version: &str,
    a_tries_left: Option<u32>,
    b_version: &str,
    b_tries_left: Option<u32>,
) -> Ordering {
    let exhausted = |left: Option<u32>| left == Some(0);
    exhausted(a_tries_left)
        .cmp(&exhausted(b_tries_left))
        .then_with(|| version_compare(a_version, b_version).reverse())
}

/// Settle the ids of every UKI entry together: a second file with identical
/// bytes gets `-2`, `-3` after its UUID, and each entry gets the shortest
/// `uki-<hex>` form (8 hex digits or more) that no other entry shares. Then
/// the UUID, the `uki-<uuid>` form and the short form become aliases.
pub(crate) fn settle_ids(entries: &mut [PlannedEntry]) {
    let mut seen: Vec<String> = Vec::new();
    let mut suffixes: Vec<String> = Vec::with_capacity(entries.len());
    for entry in entries.iter() {
        let suffix = match &entry.uuid {
            Some(uuid) => {
                let copies = seen.iter().filter(|s| *s == uuid).count();
                seen.push(uuid.clone());
                if copies == 0 {
                    String::new()
                } else {
                    format!("-{}", copies + 1)
                }
            }
            None => String::new(),
        };
        suffixes.push(suffix);
    }

    let shorts_at = |digits: usize| -> Vec<Option<String>> {
        entries
            .iter()
            .zip(&suffixes)
            .map(|(entry, suffix)| {
                entry.uuid.as_ref().map(|uuid| {
                    let hex: String = uuid.chars().filter(|c| *c != '-').take(digits).collect();
                    format!("uki-{hex}{suffix}")
                })
            })
            .collect()
    };
    let mut digits = MIN_SHORT_HEX;
    let mut shorts = shorts_at(digits);
    while digits < 32 && has_repeats(&shorts) {
        digits += 1;
        shorts = shorts_at(digits);
    }

    for ((entry, suffix), short) in entries.iter_mut().zip(&suffixes).zip(shorts) {
        let Some(uuid) = entry.uuid.clone() else {
            continue;
        };
        let full = format!("uki-{uuid}{suffix}");
        if entry.id_is_uuid {
            entry.id.clone_from(&full);
        } else if suffix.is_empty() {
            entry.aliases.push(full);
        }
        if suffix.is_empty() {
            entry.aliases.push(uuid);
        }
        if let Some(short) = short {
            entry.aliases.push(short.clone());
            if let Some(profile) = entry.profile.as_mut() {
                profile.short_id.clone_from(&short);
            }
            entry.short_id = Some(short);
        }
    }
}

fn has_repeats(shorts: &[Option<String>]) -> bool {
    let mut present: Vec<&String> = shorts.iter().flatten().collect();
    present.sort();
    present.windows(2).any(|pair| pair[0] == pair[1])
}

fn conditions_hold(conditions: ProfileConditions, host: HostFacts) -> bool {
    let holds = |wanted: Option<bool>, actual: bool| wanted.is_none_or(|w| w == actual);
    holds(conditions.tpm, host.tpm_present) && holds(conditions.secure_boot, host.secure_boot)
}

/// The label each profile's alias uses: `ID=` in lower case when it's present
/// and nobody else has it, the profile number otherwise.
fn profile_labels(profiles: &[UkiProfile]) -> Vec<String> {
    let unique = unique_ids(profiles);
    let mut labels: Vec<String> = Vec::with_capacity(profiles.len());
    for (index, profile) in profiles.iter().enumerate() {
        let mut label = match profile.id.as_deref() {
            Some(id) if unique[index] => id.to_ascii_lowercase(),
            _ => format!("{index}"),
        };
        if labels.contains(&label) {
            label = format!("p{index}");
        }
        labels.push(label);
    }
    labels
}

/// For each profile, whether its `ID=` is present and used by no other profile
/// (compared without regard to case, as the labels are).
fn unique_ids(profiles: &[UkiProfile]) -> Vec<bool> {
    profiles
        .iter()
        .map(|profile| {
            let Some(id) = profile.id.as_deref() else {
                return false;
            };
            profiles
                .iter()
                .filter(|other| {
                    other
                        .id
                        .as_deref()
                        .is_some_and(|o| o.eq_ignore_ascii_case(id))
                })
                .count()
                == 1
        })
        .collect()
}

/// How a profile is told apart inside its UKI.
#[derive(Debug, Clone, Copy)]
pub(crate) enum IdKey<'a> {
    Text(&'a str),
    Index(u32),
}

/// The name-based (version 5) UUID of an entry: SHA-1 over the namespace and
/// the section table, the profile's `.profile`, `.osrel`, `.uname` and
/// `.cmdline`, and its `ID=` (or its number when that's missing or repeated).
/// The file name is never part of it.
pub(crate) fn entry_uuid(table: &[u8], identity: &[u8], key: Option<IdKey<'_>>) -> String {
    let mut name = Vec::with_capacity(IDENTITY_TAG.len() + table.len() + identity.len() + 80);
    name.extend_from_slice(&NAMESPACE);
    name.extend_from_slice(IDENTITY_TAG);
    name.extend_from_slice(&(table.len() as u32).to_le_bytes());
    name.extend_from_slice(table);
    name.extend_from_slice(&(identity.len() as u32).to_le_bytes());
    name.extend_from_slice(identity);
    match key {
        None => name.push(0),
        Some(IdKey::Text(id)) => {
            name.push(1);
            name.extend_from_slice(id.as_bytes());
        }
        Some(IdKey::Index(n)) => {
            name.push(2);
            name.extend_from_slice(&n.to_le_bytes());
        }
    }

    let digest = sha1(&name);
    let mut bytes = [0u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    bytes[6] = (bytes[6] & 0x0f) | 0x50;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    format_uuid(&bytes)
}

fn format_uuid(bytes: &[u8; 16]) -> String {
    let mut text = String::with_capacity(36);
    for (i, byte) in bytes.iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            text.push('-');
        }
        let _ = write!(text, "{byte:02x}");
    }
    text
}

/// SHA-1, only for version 5 UUIDs (RFC 9562 names it). Nothing here relies on
/// its collision resistance: it spreads names over 122 bits.
fn sha1(data: &[u8]) -> [u8; 20] {
    let mut state: [u32; 5] = [
        0x6745_2301,
        0xEFCD_AB89,
        0x98BA_DCFE,
        0x1032_5476,
        0xC3D2_E1F0,
    ];

    let mut padded = data.to_vec();
    padded.push(0x80);
    while padded.len() % 64 != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&((data.len() as u64) * 8).to_be_bytes());

    for block in padded.as_chunks::<64>().0 {
        let mut schedule = [0u32; 80];
        for (slot, word) in schedule.iter_mut().zip(block.as_chunks::<4>().0) {
            *slot = u32::from_be_bytes(*word);
        }
        for round in 16..80 {
            schedule[round] = (schedule[round - 3]
                ^ schedule[round - 8]
                ^ schedule[round - 14]
                ^ schedule[round - 16])
                .rotate_left(1);
        }

        let [mut va, mut vb, mut vc, mut vd, mut ve] = state;
        for (round, word) in schedule.iter().enumerate() {
            let (mix, constant) = match round {
                0..=19 => ((vb & vc) | (!vb & vd), 0x5A82_7999),
                20..=39 => (vb ^ vc ^ vd, 0x6ED9_EBA1),
                40..=59 => ((vb & vc) | (vb & vd) | (vc & vd), 0x8F1B_BCDC),
                _ => (vb ^ vc ^ vd, 0xCA62_C1D6),
            };
            let next = va
                .rotate_left(5)
                .wrapping_add(mix)
                .wrapping_add(ve)
                .wrapping_add(constant)
                .wrapping_add(*word);
            ve = vd;
            vd = vc;
            vc = vb.rotate_left(30);
            vb = va;
            va = next;
        }
        for (slot, value) in state.iter_mut().zip([va, vb, vc, vd, ve]) {
            *slot = slot.wrapping_add(value);
        }
    }

    let mut out = [0u8; 20];
    for (chunk, word) in out.as_chunks_mut::<4>().0.iter_mut().zip(state) {
        *chunk = word.to_be_bytes();
    }
    out
}
