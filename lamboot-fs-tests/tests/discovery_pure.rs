//! Host-side unit tests for the pure helpers in
//! `lamboot-core/src/discovery_pure.rs`. The Volume-dependent scanner
//! (`discover_systemd_boot_dir_style`) is exercised by the QEMU /
//! fleet harness on VM 124 (Pop!_OS).
//!
//! The pure helpers cover the *recognizer* and *renderer* layers:
//!   * `looks_like_distro_uuid_dir` — true/false on directory-name shapes
//!   * `pretty_name_from_distro_uuid_dir` — display rendering
//!   * `forward_to_backslash` — path-style conversion

use lamboot_fs_tests::discovery_pure::{
    distinct_titles, forward_to_backslash, looks_like_distro_uuid_dir,
    pretty_name_from_distro_uuid_dir, same_esp_path, vendor_loader, vendor_title, TitleFacts,
    AA64_LOADER_FILES, X64_LOADER_FILES,
};

// ---------------------------------------------------------------------------
// A distribution's own GRUB in \EFI\<vendor>\
// ---------------------------------------------------------------------------

const UBUNTU: [&str; 4] = ["shimx64.efi", "grubx64.efi", "mmx64.efi", "grub.cfg"];

#[test]
fn a_vendor_grub_is_started_directly_without_secure_boot() {
    assert_eq!(
        vendor_loader(&X64_LOADER_FILES, "ubuntu", &UBUNTU, false),
        Some(("grubx64.efi", "grubx64.efi"))
    );
}

#[test]
fn under_secure_boot_the_vendor_shim_starts_it() {
    assert_eq!(
        vendor_loader(&X64_LOADER_FILES, "ubuntu", &UBUNTU, true),
        Some(("shimx64.efi", "grubx64.efi"))
    );
    // Arch's grub-install writes no shim.
    assert_eq!(
        vendor_loader(&X64_LOADER_FILES, "arch", &["grubx64.efi"], true),
        Some(("grubx64.efi", "grubx64.efi"))
    );
}

#[test]
fn file_names_match_in_any_case_and_in_opensuse_and_aarch64_spellings() {
    assert_eq!(
        vendor_loader(
            &X64_LOADER_FILES,
            "opensuse",
            &["SHIM.EFI", "GRUB.EFI"],
            true
        ),
        Some(("SHIM.EFI", "GRUB.EFI"))
    );
    assert_eq!(
        vendor_loader(
            &AA64_LOADER_FILES,
            "debian",
            &["shimaa64.efi", "grubaa64.efi"],
            true
        ),
        Some(("shimaa64.efi", "grubaa64.efi"))
    );
}

#[test]
fn a_shim_without_a_grub_and_the_other_directories_give_no_entry() {
    assert_eq!(
        vendor_loader(&X64_LOADER_FILES, "fedora", &["shimx64.efi"], true),
        None
    );
    for dir in [
        "BOOT",
        "LamBoot",
        "grub",
        "GRUB",
        "refind",
        "Linux",
        "Microsoft",
    ] {
        assert_eq!(
            vendor_loader(&X64_LOADER_FILES, dir, &UBUNTU, false),
            None,
            "{dir}"
        );
    }
}

#[test]
fn entries_are_named_after_the_vendor() {
    assert_eq!(vendor_title("ubuntu"), "Ubuntu GRUB");
    assert_eq!(vendor_title("opensuse"), "openSUSE GRUB");
    assert_eq!(vendor_title("redhat"), "Red Hat GRUB");
    assert_eq!(vendor_title("endeavouros"), "Endeavouros GRUB");
}

#[test]
fn esp_paths_compare_across_separators_and_case() {
    assert!(same_esp_path(
        "/EFI/Ubuntu/grubx64.efi",
        "\\EFI\\ubuntu\\GRUBX64.EFI"
    ));
    assert!(!same_esp_path(
        "\\EFI\\debian\\grubx64.efi",
        "\\EFI\\ubuntu\\grubx64.efi"
    ));
}

// ---------------------------------------------------------------------------
// looks_like_distro_uuid_dir — accept the cases we MUST recognize
// ---------------------------------------------------------------------------

#[test]
fn pop_os_full_uuid_layout_is_recognized() {
    // Pop!_OS canonical kernelstub layout: \EFI\Pop_OS-<root-fs-uuid>\
    assert!(looks_like_distro_uuid_dir(
        "Pop_OS-fc9ac3db-cac4-48bd-b437-cd47301f1c7f"
    ));
}

#[test]
fn pop_os_recovery_short_uuid_is_recognized() {
    // Pop!_OS Recovery uses a shorter ID: \EFI\Recovery-<short-id>\
    assert!(looks_like_distro_uuid_dir("Recovery-79EB-58C6"));
}

#[test]
fn garuda_style_full_uuid_recognized() {
    // Garuda variants and custom systemd-boot installs use the same
    // <name>-<uuid> shape — the scanner must pick them up generically,
    // not via a hard-coded distro list.
    assert!(looks_like_distro_uuid_dir(
        "Garuda-aabbccdd-eeff-0011-2233-445566778899"
    ));
}

#[test]
fn lowercase_distro_name_is_recognized() {
    assert!(looks_like_distro_uuid_dir(
        "ubuntu-12345678-90ab-cdef-1234-567890abcdef"
    ));
}

#[test]
fn underscore_in_distro_name_is_recognized() {
    // System76's `Pop_OS` uses underscore — must be permitted in
    // the name portion (before the dash).
    assert!(looks_like_distro_uuid_dir("My_Distro-abcd1234"));
}

// ---------------------------------------------------------------------------
// looks_like_distro_uuid_dir — reject the cases we MUST NOT pick up
// ---------------------------------------------------------------------------

#[test]
fn linux_dir_rejected() {
    // /EFI/Linux/ is the UKI scanner's domain, not ours
    assert!(!looks_like_distro_uuid_dir("Linux"));
}

#[test]
fn boot_dir_rejected() {
    // /EFI/BOOT/ is the firmware-fallback synthetic
    assert!(!looks_like_distro_uuid_dir("BOOT"));
}

#[test]
fn fedora_dir_rejected_no_dash() {
    // /EFI/fedora/ has no dash → not our pattern
    assert!(!looks_like_distro_uuid_dir("fedora"));
}

#[test]
fn lamboot_dir_rejected_no_dash() {
    // /EFI/LamBoot/ — our own canonical install — must never be
    // mistaken for a kernel directory.
    assert!(!looks_like_distro_uuid_dir("LamBoot"));
}

#[test]
fn systemd_dir_rejected_no_dash() {
    // /EFI/systemd/ — sd-boot binary lives here, not a kernel dir.
    assert!(!looks_like_distro_uuid_dir("systemd"));
}

#[test]
fn microsoft_dir_rejected_no_dash() {
    // /EFI/Microsoft/ — Windows Boot Manager dir.
    assert!(!looks_like_distro_uuid_dir("Microsoft"));
}

#[test]
fn dash_prefix_rejected() {
    // Empty distro name on the left of the dash.
    assert!(!looks_like_distro_uuid_dir("-fc9ac3db"));
}

#[test]
fn suffix_too_short_rejected() {
    // Suffix has fewer than 4 hex digits.
    assert!(!looks_like_distro_uuid_dir("foo-aa"));
}

#[test]
fn non_hex_suffix_rejected() {
    // Suffix contains non-hex letters → not UUID-shaped.
    assert!(!looks_like_distro_uuid_dir("foo-zzzzzzzz"));
}

#[test]
fn name_starting_with_digit_rejected() {
    // Distro names start with a letter.
    assert!(!looks_like_distro_uuid_dir(
        "1Pop_OS-fc9ac3db-cac4-48bd-b437-cd47301f1c7f"
    ));
}

#[test]
fn name_with_dot_rejected() {
    // Dots aren't allowed in the name (would be unusual + ambiguous).
    assert!(!looks_like_distro_uuid_dir("foo.bar-aabbccdd"));
}

#[test]
fn empty_string_rejected() {
    assert!(!looks_like_distro_uuid_dir(""));
}

// ---------------------------------------------------------------------------
// pretty_name_from_distro_uuid_dir — display rendering
// ---------------------------------------------------------------------------

#[test]
fn pop_os_renders_with_bang() {
    // System76 escapes `!` as `_` in the directory name; we render
    // the user-facing display correctly.
    assert_eq!(
        pretty_name_from_distro_uuid_dir("Pop_OS-fc9ac3db-cac4-48bd-b437-cd47301f1c7f"),
        "Pop!_OS"
    );
}

#[test]
fn recovery_renders_plain() {
    assert_eq!(
        pretty_name_from_distro_uuid_dir("Recovery-79EB-58C6"),
        "Recovery"
    );
}

#[test]
fn garuda_renders_plain() {
    assert_eq!(
        pretty_name_from_distro_uuid_dir("Garuda-aabbccdd-eeff-0011-2233-445566778899"),
        "Garuda"
    );
}

#[test]
fn ubuntu_renders_plain() {
    assert_eq!(
        pretty_name_from_distro_uuid_dir("ubuntu-12345678-90ab-cdef-1234-567890abcdef"),
        "ubuntu"
    );
}

// ---------------------------------------------------------------------------
// forward_to_backslash — path-style conversion
// ---------------------------------------------------------------------------

#[test]
fn forward_to_backslash_basic() {
    assert_eq!(
        forward_to_backslash("/EFI/Pop_OS-foo/vmlinuz.efi"),
        "\\EFI\\Pop_OS-foo\\vmlinuz.efi"
    );
}

#[test]
fn forward_to_backslash_already_backslash() {
    // Idempotent on backslash input.
    assert_eq!(forward_to_backslash("\\EFI\\foo\\bar"), "\\EFI\\foo\\bar");
}

#[test]
fn forward_to_backslash_empty() {
    assert_eq!(forward_to_backslash(""), "");
}

#[test]
fn shim_is_known_by_its_sbat_row_or_its_name() {
    use lamboot_fs_tests::discovery_pure::is_shim;
    let shim = b"..sbat,1,SBAT Version,sbat,1,https://x\nshim,4,UEFI shim,shim,1,https://y\n";
    let grub = b"..sbat,1,SBAT Version,sbat,1,https://x\ngrub,5,Free Software Foundation,grub\n";
    assert!(is_shim("\\EFI\\BOOT\\BOOTX64.EFI", shim));
    assert!(is_shim("\\EFI\\fedora\\shimx64.efi", b"no sbat"));
    assert!(is_shim("/EFI/debian/SHIMAA64.EFI", b""));
    assert!(!is_shim("\\EFI\\fedora\\grubx64.efi", grub));
    assert!(!is_shim(
        "\\EFI\\Microsoft\\Boot\\bootmgfw.efi",
        b"shim, in passing"
    ));
    assert!(!is_shim("", b""));
}

fn facts(title: &str, version: &str, machine: &str, id: &str) -> TitleFacts {
    let some = |s: &str| (!s.is_empty()).then(|| s.to_string());
    TitleFacts {
        title: title.to_string(),
        version: some(version),
        machine_id: some(machine),
        id: id.to_string(),
    }
}

#[test]
fn equal_titles_get_the_version_and_others_stay() {
    // kernel-install on Fedora: One title for every kernel.
    let fedora = "Fedora Linux 43 (Workstation Edition)";
    let mid = "37a4ae125ec04679814eeb5ae8b367ed";
    assert_eq!(
        distinct_titles(&[
            facts(fedora, "7.3.6-100.fc43.x86_64", mid, "a.conf"),
            facts(fedora, "7.2.11-100.fc43.x86_64", mid, "b.conf"),
            facts("Fedora GRUB", "", "", "auto-grub"),
        ]),
        [
            "Fedora Linux 43 (Workstation Edition) (7.3.6-100.fc43.x86_64)",
            "Fedora Linux 43 (Workstation Edition) (7.2.11-100.fc43.x86_64)",
            "Fedora GRUB",
        ]
    );
}

#[test]
fn equal_titles_and_versions_get_the_machine_then_the_id() {
    let titles = distinct_titles(&[
        facts("Debian", "7.3", "0123456789abcdef", "a.conf"),
        facts("Debian", "7.3", "fedcba9876543210", "b.conf"),
        facts("Arch", "", "", "c.conf"),
        facts("Arch", "", "", "d.conf"),
        // The version is in the title already and isn't repeated.
        facts("Mint (6.14)", "6.14", "", "e.conf"),
        facts("Mint (6.14)", "6.14", "", "f.conf"),
    ]);
    assert_eq!(
        titles,
        [
            "Debian (7.3) (01234567)",
            "Debian (7.3) (fedcba98)",
            "Arch (c.conf)",
            "Arch (d.conf)",
            "Mint (6.14) (e.conf)",
            "Mint (6.14) (f.conf)",
        ]
    );
    assert!(distinct_titles(&[]).is_empty());
}
