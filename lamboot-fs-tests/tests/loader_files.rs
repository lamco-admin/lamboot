//! The chainload loaders LamBoot offers are named per firmware architecture.
//! Both tables are tested here whatever the host is, against the names the
//! sources use: the UEFI specification's default removable-media file names
//! (`BOOTX64.EFI`, `BOOTAA64.EFI`), GRUB's `grub-install` (`grubx64.efi`,
//! `grubaa64.efi`), shim's `DEFAULT_LOADER` (`grub$(ARCH_SUFFIX).efi`, suffix
//! `x64` or `aa64`) and Debian's rEFInd packages (`refind_x64.efi`,
//! `refind_aa64.efi`).

use lamboot_fs_tests::discovery_pure::{
    path_ends_with_file, LoaderFiles, AA64_LOADER_FILES, NATIVE_LOADER_FILES, X64_LOADER_FILES,
};

fn all(files: &LoaderFiles) -> [&'static str; 4] {
    [
        files.grub,
        files.refind,
        files.removable_fallback,
        files.fallback_shim_next,
    ]
}

#[test]
fn the_x64_table_is_what_it_always_was() {
    assert_eq!(X64_LOADER_FILES.grub, "\\EFI\\grub\\grubx64.efi");
    assert_eq!(X64_LOADER_FILES.refind, "\\EFI\\refind\\refind_x64.efi");
    assert_eq!(
        X64_LOADER_FILES.removable_fallback,
        "\\EFI\\BOOT\\BOOTX64.EFI"
    );
    assert_eq!(
        X64_LOADER_FILES.fallback_shim_next,
        "\\EFI\\BOOT\\grubx64.efi"
    );
}

#[test]
fn the_aarch64_table_names_the_aa64_files() {
    assert_eq!(AA64_LOADER_FILES.grub, "\\EFI\\grub\\grubaa64.efi");
    assert_eq!(AA64_LOADER_FILES.refind, "\\EFI\\refind\\refind_aa64.efi");
    assert_eq!(
        AA64_LOADER_FILES.removable_fallback,
        "\\EFI\\BOOT\\BOOTAA64.EFI"
    );
    assert_eq!(
        AA64_LOADER_FILES.fallback_shim_next,
        "\\EFI\\BOOT\\grubaa64.efi"
    );
}

#[test]
fn neither_table_names_the_other_architecture() {
    for path in all(&AA64_LOADER_FILES) {
        assert!(!path.to_ascii_lowercase().contains("x64"), "{path}");
    }
    for path in all(&X64_LOADER_FILES) {
        assert!(!path.to_ascii_lowercase().contains("aa64"), "{path}");
    }
}

#[test]
fn every_path_is_a_backslash_path_from_the_esp_root() {
    for path in all(&X64_LOADER_FILES)
        .into_iter()
        .chain(all(&AA64_LOADER_FILES))
    {
        assert!(path.starts_with("\\EFI\\"), "{path}");
        assert!(!path.contains('/'), "{path}");
        assert!(path.to_ascii_lowercase().ends_with(".efi"), "{path}");
    }
}

#[test]
fn the_build_picks_the_table_for_its_own_architecture() {
    let expected = if cfg!(target_arch = "aarch64") {
        &AA64_LOADER_FILES
    } else {
        &X64_LOADER_FILES
    };
    assert_eq!(NATIVE_LOADER_FILES.grub, expected.grub);
    assert_eq!(NATIVE_LOADER_FILES.refind, expected.refind);
    assert_eq!(
        NATIVE_LOADER_FILES.removable_fallback,
        expected.removable_fallback
    );
}

#[test]
fn booting_from_the_removable_path_is_seen_for_each_architecture() {
    let aa = AA64_LOADER_FILES.removable_fallback;
    let x = X64_LOADER_FILES.removable_fallback;
    assert!(path_ends_with_file("\\EFI\\BOOT\\BOOTAA64.EFI", aa));
    assert!(path_ends_with_file("\\EFI\\BOOT\\BOOTX64.EFI", x));
    assert!(path_ends_with_file("\\efi\\boot\\bootaa64.efi", aa));
    assert!(path_ends_with_file("/EFI/BOOT/BOOTAA64.EFI", aa));
    assert!(path_ends_with_file("\\PciRoot\\EFI\\BOOT\\BOOTX64.EFI", x));
}

#[test]
fn another_architectures_or_another_directorys_file_is_not_the_removable_path() {
    let aa = AA64_LOADER_FILES.removable_fallback;
    let x = X64_LOADER_FILES.removable_fallback;
    assert!(!path_ends_with_file("\\EFI\\BOOT\\BOOTX64.EFI", aa));
    assert!(!path_ends_with_file("\\EFI\\BOOT\\BOOTAA64.EFI", x));
    assert!(!path_ends_with_file("\\EFI\\LamBoot\\lambootaa64.efi", aa));
    assert!(!path_ends_with_file("\\EFI\\fedora\\BOOTAA64.EFI", aa));
    assert!(!path_ends_with_file("\\EFI\\BOOT\\XBOOTAA64.EFI", aa));
    assert!(!path_ends_with_file("", aa));
}
