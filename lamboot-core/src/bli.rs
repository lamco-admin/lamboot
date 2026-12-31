//! Layer: 4 — Policy & State.
//!
//! systemd's Boot Loader Interface (BOOT_LOADER_INTERFACE.md in systemd's docs): the EFI
//! variables under vendor GUID 4a67b082-0a4c-41cf-b6c7-440b29bb8c4f through
//! which `bootctl`, `systemctl reboot --boot-loader-entry=` and
//! `systemd-analyze` talk to the boot loader. LamBoot reads the requests the
//! OS leaves (the default and preferred entry, a one-shot entry, the menu
//! timeout and a one-shot timeout) and publishes what it found and how it
//! booted. The vocabulary lives in `bli_pure`.
//!
//! The variables LamBoot publishes here are volatile, as the interface
//! defines them, so they describe only the boot in progress and never linger
//! into a boot by another loader. `LoaderInfo`, `LoaderEntrySelected` and
//! `LoaderBootCountPath` are volatile too; `health.rs` writes them.

use alloc::{format, string::String, vec::Vec};
use core::sync::atomic::{AtomicU64, Ordering};

use uefi::{
    cstr16, guid,
    runtime::{self, VariableAttributes, VariableVendor},
    CStr16,
};

use crate::bli_pure::{self, PickedBy, SetAside, TimeoutRequest};

pub(crate) const LOADER_VENDOR: &VariableVendor =
    &VariableVendor(guid!("4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"));

const VOLATILE: VariableAttributes =
    VariableAttributes::BOOTSERVICE_ACCESS.union(VariableAttributes::RUNTIME_ACCESS);

/// What the OS asked of this boot. The one-shot requests are removed as they
/// are read, so they take effect once, as the interface requires.
#[derive(Debug, Default)]
pub(crate) struct OsRequests {
    pub one_shot_entry: Option<String>,
    pub preferred_entry: Option<String>,
    pub default_entry: Option<String>,
    pub timeout: Option<TimeoutRequest>,
    pub timeout_one_shot: Option<TimeoutRequest>,
    /// `LoaderEntryLastBooted`, which `@saved` stands for
    pub last_booted: Option<String>,
    /// `LoaderConfigConsoleMode`: the text console mode number
    pub console_mode: Option<usize>,
    /// `LoaderEntrySysFail`, read only after a system failure
    pub system_failure_entry: Option<String>,
}

impl OsRequests {
    /// The menu timeout these requests ask for, in LamBoot's milliseconds
    /// (0 holds at the menu), with the one-shot value winning.
    pub(crate) fn timeout_ms(&self) -> Option<u32> {
        self.timeout_one_shot
            .map(|t| bli_pure::timeout_ms(t, true))
            .or_else(|| self.timeout.map(|t| bli_pure::timeout_ms(t, false)))
    }
}

/// Read the OS's requests, removing the one-shot ones. After a failed
/// firmware update, `LoaderSysFailReason` says so and the entry the OS set
/// aside for that case is asked for too.
pub(crate) fn take_os_requests(update_failed: bool) -> OsRequests {
    if update_failed {
        set_volatile(
            cstr16!("LoaderSysFailReason"),
            &bli_pure::utf16_nul(crate::sysfail_pure::FIRMWARE_UPDATE_REASON),
        );
    }
    // One-shot requests are removed once read, even when unreadable or empty,
    // so a malformed one can't sit in NVRAM for every later boot. With no
    // variable there, the delete fails harmlessly.
    let one_shot_entry = read_string(cstr16!("LoaderEntryOneShot"));
    let _ = runtime::delete_variable(cstr16!("LoaderEntryOneShot"), LOADER_VENDOR);
    let timeout_one_shot = read_string(cstr16!("LoaderConfigTimeoutOneShot"))
        .and_then(|s| bli_pure::parse_timeout(&s));
    let _ = runtime::delete_variable(cstr16!("LoaderConfigTimeoutOneShot"), LOADER_VENDOR);
    OsRequests {
        one_shot_entry,
        preferred_entry: read_string(cstr16!("LoaderEntryPreferred")),
        default_entry: read_string(cstr16!("LoaderEntryDefault")),
        timeout: read_string(cstr16!("LoaderConfigTimeout"))
            .and_then(|s| bli_pure::parse_timeout(&s)),
        timeout_one_shot,
        last_booted: read_string(cstr16!("LoaderEntryLastBooted")),
        console_mode: read_string(cstr16!("LoaderConfigConsoleMode"))
            .and_then(|s| s.trim().parse().ok()),
        system_failure_entry: update_failed
            .then(|| read_string(cstr16!("LoaderEntrySysFail")))
            .flatten(),
    }
}

/// Keep `LoaderEntryLastBooted` for `@saved` (`bli_pure::last_booted`).
pub(crate) fn remember_booted(req: &OsRequests, booted: &str) {
    let name = cstr16!("LoaderEntryLastBooted");
    // Read again: an entry that failed to start may have been recorded.
    let saved = read_string(name);
    match bli_pure::last_booted(
        req.one_shot_entry.as_deref(),
        req.preferred_entry.as_deref(),
        req.default_entry.as_deref(),
        saved.as_deref(),
        booted,
    ) {
        bli_pure::LastBooted::Keep => {}
        bli_pure::LastBooted::Store => {
            let _ = runtime::set_variable(
                name,
                LOADER_VENDOR,
                VariableAttributes::NON_VOLATILE | VOLATILE,
                &bli_pure::utf16_nul(booted),
            );
        }
        bli_pure::LastBooted::Remove => {
            let _ = runtime::delete_variable(name, LOADER_VENDOR);
        }
    }
}

/// Apply the OS's requests to the policy for this boot: the requested entry
/// becomes the default and the requested timeout replaces the policy's, as a
/// `bootctl` setting overrides `loader.conf` in systemd-boot. Each one taken
/// is recorded in the trust log, so an audit shows the OS chose the entry.
pub(crate) fn apply_os_requests(
    mut policy: crate::policy::Policy,
    entries: &[crate::boot_types::BootEntry],
    ids: &[String],
    req: &OsRequests,
    trust_log: &mut crate::trust_log::TrustLog,
) -> crate::policy::Policy {
    use crate::trust_log::TrustEvent;

    let own: Vec<String> = entries.iter().map(|e| e.id.clone()).collect();
    let aliases: Vec<Vec<String>> = entries
        .iter()
        .map(|e| match &e.kind {
            crate::boot_types::EntryKind::Uki { aliases, .. } => aliases.clone(),
            _ => Vec::new(),
        })
        .collect();
    let exhausted: Vec<bool> = entries
        .iter()
        .map(|e| {
            e.bls_filename
                .as_deref()
                .is_some_and(bli_pure::boot_count_exhausted)
                || e.uki_tries_exhausted()
        })
        .collect();
    let asked = req.system_failure_entry.is_some()
        || req.one_shot_entry.is_some()
        || req.preferred_entry.is_some()
        || req.default_entry.is_some();
    let resolve = |request: &Option<String>| match request.as_deref() {
        Some(name) if name.eq_ignore_ascii_case(bli_pure::SAVED_ENTRY) => req.last_booted.clone(),
        other => other.map(String::from),
    };
    let refused: Vec<bool> = entries.iter().map(|e| e.needs_addon).collect();
    // A request that names only a refused entry falls through to the next one,
    // and in the end to the normal choice; the log says why.
    for (by, request) in [
        (PickedBy::SystemFailure, &req.system_failure_entry),
        (PickedBy::OneShot, &req.one_shot_entry),
        (PickedBy::Preferred, &req.preferred_entry),
        (PickedBy::Default, &req.default_entry),
    ] {
        let name = resolve(request);
        let named = |refused: &[bool]| {
            let name = name.as_deref();
            let aside = SetAside {
                refused,
                ..SetAside::default()
            };
            let requests = bli_pure::Requests {
                one_shot: name,
                ..bli_pure::Requests::default()
            };
            bli_pure::pick_entry(ids, &own, &aliases, aside, requests)
        };
        if let (Some((idx, _)), None) = (named(&[]), named(&refused)) {
            trust_log.record(
                TrustEvent::new("bli_entry_request_refused")
                    .with_path(&ids[idx])
                    .with_note(&format!("variable={} reason=needs_addon", by.variable())),
            );
        }
    }
    let system_failure = resolve(&req.system_failure_entry);
    let one_shot = resolve(&req.one_shot_entry);
    let preferred = resolve(&req.preferred_entry);
    let default = resolve(&req.default_entry);
    match bli_pure::pick_entry(
        ids,
        &own,
        &aliases,
        SetAside {
            exhausted: &exhausted,
            refused: &refused,
        },
        bli_pure::Requests {
            system_failure: system_failure.as_deref(),
            one_shot: one_shot.as_deref(),
            preferred: preferred.as_deref(),
            default: default.as_deref(),
        },
    ) {
        Some((idx, by)) => {
            policy.default_entry = Some(entries[idx].id.clone());
            policy.default_pattern = None;
            trust_log.record(
                TrustEvent::new("bli_entry_requested")
                    .with_path(&ids[idx])
                    .with_note(&format!(
                        "variable={} entry_id={}",
                        by.variable(),
                        entries[idx].id
                    )),
            );
        }
        None if asked => {
            trust_log.record(
                TrustEvent::new("bli_entry_request_unmatched").with_note(&format!(
                    "sysfail={} one_shot={} preferred={} default={}",
                    req.system_failure_entry.as_deref().unwrap_or("-"),
                    req.one_shot_entry.as_deref().unwrap_or("-"),
                    req.preferred_entry.as_deref().unwrap_or("-"),
                    req.default_entry.as_deref().unwrap_or("-"),
                )),
            );
        }
        None => {}
    }
    if let Some(ms) = req.timeout_ms() {
        policy.default_timeout_ms = ms;
        let variable = if req.timeout_one_shot.is_some() {
            "LoaderConfigTimeoutOneShot"
        } else {
            "LoaderConfigTimeout"
        };
        trust_log.record(
            TrustEvent::new("bli_timeout_requested")
                .with_note(&format!("variable={variable} timeout_ms={ms}")),
        );
    }
    policy
}

/// Measure SMBIOS into PCR 1 and say so in `LoaderPcrSMBIOS`, unless an
/// earlier loader already did: extending PCR 1 twice would change its value.
/// `systemd-stub` looks for the variable too. Returns whether it's measured.
pub(crate) fn measure_smbios(tpm: &crate::tpm::TpmContext) -> bool {
    let name = cstr16!("LoaderPcrSMBIOS");
    if read_string(name).is_some() {
        return true;
    }
    let Some(table) = crate::smbios::structure_table() else {
        return false;
    };
    let measured = tpm.measure_smbios(table);
    if measured {
        set_volatile(name, &bli_pure::utf16_nul("1"));
    }
    measured
}

/// `LoaderEntries`: every entry identifier, in menu order.
pub(crate) fn publish_entries(ids: &[String]) {
    if ids.is_empty() {
        // An empty write is a delete in UEFI, which fails when there's
        // nothing to delete; no entries means no variable.
        let _ = runtime::delete_variable(cstr16!("LoaderEntries"), LOADER_VENDOR);
        return;
    }
    set_volatile(cstr16!("LoaderEntries"), &bli_pure::utf16_nul_list(ids));
}

/// The variables that describe LamBoot and the machine for this boot.
pub(crate) fn publish_boot_info(
    esp_partition_guid: Option<uefi::Guid>,
    tpm_active_banks: u32,
    smbios_measured: bool,
) {
    let layout = crate::firmware_report::keyboard_language();
    if let Some(ref language) = layout {
        set_volatile(
            cstr16!("LoaderKeyboardLayout"),
            &bli_pure::utf16_nul(language),
        );
    }
    set_volatile(
        cstr16!("LoaderFeatures"),
        &bli_pure::features(layout.is_some(), smbios_measured).to_le_bytes(),
    );
    if let Some(guid) = esp_partition_guid {
        // systemd mounts this ESP at /boot (when empty) and gpt-auto
        // discovery starts from it.
        set_volatile(
            cstr16!("LoaderDevicePartUUID"),
            &bli_pure::utf16_nul(&format!("{guid}")),
        );
    }
    if let Some(path) = image_file_path() {
        set_volatile(
            cstr16!("LoaderImageIdentifier"),
            &bli_pure::utf16_nul(&path),
        );
    }
    let fw_rev = uefi::system::firmware_revision();
    let firmware_info = format!(
        "{} {}.{:02}",
        uefi::system::firmware_vendor(),
        fw_rev >> 16,
        fw_rev & 0xFFFF
    );
    set_volatile(
        cstr16!("LoaderFirmwareInfo"),
        &bli_pure::utf16_nul(&firmware_info),
    );
    let spec = uefi::system::uefi_revision();
    set_volatile(
        cstr16!("LoaderFirmwareType"),
        &bli_pure::utf16_nul(&format!("UEFI {}.{:02}", spec.major(), spec.minor())),
    );
    set_volatile(
        cstr16!("LoaderTpm2ActivePcrBanks"),
        &bli_pure::utf16_nul(&format!("{tpm_active_banks:x}")),
    );
    let start = START_USEC.load(Ordering::Relaxed);
    if start != 0 {
        set_volatile(
            cstr16!("LoaderTimeInitUSec"),
            &bli_pure::utf16_nul(&format!("{start}")),
        );
    }
}

/// `LoaderTimeExecUSec`, just before LamBoot hands over to the entry, so
/// `systemd-analyze` can show the time spent in the firmware and in LamBoot.
pub(crate) fn publish_exec_time() {
    if let Some(us) = cpu_usec() {
        set_volatile(
            cstr16!("LoaderTimeExecUSec"),
            &bli_pure::utf16_nul(&format!("{us}")),
        );
    }
}

/// Microseconds since reset when LamBoot started; 0 until `note_start`.
static START_USEC: AtomicU64 = AtomicU64::new(0);

/// Record LamBoot's start time. Called first thing in `efi_main`, so
/// `LoaderTimeInitUSec` is the time the firmware took to reach LamBoot.
pub(crate) fn note_start() {
    if let Some(us) = cpu_usec() {
        START_USEC.store(us, Ordering::Relaxed);
    }
}

fn read_string(name: &CStr16) -> Option<String> {
    let (data, _) = runtime::get_variable_boxed(name, LOADER_VENDOR).ok()?;
    bli_pure::decode_utf16_nul(&data).filter(|s| !s.is_empty())
}

/// Write a volatile variable. Best-effort: an interface variable that can't
/// be written costs the OS a convenience, never the boot.
fn set_volatile(name: &CStr16, data: &[u8]) {
    if let Err(e) = runtime::set_variable(name, LOADER_VENDOR, VOLATILE, data) {
        log::warn!(
            "Boot Loader Interface: couldn't set {name}: {:?}",
            e.status()
        );
    }
}

/// LamBoot's own path on its volume, from its loaded-image device path (the
/// file-path nodes joined), as `LoaderImageIdentifier` expects.
fn image_file_path() -> Option<String> {
    use uefi::proto::{device_path::DevicePathNodeEnum, loaded_image::LoadedImage};
    let image =
        uefi::boot::open_protocol_exclusive::<LoadedImage>(uefi::boot::image_handle()).ok()?;
    let dp = image.file_path()?;
    let mut path = String::new();
    for node in dp.node_iter() {
        if let Ok(DevicePathNodeEnum::MediaFilePath(fp)) = node.as_enum() {
            let units: Vec<u16> = fp.path_name().to_vec();
            let part = String::from_utf16(&units).ok()?;
            path.push_str(part.trim_end_matches('\0'));
        }
    }
    (!path.is_empty()).then_some(path)
}

/// Microseconds since the CPU's counter started (at reset), as systemd-boot
/// measures `LoaderTime*USec`. On x86_64 the TSC, calibrated once against a
/// 1 ms stall; on aarch64 the generic timer, whose frequency the CPU reports.
pub(crate) fn cpu_usec() -> Option<u64> {
    #[cfg(target_arch = "x86_64")]
    {
        static TICKS_PER_USEC: AtomicU64 = AtomicU64::new(0);
        let mut per_us = TICKS_PER_USEC.load(Ordering::Relaxed);
        if per_us == 0 {
            let before = rdtsc();
            uefi::boot::stall(core::time::Duration::from_micros(1000));
            let after = rdtsc();
            per_us = after.saturating_sub(before) / 1000;
            if per_us == 0 {
                return None;
            }
            TICKS_PER_USEC.store(per_us, Ordering::Relaxed);
        }
        Some(rdtsc() / per_us)
    }
    #[cfg(target_arch = "aarch64")]
    {
        let (count, freq): (u64, u64);
        // SAFETY: Reading CNTVCT_EL0 and CNTFRQ_EL0 has no side effects, and
        // UEFI runs at EL1 or EL2, where both are readable.
        unsafe {
            core::arch::asm!("mrs {}, cntvct_el0", out(reg) count, options(nomem, nostack));
            core::arch::asm!("mrs {}, cntfrq_el0", out(reg) freq, options(nomem, nostack));
        }
        let per_us = freq / 1_000_000;
        (per_us != 0).then(|| count / per_us)
    }
}

#[cfg(target_arch = "x86_64")]
fn rdtsc() -> u64 {
    // SAFETY: RDTSC only reads the time-stamp counter; it touches no memory
    // and every x86_64 CPU UEFI runs on has it.
    unsafe { core::arch::x86_64::_rdtsc() }
}
