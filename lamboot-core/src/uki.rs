//! Layer: 3 — Parsers & Shared Types.
//!
//! UKI (Unified Kernel Image) PE section parser.
//!
//! Parses PE/COFF sections from UKI .efi files to extract display metadata:
//!   - `.osrel` — OS identification (os-release key=value format)
//!   - `.cmdline` — Embedded kernel command line
//!   - `.uname` — Kernel version string
//!   - `.profile` — `ID=`, `TITLE=`, `CONFIRM=` and the `CONDITION_*` keys of
//!     each profile of a multi-profile UKI
//!
//! Everything here is read before the file's signature is checked, so it is
//! untrusted text for display and ordering. Nothing in a UKI is applied from
//! here: addons, devicetrees, splash images and profile selection belong to the
//! UKI's own stub.
//!
//! No external crate dependency. No unsafe code.

use alloc::{format, string::String, vec::Vec};

/// Section names as 8-byte null-padded arrays for comparison
const SECTION_OSREL: [u8; 8] = *b".osrel\0\0";
const SECTION_CMDLINE: [u8; 8] = *b".cmdline";
const SECTION_UNAME: [u8; 8] = *b".uname\0\0";
const SECTION_PROFILE: [u8; 8] = *b".profile";

const SECTION_ENTRY_SIZE: usize = 40;
const FIRST_HEADER_READ: usize = 4096;
// A UKI with many `.dtbauto` or profile sections has a section table longer
// than the first read. 64 KiB holds about 1600 entries, far more than any real
// image, and bounds what a crafted `NumberOfSections` can make us read.
const MAX_HEADER_READ: usize = 65536;
// `.linux` and `.initrd` are megabytes. A metadata section is not.
const MAX_METADATA_SECTION: usize = 65536;
const MAX_PROFILE_SECTION: usize = 4096;
// Bounds the reads a crafted table of `.profile` sections can cost at boot.
const MAX_LISTED_PROFILES: usize = 32;
const MAX_LABEL_CHARS: usize = 64;
// A `CONFIRM=` message is shown in full on a prompt, so it gets more room than a title.
const MAX_CONFIRM_CHARS: usize = 240;
// What one UKI may cost in small-section reads, however many profiles it
// lists. Sections shared between profiles are read once.
const MAX_TOTAL_METADATA_READ: usize = 1 << 20;

/// The `CONDITION_*` keys of a `.profile`. A key that's absent or whose value
/// isn't a boolean is `None`: systemd-boot counts that as satisfied.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct ProfileConditions {
    pub tpm: Option<bool>,
    pub secure_boot: Option<bool>,
    pub netboot: Option<bool>,
    pub coco: Option<bool>,
}

/// One `.profile` section of a multi-profile UKI. Index in
/// `UkiMetadata::profiles` is the profile number the stub selects with `@N`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct UkiProfile {
    /// `ID=`, 7-bit printable ASCII
    pub id: Option<String>,
    /// `TITLE=`, control characters removed
    pub title: Option<String>,
    /// Display name from the `.osrel` this profile brings, when it differs
    /// from the UKI's: a snapshot's profile carries the snapshot's own name.
    pub os_name: Option<String>,
    /// `CONFIRM=`: the message to show before this profile starts
    pub confirm: Option<String>,
    pub conditions: ProfileConditions,
    /// The bytes this profile contributes to its entry's identity: its
    /// `.profile`, and the `.osrel`, `.uname` and `.cmdline` it resolves to.
    pub identity: Vec<u8>,
}

/// Metadata extracted from a UKI PE binary
#[derive(Debug, Clone)]
pub(crate) struct UkiMetadata {
    /// Display name from .osrel PRETTY_NAME
    pub os_name: Option<String>,
    /// Version from .osrel VERSION_ID (available for host-side report consumption)
    #[expect(
        dead_code,
        reason = "included in boot report via BootContext; PRETTY_NAME covers display"
    )]
    pub os_version: Option<String>,
    /// `ID=` from .osrel
    pub os_id: Option<String>,
    /// Kernel version from .uname
    pub kernel_version: Option<String>,
    /// Embedded command line from .cmdline, as profile @0 resolves it
    pub cmdline: Option<String>,
    /// The first `MAX_LISTED_PROFILES` `.profile` sections, in table order
    pub profiles: Vec<UkiProfile>,
    /// Every `.profile` section in the table, including those past the cap
    pub profile_count: usize,
    /// Name, size and file offset of every section: the part of an entry's
    /// identity that no single profile owns.
    pub table_identity: Vec<u8>,
    /// What a UKI without `.profile` sections contributes to its identity
    /// (the same fields as `UkiProfile::identity`, from the base sections).
    pub base_identity: Vec<u8>,
    /// The systemd-stub major version, from `.sdmagic`
    pub stub_version: Option<u32>,
    /// Machine type from COFF header (0x8664 = x86_64, 0xAA64 = aarch64)
    #[expect(
        dead_code,
        reason = "UEFI firmware rejects wrong-arch binaries at LoadImage; kept for future diagnostics"
    )]
    pub machine: u16,
}

impl UkiMetadata {
    /// One-line list of the profiles for the boot log, e.g. `@0 regular, @1 factory-reset`.
    pub(crate) fn profile_summary(&self) -> String {
        let mut parts: Vec<String> = self
            .profiles
            .iter()
            .enumerate()
            .map(|(index, profile)| {
                let label = profile
                    .id
                    .as_deref()
                    .or(profile.title.as_deref())
                    .unwrap_or("(unnamed)");
                format!("@{index} {label}")
            })
            .collect();
        if self.profile_count > self.profiles.len() {
            parts.push(format!(
                "and {} more",
                self.profile_count - self.profiles.len()
            ));
        }
        parts.join(", ")
    }
}

/// Location of a PE section within a file
struct SectionLoc {
    name: [u8; 8],
    offset: u64,
    size: usize,
}

/// Where the section table sits in the file, from the DOS and COFF headers.
struct SectionTable {
    machine: u16,
    offset: usize,
    count: usize,
}

impl SectionTable {
    fn end(&self) -> usize {
        self.offset
            .saturating_add(self.count.saturating_mul(SECTION_ENTRY_SIZE))
    }
}

/// Validate the DOS and PE headers and locate the section table. The table
/// itself may lie past the end of `header`; the caller decides whether to read more.
fn locate_section_table(header: &[u8]) -> Option<SectionTable> {
    if header.len() < 64 || header[0..2] != [0x4D, 0x5A] {
        return None;
    }

    let pe_offset = read_u32_le(header, 0x3C) as usize;
    // saturating_add so an attacker-supplied pe_offset near usize::MAX can
    // never wrap the bound check (the subsequent reads are then in range).
    if pe_offset.saturating_add(24) > header.len() {
        return None;
    }
    if header[pe_offset..pe_offset + 4] != [0x50, 0x45, 0x00, 0x00] {
        return None;
    }

    let coff_offset = pe_offset + 4;
    let opt_header_size = read_u16_le(header, coff_offset + 16) as usize;
    Some(SectionTable {
        machine: read_u16_le(header, coff_offset),
        offset: coff_offset + 20 + opt_header_size,
        count: read_u16_le(header, coff_offset + 2) as usize,
    })
}

/// Parse PE headers from a buffer to find section locations.
/// Returns (machine_type, section_locations) or None if not a valid PE or the
/// whole section table isn't in the buffer.
fn parse_pe_section_table(header: &[u8]) -> Option<(u16, Vec<SectionLoc>)> {
    let table = locate_section_table(header)?;
    if table.end() > header.len() {
        return None;
    }

    let mut sections = Vec::with_capacity(table.count);
    for i in 0..table.count {
        let entry = table.offset + (i * SECTION_ENTRY_SIZE);
        let mut name = [0u8; 8];
        name.copy_from_slice(&header[entry..entry + 8]);
        let raw_size = read_u32_le(header, entry + 16) as usize;
        let raw_offset = read_u32_le(header, entry + 20) as u64;
        sections.push(SectionLoc {
            name,
            offset: raw_offset,
            size: raw_size,
        });
    }

    Some((table.machine, sections))
}

/// A UKI's section table split at its `.profile` sections.
///
/// Sections before the first `.profile` are the base profile. Each `.profile`
/// opens the next profile, and its segment starts with that `.profile` section.
struct ProfileLayout<'a> {
    base: &'a [SectionLoc],
    profiles: Vec<&'a [SectionLoc]>,
}

impl<'a> ProfileLayout<'a> {
    fn split(sections: &'a [SectionLoc]) -> Self {
        let is_profile = |sec: &SectionLoc| section_name_eq(&sec.name, SECTION_PROFILE);
        let Some(first) = sections.iter().position(is_profile) else {
            return Self {
                base: sections,
                profiles: Vec::new(),
            };
        };

        let mut profiles = Vec::new();
        let mut start = first;
        for (index, sec) in sections.iter().enumerate().skip(first + 1) {
            if is_profile(sec) {
                profiles.push(&sections[start..index]);
                start = index;
            }
        }
        profiles.push(&sections[start..]);

        Self {
            base: &sections[..first],
            profiles,
        }
    }

    /// The section the stub uses for profile `index`. A UKI without `.profile`
    /// sections is profile @0 with only the base sections. Within a segment the
    /// first section of a name wins, and a profile overrides the base.
    fn section_for_profile(&self, index: usize, name: [u8; 8]) -> Option<&'a SectionLoc> {
        let first_named =
            |segment: &'a [SectionLoc]| segment.iter().find(|sec| section_name_eq(&sec.name, name));
        self.profiles
            .get(index)
            .copied()
            .and_then(first_named)
            .or_else(|| first_named(self.base))
    }
}

/// Reads the small sections of one UKI through `read(offset, size)`, which is
/// a file on the ESP at discovery and the verified bytes at boot. A section
/// shared by several profiles is read once, and the reads stop at a budget.
struct SectionReader<'a> {
    read: &'a mut dyn FnMut(u64, usize) -> Option<Vec<u8>>,
    seen: Vec<(u64, usize, Option<Vec<u8>>)>,
    budget: usize,
}

impl<'a> SectionReader<'a> {
    fn new(read: &'a mut dyn FnMut(u64, usize) -> Option<Vec<u8>>) -> Self {
        Self {
            read,
            seen: Vec::new(),
            budget: MAX_TOTAL_METADATA_READ,
        }
    }

    fn get(&mut self, sec: Option<&SectionLoc>, max_size: usize) -> Option<Vec<u8>> {
        let sec = sec.filter(|sec| sec.size <= max_size)?;
        if let Some((_, _, data)) = self
            .seen
            .iter()
            .find(|(offset, size, _)| *offset == sec.offset && *size == sec.size)
        {
            return data.clone();
        }
        let data = if sec.size <= self.budget {
            self.budget -= sec.size;
            (self.read)(sec.offset, sec.size)
        } else {
            None
        };
        self.seen.push((sec.offset, sec.size, data.clone()));
        data
    }
}

/// The sections of one profile that LamBoot reads, as the stub resolves them.
struct ProfileSections {
    profile: Option<Vec<u8>>,
    osrel: Option<Vec<u8>>,
    uname: Option<Vec<u8>>,
    cmdline: Option<Vec<u8>>,
}

impl ProfileSections {
    fn read(reader: &mut SectionReader<'_>, layout: &ProfileLayout<'_>, index: usize) -> Self {
        let mut resolved = |name| {
            let sec = layout.section_for_profile(index, name);
            reader.get(sec, MAX_METADATA_SECTION)
        };
        let osrel = resolved(SECTION_OSREL);
        let cmdline = resolved(SECTION_CMDLINE);
        let uname = resolved(SECTION_UNAME);
        let profile = layout
            .profiles
            .get(index)
            .and_then(|segment| segment.first())
            .and_then(|sec| reader.get(Some(sec), MAX_PROFILE_SECTION));
        Self {
            profile,
            osrel,
            uname,
            cmdline,
        }
    }

    fn identity(&self) -> Vec<u8> {
        let mut bytes = Vec::new();
        for field in [&self.profile, &self.osrel, &self.uname, &self.cmdline] {
            match field {
                Some(data) => {
                    bytes.extend_from_slice(&(data.len() as u32).to_le_bytes());
                    bytes.extend_from_slice(data);
                }
                None => bytes.extend_from_slice(&u32::MAX.to_le_bytes()),
            }
        }
        bytes
    }
}

fn table_identity(machine: u16, sections: &[SectionLoc]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(6 + sections.len() * 16);
    bytes.extend_from_slice(&machine.to_le_bytes());
    bytes.extend_from_slice(&(sections.len() as u32).to_le_bytes());
    for sec in sections {
        bytes.extend_from_slice(&sec.name);
        bytes.extend_from_slice(&(sec.size as u32).to_le_bytes());
        bytes.extend_from_slice(&(sec.offset as u32).to_le_bytes());
    }
    bytes
}

/// Read UKI metadata from a file using targeted seeks.
/// Reads only the PE headers (usually 4KB) and the few small sections that
/// apply to each profile, avoiding loading the entire UKI binary (which can be
/// 60-100MB).
pub(crate) fn read_uki_metadata(esp: &mut crate::fs::Volume, path: &str) -> Option<UkiMetadata> {
    // Pass 1: read PE headers (4KB is enough for DOS + PE + a typical section table)
    let mut header = esp.read_at_str(path, 0, FIRST_HEADER_READ).ok()?;
    let table_end = locate_section_table(&header)?.end();
    if table_end > header.len() && header.len() == FIRST_HEADER_READ && table_end <= MAX_HEADER_READ
    {
        header = esp.read_at_str(path, 0, table_end).ok()?;
    }
    let (machine, sections) = parse_pe_section_table(&header)?;

    // Pass 2: only the sections the stub would use for each profile
    let mut read = |offset, size| esp.read_at_str(path, offset, size).ok();
    Some(metadata_from_sections(
        machine,
        &sections,
        &mut SectionReader::new(&mut read),
    ))
}

/// The bytes of a PE image's first section called `name`, at most eight
/// bytes long.
pub(crate) fn section_bytes<'a>(image: &'a [u8], name: &[u8]) -> Option<&'a [u8]> {
    let header = &image[..image.len().min(MAX_HEADER_READ)];
    let (_, sections) = parse_pe_section_table(header)?;
    let mut wanted = [0u8; 8];
    wanted.get_mut(..name.len())?.copy_from_slice(name);
    let section = sections
        .iter()
        .find(|section| section_name_eq(&section.name, wanted))?;
    let start = usize::try_from(section.offset).ok()?;
    image.get(start..start.checked_add(section.size)?)
}

/// The systemd major version in a stub's `.sdmagic` section, which reads
/// `#### LoaderInfo: systemd-stub 263.1-2 ####`.
pub(crate) fn stub_version(sdmagic: &[u8]) -> Option<u32> {
    let text = core::str::from_utf8(sdmagic).ok()?;
    let (_, after) = text.split_once("LoaderInfo: systemd-stub ")?;
    let digits: String = after.chars().take_while(char::is_ascii_digit).collect();
    digits.parse().ok()
}

/// Whether `image` carries a kernel in a `.linux` section.
pub(crate) fn is_uki(image: &[u8]) -> bool {
    parse_pe_section_table(image).is_some_and(|(_, sections)| {
        sections
            .iter()
            .any(|section| section_name_eq(&section.name, *b".linux\0\0"))
    })
}

/// The `.cmdline` that the profile `selector` of `image` resolves to, which is
/// what its stub uses when nothing is passed to it. Empty when the image has
/// none. The editor opens on this line.
pub(crate) fn embedded_cmdline(image: &[u8], selector: Option<u32>) -> String {
    let header = &image[..image.len().min(MAX_HEADER_READ)];
    let Some((_, sections)) = parse_pe_section_table(header) else {
        return String::new();
    };
    let mut read = |offset: u64, size: usize| {
        let start = usize::try_from(offset).ok()?;
        let end = start.checked_add(size)?;
        image.get(start..end).map(<[u8]>::to_vec)
    };
    let mut reader = SectionReader::new(&mut read);
    let layout = ProfileLayout::split(&sections);
    let index = selector.map_or(0, |n| n as usize);
    layout
        .section_for_profile(index, SECTION_CMDLINE)
        .and_then(|sec| reader.get(Some(sec), MAX_METADATA_SECTION))
        .and_then(|data| cmdline_text(&data))
        .unwrap_or_default()
}

fn cmdline_text(data: &[u8]) -> Option<String> {
    core::str::from_utf8(data)
        .ok()
        .map(|s| String::from(s.trim_end_matches('\0').trim()))
}

fn metadata_from_sections(
    machine: u16,
    sections: &[SectionLoc],
    reader: &mut SectionReader<'_>,
) -> UkiMetadata {
    let layout = ProfileLayout::split(sections);
    let default = ProfileSections::read(reader, &layout, 0);
    let mut metadata = build_metadata(
        machine,
        default.osrel.as_deref(),
        default.cmdline.as_deref(),
        default.uname.as_deref(),
    );
    metadata.table_identity = table_identity(machine, sections);
    metadata.stub_version = sections
        .iter()
        .find(|section| section_name_eq(&section.name, *b".sdmagic"))
        .and_then(|section| reader.get(Some(section), MAX_PROFILE_SECTION))
        .and_then(|data| stub_version(&data));
    metadata.profile_count = layout.profiles.len();
    if layout.profiles.is_empty() {
        metadata.base_identity = default.identity();
        return metadata;
    }

    metadata.profiles = (0..layout.profiles.len().min(MAX_LISTED_PROFILES))
        .map(|index| {
            let resolved = ProfileSections::read(reader, &layout, index);
            let mut profile = parse_profile(resolved.profile.as_deref());
            profile.os_name = resolved
                .osrel
                .as_deref()
                .map(parse_os_release)
                .and_then(|info| info.display_name())
                .and_then(|name| display_label(&name, MAX_LABEL_CHARS))
                .filter(|name| metadata.os_name.as_ref() != Some(name));
            profile.identity = resolved.identity();
            profile
        })
        .collect();
    metadata
}

/// Assemble UkiMetadata from raw section data
fn build_metadata(
    machine: u16,
    osrel_data: Option<&[u8]>,
    cmdline_data: Option<&[u8]>,
    uname_data: Option<&[u8]>,
) -> UkiMetadata {
    let info = osrel_data.map(parse_os_release);
    let os_name = info.as_ref().and_then(OsReleaseInfo::display_name);
    let os_version = info.as_ref().and_then(OsReleaseInfo::display_version);
    let os_id = info.and_then(|info| info.id);

    let cmdline = cmdline_data.and_then(cmdline_text);

    let kernel_version = uname_data
        .and_then(|d| core::str::from_utf8(d).ok())
        .map(|s| String::from(s.trim_end_matches('\0').trim()));

    UkiMetadata {
        os_name,
        os_version,
        os_id,
        kernel_version,
        cmdline,
        profiles: Vec::new(),
        profile_count: 0,
        table_identity: Vec::new(),
        base_identity: Vec::new(),
        stub_version: None,
        machine,
    }
}

/// Read `ID=`, `TITLE=`, `CONFIRM=` and the `CONDITION_*` keys from a
/// `.profile` section. The text goes on screen and comes from a file nobody
/// has verified yet, so each value is sanitized and bounded.
fn parse_profile(data: Option<&[u8]>) -> UkiProfile {
    let mut profile = UkiProfile::default();
    let Some(text) = data.and_then(os_release_text) else {
        return profile;
    };

    for (key, value) in assignments(text) {
        match key {
            "ID" => profile.id = profile_id(value),
            "TITLE" => profile.title = display_label(value, MAX_LABEL_CHARS),
            "CONFIRM" => profile.confirm = display_label(value, MAX_CONFIRM_CHARS),
            "CONDITION_TPM" => profile.conditions.tpm = parse_boolean(value),
            "CONDITION_SECUREBOOT" => profile.conditions.secure_boot = parse_boolean(value),
            "CONDITION_NETBOOT" => profile.conditions.netboot = parse_boolean(value),
            "CONDITION_COCO" => profile.conditions.coco = parse_boolean(value),
            _ => {}
        }
    }
    profile
}

fn profile_id(value: &str) -> Option<String> {
    let printable = value.chars().all(|c| c.is_ascii_graphic());
    (printable && !value.is_empty() && value.len() <= MAX_LABEL_CHARS).then(|| String::from(value))
}

/// systemd's `parse_boolean`: the spellings it accepts, in any case.
fn parse_boolean(value: &str) -> Option<bool> {
    const TRUE: [&str; 6] = ["1", "yes", "y", "true", "t", "on"];
    const FALSE: [&str; 6] = ["0", "no", "n", "false", "f", "off"];
    let matches = |words: &[&str]| words.iter().any(|w| value.eq_ignore_ascii_case(w));
    if matches(&TRUE) {
        Some(true)
    } else if matches(&FALSE) {
        Some(false)
    } else {
        None
    }
}

fn display_label(value: &str, max_chars: usize) -> Option<String> {
    let label: String = value
        .chars()
        .filter(|c| !c.is_control())
        .take(max_chars)
        .collect();
    let label = label.trim();
    (!label.is_empty()).then(|| String::from(label))
}

// --- os-release parser ---

struct OsReleaseInfo {
    pretty_name: Option<String>,
    name: Option<String>,
    id: Option<String>,
    version_id: Option<String>,
}

impl OsReleaseInfo {
    /// Best display name: PRETTY_NAME > NAME > ID
    fn display_name(&self) -> Option<String> {
        self.pretty_name
            .clone()
            .or_else(|| self.name.clone())
            .or_else(|| self.id.clone())
    }

    /// Best version: VERSION_ID
    fn display_version(&self) -> Option<String> {
        self.version_id.clone()
    }
}

/// Parse os-release text and return (display_name, id).
/// Public wrapper for use by autodiscovery module.
pub(crate) fn parse_os_release_text(text: &str) -> (Option<String>, Option<String>) {
    let info = parse_os_release(text.as_bytes());
    (info.display_name(), info.id)
}

/// The text of an os-release style section, without the NUL padding a section
/// is rounded up with. Invalid UTF-8 cuts the text at the first suspect byte.
fn os_release_text(data: &[u8]) -> Option<&str> {
    let end = data
        .iter()
        .rposition(|&b| b != 0)
        .map_or(0, |last| last + 1);
    let data = &data[..end];

    if let Ok(s) = core::str::from_utf8(data) {
        return Some(s);
    }
    // Lossy: try up to the first invalid byte
    let valid_len = data
        .iter()
        .position(|&b| b > 0x7E && b != b'\n' && b != b'\r' && b != b'\t')
        .unwrap_or(data.len());
    core::str::from_utf8(&data[..valid_len]).ok()
}

/// The `key=value` lines of os-release format text (# comments skipped,
/// matching outer quotes stripped from the value).
fn assignments(text: &str) -> impl Iterator<Item = (&str, &str)> {
    text.lines().filter_map(|line| {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            return None;
        }

        let (key, value) = line.split_once('=')?;

        // Strip matching outer quotes. A lone quote character both starts and ends
        // the value, so the two are stripped one after the other, not tested
        // together and then sliced: `NAME="` must not slice from 1 to 0.
        let value = value.trim();
        let value = value
            .strip_prefix('"')
            .and_then(|inner| inner.strip_suffix('"'))
            .or_else(|| {
                value
                    .strip_prefix('\'')
                    .and_then(|inner| inner.strip_suffix('\''))
            })
            .unwrap_or(value);
        Some((key, value))
    })
}

/// Parse os-release format text (key=value, # comments, quoted values)
fn parse_os_release(data: &[u8]) -> OsReleaseInfo {
    let mut info = OsReleaseInfo {
        pretty_name: None,
        name: None,
        id: None,
        version_id: None,
    };

    let Some(text) = os_release_text(data) else {
        return info;
    };

    for (key, value) in assignments(text) {
        match key {
            "PRETTY_NAME" => info.pretty_name = Some(String::from(value)),
            "NAME" => info.name = Some(String::from(value)),
            "ID" => info.id = Some(String::from(value)),
            "VERSION_ID" => info.version_id = Some(String::from(value)),
            _ => {}
        }
    }

    info
}

// --- Helper functions ---

fn read_u16_le(data: &[u8], offset: usize) -> u16 {
    u16::from_le_bytes([data[offset], data[offset + 1]])
}

fn read_u32_le(data: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes([
        data[offset],
        data[offset + 1],
        data[offset + 2],
        data[offset + 3],
    ])
}

fn section_name_eq(name: &[u8], target: [u8; 8]) -> bool {
    name.len() >= 8 && name[..8] == target
}
