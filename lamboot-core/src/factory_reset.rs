//! Layer: 6 — Presentation.
//!
//! `LoaderFactoryResetVariables`: The OS asks, as part of a factory reset
//! (`systemd-efivars-clear.service`), that the boot loader erase the Boot
//! Loader Interface's variables and systemd's own. LamBoot asks a person first,
//! as systemd-boot does, then erases them and restarts.

use alloc::{string::ToString, vec::Vec};

use uefi::{
    cstr16, guid,
    runtime::{self, VariableVendor},
    CString16,
};

use crate::{
    bli::LOADER_VENDOR,
    bli_pure, console,
    fs::Volume,
    health, menu_session,
    trust_log::{TrustEvent, TrustLog},
};

const SYSTEMD_VENDOR: &VariableVendor =
    &VariableVendor(guid!("8cf2644b-4b0b-428f-9387-6d876050dc67"));

const PROMPT: &str = "A factory reset has been requested.\r\n\r\n\
    All EFI variables of the boot loader and of systemd are about to be erased,\r\n\
    including the stored default entry, one-shot requests and the system token.\r\n\
    The machine restarts afterwards.\r\n\r\n\
    Erase these EFI variables? (y/n) ";

/// Act on a pending request. Returns when there's none or it was declined;
/// after erasing, the machine restarts.
pub(crate) fn process_request(
    esp: &mut Volume,
    trust_log: &mut TrustLog,
    watchdog: &menu_session::Watchdog,
) {
    let name = cstr16!("LoaderFactoryResetVariables");
    let Ok((data, _)) = runtime::get_variable_boxed(name, LOADER_VENDOR) else {
        return;
    };
    let wanted = bli_pure::decode_utf16_nul(&data).and_then(|s| bli_pure::parse_boolean(&s));
    let Some(wanted) = wanted else {
        trust_log.record(TrustEvent::new("factory_reset_request_invalid"));
        let _ = runtime::delete_variable(name, LOADER_VENDOR);
        return;
    };
    if !wanted {
        return;
    }

    // It waits for a person, however long that takes.
    watchdog.off();
    let confirmed = console::ask_yes_no(PROMPT);
    watchdog.arm();
    if !confirmed {
        log::info!("Erasing EFI variables declined");
        trust_log.record(TrustEvent::new("factory_reset_declined"));
        let _ = runtime::delete_variable(name, LOADER_VENDOR);
        return;
    }

    let erased = erase(LOADER_VENDOR, "LoaderFactoryResetVariables")
        + erase(SYSTEMD_VENDOR, bli_pure::FACTORY_RESET_KEEPS);
    // The request goes last, so that an interrupted reset is asked for again.
    // It goes even when something couldn't be erased, or the machine would
    // ask and restart for ever.
    let _ = runtime::delete_variable(name, LOADER_VENDOR);
    trust_log.record(
        TrustEvent::new("factory_reset_erased").with_note(&alloc::format!("variables={erased}")),
    );
    trust_log.flush(esp);
    health::reboot();
}

/// Delete every variable of `vendor` except `keep`; the number deleted.
fn erase(vendor: &VariableVendor, keep: &str) -> usize {
    // The names are collected first: deleting while the firmware enumerates
    // makes it lose its place.
    let names: Vec<CString16> = runtime::variable_keys()
        .map_while(Result::ok)
        .filter(|key| key.vendor == *vendor)
        .map(|key| key.name)
        .filter(|name| name.to_string() != keep)
        .collect();
    names
        .iter()
        .filter(|n| {
            runtime::delete_variable(n, vendor)
                .inspect_err(|e| log::warn!("Failed to erase {n}: {:?}", e.status()))
                .is_ok()
        })
        .count()
}
