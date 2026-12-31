//! Layer: 4 (pure) — What a start does to the crash counter.
//!
//! LamBoot leaves `LamBootState` at `Booting` when it starts something, and the
//! next LamBoot boot counts that as a crash unless the running system wrote
//! `BootedOK`. Another loader or Windows never writes it, so before LamBoot
//! hands the machine to one it stores `Fresh`, which leaves the counter at what
//! the boots before this one made it.

#![allow(
    dead_code,
    reason = "reachability differs between UEFI bootloader and host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

/// The value of `LamBootState`.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BootState {
    Fresh = 0,
    Booting = 1,
    BootedOK = 2,
    CrashLoop = 3,
}

impl BootState {
    pub fn from_u8(v: u8) -> Self {
        match v {
            1 => Self::Booting,
            2 => Self::BootedOK,
            3 => Self::CrashLoop,
            _ => Self::Fresh,
        }
    }
}

/// The crash counter of a boot that finds `previous` and `counter` in NVRAM.
/// Only a good boot clears it: `Fresh` is what a handoff leaves, and what an
/// empty or reset variable store reads as, with no counter beside it.
pub fn counter_at_start(previous: BootState, counter: u8) -> u8 {
    match previous {
        BootState::Booting => counter.saturating_add(1),
        BootState::BootedOK => 0,
        BootState::Fresh | BootState::CrashLoop => counter,
    }
}
