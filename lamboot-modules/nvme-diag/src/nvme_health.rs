//! Pure decoder for the NVMe SMART / Health Information log page (LID `0x02`),
//! per the NVM Express Base Specification (§ "SMART / Health Information Log
//! Page"). Split from the UEFI transport so the byte layout is host-testable —
//! `lamboot-fs-tests` includes this file verbatim via `#[path]`. The 512-byte
//! layout is spec-fixed with zero vendor decoding, so this is a straight
//! fixed-offset read; all multi-byte counters are little-endian.
//!
//! Scope is deliberately the standardized, vendor-neutral health summary — a
//! boot-time fail-fast snapshot, not smartmontools. Deep per-vendor attribute
//! decoding, self-tests, and error-log forensics are OS-side concerns.

#![allow(
    dead_code,
    reason = "reachability differs between the UEFI module and the host test crate"
)]
#![allow(
    unreachable_pub,
    reason = "host tests need pub; the nvme-diag module treats items as crate-internal"
)]

/// SMART / Health Information log page length in bytes (NVMe spec).
pub const SMART_LOG_LEN: usize = 512;

// Critical Warning bit meanings (SMART log byte 0).
pub const CW_SPARE_BELOW_THRESHOLD: u8 = 1 << 0;
pub const CW_TEMPERATURE: u8 = 1 << 1;
pub const CW_RELIABILITY_DEGRADED: u8 = 1 << 2;
pub const CW_READ_ONLY: u8 = 1 << 3;
pub const CW_VOLATILE_BACKUP_FAILED: u8 = 1 << 4;
pub const CW_PMR_UNRELIABLE: u8 = 1 << 5;

/// Overall fail-fast verdict derived from the SMART log.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HealthVerdict {
    Ok,
    Warning,
    Critical,
}

/// The standardized, vendor-neutral subset of the SMART / Health log that
/// LamBoot surfaces. Counters are the raw NVMe values (data units are in
/// 1000×512-byte blocks per the spec; hours/counts are as reported).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NvmeHealth {
    pub critical_warning: u8,
    /// Composite temperature as reported, in Kelvin (`0` = not reported).
    pub composite_temp_kelvin: u16,
    pub available_spare: u8,
    pub available_spare_threshold: u8,
    pub percentage_used: u8,
    pub data_units_read: u128,
    pub data_units_written: u128,
    pub power_cycles: u128,
    pub power_on_hours: u128,
    pub unsafe_shutdowns: u128,
    pub media_errors: u128,
    pub error_log_entries: u128,
}

fn le_u16(b: &[u8], off: usize) -> u16 {
    u16::from_le_bytes([b[off], b[off + 1]])
}

fn le_u128(b: &[u8], off: usize) -> u128 {
    let mut a = [0u8; 16];
    a.copy_from_slice(&b[off..off + 16]);
    u128::from_le_bytes(a)
}

impl NvmeHealth {
    /// Decode a SMART / Health log `0x02`. Returns `None` if the buffer is
    /// shorter than the spec length — a truncated or failed transfer must never
    /// be misread as health data.
    pub fn parse(log: &[u8]) -> Option<Self> {
        if log.len() < SMART_LOG_LEN {
            return None;
        }
        Some(Self {
            critical_warning: log[0],
            composite_temp_kelvin: le_u16(log, 1),
            available_spare: log[3],
            available_spare_threshold: log[4],
            percentage_used: log[5],
            data_units_read: le_u128(log, 32),
            data_units_written: le_u128(log, 48),
            power_cycles: le_u128(log, 112),
            power_on_hours: le_u128(log, 128),
            unsafe_shutdowns: le_u128(log, 144),
            media_errors: le_u128(log, 160),
            error_log_entries: le_u128(log, 176),
        })
    }

    /// Composite temperature in whole degrees Celsius, or `None` when the
    /// controller reports `0` Kelvin (not implemented / not reported).
    pub fn temp_celsius(&self) -> Option<i16> {
        if self.composite_temp_kelvin == 0 {
            None
        } else {
            Some(self.composite_temp_kelvin as i16 - 273)
        }
    }

    /// Fail-fast verdict. `Critical` if any critical-warning bit is set;
    /// `Warning` if available spare has fallen to/below its threshold or the
    /// drive has consumed its rated endurance (`percentage_used >= 100`);
    /// `Ok` otherwise. This is a health gate, not a diagnosis.
    pub fn verdict(&self) -> HealthVerdict {
        if self.critical_warning != 0 {
            return HealthVerdict::Critical;
        }
        if self.available_spare <= self.available_spare_threshold || self.percentage_used >= 100 {
            return HealthVerdict::Warning;
        }
        HealthVerdict::Ok
    }
}
