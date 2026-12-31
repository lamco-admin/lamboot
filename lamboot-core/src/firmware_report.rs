//! Layer: 1 — Firmware Boundary.
//!
//! Two things the firmware knows that the Boot Loader Interface passes on: the
//! keyboard layout it was set up with, and whether its last update failed.

#![expect(
    unsafe_code,
    reason = "uefi-rs has no wrapper for GetKeyboardLayout, and the ESRT is a raw \
              firmware table"
)]

use alloc::{string::String, vec};
use core::ptr;

use uefi::{guid, proto::unsafe_protocol, Guid};
use uefi_raw::protocol::hii::database::HiiDatabaseProtocol;

use crate::{keyboard_layout_pure, sysfail_pure};

#[repr(transparent)]
#[unsafe_protocol(HiiDatabaseProtocol::GUID)]
struct KeyboardDatabase(HiiDatabaseProtocol);

/// The language tag of the firmware's active keyboard layout, such as
/// `de-DE`. Most firmware has no layout to report.
pub(crate) fn keyboard_language() -> Option<String> {
    let handle = uefi::boot::get_handle_for_protocol::<KeyboardDatabase>().ok()?;
    // SAFETY: GetProtocol leaves the drivers connected, and nothing runs that
    // could uninstall the database while the scope lives.
    let database = unsafe {
        uefi::boot::open_protocol::<KeyboardDatabase>(
            uefi::boot::OpenProtocolParams {
                handle,
                agent: uefi::boot::image_handle(),
                controller: None,
            },
            uefi::boot::OpenProtocolAttributes::GetProtocol,
        )
    }
    .ok()?;
    let this = &raw const database.0;
    let get = database.0.get_keyboard_layout;
    let mut length: u16 = 0;
    // SAFETY: A length of 0 with no buffer asks for the size, as the UEFI
    // specification defines it.
    let status = unsafe { get(this, ptr::null(), &raw mut length, ptr::null_mut()) };
    if status != uefi::Status::BUFFER_TOO_SMALL || length == 0 {
        return None;
    }
    let mut layout = vec![0u8; usize::from(length)];
    // SAFETY: The buffer is `length` bytes; the layout structure is packed, so
    // a byte buffer is aligned well enough.
    let status = unsafe {
        get(
            this,
            ptr::null(),
            &raw mut length,
            layout.as_mut_ptr().cast(),
        )
    };
    if status != uefi::Status::SUCCESS {
        return None;
    }
    keyboard_layout_pure::layout_language(layout.get(..usize::from(length))?)
}

/// `EFI_SYSTEM_RESOURCE_TABLE_GUID`
const ESRT_GUID: Guid = guid!("b122a263-3661-4f68-9929-78f8b0d62180");

/// Whether the firmware reports that its last update failed.
pub(crate) fn firmware_update_failed() -> bool {
    let Some(table) = uefi::system::with_config_table(|entries| {
        entries
            .iter()
            .find(|e| e.guid == ESRT_GUID)
            .map(|e| e.address.cast::<u8>())
    }) else {
        return false;
    };
    // SAFETY: The configuration table entry points at an ESRT, which starts
    // with its 16-byte header.
    let header = unsafe { &*table.cast::<[u8; sysfail_pure::ESRT_HEADER]>() };
    let length = sysfail_pure::esrt_length(header);
    // SAFETY: The header says how many entries follow; `esrt_length` caps it.
    let esrt = unsafe { core::slice::from_raw_parts(table, length) };
    sysfail_pure::firmware_update_failed(esrt)
}
