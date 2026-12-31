//! Hypervisor names from SMBIOS and ACPI (aarch64, which has no CPUID).

#[path = "../../lamboot-core/src/hypervisor_pure.rs"]
mod hypervisor_pure;

use hypervisor_pure::hypervisor_from_firmware as detect;

#[test]
fn qemu_is_named_from_either_table() {
    assert_eq!(detect("QEMU", "QEMU Virtual Machine", ""), Some("QEMU"));
    // A host that overrides SMBIOS type 1 still has QEMU's FADT.
    assert_eq!(detect("Acme", "Box", "QEMU\0\0\0\0"), Some("QEMU"));
}

#[test]
fn kvm_is_said_only_where_the_firmware_says_it() {
    assert_eq!(detect("Red Hat", "KVM", "QEMU"), Some("KVM"));
    assert_eq!(detect("Google", "Google Compute Engine", ""), Some("KVM"));
}

#[test]
fn other_hypervisors() {
    assert_eq!(detect("VMware, Inc.", "VMware20,1", ""), Some("VMware"));
    assert_eq!(
        detect("Microsoft Corporation", "Virtual Machine", ""),
        Some("Hyper-V")
    );
    assert_eq!(detect("Xen", "HVM domU", ""), Some("Xen"));
}

#[test]
fn hardware_is_not_a_guest() {
    for (maker, product) in [
        ("Ampere", "Mt. Jade"),
        ("Microsoft Corporation", "Surface Pro"),
        ("", ""),
    ] {
        assert_eq!(detect(maker, product, "\0\0\0\0\0\0\0\0"), None, "{maker}");
        assert_eq!(detect(maker, product, ""), None, "{maker}");
    }
}
