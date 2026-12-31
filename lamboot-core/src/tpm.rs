//! Layer: 1 — Firmware Boundary.
//!
//! TPM 2.0 measured boot via TCG2 protocol.
//!
//! Extends PCR registers with measurements of boot components:
//!   - PCR 1: Platform configuration (SMBIOS)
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
use core::cell::{Cell, RefCell};

use uefi::proto::tcg::{
    v2::{HashLogExtendEventFlags, Tcg},
    EventType, PcrIndex,
};

use crate::{
    smbios_measure_pure,
    tpm_pure::{
        image_load_event, load_options_bytes, tagged_event, LOADER_CONF_EVENT_TAG_ID,
        MEASUREMENT_OFF,
    },
};

/// PCR indices following the Linux TPM PCR Registry (UAPI Group)
const PCR_PLATFORM_CONFIG: PcrIndex = PcrIndex(1);
const PCR_BOOT_CODE: PcrIndex = PcrIndex(4);
const PCR_BOOT_CONFIG: PcrIndex = PcrIndex(5);
const PCR_KERNEL_CMDLINE: PcrIndex = PcrIndex(12);
const PCR_SYSEXTS: PcrIndex = PcrIndex(13);

/// TPM measurement context. Holds a reference to the TCG2 protocol.
pub(crate) struct TpmContext {
    available: bool,
    /// `[security] measured_boot = false` in policy.toml
    off: Cell<bool>,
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
            available,
            off: Cell::new(false),
            cmdline_measured: RefCell::new(None),
        }
    }

    /// Whether a TPM 2.0 is there.
    pub(crate) fn is_available(&self) -> bool {
        self.available
    }

    /// Whether LamBoot records what it starts: a TPM, and measured boot on.
    pub(crate) fn measures(&self) -> bool {
        self.available && !self.off.get()
    }

    /// Why a measurement wasn't made, for the trust log.
    pub(crate) fn skip_reason(&self) -> &'static str {
        if self.off.get() {
            "measured_boot_off"
        } else {
            "no_tpm_or_tcg2_error"
        }
    }

    /// Stop measuring, for the rest of this boot. One last event goes into
    /// every PCR LamBoot extends: policy.toml is on an unprotected partition,
    /// and without it whoever turns measuring off there could boot something
    /// else and extend the expected values afterwards from that system.
    pub(crate) fn switch_off(&self) {
        for pcr in [
            PCR_PLATFORM_CONFIG,
            PCR_BOOT_CODE,
            PCR_BOOT_CONFIG,
            PCR_KERNEL_CMDLINE,
            PCR_SYSEXTS,
        ] {
            let _ = self.measure(
                pcr,
                EventType::IPL,
                HashLogExtendEventFlags::empty(),
                MEASUREMENT_OFF,
                MEASUREMENT_OFF,
            );
        }
        self.off.set(true);
    }

    /// Measure `loader.conf` into PCR 5 as systemd-boot 257 and later does.
    #[must_use]
    pub(crate) fn measure_loader_conf(&self, content: &[u8]) -> bool {
        self.measure(
            PCR_BOOT_CONFIG,
            EventType::EVENT_TAG,
            HashLogExtendEventFlags::empty(),
            content,
            &tagged_event(LOADER_CONF_EVENT_TAG_ID, "loader.conf"),
        )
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

    /// Measure a kernel command line or a UKI's load options into PCR 12 as
    /// systemd-boot does: UTF-16LE with the terminating NUL, which is also
    /// what the kernel is passed.
    ///
    /// Returns `true` when this string is in PCR 12 for this boot, including
    /// when an earlier call already extended it (which then doesn't extend
    /// again): measuring the same command line twice would leave PCR 12 at a
    /// value nothing can predict.
    #[must_use]
    pub(crate) fn measure_cmdline(&self, cmdline: &str) -> bool {
        self.extend_cmdline(load_options_bytes(cmdline))
    }

    fn extend_cmdline(&self, bytes: Vec<u8>) -> bool {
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

    /// Measure an initrd archive built of an entry's `extra` files, as
    /// systemd-boot does: `EV_IPL`, described in UTF-16.
    #[must_use]
    pub(crate) fn measure_initrd(&self, pcr: u32, data: &[u8], description: &str) -> bool {
        let description: Vec<u8> = description
            .encode_utf16()
            .chain([0])
            .flat_map(u16::to_le_bytes)
            .collect();
        self.measure(
            PcrIndex(pcr),
            EventType::IPL,
            HashLogExtendEventFlags::empty(),
            data,
            &description,
        )
    }

    /// Measure SMBIOS types 1, 2 and 11 into PCR 1 as systemd-boot 261 and
    /// later does. Returns `true` when at least one was there and every one
    /// was measured.
    pub(crate) fn measure_smbios(&self, table: &[u8]) -> bool {
        let structures = smbios_measure_pure::measured_structures(table);
        !structures.is_empty()
            && structures.iter().all(|s| {
                self.measure(
                    PCR_PLATFORM_CONFIG,
                    EventType::EVENT_TAG,
                    HashLogExtendEventFlags::empty(),
                    &s.bytes,
                    &smbios_measure_pure::tagged_event(s.tag_id, s.description),
                )
            })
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
    fn measure(
        &self,
        pcr: PcrIndex,
        event_type: EventType,
        flags: HashLogExtendEventFlags,
        data: &[u8],
        description: &[u8],
    ) -> bool {
        if self.off.get() {
            return false;
        }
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
