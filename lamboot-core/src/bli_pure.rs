//! Layer: 4 (pure) — Boot Loader Interface vocabulary.
//!
//! The parts of systemd's Boot Loader Interface (BOOT_LOADER_INTERFACE.md in systemd's docs,
//! variables under vendor GUID 4a67b082-0a4c-41cf-b6c7-440b29bb8c4f) that are
//! plain data: the feature bits LamBoot sets, entry identifiers, timeout
//! values, and which entry an OS request picks. Split out so `lamboot-fs-tests`
//! can include it verbatim via `#[path]`; `bli.rs` does the NVRAM reads and
//! writes.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::{format, string::String, vec::Vec};

use crate::{
    bls_parse::split_boot_counter, default_pick_pure::without_suffix,
    uki_entries_pure::UkiProfileEntry,
};

/// `LoaderFeatures` bits, as numbered in the Boot Loader Interface.
pub const FEATURE_CONFIG_TIMEOUT: u64 = 1 << 0;
pub const FEATURE_CONFIG_TIMEOUT_ONE_SHOT: u64 = 1 << 1;
pub const FEATURE_ENTRY_DEFAULT: u64 = 1 << 2;
pub const FEATURE_ENTRY_ONE_SHOT: u64 = 1 << 3;
pub const FEATURE_BOOT_COUNTING: u64 = 1 << 4;
pub const FEATURE_XBOOTLDR: u64 = 1 << 5;
pub const FEATURE_RANDOM_SEED: u64 = 1 << 6;
pub const FEATURE_SORT_KEY: u64 = 1 << 8;
pub const FEATURE_SAVED_ENTRY: u64 = 1 << 9;
pub const FEATURE_RETAIN_SHIM: u64 = 1 << 12;
pub const FEATURE_MULTI_PROFILE_UKI: u64 = 1 << 14;
pub const FEATURE_TYPE1_UKI: u64 = 1 << 16;
pub const FEATURE_TPM2_ACTIVE_PCR_BANKS: u64 = 1 << 18;
pub const FEATURE_ENTRY_PREFERRED: u64 = 1 << 19;
pub const FEATURE_KEYBOARD_LAYOUT: u64 = 1 << 20;
pub const FEATURE_SMBIOS_MEASURED: u64 = 1 << 21;
pub const FEATURE_FACTORY_RESET: u64 = 1 << 22;
pub const FEATURE_ENTRY_ADDONS: u64 = 1 << 24;

/// What LamBoot honours or provides. Only bits LamBoot actually implements:
/// `systemctl reboot --boot-loader-entry=` and `bootctl` trust these.
/// Not claimed: drop-in drivers (7), devicetree (10), Secure Boot key
/// enrollment (11), `menu-disabled` (13, LamBoot always lets a key interrupt),
/// network boot (15, 17), fwupd (23), `efi-next-boot` (25). The keyboard layout
/// (20) and SMBIOS (21) bits depend on the machine: [`features`] adds them.
pub const LAMBOOT_FEATURES: u64 = FEATURE_CONFIG_TIMEOUT
    | FEATURE_CONFIG_TIMEOUT_ONE_SHOT
    | FEATURE_ENTRY_DEFAULT
    | FEATURE_ENTRY_ONE_SHOT
    | FEATURE_BOOT_COUNTING
    | FEATURE_XBOOTLDR
    | FEATURE_RANDOM_SEED
    | FEATURE_SORT_KEY
    | FEATURE_SAVED_ENTRY
    | FEATURE_RETAIN_SHIM
    | FEATURE_MULTI_PROFILE_UKI
    | FEATURE_TYPE1_UKI
    | FEATURE_TPM2_ACTIVE_PCR_BANKS
    | FEATURE_ENTRY_PREFERRED
    | FEATURE_FACTORY_RESET
    | FEATURE_ENTRY_ADDONS;

/// `LoaderFeatures` for this boot: two features are claimed only when the
/// firmware gave a keyboard layout, and when SMBIOS is measured.
pub fn features(keyboard_layout: bool, smbios_measured: bool) -> u64 {
    let mut bits = LAMBOOT_FEATURES;
    if keyboard_layout {
        bits |= FEATURE_KEYBOARD_LAYOUT;
    }
    if smbios_measured {
        bits |= FEATURE_SMBIOS_MEASURED;
    }
    bits
}

/// The one variable under systemd's own vendor GUID that a factory reset keeps,
/// because the OS reads it on the next boot to reset its partitions.
pub const FACTORY_RESET_KEEPS: &str = "FactoryResetRequest";

/// A boolean as systemd spells them.
pub fn parse_boolean(s: &str) -> Option<bool> {
    const YES: [&str; 6] = ["1", "yes", "y", "true", "t", "on"];
    const NO: [&str; 6] = ["0", "no", "n", "false", "f", "off"];
    let is = |words: &[&str]| words.iter().any(|w| s.eq_ignore_ascii_case(w));
    if is(&YES) {
        Some(true)
    } else if is(&NO) {
        Some(false)
    } else {
        None
    }
}

/// A `LoaderConfigTimeout` / `LoaderConfigTimeoutOneShot` value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TimeoutRequest {
    Seconds(u32),
    /// `menu-force`: show the menu, no timeout.
    MenuForce,
    /// `menu-hidden`: boot the default without showing a menu.
    MenuHidden,
    /// `menu-disabled`: like hidden, with no key to interrupt it.
    MenuDisabled,
}

/// Parse a timeout value as the interface spells it.
pub fn parse_timeout(s: &str) -> Option<TimeoutRequest> {
    match s.trim() {
        "menu-force" => Some(TimeoutRequest::MenuForce),
        "menu-hidden" => Some(TimeoutRequest::MenuHidden),
        "menu-disabled" => Some(TimeoutRequest::MenuDisabled),
        t => t.parse::<u32>().ok().map(TimeoutRequest::Seconds),
    }
}

/// LamBoot's menu timeout in milliseconds for a timeout request, where 0
/// means LamBoot holds at the menu. Booting at once is the shortest wait the
/// menu has, so it still draws once and a held key still interrupts it.
///
/// The two variables read `0` oppositely: the persistent one means "boot at
/// once", the one-shot one (what `systemctl reboot --boot-loader-menu=0`
/// sets) means "show the menu with no timeout".
pub fn timeout_ms(req: TimeoutRequest, one_shot: bool) -> u32 {
    const HOLD: u32 = 0;
    const AT_ONCE_MS: u32 = 1;
    match req {
        TimeoutRequest::MenuForce => HOLD,
        TimeoutRequest::MenuHidden | TimeoutRequest::MenuDisabled => AT_ONCE_MS,
        TimeoutRequest::Seconds(0) => {
            if one_shot {
                HOLD
            } else {
                AT_ONCE_MS
            }
        }
        TimeoutRequest::Seconds(n) => n.saturating_mul(1000),
    }
}

/// The interface's identifier for a LamBoot entry that isn't a file of its
/// own: what LamBoot found by itself gets the `auto-` prefix the spec asks
/// for, with `windows` as the spec spells it.
pub fn auto_id(internal_id: &str) -> String {
    let id = internal_id.to_lowercase();
    if id.starts_with("auto-") {
        id
    } else {
        format!("auto-{id}")
    }
}

/// The identifier of a `.conf` entry, as systemd-boot builds it: the file name
/// in lower case, with `.conf` and without the boot counter.
pub fn conf_id(filename: &str) -> String {
    let stem = match filename.len().checked_sub(5) {
        Some(cut) if filename.is_char_boundary(cut) => {
            if filename[cut..].eq_ignore_ascii_case(".conf") {
                &filename[..cut]
            } else {
                filename
            }
        }
        _ => filename,
    };
    format!("{}.conf", split_boot_counter(stem).0.to_lowercase())
}

/// File name without directory or `.efi` suffix, for a UKI's identifier.
pub fn uki_stem(path: &str) -> &str {
    let name = path.rsplit(['\\', '/']).next().unwrap_or(path);
    name.strip_suffix(".efi")
        .or_else(|| name.strip_suffix(".EFI"))
        .unwrap_or(name)
}

/// The interface identifier of a UKI entry, as systemd-boot builds it: the
/// file name in lower case with `.efi`, and `@<profile>` for every profile
/// after the first.
///
/// The boot counter isn't part of it (`foo+3.efi` is `foo.efi`), so the id the
/// OS reads from `LoaderEntries` and `LoaderEntrySelected` survives each
/// boot-counting rename.
pub(crate) fn uki_entry_id(path: &str, profile: Option<&UkiProfileEntry>) -> String {
    let stem = crate::uki_entries_pure::split_uki_stem(uki_stem(path)).0;
    let id = match profile {
        Some(profile) if profile.selector > 0 => format!("{stem}.efi@{}", profile.label),
        _ => format!("{stem}.efi"),
    };
    id.to_lowercase()
}

/// Whether a boot-counted BLS file name says the entry has no tries left
/// (`name+0.conf` or `name+0-N.conf`), which `LoaderEntryPreferred` skips.
pub fn boot_count_exhausted(bls_filename: &str) -> bool {
    let stem = bls_filename.strip_suffix(".conf").unwrap_or(bls_filename);
    let Some((_, counter)) = stem.rsplit_once('+') else {
        return false;
    };
    // A counter is digits, or digits-digits. Anything else after a `+` is part
    // of the name, as in Debian's `7.3.6+0-amd64`-style versions.
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let (left, done) = match counter.split_once('-') {
        Some((l, d)) => (l, Some(d)),
        None => (counter, None),
    };
    digits(left) && done.is_none_or(digits) && left.bytes().all(|b| b == b'0')
}

/// Which OS request chose the entry, for the trust log.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PickedBy {
    SystemFailure,
    OneShot,
    Preferred,
    Default,
}

impl PickedBy {
    pub fn variable(self) -> &'static str {
        match self {
            Self::SystemFailure => "LoaderEntrySysFail",
            Self::OneShot => "LoaderEntryOneShot",
            Self::Preferred => "LoaderEntryPreferred",
            Self::Default => "LoaderEntryDefault",
        }
    }
}

/// Entries that a request passes over, flagged by menu position.
#[derive(Debug, Clone, Copy, Default)]
pub struct SetAside<'a> {
    /// Out of boot-counting tries: `LoaderEntryPreferred` skips these
    pub exhausted: &'a [bool],
    /// Can't start: every request skips these
    pub refused: &'a [bool],
}

/// The requests for an entry that apply to this boot.
#[derive(Debug, Clone, Copy, Default)]
pub struct Requests<'a> {
    /// `LoaderEntrySysFail`, set only when a system failure was found
    pub system_failure: Option<&'a str>,
    pub one_shot: Option<&'a str>,
    pub preferred: Option<&'a str>,
    pub default: Option<&'a str>,
}

/// The entry the OS asked for, in the interface's order: the system failure
/// entry after a failure, as systemd-boot does it, over a one-shot request
/// over the preferred entry (which skips entries out of boot-count tries) over
/// the default. Each request may be a glob (`*`, `?`), and the first entry in
/// menu order that matches wins, as in systemd-boot, without regard to case.
///
/// A request matches an entry by its published identifier (`ids`). Only when
/// none has the name does it match that identifier without `.conf` or `.efi`,
/// which LamBoot published before, or LamBoot's own id (`own_ids`, such as
/// `bls-fedora-6.17`); and only then an alias (`aliases`: a UKI's UUID or file
/// name).
pub fn pick_entry(
    ids: &[String],
    own_ids: &[String],
    aliases: &[Vec<String>],
    aside: SetAside<'_>,
    requests: Requests<'_>,
) -> Option<(usize, PickedBy)> {
    let first = |pattern: &str, skip_exhausted: bool| {
        let pattern = pattern.to_lowercase();
        let matches = |name: &str| glob_match(&pattern, &name.to_lowercase());
        let usable = |i: &usize| {
            let set = |flags: &[bool]| flags.get(*i).copied().unwrap_or(false);
            !(set(aside.refused) || skip_exhausted && set(aside.exhausted))
        };
        let find =
            |named: &dyn Fn(usize) -> bool| (0..ids.len()).filter(usable).find(|&i| named(i));
        find(&|i| matches(&ids[i]))
            .or_else(|| {
                find(&|i| {
                    matches(&without_suffix(&ids[i]))
                        || own_ids.get(i).is_some_and(|own| matches(own))
                })
            })
            .or_else(|| {
                find(&|i| {
                    aliases
                        .get(i)
                        .is_some_and(|names| names.iter().any(|a| matches(a)))
                })
            })
    };
    let Requests {
        system_failure,
        one_shot,
        preferred,
        default,
    } = requests;
    if let Some(i) = system_failure.and_then(|p| first(p, false)) {
        return Some((i, PickedBy::SystemFailure));
    }
    if let Some(i) = one_shot.and_then(|p| first(p, false)) {
        return Some((i, PickedBy::OneShot));
    }
    if let Some(i) = preferred.and_then(|p| first(p, true)) {
        return Some((i, PickedBy::Preferred));
    }
    default
        .and_then(|p| first(p, false))
        .map(|i| (i, PickedBy::Default))
}

/// The entry name that stands for "the one booted last".
pub const SAVED_ENTRY: &str = "@saved";

/// What to do with `LoaderEntryLastBooted` when `booted` is about to start.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LastBooted {
    Keep,
    Store,
    Remove,
}

/// As systemd-boot does: the variable exists only while the default or the
/// preferred entry is `@saved`, and a one-shot boot leaves it alone.
pub fn last_booted(
    one_shot: Option<&str>,
    preferred: Option<&str>,
    default: Option<&str>,
    saved: Option<&str>,
    booted: &str,
) -> LastBooted {
    let same = |name: Option<&str>| name.is_some_and(|n| n.eq_ignore_ascii_case(booted));
    let wanted = [preferred, default]
        .iter()
        .any(|v| v.is_some_and(|v| v.eq_ignore_ascii_case(SAVED_ENTRY)));
    match () {
        () if same(one_shot) => LastBooted::Keep,
        () if !wanted && saved.is_none() => LastBooted::Keep,
        () if !wanted => LastBooted::Remove,
        () if same(saved) => LastBooted::Keep,
        () => LastBooted::Store,
    }
}

/// `*` and `?` glob match over the whole string.
pub fn glob_match(pattern: &str, s: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = s.chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star: Option<(usize, usize)> = None;
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star = Some((pi, ti));
            pi += 1;
        } else if let Some((sp, st)) = star {
            pi = sp + 1;
            ti = st + 1;
            star = Some((sp, st + 1));
        } else {
            return false;
        }
    }
    p[pi..].iter().all(|&c| c == '*')
}

/// A string as the interface stores it: UTF-16LE with a NUL.
pub fn utf16_nul(s: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity((s.len() + 1) * 2);
    for unit in s.encode_utf16() {
        out.extend_from_slice(&unit.to_le_bytes());
    }
    out.extend_from_slice(&[0, 0]);
    out
}

/// `LoaderEntries`: each identifier NUL-terminated, one after another.
pub fn utf16_nul_list(ids: &[String]) -> Vec<u8> {
    let mut out = Vec::new();
    for id in ids {
        out.extend_from_slice(&utf16_nul(id));
    }
    out
}

/// Read a UTF-16LE string up to its NUL (or the end). `None` for an odd length
/// or invalid UTF-16, which LamBoot treats as unset.
pub fn decode_utf16_nul(bytes: &[u8]) -> Option<String> {
    if !bytes.len().is_multiple_of(2) {
        return None;
    }
    let units: Vec<u16> = bytes
        .as_chunks::<2>()
        .0
        .iter()
        .map(|c| u16::from_le_bytes(*c))
        .take_while(|&u| u != 0)
        .collect();
    String::from_utf16(&units).ok()
}
