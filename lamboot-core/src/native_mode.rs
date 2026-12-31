//! Layer: 1 — Firmware Boundary.
//!
//! `[menu] console_mode = "native"`: the graphics mode the display itself
//! prefers, read from its EDID. Anything short of certainty leaves the mode as
//! it is, because a wrong mode is a black screen. The parsing and the choice
//! are in `edid_pure.rs`.

#![expect(
    unsafe_code,
    reason = "uefi-rs has no safe wrapper for the EDID protocols, and GetProtocol \
              is the one way to read them without disconnecting the display's drivers"
)]

use alloc::{format, string::String, vec::Vec};
use core::sync::atomic::{AtomicU32, Ordering};

use uefi::{
    boot::{OpenProtocolAttributes, OpenProtocolParams, ScopedProtocol},
    proto::{
        console::gop::{GraphicsOutput, Mode, PixelFormat},
        unsafe_protocol,
    },
    Handle,
};

use crate::edid_pure::{self, ModeChoice, ModeShape};

/// `EFI_EDID_ACTIVE_PROTOCOL`
#[repr(C)]
#[unsafe_protocol("bd8c1056-9f36-44ec-92a8-a6337f817986")]
struct EdidActive {
    size_of_edid: u32,
    edid: *const u8,
}

/// `EFI_EDID_DISCOVERED_PROTOCOL`
#[repr(C)]
#[unsafe_protocol("1c0c34f6-d380-41fa-a049-8ad06c1a66aa")]
struct EdidDiscovered {
    size_of_edid: u32,
    edid: *const u8,
}

/// Width and height chosen for this boot; 0 while the mode was left alone.
static CHOSEN_WIDTH: AtomicU32 = AtomicU32::new(0);
static CHOSEN_HEIGHT: AtomicU32 = AtomicU32::new(0);

/// What became of the request, for the logs.
pub(crate) enum Outcome {
    /// The display's preferred mode is set (or was already)
    Native(u32, u32),
    /// The mode is what it was, and why
    Kept(String),
}

fn get_protocol<P: uefi::proto::ProtocolPointer + ?Sized>(
    handle: Handle,
) -> Option<ScopedProtocol<P>> {
    let params = OpenProtocolParams {
        handle,
        agent: uefi::boot::image_handle(),
        controller: None,
    };
    // SAFETY: Nothing else runs between this open and the drop of the scope, so
    // no driver can uninstall the protocol while it's read.
    unsafe { uefi::boot::open_protocol::<P>(params, OpenProtocolAttributes::GetProtocol) }.ok()
}

/// The preferred resolution in an EDID protocol's block.
fn read_block(size: u32, edid: *const u8) -> Result<(u32, u32), &'static str> {
    if edid.is_null() || (size as usize) < edid_pure::BASE_BLOCK {
        return Err(edid_pure::EdidError::Short.reason());
    }
    // SAFETY: The protocol says `edid` points at `size` bytes, and at least one
    // block's worth was just checked; no more than that is read.
    let block = unsafe { core::slice::from_raw_parts(edid, edid_pure::BASE_BLOCK) };
    edid_pure::preferred_resolution(block).map_err(edid_pure::EdidError::reason)
}

/// What the display behind `handle` prefers; `None` without an EDID protocol.
fn preferred_on(handle: Handle) -> Option<Result<(u32, u32), &'static str>> {
    let active = get_protocol::<EdidActive>(handle).map(|p| read_block(p.size_of_edid, p.edid));
    if let Some(Ok(size)) = active {
        return Some(Ok(size));
    }
    let discovered =
        get_protocol::<EdidDiscovered>(handle).map(|p| read_block(p.size_of_edid, p.edid));
    discovered.or(active)
}

/// The preferred resolution of the one display that reports an EDID.
fn preferred() -> Result<(u32, u32), String> {
    let handles = uefi::boot::find_handles::<GraphicsOutput>()
        .map_err(|_| String::from("no graphics output"))?;
    let found: Vec<_> = handles.iter().filter_map(|&h| preferred_on(h)).collect();
    let mut sizes: Vec<(u32, u32)> = found.iter().filter_map(|r| r.ok()).collect();
    sizes.sort_unstable();
    sizes.dedup();
    match sizes[..] {
        [one] => Ok(one),
        [] => Err(match found.first() {
            Some(Err(why)) => format!("EDID unusable: {why}"),
            _ => String::from("the firmware gives no EDID"),
        }),
        _ => Err(String::from(
            "displays with different preferred resolutions",
        )),
    }
}

/// The GOP LamBoot draws with, opened without disconnecting anyone.
fn gop() -> Option<ScopedProtocol<GraphicsOutput>> {
    get_protocol(uefi::boot::get_handle_for_protocol::<GraphicsOutput>().ok()?)
}

fn shape(mode: &Mode) -> ModeShape {
    let info = mode.info();
    let (width, height) = info.resolution();
    ModeShape {
        width: u32::try_from(width).unwrap_or(0),
        height: u32::try_from(height).unwrap_or(0),
        framebuffer: info.pixel_format() != PixelFormat::BltOnly,
    }
}

fn current_size(gop: &GraphicsOutput) -> (u32, u32) {
    let (width, height) = gop.current_mode_info().resolution();
    (
        u32::try_from(width).unwrap_or(0),
        u32::try_from(height).unwrap_or(0),
    )
}

/// Switch to the display's preferred resolution, or leave the mode alone.
pub(crate) fn switch() -> Outcome {
    let want = match preferred() {
        Ok(size) => size,
        Err(why) => return Outcome::Kept(why),
    };
    let outcome = set_size(want);
    if matches!(outcome, Outcome::Native(..)) {
        CHOSEN_WIDTH.store(want.0, Ordering::Relaxed);
        CHOSEN_HEIGHT.store(want.1, Ordering::Relaxed);
    }
    outcome
}

fn set_size(want: (u32, u32)) -> Outcome {
    let (width, height) = want;
    let Some(mut gop) = gop() else {
        return Outcome::Kept(String::from("no graphics output"));
    };
    let modes: Vec<Mode> = gop.modes().collect();
    let shapes: Vec<ModeShape> = modes.iter().map(shape).collect();
    let before = current_size(&gop);
    let index = match edid_pure::choose_mode(&shapes, before, want) {
        ModeChoice::AlreadyThere => return Outcome::Native(width, height),
        ModeChoice::Switch(index) => index,
        ModeChoice::TooSmallForMenu => {
            return Outcome::Kept(format!("the menu doesn't fit on {width}x{height}"));
        }
        ModeChoice::NotOffered => {
            return Outcome::Kept(format!("the firmware has no {width}x{height} mode"));
        }
    };
    // The menu draws into a buffer of this size, and running out of memory
    // there would stop the boot.
    let pixels = (width as usize).saturating_mul(height as usize);
    if Vec::<u32>::new()
        .try_reserve_exact(pixels.saturating_mul(2))
        .is_err()
    {
        return Outcome::Kept(format!("not enough memory for {width}x{height}"));
    }
    let previous = modes
        .iter()
        .find(|m| (shape(m).width, shape(m).height) == before);
    let set = gop.set_mode(&modes[index]);
    if set.is_ok() && current_size(&gop) == want {
        return Outcome::Native(width, height);
    }
    if let Some(previous) = previous {
        let _ = gop.set_mode(previous);
    }
    Outcome::Kept(format!("setting {width}x{height} failed"))
}

/// Set the chosen resolution again. Reconnecting the console drivers lets the
/// firmware go back to its own mode, and the kernel gets the one set last.
pub(crate) fn restore() {
    let want = (
        CHOSEN_WIDTH.load(Ordering::Relaxed),
        CHOSEN_HEIGHT.load(Ordering::Relaxed),
    );
    if want.0 == 0 {
        return;
    }
    if let Outcome::Kept(why) = set_size(want) {
        log::warn!("Screen resolution not restored: {why}");
    }
}

/// Whether the native resolution is in use, so that nothing else changes it.
pub(crate) fn is_set() -> bool {
    CHOSEN_WIDTH.load(Ordering::Relaxed) != 0
}
