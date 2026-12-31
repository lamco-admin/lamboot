//! Layer: 3 (pure), Parsers & Shared Types.
//!
//! Which entry starts when nothing else decides. Menu order is a listing order
//! and isn't the answer: it puts the machine ID ahead of the version, so a
//! cloned system that got a new ID kept booting the kernel it was cloned with.
//!
//! The user's choices come first (`default_pattern`, then `default_entry`,
//! which also carries the Boot Loader Interface requests and the crash
//! recovery pick). Then the `default` line of `loader.conf`, as the newest
//! kernel of the kind it names. Below them, the newest kernel of the default installation
//! starts, the default installation being the one whose entry is listed first.

#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::{string::String, vec::Vec};
use core::cmp::Ordering;

use crate::bls_parse::{id_before_0_17, version_compare, BlsEntry, BootCountState};

/// What tells two installations on one machine apart. `root=` comes first
/// because a clone or a template keeps it when its machine ID is regenerated.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Installation {
    /// `root=`, with the btrfs subvolume from `rootflags=` when there is one
    Root {
        root: String,
        subvol: Option<String>,
    },
    MachineId(String),
    Unidentified,
}

/// What an entry that starts a Linux kernel says about that kernel.
#[derive(Debug, Clone)]
pub struct KernelFacts {
    /// Absent unless it has a digit: "linux" names a flavor, not a version
    pub version: Option<String>,
    pub installation: Installation,
    /// Ties two spellings of one root together (`Installation::is`)
    pub machine_id: Option<String>,
    /// Distribution name, to keep an entry with no identity from joining
    /// another distribution's installation
    pub os: Option<String>,
    /// Rescue, recovery, fallback and alternate-profile entries
    pub spare: bool,
    /// An older state of the system that `sdbootutil` made an entry for
    pub snapshot: bool,
    /// Out of boot-counting tries
    pub exhausted: bool,
}

const SPARE_WORDS: [&str; 3] = ["rescue", "recovery", "fallback"];
const SPARE_OPTIONS: [&str; 6] = [
    "single",
    "rescue",
    "emergency",
    "recovery",
    "systemd.unit=rescue.target",
    "systemd.unit=emergency.target",
];

/// Arguments the kernel reads; what follows `--` goes to init.
fn kernel_arguments(options: &str) -> impl Iterator<Item = &str> {
    options
        .split_whitespace()
        .take_while(|arg| *arg != "--")
        .map(|arg| arg.trim_matches('"'))
}

/// The last `root=` and the last `rootflags=` count, as in the kernel.
fn root_of(options: &str) -> Option<Installation> {
    let mut root = None;
    let mut subvol = None;
    for arg in kernel_arguments(options) {
        if let Some(value) = arg.strip_prefix("root=") {
            root = Some(value.trim_matches('"')).filter(|v| !v.is_empty());
        } else if let Some(flags) = arg.strip_prefix("rootflags=") {
            subvol = flags.trim_matches('"').split(',').find_map(|flag| {
                if let Some(path) = flag.strip_prefix("subvol=") {
                    Some(String::from(path.trim_matches('/')))
                } else {
                    flag.strip_prefix("subvolid=")
                        .map(|id| alloc::format!("id={id}"))
                }
            });
        }
    }
    root.map(|root| Installation::Root {
        root: spelled_one_way(root),
        subvol,
    })
}

/// One spelling for the forms of `root=` that name the same thing.
fn spelled_one_way(root: &str) -> String {
    for (path, tag) in [
        ("/dev/disk/by-uuid/", "UUID="),
        ("/dev/disk/by-partuuid/", "PARTUUID="),
        ("/dev/disk/by-label/", "LABEL="),
    ] {
        if let Some(value) = root.strip_prefix(path) {
            return spelled_one_way(&alloc::format!("{tag}{value}"));
        }
    }
    if root.starts_with("UUID=") || root.starts_with("PARTUUID=") {
        root.to_ascii_lowercase()
    } else {
        String::from(root)
    }
}

fn identify(options: &str, machine_id: Option<&str>) -> Installation {
    root_of(options).unwrap_or_else(|| match machine_id {
        Some(id) if !id.is_empty() => Installation::MachineId(String::from(id)),
        _ => Installation::Unidentified,
    })
}

/// The kind of name a `root=` value is, for the kinds that can name one
/// filesystem two ways. A ZFS dataset or an NFS root has none.
fn root_kind(root: &str) -> Option<&str> {
    if root.starts_with("/dev/") {
        return Some("/dev/");
    }
    let (tag, _) = root.split_once('=')?;
    ["uuid", "partuuid", "label", "partlabel"]
        .into_iter()
        .find(|known| tag.eq_ignore_ascii_case(known))
}

impl KernelFacts {
    /// Whether two identified entries belong to one installation. Tools write
    /// `root=` differently for one system (the UUID from the mount table, the
    /// device from `/proc/cmdline`), so under one machine ID two names that
    /// can't be compared count as one. Not transitive: compare with the entry
    /// that defines the installation.
    fn is(&self, other: &Self) -> bool {
        if self.installation == other.installation {
            return true;
        }
        let (
            Installation::Root { root, subvol },
            Installation::Root {
                root: other_root,
                subvol: other_subvol,
            },
        ) = (&self.installation, &other.installation)
        else {
            return false;
        };
        let kinds_differ = matches!(
            (root_kind(root), root_kind(other_root)),
            (Some(a), Some(b)) if a != b
        );
        // `unknown` is what an installer writes when there's no ID.
        self.machine_id.is_some()
            && self.machine_id.as_deref() != Some("unknown")
            && self.machine_id == other.machine_id
            && kinds_differ
            && (subvol == other_subvol || subvol.is_none() || other_subvol.is_none())
    }
}

fn is_spare<'a>(names: impl IntoIterator<Item = &'a str>, options: &str) -> bool {
    names.into_iter().any(|name| {
        let name = name.to_ascii_lowercase();
        SPARE_WORDS.iter().any(|word| name.contains(word))
    }) || kernel_arguments(options).any(|arg| SPARE_OPTIONS.contains(&arg))
}

/// openSUSE's `sdbootutil` writes an entry for each kernel of each Snapper
/// snapshot. Those of the running system don't have this title.
fn is_snapper_entry(entry: &BlsEntry) -> bool {
    entry
        .title
        .as_deref()
        .is_some_and(|title| title.starts_with("Snapper:"))
}

/// A published identifier as LamBoot wrote it before it carried the file
/// name's suffix: `x.conf` is `x`, and `x.efi@rescue` is `x@rescue`.
pub fn without_suffix(listed: &str) -> String {
    let (file, profile) = match listed.rfind(".efi@") {
        Some(at) => (&listed[..at + 4], &listed[at + 4..]),
        None => (listed, ""),
    };
    let stem = [".conf", ".efi"]
        .iter()
        .find_map(|suffix| file.strip_suffix(suffix))
        .unwrap_or(file);
    alloc::format!("{stem}{profile}")
}

fn comparable(version: Option<&str>) -> Option<String> {
    version
        .filter(|v| v.bytes().any(|b| b.is_ascii_digit()))
        .map(String::from)
}

impl KernelFacts {
    /// `None` for a `.conf` entry that doesn't start a Linux kernel, such as a
    /// memory tester or another boot manager.
    pub fn from_bls(entry: &BlsEntry) -> Option<Self> {
        let options = entry.combined_options();
        let kernel = match (&entry.linux, &entry.efi) {
            (_, Some(efi)) => {
                efi.to_ascii_lowercase().starts_with("\\efi\\linux\\")
                    || root_of(&options).is_some()
            }
            (Some(linux), None) => !linux.to_ascii_lowercase().contains("memtest"),
            (None, None) => entry.uki.is_some(),
        };
        if !kernel {
            return None;
        }
        let names = [
            Some(entry.id.as_str()),
            entry.title.as_deref(),
            entry.version.as_deref(),
            entry.linux.as_deref(),
            entry.uki.as_deref(),
        ]
        .into_iter()
        .flatten()
        .chain(entry.initrd.iter().map(String::as_str));
        Some(Self {
            version: comparable(entry.version.as_deref()),
            installation: identify(&options, entry.machine_id.as_deref()),
            machine_id: entry.machine_id.clone(),
            os: entry.sort_key.clone(),
            spare: is_spare(names, &options),
            snapshot: is_snapper_entry(entry),
            exhausted: entry.boot_count_state() == BootCountState::Bad,
        })
    }

    /// A `.conf` entry that starts a UKI. What the entry says comes first; the
    /// image supplies what it leaves out.
    pub fn from_bls_uki(
        entry: &BlsEntry,
        uname: Option<&str>,
        cmdline: Option<&str>,
        os_id: Option<&str>,
    ) -> Option<Self> {
        let mut facts = Self::from_bls(entry)?;
        let options = entry.combined_options();
        let cmdline = cmdline.unwrap_or("");
        facts.version = facts.version.or_else(|| comparable(uname));
        if root_of(&options).is_none() {
            facts.installation = identify(cmdline, entry.machine_id.as_deref());
        }
        facts.os = facts.os.or_else(|| os_id.map(String::from));
        // Never pick a profile other than the first by itself, as
        // systemd-boot doesn't.
        facts.spare |= entry.profile.is_some_and(|n| n > 0) || is_spare([], cmdline);
        Some(facts)
    }

    /// A UKI. `cmdline` is the embedded one, which many UKIs leave without a
    /// `root=` or don't carry at all.
    pub fn from_uki(
        file_stem: &str,
        uname: Option<&str>,
        cmdline: Option<&str>,
        os_id: Option<&str>,
        alternate_profile: bool,
        tries_left: Option<u32>,
    ) -> Self {
        let cmdline = cmdline.unwrap_or("");
        Self {
            version: comparable(uname),
            installation: identify(cmdline, None),
            machine_id: None,
            os: os_id.map(String::from),
            spare: alternate_profile || is_spare([file_stem], cmdline),
            snapshot: false,
            exhausted: tries_left == Some(0),
        }
    }

    /// A kernel found in a distribution's own ESP directory, which has a
    /// command line and no version.
    pub fn from_loader_dir(id: &str, cmdline: &str) -> Self {
        Self {
            version: None,
            installation: identify(cmdline, None),
            machine_id: None,
            os: None,
            spare: id.ends_with("-previous") || is_spare([id], cmdline),
            snapshot: false,
            exhausted: false,
        }
    }

    fn normal(&self) -> bool {
        !self.spare && !self.snapshot && !self.exhausted
    }
}

/// One menu entry, as the pick sees it. Slices are in menu order.
pub struct Candidate<'a> {
    pub id: &'a str,
    /// The identifier `LoaderEntries` publishes, which a setting may name too
    pub listed: &'a str,
    pub aliases: &'a [String],
    pub kernel: Option<&'a KernelFacts>,
    /// Whether an automatic pick may take it: its files are there, and nothing
    /// has set it aside
    pub usable: bool,
    /// An entry that can't start: no setting and no rule picks it
    pub refused: bool,
    /// A memory tester, a shell and the like: Started by itself only when the
    /// menu holds nothing else
    pub tool: bool,
}

/// The entry that starts by itself; `None` only when there are no entries.
/// `matches_pattern` is `default_pattern`, `default_entry` the exact setting,
/// and `matches_loader_conf` the `default` line of `loader.conf`.
pub fn pick_default(
    entries: &[Candidate<'_>],
    matches_pattern: Option<&dyn Fn(&str) -> bool>,
    default_entry: Option<&str>,
    matches_loader_conf: Option<&dyn Fn(&str) -> bool>,
) -> Option<usize> {
    named_entry(entries, matches_pattern, default_entry)
        .or_else(|| loader_conf_entry(entries, matches_loader_conf?))
        .or_else(|| newest_kernel(entries))
        .or_else(|| {
            entries
                .iter()
                .position(|e| !e.refused && !e.tool)
                .or_else(|| entries.iter().position(|e| !e.refused))
        })
}

/// Whether a setting, `loader.conf`'s included, names an entry that can start.
pub fn names_an_entry(
    entries: &[Candidate<'_>],
    matches_pattern: Option<&dyn Fn(&str) -> bool>,
    default_entry: Option<&str>,
    matches_loader_conf: Option<&dyn Fn(&str) -> bool>,
) -> bool {
    named_entry(entries, matches_pattern, default_entry).is_some()
        || matches_loader_conf
            .and_then(|matches| loader_conf_entry(entries, matches))
            .is_some()
}

/// The entry a setting names, if one that can start does.
fn named_entry(
    entries: &[Candidate<'_>],
    matches_pattern: Option<&dyn Fn(&str) -> bool>,
    default_entry: Option<&str>,
) -> Option<usize> {
    if let Some(matches) = matches_pattern {
        // The highest id wins; the first listed wins a tie.
        let best = entries
            .iter()
            .enumerate()
            .filter(|(_, e)| !e.refused && matches(e.id))
            .reduce(|best, next| {
                if version_compare(next.1.id, best.1.id) == Ordering::Greater {
                    next
                } else {
                    best
                }
            });
        if let Some((idx, _)) = best {
            return Some(idx);
        }
    }

    if let Some(wanted) = default_entry {
        let first = |named: &dyn Fn(&Candidate<'_>) -> bool| {
            entries.iter().position(|e| !e.refused && named(e))
        };
        let found = first(&|e| e.id == wanted)
            // The identifier `bootctl list` shows, with or without its
            // `.conf` or `.efi`.
            .or_else(|| first(&|e| e.listed.eq_ignore_ascii_case(wanted)))
            .or_else(|| first(&|e| without_suffix(e.listed).eq_ignore_ascii_case(wanted)))
            // A UKI's UUID, short form or file name selects it when no entry
            // has that id.
            .or_else(|| first(&|e| e.aliases.iter().any(|a| a == wanted)))
            // A default written before 0.17 names the id as it was then, cut
            // at a `+` in the version.
            .or_else(|| first(&|e| id_before_0_17(e.id) == Some(wanted)));
        if found.is_some() {
            return found;
        }
    }

    None
}

/// The entry `loader.conf` names, the first listed one as in systemd-boot, or
/// the newest kernel of its kind. The line is often a tool's or an old choice
/// of an exact file, so it says which system and which flavor of kernel to
/// start, and doesn't hold the machine on last month's version.
fn loader_conf_entry(entries: &[Candidate<'_>], matches: &dyn Fn(&str) -> bool) -> Option<usize> {
    let named = entries.iter().position(|e| {
        let without_profile = e.listed.find(".efi@").map(|at| &e.listed[..at + 4]);
        e.usable
            && !e.refused
            && (matches(e.listed)
                || without_profile.is_some_and(matches)
                || matches(&without_suffix(e.listed)))
    })?;
    // proxmox-boot-tool writes `proxmox-*` there, and one entry's name only for
    // a kernel the operator pinned, which then starts whatever else is newer.
    if entries[named].listed.starts_with("proxmox-") && !matches("proxmox-") {
        return Some(named);
    }
    let Some(kernel) = entries[named].kernel.filter(|k| k.normal()) else {
        return Some(named);
    };
    let Some(version) = kernel.version.as_deref() else {
        return Some(named);
    };
    if kernel.installation == Installation::Unidentified {
        return Some(named);
    }
    let mut best = (named, version);
    for (i, entry) in entries.iter().enumerate() {
        let Some(other) = entry.kernel.filter(|k| entry.usable && k.normal()) else {
            continue;
        };
        let Some(candidate) = other.version.as_deref() else {
            continue;
        };
        if kernel.is(other)
            && kernel_flavor(candidate) == kernel_flavor(version)
            && version_compare(candidate, best.1) == Ordering::Greater
        {
            best = (i, candidate);
        }
    }
    Some(best.0)
}

/// What a version says about the kind of kernel, the numbers left out:
/// `arch` in `7.3.11-arch1-2`, `lts` in `7.1.5-1-lts`, `generic`, `default`.
/// A release candidate is of the kind it's a candidate for.
fn kernel_flavor(version: &str) -> String {
    version
        .split(|c: char| !c.is_ascii_alphabetic())
        .filter(|word| !word.is_empty() && !word.eq_ignore_ascii_case("rc"))
        .map(str::to_ascii_lowercase)
        .collect::<Vec<String>>()
        .join(" ")
}

/// Whether the menu has to wait for the operator: an entry is refused, no
/// setting names one that can start, and no kernel is left to start instead.
/// A snapshot is an older, read-only state, so it doesn't count as one.
/// Whatever else is listed, such as another loader, doesn't start by itself.
pub fn holds_for_refused(
    entries: &[Candidate<'_>],
    matches_pattern: Option<&dyn Fn(&str) -> bool>,
    default_entry: Option<&str>,
    matches_loader_conf: Option<&dyn Fn(&str) -> bool>,
) -> bool {
    entries.iter().any(|e| e.refused)
        && named_entry(entries, matches_pattern, default_entry).is_none()
        && matches_loader_conf
            .and_then(|matches| loader_conf_entry(entries, matches))
            .is_none()
        && !entries
            .iter()
            .any(|e| e.usable && e.kernel.is_some_and(|k| !k.snapshot))
}

/// The newest usable kernel of the default installation. When that one has
/// none left, the next listed installation's; without a normal kernel at all,
/// the first usable entry that isn't a tool, and a tool only after that. A
/// named boot loader goes before `EFI Fallback`, wherever each is listed.
pub fn newest_kernel(entries: &[Candidate<'_>]) -> Option<usize> {
    let kernels: Vec<(usize, &KernelFacts)> = entries
        .iter()
        .enumerate()
        .filter_map(|(i, e)| e.kernel.filter(|k| k.normal()).map(|k| (i, k)))
        .collect();

    let identified = |k: &KernelFacts| k.installation != Installation::Unidentified;
    // An entry with no identity can only be placed when there's no choice of
    // installations to place it in.
    let same = |a: &KernelFacts, b: &KernelFacts| {
        if identified(a) && identified(b) {
            return a.is(b);
        }
        let os_agrees = match (&a.os, &b.os) {
            (Some(x), Some(y)) => x.eq_ignore_ascii_case(y),
            _ => true,
        };
        let mut known = kernels.iter().map(|&(_, k)| k).filter(|k| identified(k));
        let one = [a, b]
            .into_iter()
            .find(|k| identified(k))
            .or_else(|| known.clone().next());
        os_agrees && one.is_none_or(|one| known.all(|k| one.is(k)))
    };

    for &(first, anchor) in &kernels {
        let members = kernels
            .iter()
            .filter(|(i, k)| entries[*i].usable && (*i == first || same(anchor, k)));
        // A first entry with no version can't be compared. It names a file the
        // distribution overwrites on update, so it stays.
        if anchor.version.is_none() && entries[first].usable {
            return Some(first);
        }
        let newest = members.reduce(|best, next| match (&best.1.version, &next.1.version) {
            (None, Some(_)) => next,
            (Some(b), Some(n)) if version_compare(n, b) == Ordering::Greater => next,
            _ => best,
        });
        if let Some(&(idx, _)) = newest {
            return Some(idx);
        }
    }

    let last_choice = |e: &Candidate<'_>| e.kernel.is_some_and(|k| k.exhausted || k.snapshot);
    // A tool is no operating system, so anything else that can start goes first.
    let fallback = |tools: bool| {
        entries
            .iter()
            .position(|e| e.usable && e.tool == tools && !last_choice(e))
            .or_else(|| entries.iter().position(|e| e.usable && e.tool == tools))
    };
    let picked = fallback(false).or_else(|| fallback(true))?;
    if entries[picked].id != GENERIC_FALLBACK {
        return Some(picked);
    }
    // The removable-media path holds whichever installer wrote it last, and
    // starting a shim there lets it rewrite the firmware's boot order.
    entries
        .iter()
        .position(|e| e.usable && !e.refused && !e.tool && is_named_loader(e.id))
        .or(Some(picked))
}

/// The entry for `\EFI\BOOT\BOOTX64.EFI` on LamBoot's own ESP.
const GENERIC_FALLBACK: &str = "fallback";

/// A distribution's GRUB, systemd-boot or Limine, on this disk or another.
fn is_named_loader(id: &str) -> bool {
    id == "grub"
        || ["grub-", "systemd-boot", "limine"]
            .iter()
            .any(|prefix| id.starts_with(prefix))
}
