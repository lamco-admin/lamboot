//! Layer: 0 (pure)
//!
//! Name the hypervisor from what firmware says, for processors without CPUID.
//!
//! SMBIOS and ACPI name the machine model, not the accelerator: QEMU under KVM,
//! QEMU emulating, and a Proxmox guest all read as QEMU. `KVM` is said only
//! where the product says it (oVirt, OpenStack), and Google's guests run on it.

/// `manufacturer` and `product` are SMBIOS type 1; `fadt_vendor` is the FADT's
/// "Hypervisor Vendor Identity" (ACPI 6.0), which QEMU fills with `QEMU`.
/// `None` is a physical machine, or a hypervisor that says neither.
pub(crate) fn hypervisor_from_firmware<'a>(
    manufacturer: &str,
    product: &str,
    fadt_vendor: &'a str,
) -> Option<&'a str> {
    if product.contains("KVM") || manufacturer.starts_with("Google") {
        return Some("KVM");
    }
    let by_maker = match manufacturer {
        "QEMU" => Some("QEMU"),
        "Xen" => Some("Xen"),
        "innotek GmbH" => Some("VirtualBox"),
        m if m.starts_with("VMware") => Some("VMware"),
        m if m.starts_with("Parallels") => Some("Parallels"),
        "Microsoft Corporation" if product == "Virtual Machine" => Some("Hyper-V"),
        _ => None,
    };
    if by_maker.is_some() {
        return by_maker;
    }
    // Hardware leaves the field zero or blank.
    let vendor = fadt_vendor.trim_matches(|c: char| c == '\0' || c == ' ');
    (!vendor.is_empty()).then_some(vendor)
}
