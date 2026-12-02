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

use alloc::{string::String, vec::Vec};

/// `LoaderFeatures` bits, as numbered in the Boot Loader Interface.
pub const FEATURE_CONFIG_TIMEOUT: u64 = 1 << 0;
pub const FEATURE_CONFIG_TIMEOUT_ONE_SHOT: u64 = 1 << 1;
pub const FEATURE_ENTRY_DEFAULT: u64 = 1 << 2;
pub const FEATURE_ENTRY_ONE_SHOT: u64 = 1 << 3;
pub const FEATURE_BOOT_COUNTING: u64 = 1 << 4;
pub const FEATURE_XBOOTLDR: u64 = 1 << 5;
pub const FEATURE_SORT_KEY: u64 = 1 << 8;
pub const FEATURE_RETAIN_SHIM: u64 = 1 << 12;
pub const FEATURE_TPM2_ACTIVE_PCR_BANKS: u64 = 1 << 18;
pub const FEATURE_ENTRY_PREFERRED: u64 = 1 << 19;

/// What LamBoot honours or provides. Only bits LamBoot actually implements:
/// `systemctl reboot --boot-loader-entry=` and `bootctl` trust these.
/// Not claimed: random seed (6), drop-in drivers (7), `@saved` (9),
/// devicetree (10), Secure Boot key enrollment (11), `menu-disabled` (13,
/// LamBoot always lets a key interrupt), multi-profile UKIs (14), network boot
/// (15, 17), the `uki` BLS field (16), keyboard layout (20), SMBIOS (21).
pub const LAMBOOT_FEATURES: u64 = FEATURE_CONFIG_TIMEOUT
    | FEATURE_CONFIG_TIMEOUT_ONE_SHOT
    | FEATURE_ENTRY_DEFAULT
    | FEATURE_ENTRY_ONE_SHOT
    | FEATURE_BOOT_COUNTING
    | FEATURE_XBOOTLDR
    | FEATURE_SORT_KEY
    | FEATURE_RETAIN_SHIM
    | FEATURE_TPM2_ACTIVE_PCR_BANKS
    | FEATURE_ENTRY_PREFERRED;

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

/// The interface's identifier for a LamBoot entry.
///
/// A BLS Type #1 entry is named by its file name without `.conf` (LamBoot's
/// internal id is that with a `bls-` prefix); a Type #2 UKI by its file name
/// without `.efi` (`uki_stem`). Everything LamBoot found on its own gets the
/// `auto-` prefix the spec asks for, with `windows` as the spec spells it.
pub fn bli_id(internal_id: &str, uki_stem: Option<&str>) -> String {
    if let Some(stem) = uki_stem {
        return String::from(stem);
    }
    if let Some(name) = internal_id.strip_prefix("bls-") {
        return String::from(name);
    }
    if internal_id.starts_with("auto-") {
        return String::from(internal_id);
    }
    let mut id = String::from("auto-");
    id.push_str(internal_id);
    id
}

/// File name without directory or `.efi` suffix, for a UKI's identifier.
pub fn uki_stem(path: &str) -> &str {
    let name = path.rsplit(['\\', '/']).next().unwrap_or(path);
    name.strip_suffix(".efi")
        .or_else(|| name.strip_suffix(".EFI"))
        .unwrap_or(name)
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
    OneShot,
    Preferred,
    Default,
}

impl PickedBy {
    pub fn variable(self) -> &'static str {
        match self {
            Self::OneShot => "LoaderEntryOneShot",
            Self::Preferred => "LoaderEntryPreferred",
            Self::Default => "LoaderEntryDefault",
        }
    }
}

/// The entry the OS asked for, in the interface's order: a one-shot request
/// over the preferred entry (which skips entries out of boot-count tries) over
/// the default. Each request may be a glob (`*`, `?`), and the first entry in
/// menu order that matches wins, as in systemd-boot. A request matches an
/// entry by its interface identifier (`ids`) or by LamBoot's own id
/// (`own_ids`, such as `bls-fedora-6.17`), so tools that learned the old
/// `LoaderEntrySelected` value keep working.
pub fn pick_entry(
    ids: &[String],
    own_ids: &[String],
    exhausted: &[bool],
    one_shot: Option<&str>,
    preferred: Option<&str>,
    default: Option<&str>,
) -> Option<(usize, PickedBy)> {
    let first = |pattern: &str, skip_exhausted: bool| {
        (0..ids.len()).find(|&i| {
            let named = glob_match(pattern, &ids[i])
                || own_ids.get(i).is_some_and(|own| glob_match(pattern, own));
            named && !(skip_exhausted && exhausted.get(i).copied().unwrap_or(false))
        })
    };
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
