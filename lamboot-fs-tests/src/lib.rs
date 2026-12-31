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

#[path = "../../lamboot-core/src/btrfs_root_pure.rs"]
pub mod btrfs_root_pure;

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

// Which entry starts when nothing else decides: the newest kernel of the
// default installation, below every user choice.
#[path = "../../lamboot-core/src/default_pick_pure.rs"]
pub mod default_pick_pure;

// Pop!_OS / systemd-boot-discoverable-EFI auto-discovery helpers. Lives
// at `../../lamboot-core/src/discovery_pure.rs`; tests under
// `tests/discovery_pure.rs` cover the dirname-pattern recognizer and
// the pretty-name renderer. The Volume-dependent scanner
// (`discover_systemd_boot_dir_style` in `discovery.rs`) is exercised
// by the fleet QEMU validation on VM 124 (Pop!_OS).
#[path = "../../lamboot-core/src/discovery_pure.rs"]
pub mod discovery_pure;

#[path = "../../lamboot-core/src/other_esp_pure.rs"]
pub mod other_esp_pure;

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

// The device paths that give a started image its DeviceHandle and FilePath.
// What a start does to the crash counter.
#[path = "../../lamboot-core/src/boot_next_pure.rs"]
pub mod boot_next_pure;

#[path = "../../lamboot-core/src/boot_health_pure.rs"]
pub mod boot_health_pure;

#[path = "../../lamboot-core/src/image_path_pure.rs"]
pub mod image_path_pure;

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

// The trust-log `reason=` code for an LV that failed to open, from the message
// inside an `FsError::Unsupported`. Included before the LVM backends, which
// build their errors from its message constants.
#[path = "../../lamboot-core/src/lv_open_reason_pure.rs"]
pub mod lv_open_reason_pure;

// Where an LVM PV label may sit. The probe reads BlockIO in `partitions`; the
// sector scan is pure and runs here against PV images built in memory.
#[path = "../../lamboot-core/src/lvm_label_probe_pure.rs"]
pub mod lvm_label_probe_pure;

// The superblock of an md RAID1 member. `partitions` reads it off BlockIO; the
// parser is pure and runs here against superblocks mdadm wrote.
#[path = "../../lamboot-core/src/md_raid_pure.rs"]
pub mod md_raid_pure;

// The ZFS member probe's label offsets and magic scan. The probe itself reads
// BlockIO in `partitions::probe_superblock`; the offsets and the scan are pure
// and run here against real pool images.
#[path = "../../lamboot-core/src/zfs_label_probe_pure.rs"]
pub mod zfs_label_probe_pure;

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
// UKI PE section reader and os-release parser. It reads its file through
// `crate::fs::Volume`, so this crate supplies a stand-in that serves one
// in-memory file. The tests are in `uki_tests.rs`.
#[path = "../../lamboot-core/src/uki.rs"]
#[cfg_attr(
    not(test),
    expect(
        dead_code,
        reason = "only the tests in uki_tests.rs call this module's crate-private items"
    )
)]
pub mod uki;

#[path = "../../lamboot-core/src/uki_extras_pure.rs"]
pub mod uki_extras_pure;

#[path = "../../lamboot-core/src/random_seed_pure.rs"]
pub mod random_seed_pure;

// A UKI's menu entries: profiles, ids, aliases and the name-based UUID. The
// tests are in `uki_tests.rs`.
#[path = "../../lamboot-core/src/uki_entries_pure.rs"]
#[cfg_attr(
    not(test),
    expect(
        dead_code,
        reason = "only the tests in uki_tests.rs call this module's crate-private items"
    )
)]
pub mod uki_entries_pure;

#[cfg_attr(
    not(test),
    expect(
        dead_code,
        reason = "only uki.rs and its tests use the stand-in volume"
    )
)]
pub(crate) mod fs {
    pub(crate) struct FsError;

    pub(crate) struct Volume {
        pub(crate) file: Vec<u8>,
    }

    impl Volume {
        pub(crate) fn read_at_str(
            &mut self,
            _path: &str,
            offset: u64,
            len: usize,
        ) -> Result<Vec<u8>, FsError> {
            let start = usize::try_from(offset).map_err(|_| FsError)?;
            // A short read at the end of the file returns what is there, as the
            // real volume does.
            let end = start.saturating_add(len).min(self.file.len());
            self.file.get(start..end).map(<[u8]>::to_vec).ok_or(FsError)
        }
    }
}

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

#[path = "../../lamboot-core/src/ext4_claims_pure.rs"]
pub mod ext4_claims_pure;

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

// The reader wrappers LamBoot adds on top of the filesystem crates, included
// by path so the tests run the code that ships. `fs_backend` is the trait and
// error type they speak, `block_source` the seam they read through, and
// `fs_shared` what `block_source` shares a backend with.
#[path = "../../lamboot-core/src/fs_backend.rs"]
pub(crate) mod fs_backend;

#[path = "../../lamboot-core/src/fs_shared.rs"]
#[expect(
    dead_code,
    reason = "block_source only needs the SharedBackend alias; the rest of fs_shared is for the dispatcher"
)]
pub(crate) mod fs_shared;

#[path = "../../lamboot-core/src/block_source.rs"]
#[expect(
    dead_code,
    reason = "the UEFI block and file sources are in the same file and nothing here reads a BlockIO"
)]
pub(crate) mod block_source;

#[cfg(feature = "media")]
#[path = "../../lamboot-core/src/fs_backend_lamfold.rs"]
#[cfg_attr(
    not(test),
    expect(dead_code, reason = "only the reader tests mount a lamfold backend")
)]
pub(crate) mod fs_backend_lamfold;

// The btrfs wrapper reads `FsInfo::uuid` from the partition probe, which lives in
// lamboot-core's UEFI-only `partitions` module. This stand-in has the one field
// the wrapper uses; if the wrapper starts to use another, this stops compiling.
pub(crate) mod partitions {
    pub(crate) struct FsInfo {
        pub(crate) uuid: Option<alloc::string::String>,
    }
}

// The LVM adapters, the FAT reader and the dispatcher, which probes a source and
// picks the backend. Included so the tests run the real `dispatch_fs_over_source`.
#[path = "../../lamboot-core/src/fs_backend_ext4.rs"]
#[expect(
    dead_code,
    reason = "only the source-generic paths run on the host; the UEFI handle and LVM entry points don't"
)]
pub(crate) mod fs_backend_ext4;

#[path = "../../lamboot-core/src/fs_backend_fat_ro.rs"]
#[expect(
    dead_code,
    reason = "only the source-generic paths run on the host; the UEFI handle and LVM entry points don't"
)]
pub(crate) mod fs_backend_fat_ro;

#[path = "../../lamboot-core/src/fs_backend_lvm.rs"]
#[expect(
    dead_code,
    reason = "only the source-generic paths run on the host; the UEFI handle and LVM entry points don't"
)]
pub(crate) mod fs_backend_lvm;

#[path = "../../lamboot-core/src/fs_backend_lvm_btrfs.rs"]
pub(crate) mod fs_backend_lvm_btrfs;

#[path = "../../lamboot-core/src/fs_backend_lvm_fat.rs"]
pub(crate) mod fs_backend_lvm_fat;

#[path = "../../lamboot-core/src/fs_backend_lvm_dispatch.rs"]
#[expect(
    dead_code,
    reason = "only the source-generic paths run on the host; the UEFI handle and LVM entry points don't"
)]
pub(crate) mod fs_backend_lvm_dispatch;

#[path = "../../lamboot-core/src/fs_backend_btrfs.rs"]
#[expect(
    dead_code,
    reason = "the constructor that takes a UEFI handle is never called on the host"
)]
pub(crate) mod fs_backend_btrfs;

#[cfg(feature = "xfs")]
#[path = "../../lamboot-core/src/fs_backend_xfs.rs"]
#[expect(
    dead_code,
    reason = "the constructor that takes a UEFI handle is never called on the host"
)]
pub(crate) mod fs_backend_xfs;

#[cfg(feature = "zfs")]
#[path = "../../lamboot-core/src/fs_backend_zfs.rs"]
#[expect(
    dead_code,
    reason = "only the source-generic pool import runs on the host"
)]
pub(crate) mod fs_backend_zfs;

#[cfg(feature = "exfat")]
#[path = "../../lamboot-core/src/fs_backend_exfat.rs"]
#[expect(
    dead_code,
    reason = "the constructor that takes a UEFI handle is never called on the host"
)]
pub(crate) mod fs_backend_exfat;

#[cfg(test)]
mod tests;

#[cfg(test)]
mod uki_tests;

#[cfg(test)]
mod reader_tests;

// Which glyph of the menu's font a character is drawn with.
#[path = "../../lamboot-core/src/glyph_pure.rs"]
pub mod glyph_pure;

// The menu's command line editor: the line, its cursor and its scrolling,
// without the firmware keys and drawing around it.
#[path = "../../lamboot-core/src/line_editor_pure.rs"]
pub mod line_editor_pure;

// The keys a serial terminal sends as escape sequences.
#[path = "../../lamboot-core/src/terminal_keys_pure.rs"]
pub mod terminal_keys_pure;

#[cfg(test)]
mod btrfs_root_tests {
    use crate::btrfs_root_pure::{
        root_filesystem_uuid, rootflags_subvolume, Subvolume, TOP_LEVEL_ID,
    };

    fn path(p: &str) -> Option<Subvolume> {
        Some(Subvolume::Path(p.into()))
    }

    #[test]
    fn rootflags_name_the_subvolume_as_the_kernel_reads_them() {
        let cases = [
            ("root=UUID=x rw rootflags=subvol=@ quiet", path("/@")),
            ("rootflags=subvol=/@rootfs/", path("/@rootfs")),
            ("rootflags=compress=zstd:1,subvol=root", path("/root")),
            (
                "rootflags=subvol=@/.snapshots/1/snapshot",
                path("/@/.snapshots/1/snapshot"),
            ),
            ("rootflags=subvol=@old rootflags=subvol=@", path("/@")),
            ("rootflags=subvolid=256", Some(Subvolume::Id(256))),
            ("rootflags=subvolid=256,subvol=@", path("/@")),
            ("rootflags=subvol=/", Some(Subvolume::Id(TOP_LEVEL_ID))),
            (r#"rootflags="subvol=@""#, path("/@")),
            ("rootflags=noatime", None),
            ("rootflags=subvol=@/../x", None),
            ("rootflags=subvol=", None),
            ("rootflags=subvolid=0", None),
            ("quiet -- rootflags=subvol=@", None),
            ("", None),
        ];
        for (options, want) in cases {
            assert_eq!(rootflags_subvolume(options), want, "{options}");
        }
        let long = "a/".repeat(4000);
        assert_eq!(
            rootflags_subvolume(&format!("rootflags=subvol={long}")),
            None
        );
    }

    #[test]
    fn only_root_by_filesystem_uuid_identifies_the_volume() {
        assert_eq!(root_filesystem_uuid("root=UUID=ab-cd rw"), Some("ab-cd"));
        assert_eq!(root_filesystem_uuid("root=PARTUUID=ab-cd"), None);
        assert_eq!(root_filesystem_uuid("rw"), None);
    }
}

#[cfg(test)]
mod root_logical_volume_tests {
    use crate::lvm_label_probe_pure::root_logical_volume;

    #[test]
    fn root_names_a_logical_volume_by_either_of_its_paths() {
        let cases = [
            ("root=/dev/mapper/vg0-slash rw", Some(("vg0", "slash"))),
            (
                "root=/dev/mapper/my--vg-my--root",
                Some(("my-vg", "my-root")),
            ),
            ("root=/dev/vg0/slash", Some(("vg0", "slash"))),
            ("root=/dev/mapper/cryptroot", None),
            ("root=/dev/vda2", None),
            ("root=UUID=ab", None),
            ("root=/dev/disk/by-id/x", None),
            ("rw -- root=/dev/vg0/slash", None),
        ];
        for (options, want) in cases {
            let want = want.map(|(vg, lv): (&str, &str)| (vg.to_string(), lv.to_string()));
            assert_eq!(root_logical_volume(options), want, "{options}");
        }
    }
}

// What the firmware and the display hand LamBoot as raw bytes, re-hosted
// verbatim: the EDID, the SMBIOS structures measured into PCR 1, a HII keyboard
// layout and the EFI System Resource Table.
#[path = "../../lamboot-core/src/edid_pure.rs"]
pub mod edid_pure;
#[path = "../../lamboot-core/src/keyboard_layout_pure.rs"]
pub mod keyboard_layout_pure;
#[path = "../../lamboot-core/src/smbios_measure_pure.rs"]
pub mod smbios_measure_pure;
#[path = "../../lamboot-core/src/sysfail_pure.rs"]
pub mod sysfail_pure;
