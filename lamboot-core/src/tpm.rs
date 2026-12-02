//! Layer: 1 — Firmware Boundary.
//!
//! TPM 2.0 measured boot via TCG2 protocol.
//!
//! Extends PCR registers with measurements of boot components:
//!   - PCR 4: Boot loader code (kernel image)
//!   - PCR 5: Boot loader configuration (policy, BLS entries)
//!   - PCR 12: Kernel command line
//!
//! Image measurements in PCR 4 carry a `UEFI_IMAGE_LOAD_EVENT`, as firmware
//! `LoadImage` writes them, so event-log tools (systemd-pcrlock, tpm2_eventlog)
//! parse them as image loads. The event data is only the log's description of
//! a measurement; the extended digest is the image's PE/COFF hash either way.
//!
//! Gracefully degrades when TPM is not present — never blocks boot.

use alloc::vec::Vec;
use core::cell::RefCell;

use uefi::proto::tcg::{
    v2::{HashLogExtendEventFlags, Tcg},
    EventType, PcrIndex,
};

use crate::tpm_pure::image_load_event;

/// PCR indices following the Linux TPM PCR Registry (UAPI Group)
const PCR_BOOT_CODE: PcrIndex = PcrIndex(4);
const PCR_BOOT_CONFIG: PcrIndex = PcrIndex(5);
const PCR_KERNEL_CMDLINE: PcrIndex = PcrIndex(12);

/// TPM measurement context. Holds a reference to the TCG2 protocol.
pub(crate) struct TpmContext {
    _available: bool,
    /// The command line (as measured, UTF-16LE) already extended into PCR 12
    /// this boot. The selection block and the boot path both measure it;
    /// the second call must not extend the same string again.
    cmdline_measured: RefCell<Option<Vec<u8>>>,
}

impl TpmContext {
    /// Initialize TPM context. Returns a context even if TPM is absent.
    pub(crate) fn new() -> Self {
        let available = Self::check_tpm_available();
        if available {
            log::info!("TPM 2.0: available, measured boot enabled");
        } else {
            log::info!("TPM 2.0: not available, measurements skipped");
        }
        Self {
            _available: available,
            cmdline_measured: RefCell::new(None),
        }
    }

    /// The TCG2 active PCR bank bitmap (`EFI_TCG2_BOOT_HASH_ALG_*`), or 0 when
    /// there's no TPM, for the Boot Loader Interface's
    /// `LoaderTpm2ActivePcrBanks`.
    #[expect(
        clippy::unused_self,
        reason = "TpmContext methods keep &self for API consistency, like measure()"
    )]
    pub(crate) fn active_pcr_banks(&self) -> u32 {
        let Ok(handle) = uefi::boot::get_handle_for_protocol::<Tcg>() else {
            return 0;
        };
        let Ok(mut tcg) = uefi::boot::open_protocol_exclusive::<Tcg>(handle) else {
            return 0;
        };
        match tcg.get_capability() {
            Ok(cap) if cap.tpm_present() => cap.active_pcr_banks.bits(),
            _ => 0,
        }
    }

    /// Check if TPM 2.0 is present and operational
    fn check_tpm_available() -> bool {
        let Ok(handle) = uefi::boot::get_handle_for_protocol::<Tcg>() else {
            return false;
        };

        let Ok(mut tcg) = uefi::boot::open_protocol_exclusive::<Tcg>(handle) else {
            return false;
        };

        match tcg.get_capability() {
            Ok(cap) => cap.tpm_present(),
            Err(_) => false,
        }
    }

    /// Measure a kernel image into PCR 4. Returns `true` iff the PCR was
    /// actually extended (so the caller can record an honest trust event
    /// rather than claiming a measurement that did not happen).
    #[must_use]
    pub(crate) fn measure_kernel(&self, kernel_data: &[u8], path: &str) -> bool {
        self.measure(
            PCR_BOOT_CODE,
            EventType::EFI_BOOT_SERVICES_APPLICATION,
            HashLogExtendEventFlags::PE_COFF_IMAGE,
            kernel_data,
            &image_load_event(kernel_data, path),
        )
    }

    /// Measure boot configuration (policy file) into PCR 5.
    #[must_use]
    pub(crate) fn measure_config(&self, config_data: &[u8]) -> bool {
        self.measure(
            PCR_BOOT_CONFIG,
            EventType::IPL,
            HashLogExtendEventFlags::empty(),
            config_data,
            b"LamBoot: Boot Configuration",
        )
    }

    /// Measure kernel command line into PCR 12 (UTF-16, no trailing NUL).
    #[must_use]
    ///
    /// Returns `true` when this string is in PCR 12 for this boot, including
    /// when an earlier call already extended it (which then doesn't extend
    /// again): measuring the same command line twice would leave PCR 12 at a
    /// value nothing can predict.
    pub(crate) fn measure_cmdline(&self, cmdline: &str) -> bool {
        // Convert to UTF-16 without trailing NUL (per systemd convention)
        let utf16: Vec<u16> = cmdline.encode_utf16().collect();
        let bytes: Vec<u8> = utf16.iter().flat_map(|c| c.to_le_bytes()).collect();

        if self.cmdline_measured.borrow().as_deref() == Some(bytes.as_slice()) {
            return true;
        }
        let extended = self.measure(
            PCR_KERNEL_CMDLINE,
            EventType::IPL,
            HashLogExtendEventFlags::empty(),
            &bytes,
            b"LamBoot: Kernel Command Line",
        );
        if extended {
            *self.cmdline_measured.borrow_mut() = Some(bytes);
        }
        extended
    }

    /// Measure a loaded driver/module binary into PCR 4.
    pub(crate) fn measure_driver(&self, data: &[u8], path: &str) -> bool {
        self.measure(
            PCR_BOOT_CODE,
            EventType::EFI_BOOT_SERVICES_APPLICATION,
            HashLogExtendEventFlags::PE_COFF_IMAGE,
            data,
            &image_load_event(data, path),
        )
    }

    /// Measure a BLS entry file into PCR 5.
    pub(crate) fn measure_bls_entry(&self, entry_data: &[u8], entry_id: &str) -> bool {
        let desc = alloc::format!("LamBoot: BLS Entry {entry_id}");
        self.measure(
            PCR_BOOT_CONFIG,
            EventType::IPL,
            HashLogExtendEventFlags::empty(),
            entry_data,
            desc.as_bytes(),
        )
    }

    /// Core measurement function — hash, extend PCR, and log event. Returns
    /// `true` iff the PCR was actually extended; `false` when the TPM is
    /// absent, the protocol won't open, or the extend call fails (all
    /// non-fatal — measured boot never blocks boot). The boolean lets callers
    /// record `kernel_measured` only when a real extend occurred.
    #[expect(
        clippy::unused_self,
        reason = "TpmContext methods keep &self for API consistency — future implementations will use stored protocol handle"
    )]
    fn measure(
        &self,
        pcr: PcrIndex,
        event_type: EventType,
        flags: HashLogExtendEventFlags,
        data: &[u8],
        description: &[u8],
    ) -> bool {
        let Ok(handle) = uefi::boot::get_handle_for_protocol::<Tcg>() else {
            return false; // No TPM — no extend happened.
        };

        let Ok(mut tcg) = uefi::boot::open_protocol_exclusive::<Tcg>(handle) else {
            return false;
        };

        // Create event input
        let event =
            match uefi::proto::tcg::v2::PcrEventInputs::new_in_box(pcr, event_type, description) {
                Ok(e) => e,
                Err(e) => {
                    log::warn!("Failed to create PCR event: {e:?}");
                    return false;
                }
            };

        // Hash, extend, and log
        match tcg.hash_log_extend_event(flags, data, &event) {
            Ok(()) => {
                log::info!("TPM: measured {} bytes into PCR {}", data.len(), pcr.0);
                true
            }
            Err(e) => {
                log::warn!("TPM measurement failed for PCR {}: {e:?}", pcr.0);
                // Non-fatal — never block boot for TPM errors
                false
            }
        }
    }
}
