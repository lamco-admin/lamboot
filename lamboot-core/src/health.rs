//! Layer: 4 — Policy & State.
//!
//! Boot health monitoring via UEFI NVRAM variables.
//!
//! Implements a state machine for crash detection and recovery:
//!   Fresh → Booting → BootedOK (success), or back to Fresh on a handoff
//!
//! All variables use vendor GUID 4C414D42-4F4F-5400-0000-000000000001
//! ("LAMBOOT") and are readable from the Proxmox host via OVMF_VARS.fd.

use uefi::{
    guid,
    prelude::*,
    runtime,
    runtime::{ResetType, VariableAttributes, VariableVendor},
    CStr16, Result,
};

/// LamBoot vendor GUID: 4C414D42-4F4F-5400-0000-000000000001
pub(crate) const LAMBOOT_VENDOR: &VariableVendor =
    &VariableVendor(guid!("4c414d42-4f4f-5400-0000-000000000001"));

/// Boot Loader Interface vendor GUID (systemd-boot compatible)
const LOADER_VENDOR: &VariableVendor =
    &VariableVendor(guid!("4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"));

// LamBoot-specific variables
const STATE_VAR: &CStr16 = cstr16!("LamBootState");
const CRASH_COUNTER_VAR: &CStr16 = cstr16!("LamBootCrashCount");
const LAST_ENTRY_VAR: &CStr16 = cstr16!("LamBootLastEntry");
const TIMESTAMP_VAR: &CStr16 = cstr16!("LamBootTimestamp");
const SUCCESS_SEEN_VAR: &CStr16 = cstr16!("LamBootSuccessSeen");
const VERSION_VAR: &CStr16 = cstr16!("LamBootVersion");

// Boot Loader Interface variables (systemd-boot compatible)
const LOADER_INFO_VAR: &CStr16 = cstr16!("LoaderInfo");
const LOADER_ENTRY_SELECTED_VAR: &CStr16 = cstr16!("LoaderEntrySelected");
const LOADER_BOOT_COUNT_PATH_VAR: &CStr16 = cstr16!("LoaderBootCountPath");

const ATTRS: VariableAttributes = VariableAttributes::NON_VOLATILE
    .union(VariableAttributes::BOOTSERVICE_ACCESS)
    .union(VariableAttributes::RUNTIME_ACCESS);

/// What the Boot Loader Interface asks of a variable the loader sets.
const VOLATILE: VariableAttributes =
    VariableAttributes::BOOTSERVICE_ACCESS.union(VariableAttributes::RUNTIME_ACCESS);

// Version constants come from `crate::version` — the single source of
// truth derived from CARGO_PKG_VERSION. Never reintroduce a literal
// version here. See `version.rs` for the rule and the Bug 20 history.
use crate::{
    boot_health_pure::{counter_at_start, BootState},
    version::{loader_info_utf16le, VERSION_PACKED_U32},
};

/// Read the current boot state from NVRAM
pub(crate) fn get_state() -> BootState {
    let mut buf = [0u8; 1];
    match runtime::get_variable(STATE_VAR, LAMBOOT_VENDOR, &mut buf) {
        Ok((data, _)) if !data.is_empty() => BootState::from_u8(data[0]),
        _ => BootState::Fresh,
    }
}

/// Write boot state to NVRAM
fn set_state(state: BootState) -> Result {
    runtime::set_variable(STATE_VAR, LAMBOOT_VENDOR, ATTRS, &[state as u8])?;
    Ok(())
}

/// Get the current crash counter
pub(crate) fn get_crash_counter() -> u8 {
    let mut buf = [0u8; 1];
    match runtime::get_variable(CRASH_COUNTER_VAR, LAMBOOT_VENDOR, &mut buf) {
        Ok((data, _)) if !data.is_empty() => data[0],
        _ => 0,
    }
}

/// The entry the previous boot started, as `record_boot_entry` left it.
pub(crate) fn last_boot_entry() -> Option<alloc::string::String> {
    // Boxed: A UKI's id is its file name, which has no short limit.
    let (data, _) = runtime::get_variable_boxed(LAST_ENTRY_VAR, LAMBOOT_VENDOR).ok()?;
    core::str::from_utf8(&data)
        .ok()
        .filter(|id| !id.is_empty())
        .map(Into::into)
}

/// Write the current EFI timestamp to NVRAM
fn write_timestamp() -> Result {
    match uefi::runtime::get_time() {
        Ok(time) => {
            // Pack as 8 bytes: year(2) month(1) day(1) hour(1) min(1) sec(1) pad(1)
            let bytes = [
                (time.year() & 0xFF) as u8,
                (time.year() >> 8) as u8,
                time.month(),
                time.day(),
                time.hour(),
                time.minute(),
                time.second(),
                0, // padding
            ];
            runtime::set_variable(TIMESTAMP_VAR, LAMBOOT_VENDOR, ATTRS, &bytes)?;
        }
        Err(_) => {
            // No RTC available — write zeros
            runtime::set_variable(TIMESTAMP_VAR, LAMBOOT_VENDOR, ATTRS, &[0u8; 8])?;
        }
    }
    Ok(())
}

/// Set Boot Loader Interface variables (systemd-boot compatible).
/// The strings are built from `crate::version` so they always match the
/// shipping binary; never re-introduce a literal version here (Bug 20).
fn set_loader_info() -> Result {
    // These describe the boot in progress only. 0.17.1 and earlier wrote them
    // non-volatile, which also makes the firmware refuse a volatile write (by
    // LamBoot, or by a loader LamBoot starts) until the old one is gone.
    for name in [
        LOADER_INFO_VAR,
        LOADER_ENTRY_SELECTED_VAR,
        LOADER_BOOT_COUNT_PATH_VAR,
    ] {
        let _ = runtime::delete_variable(name, LOADER_VENDOR);
    }

    // LoaderInfo — UTF-16LE "LamBoot X.Y.Z\0", read by systemd-boot's bootctl
    let info = loader_info_utf16le();
    runtime::set_variable(LOADER_INFO_VAR, LOADER_VENDOR, VOLATILE, &info)?;

    // LamBootVersion — machine-readable packed u32 for fleet tooling
    runtime::set_variable(
        VERSION_VAR,
        LAMBOOT_VENDOR,
        ATTRS,
        &VERSION_PACKED_U32.to_le_bytes(),
    )?;

    Ok(())
}

/// Assess boot health on startup. Returns the crash counter value.
///
/// State machine (`boot_health_pure::counter_at_start`):
/// - Previous state Booting → crash detected → increment counter
/// - Previous state BootedOK → success → reset counter
/// - Previous state Fresh → a handoff or nothing stored → keep counter
/// - Sets state to Booting, writes timestamp, sets loader info
///
/// Infallible by design: NVRAM persistence is best-effort (a read-only or full
/// variable store must never abort an otherwise-bootable machine), so the
/// computed crash count is always returned — never an error.
pub(crate) fn assess_boot_health() -> u8 {
    // vmgenid check: if VM generation changed (snapshot restore, template clone),
    // reset state to Fresh to avoid false crash loop detection
    if let Some(current_genid) = crate::partitions::read_vmgenid() {
        let stored_genid = get_vmgenid();
        if stored_genid.is_none() || stored_genid.as_ref() != Some(&current_genid) {
            log::info!("VM generation ID changed — resetting boot state");
            // NVRAM persistence is best-effort: a read-only / full variable
            // store must not abort an otherwise-bootable machine. Health
            // tracking degrades gracefully when it can't write.
            let _ = set_state(BootState::Fresh);
            let _ = runtime::set_variable(CRASH_COUNTER_VAR, LAMBOOT_VENDOR, ATTRS, &[0]);
            let _ = set_vmgenid(&current_genid);
            let _ = write_timestamp();
            let _ = set_loader_info();
            return 0;
        }
    }

    let prev_state = get_state();
    let counter = counter_at_start(prev_state, get_crash_counter());

    match prev_state {
        BootState::Booting => {
            log::warn!("Previous boot did not complete. Crash counter: {counter}");
        }
        BootState::BootedOK => {
            // Only the running system writes BootedOK, so seeing it proves
            // this machine reports its good boots. See `success_reporting_seen`.
            if !success_reporting_seen() {
                let _ = runtime::set_variable(SUCCESS_SEEN_VAR, LAMBOOT_VENDOR, ATTRS, &[1]);
            }
        }
        BootState::Fresh => {}
        BootState::CrashLoop => {
            log::error!("System is in crash loop state. Counter: {counter}");
        }
    }

    // Write updated counter + transition to Booting. Both are best-effort:
    // a machine that cannot persist health bookkeeping (read-only OVMF_VARS,
    // exhausted variable store, locked-down firmware) is still bootable, so
    // these writes must never abort the boot. The computed crash count is
    // returned regardless — when persistence fails the next boot simply sees
    // stale state, which is far better than refusing to boot at phase 1.
    let _ = runtime::set_variable(CRASH_COUNTER_VAR, LAMBOOT_VENDOR, ATTRS, &[counter]);
    let _ = set_state(BootState::Booting);

    // Record timestamp and loader info
    let _ = write_timestamp();
    let _ = set_loader_info();

    log::info!("Boot health: prev={prev_state:?}, crash_counter={counter}");
    counter
}

/// Where Linux can't change EFI variables (U-Boot), it can't write `BootedOK`.
/// `lamboot-mark-success.service` leaves this file on the ESP there instead.
const GOOD_START_NOTE: &str = "/EFI/LamBoot/reports/good-start";

/// Take the running system's note that the previous boot went well, and return
/// the crash counter that follows from it.
///
/// The note counts only once it's deleted. One that stays, on a read-only ESP
/// say, would call every later boot good, the failed ones too.
pub(crate) fn take_good_start_note(esp: &mut crate::fs::Volume, counter: u8) -> u8 {
    if !esp.exists_str(GOOD_START_NOTE) {
        return counter;
    }
    let Ok(note) = crate::fs_backend::PathBuf::from_str(GOOD_START_NOTE) else {
        return counter;
    };
    let deleted = crate::fs_writer::EspWriter::new(esp)
        .is_some_and(|mut writer| writer.delete(note.as_path()).is_ok());
    if !deleted {
        log::warn!("{GOOD_START_NOTE} can't be deleted, so it isn't counted");
        return counter;
    }
    let _ = runtime::set_variable(CRASH_COUNTER_VAR, LAMBOOT_VENDOR, ATTRS, &[0]);
    if !success_reporting_seen() {
        let _ = runtime::set_variable(SUCCESS_SEEN_VAR, LAMBOOT_VENDOR, ATTRS, &[1]);
    }
    log::info!("The previous boot left a note that it went well: crash_counter=0");
    0
}

/// Whether this machine has ever reported a good boot back to LamBoot.
///
/// The crash counter counts boots that weren't marked good, and only
/// `lamboot-mark-success.service` marks them. On a system without that
/// service (an install from before it existed, an OS it doesn't run on) the
/// counter climbs on every boot and means nothing. A decision that takes an
/// entry away from the operator's default must not rest on it there: VM 133
/// arrived at its first 0.17.0 boot with a counter of 15 from such an
/// install, and had its newest kernel set aside for the one before.
pub(crate) fn success_reporting_seen() -> bool {
    let mut buf = [0u8; 1];
    matches!(
        runtime::get_variable(SUCCESS_SEEN_VAR, LAMBOOT_VENDOR, &mut buf),
        Ok((data, _)) if data.first() == Some(&1)
    )
}

/// Check if we're in a crash loop based on the threshold
pub(crate) fn is_crash_loop(threshold: u8) -> bool {
    get_crash_counter() >= threshold
}

/// Record which entry we're about to boot: LamBoot's own id in
/// `LamBootLastEntry`, and the Boot Loader Interface identifier (`bli_id`, the
/// one `LoaderEntries` lists and `bootctl` shows) in `LoaderEntrySelected`.
pub(crate) fn record_boot_entry(entry_id: &str, bli_id: &str) -> Result {
    let bytes = entry_id.as_bytes();
    let len = bytes.len().min(128);
    runtime::set_variable(LAST_ENTRY_VAR, LAMBOOT_VENDOR, ATTRS, &bytes[..len])?;

    let _ = runtime::set_variable(
        LOADER_ENTRY_SELECTED_VAR,
        LOADER_VENDOR,
        VOLATILE,
        &crate::bli_pure::utf16_nul(bli_id),
    );

    Ok(())
}

/// A boot handed to another loader, until it comes back.
pub(crate) struct Handoff {
    entry: Option<alloc::string::String>,
}

/// Just before starting another loader or Windows: Don't let the next boot
/// count this one as a crash, and leave `LamBootLastEntry` at the entry the
/// boots before it started, which is the one a crash loop sets aside.
pub(crate) fn hand_off(previous_entry: Option<&str>) -> Handoff {
    let entry = last_boot_entry();
    store_last_entry(previous_entry);
    let _ = set_state(BootState::Fresh);
    Handoff { entry }
}

impl Handoff {
    /// The image came back, so the boot is judged like any other.
    pub(crate) fn returned(self) {
        store_last_entry(self.entry.as_deref());
        let _ = set_state(BootState::Booting);
    }
}

fn store_last_entry(entry: Option<&str>) {
    let _ = match entry {
        Some(id) => runtime::set_variable(LAST_ENTRY_VAR, LAMBOOT_VENDOR, ATTRS, id.as_bytes()),
        None => runtime::delete_variable(LAST_ENTRY_VAR, LAMBOOT_VENDOR),
    };
}

/// Set the LoaderBootCountPath variable (for systemd-bless-boot compatibility)
pub(crate) fn set_boot_count_path(path: &str) -> Result {
    let bytes = path.as_bytes();
    let len = bytes.len().min(256);
    let mut utf16_buf = alloc::vec::Vec::with_capacity((len + 1) * 2);
    for &b in &bytes[..len] {
        utf16_buf.push(b);
        utf16_buf.push(0);
    }
    utf16_buf.push(0);
    utf16_buf.push(0);
    runtime::set_variable(
        LOADER_BOOT_COUNT_PATH_VAR,
        LOADER_VENDOR,
        VOLATILE,
        &utf16_buf,
    )?;
    Ok(())
}

/// Mark boot as successful — state → BootedOK, counter → 0
pub(crate) fn mark_boot_success() -> Result {
    set_state(BootState::BootedOK)?;
    runtime::set_variable(CRASH_COUNTER_VAR, LAMBOOT_VENDOR, ATTRS, &[0])?;
    let _ = write_timestamp();
    log::info!("Boot marked successful, counter cleared");
    Ok(())
}

/// Clear the crash counter after a *deterministic* boot failure — one that
/// retrying can never fix (e.g. a Secure Boot `db` reject of an unauthenticated
/// kernel under ActiveDirect). Such a failure must not accumulate toward
/// crash-loop recovery: recovery would churn NVRAM and re-select the same
/// unbootable entry to no avail. Unlike [`mark_boot_success`], this leaves
/// `BootState` untouched — the boot did NOT succeed; it failed in a way the
/// operator must resolve out-of-band, so it simply must not count as a crash.
pub(crate) fn clear_crash_counter_deterministic() -> Result {
    runtime::set_variable(CRASH_COUNTER_VAR, LAMBOOT_VENDOR, ATTRS, &[0])?;
    log::info!("Deterministic boot failure — crash counter cleared (not a crash)");
    Ok(())
}

// --- vmgenid NVRAM Storage ---

const VMGENID_VAR: &CStr16 = cstr16!("LamBootVmGenId");

fn get_vmgenid() -> Option<[u8; 16]> {
    let mut buf = [0u8; 16];
    match runtime::get_variable(VMGENID_VAR, LAMBOOT_VENDOR, &mut buf) {
        Ok((data, _)) if data.len() == 16 => {
            let mut arr = [0u8; 16];
            arr.copy_from_slice(data);
            Some(arr)
        }
        _ => None,
    }
}

fn set_vmgenid(genid: &[u8; 16]) -> Result {
    runtime::set_variable(VMGENID_VAR, LAMBOOT_VENDOR, ATTRS, genid)?;
    Ok(())
}

// --- System Recovery Actions ---

/// EFI Global Variable GUID (for OsIndications)
const EFI_GLOBAL_VARIABLE: &VariableVendor =
    &VariableVendor(guid!("8be4df61-93ca-11d2-aa0d-00e098032b8c"));

const OS_INDICATIONS_VAR: &CStr16 = cstr16!("OsIndications");
const OS_INDICATIONS_SUPPORTED_VAR: &CStr16 = cstr16!("OsIndicationsSupported");

/// Bit 0 of OsIndications: request firmware UI on next boot
const EFI_OS_INDICATIONS_BOOT_TO_FW_UI: u64 = 1;

/// Reboot into UEFI firmware setup (BIOS menu).
/// Sets OsIndications variable to request firmware UI, then cold resets.
/// This function does not return.
pub(crate) fn reboot_to_firmware_setup() -> ! {
    // Check if firmware supports boot-to-FW-UI
    let mut buf = [0u8; 8];
    let supported =
        match runtime::get_variable(OS_INDICATIONS_SUPPORTED_VAR, EFI_GLOBAL_VARIABLE, &mut buf) {
            Ok((data, _)) if data.len() >= 8 => {
                u64::from_le_bytes(data[..8].try_into().unwrap_or([0; 8]))
            }
            Ok((data, _)) if !data.is_empty() => {
                // Handle shorter-than-expected variable
                let mut arr = [0u8; 8];
                arr[..data.len()].copy_from_slice(data);
                u64::from_le_bytes(arr)
            }
            _ => 0,
        };

    if supported & EFI_OS_INDICATIONS_BOOT_TO_FW_UI != 0 {
        // Read current OsIndications value (may have other bits set)
        let current = match runtime::get_variable(OS_INDICATIONS_VAR, EFI_GLOBAL_VARIABLE, &mut buf)
        {
            Ok((data, _)) if !data.is_empty() => {
                let mut arr = [0u8; 8];
                arr[..data.len().min(8)].copy_from_slice(&data[..data.len().min(8)]);
                u64::from_le_bytes(arr)
            }
            _ => 0,
        };

        // Set the boot-to-FW-UI bit
        let new_value = current | EFI_OS_INDICATIONS_BOOT_TO_FW_UI;
        let _ = runtime::set_variable(
            OS_INDICATIONS_VAR,
            EFI_GLOBAL_VARIABLE,
            ATTRS,
            &new_value.to_le_bytes(),
        );
        log::info!("OsIndications set for firmware setup, resetting...");
    } else {
        log::warn!("Firmware does not support boot-to-FW-UI, performing cold reboot instead");
    }

    runtime::reset(ResetType::COLD, Status::SUCCESS, None)
}

/// Cold reboot the system. This function does not return.
pub(crate) fn reboot() -> ! {
    log::info!("Cold reboot requested");
    runtime::reset(ResetType::COLD, Status::SUCCESS, None)
}
