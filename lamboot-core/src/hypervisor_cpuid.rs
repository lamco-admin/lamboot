//! Layer: 0 (pure)
//!
//! Name the hypervisor from its CPUID vendor signatures (x86_64).

/// The name for a vendor signature, EBX:ECX:EDX of a hypervisor's base leaf.
fn vendor_name(signature: &[u8; 12]) -> Option<&'static str> {
    match signature {
        b"KVMKVMKVM\0\0\0" => Some("KVM"),
        b"Microsoft Hv" => Some("Hyper-V"),
        b"VMwareVMware" => Some("VMware"),
        b"XenVMMXenVMM" => Some("Xen"),
        b" lrpepyh \0\0\0" => Some("Parallels"),
        b"VBoxVBoxVBox" => Some("VirtualBox"),
        _ => None,
    }
}

/// `first` is leaf 0x40000000, `behind` leaf 0x40000100. KVM and Xen show a
/// guest set up for Windows Hyper-V's signature in the first and move their own
/// to the second. On Hyper-V itself the second leaf holds no signature.
pub(crate) fn hypervisor_from_signatures(
    first: &[u8; 12],
    behind: &[u8; 12],
) -> Option<&'static str> {
    let named = vendor_name(first);
    if named != Some("Hyper-V") {
        return named;
    }
    vendor_name(behind).or(named)
}
