//! Host unit tests for the NVMe SMART / Health log `0x02` decoder.
//!
//! The module lives at `lamboot-modules/nvme-diag/src/nvme_health.rs` and is
//! included verbatim here via `#[path]`. The UEFI transport that fetches the
//! 512-byte log (Get Log Page, alignment, timeouts) stays in the module and is
//! exercised by the OVMF/QEMU fleet; this asserts the spec-fixed byte layout,
//! the Kelvin→Celsius conversion, and the fail-fast verdict boundaries.

use lamboot_fs_tests::nvme_health::{
    HealthVerdict, NvmeHealth, CW_RELIABILITY_DEGRADED, SMART_LOG_LEN,
};

/// Build a 512-byte SMART log with a healthy baseline; callers mutate fields.
fn healthy_log() -> [u8; SMART_LOG_LEN] {
    let mut log = [0u8; SMART_LOG_LEN];
    log[0] = 0x00; // critical warning: none
    log[1..3].copy_from_slice(&313u16.to_le_bytes()); // 313 K = 40 C
    log[3] = 100; // available spare 100%
    log[4] = 10; //  threshold 10%
    log[5] = 5; //   percentage used 5%
    log[112..128].copy_from_slice(&42u128.to_le_bytes()); // power cycles
    log[128..144].copy_from_slice(&1234u128.to_le_bytes()); // power-on hours
    log[144..160].copy_from_slice(&3u128.to_le_bytes()); // unsafe shutdowns
    log
}

#[test]
fn parse_reads_spec_fixed_offsets() {
    let h = NvmeHealth::parse(&healthy_log()).unwrap();
    assert_eq!(h.critical_warning, 0);
    assert_eq!(h.composite_temp_kelvin, 313);
    assert_eq!(h.temp_celsius(), Some(40));
    assert_eq!(h.available_spare, 100);
    assert_eq!(h.available_spare_threshold, 10);
    assert_eq!(h.percentage_used, 5);
    assert_eq!(h.power_cycles, 42);
    assert_eq!(h.power_on_hours, 1234);
    assert_eq!(h.unsafe_shutdowns, 3);
    assert_eq!(h.verdict(), HealthVerdict::Ok);
}

#[test]
fn zero_kelvin_reads_as_temp_not_reported() {
    let mut log = healthy_log();
    log[1..3].copy_from_slice(&0u16.to_le_bytes());
    assert_eq!(NvmeHealth::parse(&log).unwrap().temp_celsius(), None);
}

#[test]
fn any_critical_warning_bit_is_critical() {
    let mut log = healthy_log();
    log[0] = CW_RELIABILITY_DEGRADED;
    assert_eq!(
        NvmeHealth::parse(&log).unwrap().verdict(),
        HealthVerdict::Critical
    );
}

#[test]
fn spare_at_or_below_threshold_is_warning() {
    let mut log = healthy_log();
    log[3] = 10; // spare == threshold (10)
    assert_eq!(
        NvmeHealth::parse(&log).unwrap().verdict(),
        HealthVerdict::Warning
    );
}

#[test]
fn endurance_consumed_is_warning() {
    let mut log = healthy_log();
    log[5] = 100; // percentage used 100%
    assert_eq!(
        NvmeHealth::parse(&log).unwrap().verdict(),
        HealthVerdict::Warning
    );
}

#[test]
fn short_buffer_is_rejected_not_misread() {
    let short = [0u8; SMART_LOG_LEN - 1];
    assert!(NvmeHealth::parse(&short).is_none());
}
