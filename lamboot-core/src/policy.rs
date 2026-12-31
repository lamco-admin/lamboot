//! Layer: 4 — Policy & State.
//!
//! The policy's fields, parser and floor are in `policy_pure.rs`, where the
//! host tests reach them. This file reads `policy.toml` from the ESP and
//! applies the policy to the discovered entries.

use alloc::vec::Vec;

use uefi::Result;

pub(crate) use crate::policy_pure::{
    path_matches_pattern, DriversLegacyMode, EditRefusal, EditTarget, EditorRule,
    LoaderNativePeMode, Policy, PolicyClampReport,
};
use crate::{
    default_pick_pure::{self, pick_default},
    fs::Volume,
    policy_pure::{apply_policy_floor, loader_conf_default, parse_policy_toml},
};

/// Load policy from ESP and apply the compiled-in security floor.
/// Returns the clamped policy plus a report of any fields that were
/// adjusted (empty if the ESP policy was within bounds).
pub(crate) fn load_policy(esp: &mut Volume) -> Result<(Policy, Vec<PolicyClampReport>)> {
    let content = esp.read_to_string_str("/EFI/LamBoot/policy.toml")?;
    let mut policy = parse_policy_toml(&content);
    let clamps = apply_policy_floor(&mut policy);
    Ok((policy, clamps))
}

/// The `default` line of the ESP's `loader.conf`, which systemd-boot, Omarchy
/// and other tools keep. A missing file is the normal case.
pub(crate) fn read_loader_conf_default(content: &[u8]) -> Option<alloc::string::String> {
    loader_conf_default(core::str::from_utf8(content).ok()?)
}

fn names_loader_conf_default(id: &str, policy: &Policy) -> bool {
    policy
        .loader_conf_default
        .as_deref()
        .is_some_and(|pattern| path_matches_pattern(id, pattern))
}

/// The default entry among `boot_eligible`, indices into `entries` in menu
/// order. The rules are `default_pick_pure::pick_default`'s: `default_pattern`,
/// then `default_entry`, then `loader.conf`, then the newest kernel of the default installation.
/// `None` only when `boot_eligible` is empty.
pub(crate) fn select_default_entry(
    entries: &[crate::boot_types::BootEntry],
    boot_eligible: &[usize],
    policy: &Policy,
) -> Option<usize> {
    let listed = boot_eligible.iter().map(|&i| &entries[i]);
    let candidates: Vec<_> = listed.map(|e| e.candidate(!e.preflight_failed())).collect();
    let matches = |id: &str| {
        policy
            .default_pattern
            .as_deref()
            .is_some_and(|pattern| path_matches_pattern(id, pattern))
    };
    let matches_loader_conf = |id: &str| names_loader_conf_default(id, policy);
    pick_default(
        &candidates,
        Some(&matches),
        policy.default_entry.as_deref(),
        Some(&matches_loader_conf),
    )
    .map(|i| boot_eligible[i])
}

/// Whether nothing may start by itself because all there is was found on other
/// disks (`other_esp_pure::nothing_starts_itself`).
pub(crate) fn holds_for_other_disks(
    entries: &[crate::boot_types::BootEntry],
    policy: &Policy,
) -> bool {
    let elsewhere: Vec<bool> = entries
        .iter()
        .filter(|e| e.icon != crate::boot_types::Icon::Tools)
        .map(crate::boot_types::BootEntry::found_on_other_disk)
        .collect();
    let candidates: Vec<_> = entries
        .iter()
        .map(|e| e.candidate(!e.preflight_failed()))
        .collect();
    let matches = |id: &str| {
        policy
            .default_pattern
            .as_deref()
            .is_some_and(|pattern| path_matches_pattern(id, pattern))
    };
    let named = default_pick_pure::names_an_entry(
        &candidates,
        Some(&matches),
        policy.default_entry.as_deref(),
        Some(&|id: &str| names_loader_conf_default(id, policy)),
    );
    crate::other_esp_pure::nothing_starts_itself(&elsewhere, named)
}

/// Whether nothing may start by itself because of a refused entry
/// (`default_pick_pure::holds_for_refused`).
pub(crate) fn holds_for_refused(entries: &[crate::boot_types::BootEntry], policy: &Policy) -> bool {
    let candidates: Vec<_> = entries
        .iter()
        .map(|e| e.candidate(!e.preflight_failed()))
        .collect();
    let matches = |id: &str| {
        policy
            .default_pattern
            .as_deref()
            .is_some_and(|pattern| path_matches_pattern(id, pattern))
    };
    default_pick_pure::holds_for_refused(
        &candidates,
        Some(&matches),
        policy.default_entry.as_deref(),
        Some(&|id: &str| names_loader_conf_default(id, policy)),
    )
}
