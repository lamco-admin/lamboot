//! Layer: 0 (pure) — The display's EDID, and the graphics mode that matches it.
//!
//! The block comes from the monitor, so it's untrusted: Nothing here reads
//! past what was checked. Split out so `lamboot-fs-tests` can include it
//! verbatim via `#[path]`; `native_mode.rs` asks the firmware.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

/// Size of the base block, which holds the preferred timing.
pub const BASE_BLOCK: usize = 128;

/// The smallest screen the graphical menu fits on.
pub const MENU_MIN: (u32, u32) = (640, 480);

const HEADER: [u8; 8] = [0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0];
const FIRST_DESCRIPTOR: usize = 54;
const DESCRIPTOR: usize = 18;

/// Why an EDID names no resolution.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EdidError {
    Short,
    Header,
    Checksum,
    Version,
    NoTiming,
    Interlaced,
    EmptyTiming,
}

impl EdidError {
    pub fn reason(self) -> &'static str {
        match self {
            Self::Short => "shorter than one block",
            Self::Header => "no EDID header",
            Self::Checksum => "wrong checksum",
            Self::Version => "not EDID version 1",
            Self::NoTiming => "no detailed timing first",
            Self::Interlaced => "the preferred timing is interlaced",
            Self::EmptyTiming => "the preferred timing has no size",
        }
    }
}

/// Width and height of the display's preferred mode: the first detailed timing
/// descriptor of the base block.
pub fn preferred_resolution(edid: &[u8]) -> Result<(u32, u32), EdidError> {
    let block: &[u8; BASE_BLOCK] = edid.first_chunk().ok_or(EdidError::Short)?;
    if block[..HEADER.len()] != HEADER {
        return Err(EdidError::Header);
    }
    if block.iter().fold(0u8, |sum, &b| sum.wrapping_add(b)) != 0 {
        return Err(EdidError::Checksum);
    }
    if block[18] != 1 {
        return Err(EdidError::Version);
    }
    let timing = &block[FIRST_DESCRIPTOR..FIRST_DESCRIPTOR + DESCRIPTOR];
    // A pixel clock of zero marks a display descriptor (name, serial, limits).
    if timing[0] == 0 && timing[1] == 0 {
        return Err(EdidError::NoTiming);
    }
    // An interlaced timing gives the lines of one field, not of the picture.
    if timing[17] & 0x80 != 0 {
        return Err(EdidError::Interlaced);
    }
    let width = u32::from(timing[2]) | u32::from(timing[4] & 0xF0) << 4;
    let height = u32::from(timing[5]) | u32::from(timing[7] & 0xF0) << 4;
    if width == 0 || height == 0 {
        return Err(EdidError::EmptyTiming);
    }
    Ok((width, height))
}

/// A graphics mode, as far as choosing one needs it.
#[derive(Debug, Clone, Copy)]
pub struct ModeShape {
    pub width: u32,
    pub height: u32,
    /// Whether the OS gets a framebuffer to write to in this mode
    pub framebuffer: bool,
}

/// What to do about the graphics mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModeChoice {
    /// The current mode already has the wanted size
    AlreadyThere,
    /// Switch to the mode at this position
    Switch(usize),
    TooSmallForMenu,
    /// The firmware offers no mode of exactly this size with a framebuffer
    NotOffered,
}

/// The mode with exactly the wanted size; `current` is the size now set.
pub fn choose_mode(modes: &[ModeShape], current: (u32, u32), want: (u32, u32)) -> ModeChoice {
    if current == want {
        return ModeChoice::AlreadyThere;
    }
    if want.0 < MENU_MIN.0 || want.1 < MENU_MIN.1 {
        return ModeChoice::TooSmallForMenu;
    }
    modes
        .iter()
        .position(|m| (m.width, m.height) == want && m.framebuffer)
        .map_or(ModeChoice::NotOffered, ModeChoice::Switch)
}
