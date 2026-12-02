//! Host-runnable unit tests for SPEC-FS-BACKEND-TRAIT §10.2.
//!
//! The real bootloader types live in `lamboot-core`, which is a `no_std` +
//! `no_main` UEFI binary crate. That crate cannot host `cargo test`, so we
//! re-include the pure pieces here via `#[path]` and run the §10.2 suite
//! against them. No code duplication — the real module file IS the tested
//! module file.
//!
//! What this crate covers:
//!   * `fs_types` module verbatim (Path, PathBuf, Uuid, FileKind, DirEntry,
//!     Metadata, PathError). Pure Rust, zero UEFI deps — re-included as-is.
//!   * An in-memory `MockBackend` that implements a host-compatible
//!     equivalent of `FsBackend` for cache/behavior tests.
//!   * A host-side `VolumeCache` mirror to exercise LRU semantics.
//!
//! What this crate does NOT cover (deferred to SPEC §10.3 QEMU tests):
//!   * FAT adapter behavior (requires UEFI SimpleFileSystem)
//!   * EspWriter FAT-only compile-time enforcement (requires Volume)
//!   * Real boot of EndeavourOS VM 123 (SPEC §12 last bullet)

#![forbid(unsafe_op_in_unsafe_fn)]
#![warn(unreachable_pub)]

extern crate alloc;

// Re-include the pure-types module verbatim. File lives at
// `../lamboot-core/src/fs_types.rs` and is authoritative.
#[path = "../../lamboot-core/src/fs_types.rs"]
mod fs_types;

// SDS-5 PR-2: include the pure BLS parser verbatim. Lives at
// `../../lamboot-core/src/bls_parse.rs`. Tests exercise the parser
// here; the Volume-dependent side (`scan_volume_for_bls`,
// `decrement_boot_count`) is covered by the QEMU harness (PR-4).
//
// This module is `pub` (not `pub(crate)`) because tests under
// `tests/bls_parse.rs` are compiled as external consumers of the
// library and need access. The parser items themselves stay
// `pub(crate)` in the included file — they are crate-visible in
// both lamboot-core and this test crate, which matches the design
// intent (parser is internal; tests are part of "crate internals"
// from a governance perspective even though cargo compiles them
// against the published surface).
#[path = "../../lamboot-core/src/bls_parse.rs"]
pub mod bls_parse;

// SDS-3 PR-2: same pattern as bls_parse. Pure PE-loader logic lives
// at `../../lamboot-core/src/pe_loader_pure.rs`; tests under
// `tests/pe_loader_pure.rs` compile against it as an external
// consumer. The Volume-dependent side (`pe_loader.rs` — allocate,
// install protocol, start_image) is out of scope for host tests and
// is exercised by the QEMU harness in SDS-3 PR-4.
#[path = "../../lamboot-core/src/pe_loader_pure.rs"]
pub mod pe_loader_pure;

// SDS-4 PR-4: same pattern. Pure trust-log logic (schema, accumulator,
// stable vocabulary, JSON-Lines serializer) lives at
// `../../lamboot-core/src/trust_log_pure.rs`; tests under
// `tests/trust_log_pure.rs` exercise ordering, field-schema stability,
// and vocabulary constants. The Volume-dependent side (the `flush()`
// wrapper in `trust_log.rs` that writes the buffer via `EspWriter`) is
// exercised by the QEMU harness.
#[path = "../../lamboot-core/src/trust_log_pure.rs"]
pub mod trust_log_pure;

// Pop!_OS / systemd-boot-discoverable-EFI auto-discovery helpers. Lives
// at `../../lamboot-core/src/discovery_pure.rs`; tests under
// `tests/discovery_pure.rs` cover the dirname-pattern recognizer and
// the pretty-name renderer. The Volume-dependent scanner
// (`discover_systemd_boot_dir_style` in `discovery.rs`) is exercised
// by the fleet QEMU validation on VM 124 (Pop!_OS).
#[path = "../../lamboot-core/src/discovery_pure.rs"]
pub mod discovery_pure;

// v0.14.1 dual-contract extractions — pure decision cores re-hosted verbatim so
// the security/flexibility truth tables are exercised on the host. The
// Volume/firmware-bound shells that adapt into these (`boot::choose_load_path`,
// `fs_backend::checked_full_read_len`, `secure::read_secure_boot_enabled`) stay
// in lamboot-core and are covered by the QEMU harness.
#[path = "../../lamboot-core/src/boot_route_pure.rs"]
pub mod boot_route_pure;

// #17: deterministic Secure Boot db-reject classifier, re-hosted verbatim so
// the "Auto+ActiveDirect firmware LoadImage refused a non-db kernel → fail
// actionably, not reset-loop" decision is exercised on the host. The boot-loop
// shell that acts on it (menu hold, crash-counter clear) stays in lamboot-core.
#[path = "../../lamboot-core/src/sb_reject_pure.rs"]
pub mod sb_reject_pure;

// Boot Loader Interface vocabulary (feature bits, entry identifiers, timeout
// values, which entry an OS request picks), re-hosted verbatim. The NVRAM
// reads and writes in `bli.rs` stay in lamboot-core.
#[path = "../../lamboot-core/src/bli_pure.rs"]
pub mod bli_pure;

// The TPM event-log records LamBoot writes with its PCR 4 image measurements
// (UEFI_IMAGE_LOAD_EVENT and its file-path device path), re-hosted verbatim.
// The TCG2 calls in `tpm.rs` stay in lamboot-core.
#[path = "../../lamboot-core/src/tpm_pure.rs"]
pub mod tpm_pure;

// NVMe SMART/Health log 0x02 decoder, re-hosted verbatim from the nvme-diag
// module so the spec-fixed 512-byte byte layout + fail-fast verdict are
// exercised on the host. The UEFI pass-thru transport (locate + Get Log Page)
// stays in the module and is exercised by the OVMF/QEMU fleet.
#[path = "../../lamboot-modules/nvme-diag/src/nvme_health.rs"]
pub mod nvme_health;

// Robust-discovery extraction: pure legacy-MBR `os_type` mountability
// classifier re-hosted verbatim so the BIOS-converted-disk truth table is
// exercised on the host. The Volume/firmware-bound shell
// (`partitions::scan_discoverable_partitions`, which reads PartitionInfo +
// BlockIO) stays in lamboot-core and is covered by the QEMU/fleet harness
// (RHEL VM 166). Lives at `../../lamboot-core/src/partition_classify_pure.rs`.
#[path = "../../lamboot-core/src/partition_classify_pure.rs"]
pub mod partition_classify_pure;

// (b) NVRAM self-install codecs: EFI_LOAD_OPTION encode/parse + BootOrder
// decode/encode/insert, re-hosted verbatim so the byte-exact firmware-variable
// layout is exercised on the host (a wrong byte corrupts a Boot#### variable).
// The UEFI I/O shell (`boot_entry::ensure_named_boot_entry`, which reads
// LoadedImage + writes the variables) stays in lamboot-core and is covered by
// the QEMU/fleet harness. Lives at `../../lamboot-core/src/boot_entry_pure.rs`.
#[path = "../../lamboot-core/src/boot_entry_pure.rs"]
pub mod boot_entry_pure;

// Pure grub `loopback.cfg` menuentry extractor (boot-from-ISO Path A1). Its
// inline `#[cfg(test)]` suite runs here on the host. Lives at
// `../../lamboot-core/src/loopback_cfg.rs`.
#[path = "../../lamboot-core/src/loopback_cfg.rs"]
#[cfg_attr(
    not(test),
    expect(
        dead_code,
        reason = "only the module's own #[cfg(test)] suite calls its crate-private items here"
    )
)]
pub mod loopback_cfg;

// Pure distro-family fingerprint + kernel/initrd/cmdline table (boot-from-ISO
// Path A2). Its inline `#[cfg(test)]` suite runs here on the host. Lives at
// `../../lamboot-core/src/distro_iso.rs`.
#[path = "../../lamboot-core/src/distro_iso.rs"]
#[cfg_attr(
    not(test),
    expect(
        dead_code,
        reason = "only the module's own #[cfg(test)] suite calls its crate-private items here"
    )
)]
pub mod distro_iso;

#[path = "../../lamboot-core/src/read_limit_pure.rs"]
pub mod read_limit_pure;

#[path = "../../lamboot-core/src/sb_classify_pure.rs"]
pub mod sb_classify_pure;

// The boot policy: fields and defaults, the `policy.toml` parser, the
// compiled-in floor and path matching, re-hosted verbatim. Reading the file
// from the ESP stays in `policy.rs`.
#[path = "../../lamboot-core/src/policy_pure.rs"]
pub mod policy_pure;

// The fw_cfg `opt/lamboot/config` JSON reader (Proxmox hookscript hand-off)
// and the version constants. Both are pure and carried inline suites that no
// build compiled: a UEFI crate can't run tests, and nothing included them
// here.
#[path = "../../lamboot-core/src/fw_cfg_config.rs"]
#[cfg_attr(
    not(test),
    expect(
        dead_code,
        reason = "only the module's own #[cfg(test)] suite calls its crate-private items here"
    )
)]
pub mod fw_cfg_config;

#[path = "../../lamboot-core/src/version.rs"]
#[expect(
    dead_code,
    reason = "the bootloader reads these constants; here only the module's own suite does, and it never reads the linker marker"
)]
pub mod version;

pub(crate) mod cache;
pub(crate) mod mock;

// The `fs_types` items are `pub(crate)` by design (they mirror the
// lamboot-core originals verbatim). Tests reference them through the
// module path rather than re-exporting, keeping visibility identical
// to the authoritative source.

#[cfg(test)]
mod tests;
