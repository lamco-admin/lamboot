//! Hypervisor names from CPUID vendor signatures (x86_64).

#[path = "../../lamboot-core/src/hypervisor_cpuid.rs"]
mod hypervisor_cpuid;

use hypervisor_cpuid::hypervisor_from_signatures as detect;

const HYPERV: &[u8; 12] = b"Microsoft Hv";
const KVM: &[u8; 12] = b"KVMKVMKVM\0\0\0";
const XEN: &[u8; 12] = b"XenVMMXenVMM";
const NONE: &[u8; 12] = &[0; 12];

#[test]
fn kvm_and_xen_are_named_behind_the_signature_for_windows() {
    assert_eq!(detect(HYPERV, KVM), Some("KVM"));
    assert_eq!(detect(HYPERV, XEN), Some("Xen"));
}

#[test]
fn hyper_v_itself_stays_hyper_v() {
    assert_eq!(detect(HYPERV, NONE), Some("Hyper-V"));
    // A leaf out of range can return another leaf's data.
    assert_eq!(
        detect(HYPERV, b"\x07\0\0\0\x01\0\0\0\xff\0\0\0"),
        Some("Hyper-V")
    );
}

#[test]
fn a_first_signature_with_a_name_of_its_own_wins() {
    assert_eq!(detect(KVM, NONE), Some("KVM"));
    assert_eq!(detect(b"VMwareVMware", KVM), Some("VMware"));
    assert_eq!(detect(b"TCGTCGTCGTCG", NONE), None);
}
