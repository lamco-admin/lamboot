#![no_main]
#![no_std]

//! NVMe SMART / Health diagnostic module.
//!
//! Locates every NVMe controller exposing `EFI_NVM_EXPRESS_PASS_THRU_PROTOCOL`,
//! reads the SMART / Health Information log (Admin Get Log Page, LID `0x02`,
//! namespace `0xFFFFFFFF`), decodes it (`nvme_health`), and displays a fail-fast
//! health summary per controller. Read-only: it opens the pass-thru protocol
//! `GetProtocol` (never exclusive — this must not disturb the firmware NVMe
//! driver on a controller we may boot from) and sends only an admin log read.
//!
//! Graceful by construction: a missing protocol, a failed command, a non-zero
//! NVMe completion status, or a short transfer each yield "unavailable" for that
//! controller and never abort the tool. In a virtual guest without PCIe
//! passthrough the values are the hypervisor's synthetic ones (virtio-blk
//! exposes none); real device health requires bare metal or VFIO passthrough.

mod nvme_health;

use core::time::Duration;

use log::info;
use nvme_health::{HealthVerdict, NvmeHealth, SMART_LOG_LEN};
use uefi::{
    boot::{self, OpenProtocolAttributes, OpenProtocolParams, SearchType},
    prelude::*,
    proto::nvme::{pass_thru::NvmePassThru, NvmeQueueType, NvmeRequestBuilder},
    Identify,
};

/// Admin command opcode: Get Log Page.
const NVME_ADMIN_GET_LOG_PAGE: u8 = 0x02;
/// CDW10: LID `0x02` (SMART/Health) in bits 7:0; NUMDL (dwords − 1) in bits 31:16.
const SMART_LOG_CDW10: u32 = 0x02 | (((SMART_LOG_LEN as u32) / 4 - 1) << 16);
/// Bounded per-command timeout — firmware that ships the protocol but stalls on
/// admin commands must not hang the tool.
const CMD_TIMEOUT: Duration = Duration::from_secs(2);

#[entry]
fn efi_main() -> Status {
    if uefi::helpers::init().is_err() {
        return Status::ABORTED;
    }

    info!("NVMe SMART / Health");
    info!("===================");

    let Ok(handles) = boot::locate_handle_buffer(SearchType::ByProtocol(&NvmePassThru::GUID))
    else {
        info!("No NVMe pass-thru protocol present (no NVMe controller, or firmware omits it).");
        wait_key();
        return Status::SUCCESS;
    };
    info!("NVMe controllers found: {}", handles.len());
    info!("");

    for (i, &handle) in handles.iter().enumerate() {
        let idx = i + 1;
        match read_health(handle) {
            Ok(health) => report(idx, &health),
            Err(status) => {
                info!("Controller #{idx}: drive health unavailable ({status:?})");
                info!("");
            }
        }
    }

    info!("Press any key to return to LamBoot...");
    wait_key();
    Status::SUCCESS
}

/// Read + decode the SMART/Health log for one NVMe controller handle.
fn read_health(handle: Handle) -> Result<NvmeHealth, Status> {
    let params = OpenProtocolParams {
        handle,
        agent: boot::image_handle(),
        controller: None,
    };
    // SAFETY: `GetProtocol` shares the protocol without disturbing the firmware
    // NVMe driver's ownership (unlike exclusive/BY_DRIVER), so the boot device
    // is never disconnected. `handle` came from `locate_handle_buffer` for this
    // exact protocol, and the returned `ScopedProtocol` closes it on drop.
    let pt =
        unsafe { boot::open_protocol::<NvmePassThru>(params, OpenProtocolAttributes::GetProtocol) }
            .map_err(|e| e.status())?;

    let req = NvmeRequestBuilder::new(pt.io_align(), NVME_ADMIN_GET_LOG_PAGE, NvmeQueueType::ADMIN)
        .with_cdw10(SMART_LOG_CDW10)
        .with_transfer_buffer(SMART_LOG_LEN)
        .map_err(|_| Status::OUT_OF_RESOURCES)?
        .with_timeout(CMD_TIMEOUT)
        .build();

    // The SMART/Health log is controller-wide → namespace 0xFFFFFFFF (broadcast).
    let mut ns = pt.broadcast();
    let resp = ns.execute_command(req).map_err(|e| e.status())?;

    // NVMe completion Status Field lives in dw3 bits 31:17; non-zero => the
    // controller rejected the command even though the EFI call returned SUCCESS.
    if (resp.completion().dw3 >> 17) & 0x7FFF != 0 {
        return Err(Status::DEVICE_ERROR);
    }
    let buf = resp.transfer_buffer().ok_or(Status::DEVICE_ERROR)?;
    NvmeHealth::parse(buf).ok_or(Status::DEVICE_ERROR)
}

fn report(idx: usize, h: &NvmeHealth) {
    let verdict = match h.verdict() {
        HealthVerdict::Ok => "OK",
        HealthVerdict::Warning => "WARNING",
        HealthVerdict::Critical => "CRITICAL",
    };
    info!("Controller #{idx}: {verdict}");
    match h.temp_celsius() {
        Some(c) => info!("    temperature       : {c} C"),
        None => info!("    temperature       : (not reported)"),
    }
    info!("    wear (used)       : {}%", h.percentage_used);
    info!(
        "    available spare   : {}% (threshold {}%)",
        h.available_spare, h.available_spare_threshold
    );
    info!("    power-on hours    : {}", h.power_on_hours);
    info!("    power cycles      : {}", h.power_cycles);
    info!("    unsafe shutdowns  : {}", h.unsafe_shutdowns);
    info!("    media errors      : {}", h.media_errors);
    info!("    error-log entries : {}", h.error_log_entries);
    info!("    data units read   : {}", h.data_units_read);
    info!("    data units written: {}", h.data_units_written);
    if h.critical_warning != 0 {
        info!("    critical warning  : 0x{:02x}", h.critical_warning);
        report_critical_warning(h.critical_warning);
    }
    info!("");
}

fn report_critical_warning(cw: u8) {
    if cw & nvme_health::CW_SPARE_BELOW_THRESHOLD != 0 {
        info!("      - available spare below threshold");
    }
    if cw & nvme_health::CW_TEMPERATURE != 0 {
        info!("      - temperature threshold exceeded");
    }
    if cw & nvme_health::CW_RELIABILITY_DEGRADED != 0 {
        info!("      - NVM subsystem reliability degraded");
    }
    if cw & nvme_health::CW_READ_ONLY != 0 {
        info!("      - media placed in read-only mode");
    }
    if cw & nvme_health::CW_VOLATILE_BACKUP_FAILED != 0 {
        info!("      - volatile memory backup device failed");
    }
    if cw & nvme_health::CW_PMR_UNRELIABLE != 0 {
        info!("      - persistent memory region unreliable");
    }
}

fn wait_key() {
    uefi::system::with_stdin(|stdin| {
        let _ = stdin.read_key();
    });
}
