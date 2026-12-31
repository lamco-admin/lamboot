//! Layer: 0 — Platform Introspection.
//!
//! Hypervisor detection.
//!
//! Detects whether LamBoot is running inside a virtual machine and
//! identifies the hypervisor. On x86_64 from CPUID leaf 0x1 bit 31
//! (hypervisor present) and the vendor signatures (`hypervisor_cpuid`); elsewhere from
//! SMBIOS and the ACPI FADT (`hypervisor_pure`).

use alloc::string::String;

use crate::smbios::SystemInfo;

/// Hypervisor detection result
#[derive(Debug, Clone)]
pub(crate) struct HypervisorInfo {
    pub present: bool,
    pub name: Option<String>,
}

/// Detect hypervisor presence and identify vendor via CPUID.
#[cfg(target_arch = "x86_64")]
pub(crate) fn detect_hypervisor(_firmware: &SystemInfo) -> HypervisorInfo {
    // CPUID leaf 0x1, ECX bit 31 = hypervisor present
    let (_, _, ecx, _) = cpuid(0x01, 0);
    if ecx & 0x8000_0000 == 0 {
        return HypervisorInfo {
            present: false,
            name: None,
        };
    }

    let first = vendor_signature(0x4000_0000);
    let behind = vendor_signature(0x4000_0100);
    let name = crate::hypervisor_cpuid::hypervisor_from_signatures(&first, &behind)
        .map(String::from)
        .or_else(|| {
            // An unknown vendor is shown as it signs itself.
            let raw = core::str::from_utf8(&first)
                .unwrap_or("unknown")
                .trim_end_matches('\0');
            (!raw.is_empty()).then(|| String::from(raw))
        });
    HypervisorInfo {
        present: true,
        name,
    }
}

#[cfg(target_arch = "x86_64")]
fn vendor_signature(leaf: u32) -> [u8; 12] {
    let (_, ebx, ecx, edx) = cpuid(leaf, 0);
    let mut sig = [0u8; 12];
    sig[0..4].copy_from_slice(&ebx.to_le_bytes());
    sig[4..8].copy_from_slice(&ecx.to_le_bytes());
    sig[8..12].copy_from_slice(&edx.to_le_bytes());
    sig
}

#[cfg(not(target_arch = "x86_64"))]
pub(crate) fn detect_hypervisor(firmware: &SystemInfo) -> HypervisorInfo {
    let vendor = crate::acpi::fadt_hypervisor_vendor().unwrap_or_default();
    let name = crate::hypervisor_pure::hypervisor_from_firmware(
        firmware.manufacturer.as_deref().unwrap_or(""),
        firmware.product_name.as_deref().unwrap_or(""),
        &vendor,
    )
    .map(String::from);
    HypervisorInfo {
        present: name.is_some(),
        name,
    }
}

/// Execute CPUID instruction with leaf (EAX) and subleaf (ECX).
/// Returns (EAX, EBX, ECX, EDX).
#[cfg(target_arch = "x86_64")]
fn cpuid(leaf: u32, subleaf: u32) -> (u32, u32, u32, u32) {
    let eax: u32;
    let ebx: u32;
    let ecx: u32;
    let edx: u32;
    // SAFETY: CPUID is a read-only instruction with no side effects.
    // It's always available on x86_64 processors.
    // rbx is LLVM-reserved, so we save/restore it manually.
    unsafe {
        core::arch::asm!(
            "push rbx",
            "cpuid",
            "mov {ebx_out:e}, ebx",
            "pop rbx",
            inout("eax") leaf => eax,
            ebx_out = out(reg) ebx,
            inout("ecx") subleaf => ecx,
            inout("edx") 0u32 => edx,
            options(preserves_flags),
        );
    }
    (eax, ebx, ecx, edx)
}
