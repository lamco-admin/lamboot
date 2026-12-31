//! Layer: 4 — Have the firmware start Windows, through `BootNext`.

use alloc::{string::String, vec::Vec};

use uefi::{
    cstr16,
    proto::{device_path::DevicePath, loaded_image::LoadedImage},
    runtime::{self, ResetType, VariableAttributes, VariableVendor},
    CStr16, CString16, Handle, Status,
};

use crate::{
    boot_entry_pure::{
        boot_var_name, decode_boot_order, encode_load_option, first_free_boot_number,
        LOAD_OPTION_ACTIVE,
    },
    boot_next_pure::{boot_number, next_request, partition_guid, stamp, starts, Requests},
    health::LAMBOOT_VENDOR,
    image_path_pure::full_device_path,
};

const BOOT_NEXT: &CStr16 = cstr16!("BootNext");
const BOOT_ORDER: &CStr16 = cstr16!("BootOrder");
/// The requests in quick succession, as `Requests` stores them
const REQUESTS: &CStr16 = cstr16!("LamBootNextRequests");
const GLOBAL: VariableVendor = VariableVendor::GLOBAL_VARIABLE;
const LAST_BOOT_NUMBER: u16 = 0x00FF;

fn attributes() -> VariableAttributes {
    VariableAttributes::NON_VOLATILE
        | VariableAttributes::BOOTSERVICE_ACCESS
        | VariableAttributes::RUNTIME_ACCESS
}

fn read(name: &CStr16, vendor: &VariableVendor) -> Option<Vec<u8>> {
    runtime::get_variable_boxed(name, vendor)
        .ok()
        .map(|(data, _)| data.into_vec())
}

fn load_option(number: u16) -> Option<Vec<u8>> {
    let name = CString16::try_from(boot_var_name(number).as_str()).ok()?;
    read(&name, &GLOBAL)
}

/// The volume LamBoot was started from.
fn own_volume(image: Handle) -> Option<Handle> {
    uefi::boot::open_protocol_exclusive::<LoadedImage>(image)
        .ok()?
        .device()
}

fn volume_path(volume: Handle) -> Option<Vec<u8>> {
    let path = uefi::boot::open_protocol_exclusive::<DevicePath>(volume).ok()?;
    Some(path.as_bytes().to_vec())
}

/// The firmware's entry for `file`: the first in `BootOrder`, else any.
fn entry_for(partition: &[u8; 16], file: &str) -> Option<u16> {
    let ordered = decode_boot_order(&read(BOOT_ORDER, &GLOBAL).unwrap_or_default());
    let mut others: Vec<u16> = runtime::variable_keys()
        .flatten()
        .filter(|key| key.vendor == GLOBAL)
        .filter_map(|key| boot_number(&String::from(&key.name)))
        .collect();
    others.sort_unstable();
    ordered
        .into_iter()
        .chain(others)
        .find(|n| load_option(*n).is_some_and(|option| starts(&option, partition, file)))
}

fn now() -> Option<u64> {
    let t = runtime::get_time().ok()?;
    Some(stamp(
        t.year(),
        t.month(),
        t.day(),
        t.hour(),
        t.minute(),
        t.second(),
    ))
}

/// Write a firmware entry for `file` on the volume whose device path is
/// `volume`. It stays out of `BootOrder`: Only `BootNext` names it.
fn add_entry(volume: &[u8], file: &str) -> Option<u16> {
    let path = full_device_path(volume, file)?;
    let used: Vec<u16> = runtime::variable_keys()
        .flatten()
        .filter(|key| key.vendor == GLOBAL)
        .filter_map(|key| boot_number(&String::from(&key.name)))
        .collect();
    let number = first_free_boot_number(&used, LAST_BOOT_NUMBER)?;
    let option = encode_load_option(
        LOAD_OPTION_ACTIVE,
        "Windows Boot Manager (LamBoot)",
        &path,
        &[],
    );
    let name = CString16::try_from(boot_var_name(number).as_str()).ok()?;
    runtime::set_variable(&name, &GLOBAL, attributes(), &option).ok()?;
    Some(number)
}

/// Name the firmware's entry for `file` as the next start. The caller restarts
/// then. `other` is the volume of a Windows that isn't on LamBoot's ESP. When
/// the firmware has no entry for that Windows, one is written. An error says
/// why Windows has to be started the direct way.
pub(crate) fn request(
    image: Handle,
    other: Option<Handle>,
    file: &str,
) -> Result<u16, &'static str> {
    let pending = read(BOOT_NEXT, &GLOBAL).is_some();
    let last = read(REQUESTS, LAMBOOT_VENDOR).and_then(|raw| Requests::from_bytes(&raw));
    let Some(requests) = next_request(last, now(), pending) else {
        if pending {
            let _ = runtime::delete_variable(BOOT_NEXT, &GLOBAL);
        }
        return Err("firmware_ignores_bootnext");
    };
    let volume = other
        .or_else(|| own_volume(image))
        .and_then(volume_path)
        .ok_or("no_partition_guid")?;
    let partition = partition_guid(&volume).ok_or("no_partition_guid")?;
    let number = match entry_for(&partition, file) {
        Some(number) => number,
        None => add_entry(&volume, file).ok_or("nvram_write_failed")?,
    };
    runtime::set_variable(REQUESTS, LAMBOOT_VENDOR, attributes(), &requests.to_bytes())
        .and_then(|()| {
            runtime::set_variable(BOOT_NEXT, &GLOBAL, attributes(), &number.to_le_bytes())
        })
        .map_err(|_| "nvram_write_failed")?;
    Ok(number)
}

/// A cold reset, so that the TPM starts over and measures only what the
/// firmware runs now.
pub(crate) fn restart() -> ! {
    runtime::reset(ResetType::COLD, Status::SUCCESS, None)
}
