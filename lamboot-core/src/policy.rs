//! Layer: 4 — Policy & State.
//!
//! The policy's fields, parser and floor are in `policy_pure.rs`, where the
//! host tests reach them. This file reads `policy.toml` from the ESP and
//! applies the policy to the discovered entries.

use alloc::vec::Vec;

use uefi::Result;

pub(crate) use crate::policy_pure::{
    path_matches_pattern, DriversLegacyMode, LoaderNativePeMode, Policy, PolicyClampReport,
};
use crate::{
    fs::Volume,
    policy_pure::{apply_policy_floor, parse_policy_toml},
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

/// v0.10 — Bug 22 Option E: select the default entry index honoring
/// policy precedence. Lookup order:
///
///   1. `policy.default_pattern` (glob over entry `id` across all entries):
///      if at least one boot-eligible entry matches, return the index of
///      the highest-`version_compare` match. Mirrors sd-boot's
///      `default <machine-id>*.conf` escape hatch (keszybz,
///      systemd#23669) for distros that emit `sort-key` inconsistently.
///
///   2. `policy.default_entry` (exact id match, current behavior):
///      returns the index of the first entry whose `id` matches. The
///      `boot_eligible` slice restricts the candidate set to entries
///      that are bootable (filters out tools/recovery if caller
///      pre-filtered).
///
///   3. Fall-through: caller picks the first boot-eligible entry by
///      sort order (the pre-v0.10 default).
///
/// The `boot_eligible` parameter is a slice of indices into `entries`
/// that the caller has already filtered as bootable. Returns `None`
/// when neither rule matches; callers must fall through to their own
/// "first entry" default.
///
/// Layer note: lives here (Policy & State, Layer 4) rather than in
/// `discovery` because it is policy application, not discovery. It names
/// only the pure `bls_parse::version_compare` (Layer 3) and the
/// `BootEntry` type (Layer 3 types) — no upward dependency.
pub(crate) fn select_default_entry(
    entries: &[crate::boot_types::BootEntry],
    boot_eligible: &[usize],
    policy: &Policy,
) -> Option<usize> {
    use core::cmp::Ordering;

    use crate::bls_parse::version_compare;

    // Rule 1: default_pattern glob over entry.id (highest version wins).
    if let Some(pattern) = policy.default_pattern.as_deref() {
        let mut best: Option<(usize, &str)> = None;
        for &idx in boot_eligible {
            let entry = &entries[idx];
            if path_matches_pattern(&entry.id, pattern) {
                // Use entry.id as the version-comparable string when
                // no explicit version field is available on BootEntry.
                // version_compare handles arbitrary strings; in the
                // BLS-entry case the id is `bls-<filename-stem>` which
                // sorts roughly version-like (`bls-debian-7.0.7` >
                // `bls-debian-6.19.11`). Refinement to read the
                // underlying BLS version is deferred — id-based works
                // for the documented use cases.
                let pick = match best {
                    None => true,
                    Some((_, current_best_id)) => {
                        version_compare(&entry.id, current_best_id) == Ordering::Greater
                    }
                };
                if pick {
                    best = Some((idx, &entry.id));
                }
            }
        }
        if let Some((idx, _)) = best {
            return Some(idx);
        }
    }

    // Rule 2: default_entry exact id match (current behavior).
    if let Some(default_id) = policy.default_entry.as_deref() {
        for &idx in boot_eligible {
            if entries[idx].id == default_id {
                return Some(idx);
            }
        }
        // A default written before 0.17 names the id as it was then, cut at
        // a `+` in the version. The exact id wins when both exist.
        for &idx in boot_eligible {
            if crate::bls_parse::id_before_0_17(&entries[idx].id) == Some(default_id) {
                return Some(idx);
            }
        }
    }

    None
}
