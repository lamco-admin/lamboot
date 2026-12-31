//! Layer: 3 (pure) — what a btrfs snapshot says about itself, and what LamBoot
//! may take from it.
//!
//! Everything here reads bytes off a volume that may be damaged or hostile, so
//! every input has a size limit and nothing that reaches a command line or the
//! screen is passed through unchecked.

// `unreachable_pub` and `dead_code` are allowed as in `bls_parse`: The module
// is `#[path]`-included into the host tests, which need the items `pub`.
#![allow(dead_code)]
#![allow(unreachable_pub)]

use alloc::{format, string::String, vec::Vec};

/// An `info.xml` or `info.json` is a few hundred bytes; more than this isn't one.
pub const MAX_INFO_BYTES: usize = 16 * 1024;
/// Longest description kept, in characters.
pub const MAX_TITLE: usize = 60;

/// Text from a volume, fit to draw: Control characters and line breaks become
/// spaces, runs of spaces collapse and the length is limited.
pub fn clean_title(text: &str) -> String {
    let mut out = String::new();
    let mut length = 0;
    for c in text.chars() {
        let c = if c.is_control() || c.is_whitespace() || is_invisible(c) {
            ' '
        } else {
            c
        };
        if c == ' ' && (out.is_empty() || out.ends_with(' ')) {
            continue;
        }
        if length == MAX_TITLE {
            break;
        }
        out.push(c);
        length += 1;
    }
    while out.ends_with(' ') {
        out.pop();
    }
    out
}

/// Format characters that reorder or hide the text around them.
fn is_invisible(c: char) -> bool {
    matches!(c, '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{2069}' | '\u{feff}')
}

/// What a snapshot tool recorded.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SnapshotInfo {
    /// Year to minute, as `2026-01-31 09:15`; empty when the file has no date
    pub date: String,
    pub description: String,
}

/// The first sixteen characters of a date and time, when they read as one.
fn minute_of(date: &str) -> Option<String> {
    let head = date.get(..16)?;
    let fits = head.bytes().enumerate().all(|(i, b)| match i {
        4 | 7 => b == b'-',
        10 => b == b' ',
        13 => b == b':',
        _ => b.is_ascii_digit(),
    });
    fits.then(|| String::from(head))
}

/// Snapper's `info.xml`. `None` when it isn't a snapshot's.
pub fn parse_snapper_info(bytes: &[u8]) -> Option<SnapshotInfo> {
    if bytes.len() > MAX_INFO_BYTES {
        return None;
    }
    let text = core::str::from_utf8(bytes).ok()?;
    let (_, body) = text.split_once("<snapshot>")?;
    let body = body.split_once("</snapshot>")?.0;
    let element = |name: &str| {
        let (_, rest) = body.split_once(&format!("<{name}>"))?;
        let (value, _) = rest.split_once(&format!("</{name}>"))?;
        Some(unescape_xml(value))
    };
    element("num")?;
    Some(SnapshotInfo {
        date: element("date")
            .and_then(|date| minute_of(&date))
            .unwrap_or_default(),
        description: clean_title(&element("description").unwrap_or_default()),
    })
}

fn unescape_xml(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some(at) = rest.find('&') {
        out.push_str(&rest[..at]);
        rest = &rest[at + 1..];
        // The longest entity read here is `#x10FFFF`.
        let end = rest.bytes().take(9).position(|b| b == b';');
        let decoded = end.and_then(|end| match &rest[..end] {
            "amp" => Some('&'),
            "lt" => Some('<'),
            "gt" => Some('>'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            entity => {
                let number = entity.strip_prefix('#')?;
                let code = match number.strip_prefix('x') {
                    Some(hex) => u32::from_str_radix(hex, 16).ok()?,
                    None => number.parse().ok()?,
                };
                char::from_u32(code)
            }
        });
        match (decoded, end) {
            (Some(c), Some(end)) => {
                out.push(c);
                rest = &rest[end + 1..];
            }
            _ => out.push('&'),
        }
    }
    out.push_str(rest);
    out
}

/// Timeshift's `info.json`: A flat object of strings. `None` when it isn't one
/// for a btrfs snapshot.
pub fn parse_timeshift_info(bytes: &[u8]) -> Option<SnapshotInfo> {
    if bytes.len() > MAX_INFO_BYTES {
        return None;
    }
    let text = core::str::from_utf8(bytes).ok()?;
    let mut chars = text.chars();
    let mut depth = 0_usize;
    let mut key: Option<String> = None;
    let mut after_colon = false;
    let mut comments = String::new();
    let mut btrfs = false;
    while let Some(c) = chars.next() {
        match c {
            '{' | '[' => {
                depth += 1;
                after_colon = false;
            }
            '}' | ']' => depth = depth.checked_sub(1)?,
            ':' => after_colon = true,
            ',' => after_colon = false,
            '"' => {
                let string = json_string(&mut chars)?;
                if depth != 1 {
                    continue;
                }
                if after_colon {
                    match key.as_deref() {
                        Some("comments") => comments = string,
                        Some("type") => btrfs = string.eq_ignore_ascii_case("btrfs"),
                        _ => {}
                    }
                } else {
                    key = Some(string);
                }
            }
            _ => {}
        }
    }
    (depth == 0 && btrfs).then(|| SnapshotInfo {
        date: String::new(),
        description: clean_title(&comments),
    })
}

/// The rest of a JSON string, after its opening quote.
fn json_string(chars: &mut core::str::Chars<'_>) -> Option<String> {
    let mut out = String::new();
    loop {
        match chars.next()? {
            '"' => return Some(out),
            '\\' => match chars.next()? {
                'u' => {
                    let mut code = 0;
                    for _ in 0..4 {
                        code = code * 16 + chars.next()?.to_digit(16)?;
                    }
                    out.push(char::from_u32(code).unwrap_or('\u{fffd}'));
                }
                'n' | 't' | 'r' | 'b' | 'f' => out.push(' '),
                other => out.push(other),
            },
            c => out.push(c),
        }
    }
}

/// A Snapper snapshot's directory name: its number.
pub fn snapper_number(name: &str) -> Option<u64> {
    if name.is_empty() || !name.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    name.parse().ok()
}

/// A Timeshift snapshot's directory name is when it was taken, in local time, as
/// `2026-01-31_09-15-00`. Only such a name is used, so nothing else gets into a
/// command line.
pub fn timeshift_date(name: &str) -> Option<String> {
    let fits = name.len() == 19
        && name.bytes().enumerate().all(|(i, b)| match i {
            4 | 7 | 13 | 16 => b == b'-',
            10 => b == b'_',
            _ => b.is_ascii_digit(),
        });
    fits.then(|| format!("{} {}:{}", &name[..10], &name[11..13], &name[14..16]))
}

/// Whether the snapshot's `/etc/fstab` mounts something on `/boot`. What a
/// snapshot holds under that directory is then hidden in the running system, so
/// it isn't this system's kernel.
pub fn boot_is_mounted(fstab: &str) -> bool {
    fstab.lines().any(|line| {
        let line = line.trim_start();
        !line.starts_with('#')
            && line
                .split_whitespace()
                .nth(1)
                .is_some_and(|at| at.trim_end_matches('/') == "/boot")
    })
}

/// A kernel in a snapshot's `/boot` and the initrds that go with it, as file
/// names in that directory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BootFiles {
    pub version: String,
    pub kernel: String,
    pub initrds: Vec<String>,
}

/// Every kernel in the listing of `/boot` that has an initrd beside it.
/// Microcode images go in front of each initrd, as GRUB loads them.
pub fn boot_files(names: &[String]) -> Vec<BootFiles> {
    let present = |wanted: &str| names.iter().any(|n| n == wanted);
    let microcode: Vec<String> = ["intel-ucode.img", "amd-ucode.img"]
        .iter()
        .filter(|n| present(n))
        .map(|&n| String::from(n))
        .collect();
    let mut found = Vec::new();
    for name in names {
        let version = if name == "vmlinuz" {
            ""
        } else if let Some(version) = name
            .strip_prefix("vmlinuz-")
            .or_else(|| name.strip_prefix("Image-"))
        {
            version
        } else {
            continue;
        };
        if version.contains("rescue") || !is_plain_name(name) {
            continue;
        }
        let candidates = if version.is_empty() {
            [
                String::from("initrd.img"),
                String::from("initrd"),
                String::from("initramfs.img"),
            ]
        } else {
            [
                format!("initrd.img-{version}"),
                format!("initrd-{version}"),
                format!("initramfs-{version}.img"),
            ]
        };
        if let Some(initrd) = candidates.into_iter().find(|c| present(c)) {
            let mut initrds = microcode.clone();
            initrds.push(initrd);
            found.push(BootFiles {
                version: String::from(version),
                kernel: name.clone(),
                initrds,
            });
        }
    }
    found
}

fn is_plain_name(name: &str) -> bool {
    name.bytes()
        .all(|b| b.is_ascii_alphanumeric() || b"._+-~".contains(&b))
}

/// Split a command line as the kernel does: on spaces outside double quotes.
pub fn parameters(options: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut quoted = false;
    let mut start = None;
    for (at, c) in options.char_indices() {
        if c == '"' {
            quoted = !quoted;
        }
        if c.is_ascii_whitespace() && !quoted {
            if let Some(from) = start.take() {
                out.push(&options[from..at]);
            }
        } else if start.is_none() {
            start = Some(at);
        }
    }
    if let Some(from) = start {
        out.push(&options[from..]);
    }
    out
}

/// The command line that starts the snapshot at `subvolume`, a path from the top
/// of the filesystem, made from the line of an entry that starts the system.
///
/// `resume=` is dropped and `noresume` added: A hibernation image belongs to the
/// running system, and systemd can find one without `resume=`.
pub fn snapshot_options(options: &str, subvolume: &str) -> String {
    let mut kept: Vec<&str> = Vec::new();
    let mut flags: Vec<&str> = Vec::new();
    let mut after_separator: Vec<&str> = Vec::new();
    let mut separated = false;
    for parameter in parameters(options) {
        if separated || parameter == "--" {
            separated = true;
            after_separator.push(parameter);
            continue;
        }
        let name = parameter
            .split_once('=')
            .map_or(parameter, |(name, _)| name);
        match name {
            "rootflags" => {
                let value = parameter.split_once('=').map_or("", |(_, v)| v);
                // The kernel uses the last `rootflags=` only.
                flags = value
                    .trim_matches('"')
                    .split(',')
                    .filter(|f| {
                        !f.is_empty() && !f.starts_with("subvol=") && !f.starts_with("subvolid=")
                    })
                    .collect();
            }
            "resume" | "resume_offset" | "noresume" | "initrd" | "BOOT_IMAGE" => {}
            _ => kept.push(parameter),
        }
    }
    let subvol = format!("subvol={}", subvolume.trim_start_matches('/'));
    flags.push(&subvol);
    let rootflags = format!("rootflags={}", flags.join(","));
    kept.push(&rootflags);
    kept.push("noresume");
    kept.extend(after_separator);
    kept.join(" ")
}

/// Whether the line says the root is behind disk encryption.
pub fn names_encryption(options: &str) -> bool {
    parameters(options).iter().any(|p| {
        p.starts_with("rd.luks")
            || p.starts_with("luks.")
            || p.starts_with("cryptdevice=")
            || p.starts_with("root=/dev/mapper/luks")
            || p.starts_with("root=/dev/mapper/crypt")
    })
}

/// Why snapshots aren't offered.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Withheld {
    /// `/boot` is mounted from somewhere else
    BootOutside,
    /// No kernel and initrd inside
    NoKernel,
    /// The snapshot's subvolume can't be opened
    Unreadable,
    /// The main menu already has an entry for it
    InMainMenu,
    /// The root volume itself can't be read
    RootUnreadable,
}

impl Withheld {
    /// The line the menu shows when nothing is offered.
    pub fn line(self) -> &'static str {
        match self {
            Self::BootOutside => {
                "/boot is a partition or subvolume of its own: No snapshot holds its kernel."
            }
            Self::NoKernel => "No snapshot holds both a kernel and an initrd.",
            Self::Unreadable => "The snapshots can't be read.",
            Self::InMainMenu => "This system's snapshots are already in the main menu.",
            Self::RootUnreadable => {
                "The btrfs root can't be read (encrypted?), so no snapshot can start."
            }
        }
    }

    /// The word the trust log records.
    pub fn code(self) -> &'static str {
        match self {
            Self::BootOutside => "boot_outside_snapshot",
            Self::NoKernel => "no_kernel_and_initrd",
            Self::Unreadable => "unreadable",
            Self::InMainMenu => "in_main_menu",
            Self::RootUnreadable => "root_unreadable",
        }
    }
}
