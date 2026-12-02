//! Layer: 1 — Firmware Boundary.
//!
//! Brings a natively loaded image's `BS->Exit` back to LamBoot.
//!
//! The firmware's `Exit` only works for images the firmware loaded: EDK2 looks
//! up its own record of the image beside the `LoadedImage` protocol, finds
//! LamBoot's struct there instead, and in OVMF resets the machine. A Linux
//! kernel's EFI stub calls `Exit` whenever it fails (an initrd it can't load, a
//! command line it rejects), so a failing kernel under the native loader reset
//! the machine instead of coming back to LamBoot. shim has the same problem
//! with the images it loads and solves it the same way: While such an image
//! runs, `Exit` is replaced, and a call for that image unwinds to where the
//! image was started, as if its entry point had returned the exit status.
//! Calls for any other image go on to the `Exit` that was there before.
//!
//! The unwind is setjmp/longjmp written as one assembly routine per
//! architecture. `call_entry` saves the registers the calling convention says
//! a callee preserves, then calls the entry point; `unwind` puts them back and
//! returns from `call_entry` with the exit status. Rust only ever sees
//! `call_entry` return once, which is why it isn't a Rust setjmp.

use core::ptr;

use uefi::{boot, Handle};
use uefi_raw::{
    table::{boot::BootServices, system::SystemTable},
    Char16, Status,
};

/// `EFI_IMAGE_ENTRY_POINT`.
pub(crate) type EntryFn =
    unsafe extern "efiapi" fn(image_handle: Handle, system_table: *mut SystemTable) -> Status;

type ExitFn = unsafe extern "efiapi" fn(
    image_handle: uefi_raw::Handle,
    exit_status: Status,
    exit_data_size: usize,
    exit_data: *mut Char16,
) -> Status;

/// The registers `call_entry` saved, laid out as its assembly writes them.
#[repr(C, align(16))]
struct JumpBuffer([u64; 32]);

struct Trap {
    jump: JumpBuffer,
    /// The image whose `Exit` unwinds; null while nothing is trapped.
    image: uefi_raw::Handle,
    /// The `Exit` that was in the table when the trap went in.
    previous: Option<ExitFn>,
    /// The exit data the image passed, freed once it's back.
    exit_data: *mut Char16,
    /// An image put its own `Exit` over LamBoot's and left it there. LamBoot's
    /// hook is then only reached through that one, and putting it on top
    /// again would make each call the other.
    buried: bool,
}

// SAFETY invariant: Boot services run on one processor without preemption of
// LamBoot's code, so TRAP is only touched by `start` and by `exit_hook`, which
// the firmware calls from inside the entry point `start` is running. Nothing
// holds a reference across either: Every access goes through `&raw mut`.
static mut TRAP: Trap = Trap {
    jump: JumpBuffer([0; 32]),
    image: ptr::null_mut(),
    previous: None,
    exit_data: ptr::null_mut(),
    buried: false,
};

/// Call `entry` for the image on `handle`, and return its status whether it
/// returns or calls `BS->Exit`.
///
/// # Safety
///
/// `entry` must be the entry point of the image installed on `handle`, which
/// LamBoot loaded itself and has verified, and `system_table` the firmware's.
/// Calls can't nest.
pub(crate) unsafe fn start(
    entry: EntryFn,
    handle: Handle,
    system_table: *mut SystemTable,
) -> Status {
    let trap = &raw mut TRAP;
    // SAFETY: The system table is valid while boot services run.
    let bs = unsafe { system_table.as_ref() }.map_or(ptr::null_mut(), |st| st.boot_services);
    // SAFETY: TRAP is LamBoot's own (see its invariant).
    if bs.is_null() || !unsafe { (*trap).image }.is_null() {
        // SAFETY: The caller's contract.
        return unsafe { entry(handle, system_table) };
    }

    // SAFETY: `bs` is the firmware's boot services table, which stays put
    // while boot services run. Swapping one pointer in it is how shim and
    // EDK2's own debug tools hook a service.
    unsafe {
        (*trap).image = handle.as_ptr();
        (*trap).exit_data = ptr::null_mut();
        if !(*trap).buried && !ptr::fn_addr_eq((*bs).exit, exit_hook as ExitFn) {
            (*trap).previous = Some((*bs).exit);
            (*bs).exit = exit_hook;
            reseal(bs);
        }
    }

    // SAFETY: The caller's contract for `entry`; TRAP's buffer is static, so
    // it outlives the call.
    let status = unsafe { call_entry(entry, handle, system_table, &raw mut (*trap).jump) };

    // SAFETY: As above. When something hooked `Exit` on top of LamBoot's and
    // left it there, LamBoot's hook stays in its chain and passes calls on.
    unsafe {
        (*trap).image = ptr::null_mut();
        if ptr::fn_addr_eq((*bs).exit, exit_hook as ExitFn) {
            if let Some(previous) = (*trap).previous {
                (*bs).exit = previous;
                reseal(bs);
            }
        } else {
            (*trap).buried = true;
        }
        if let Some(data) = ptr::NonNull::new((*trap).exit_data) {
            (*trap).exit_data = ptr::null_mut();
            // The image allocated it from pool, as the spec requires.
            let _ = boot::free_pool(data.cast());
        }
    }
    status
}

/// `BS->Exit` while a native image runs.
unsafe extern "efiapi" fn exit_hook(
    image_handle: uefi_raw::Handle,
    exit_status: Status,
    exit_data_size: usize,
    exit_data: *mut Char16,
) -> Status {
    let trap = &raw mut TRAP;
    // SAFETY: TRAP's invariant. The jump buffer was filled by the
    // `call_entry` that's still on the stack, because `image` is set only
    // while it runs; unwinding returns from it to `start`.
    unsafe {
        if !image_handle.is_null() && image_handle == (*trap).image {
            if exit_data_size > 0 {
                (*trap).exit_data = exit_data;
            }
            unwind(&raw const (*trap).jump, exit_status);
        }
        match (*trap).previous {
            Some(previous) => previous(image_handle, exit_status, exit_data_size, exit_data),
            None => Status::INVALID_PARAMETER,
        }
    }
}

/// Recompute the table's CRC after changing it, as the spec requires of
/// anyone who does.
///
/// # Safety
///
/// `bs` must be the firmware's boot services table.
unsafe fn reseal(bs: *mut BootServices) {
    // SAFETY: The caller's contract; the header says how long the table is,
    // and nothing writes to it while the slice is alive.
    unsafe {
        (*bs).header.crc = 0;
        let table = core::slice::from_raw_parts(bs.cast::<u8>(), (*bs).header.size as usize);
        if let Ok(crc) = boot::calculate_crc32(table) {
            (*bs).header.crc = crc;
        }
    }
}

// x86_64, Microsoft x64 calling convention (efiapi): The callee preserves RBX,
// RBP, RDI, RSI, R12 to R15, RSP, XMM6 to XMM15, MXCSR's control bits and the
// x87 control word. EDK2's SetJump saves the same set.
//
// Jump buffer: 0x00 RBX, 0x08 RBP, 0x10 RDI, 0x18 RSI, 0x20 R12 to 0x38 R15,
// 0x40 RSP after the return, 0x48 return address, 0x50 MXCSR, 0x54 x87 control
// word, 0x60 XMM6 to 0xF0 XMM15.

#[cfg(target_arch = "x86_64")]
#[unsafe(naked)]
unsafe extern "efiapi" fn call_entry(
    entry: EntryFn,
    image: Handle,
    system_table: *mut SystemTable,
    jump: *mut JumpBuffer,
) -> Status {
    core::arch::naked_asm!(
        "mov [r9 + 0x00], rbx",
        "mov [r9 + 0x08], rbp",
        "mov [r9 + 0x10], rdi",
        "mov [r9 + 0x18], rsi",
        "mov [r9 + 0x20], r12",
        "mov [r9 + 0x28], r13",
        "mov [r9 + 0x30], r14",
        "mov [r9 + 0x38], r15",
        "lea rax, [rsp + 8]",
        "mov [r9 + 0x40], rax",
        "mov rax, [rsp]",
        "mov [r9 + 0x48], rax",
        "stmxcsr dword ptr [r9 + 0x50]",
        "fnstcw word ptr [r9 + 0x54]",
        "movdqu xmmword ptr [r9 + 0x60], xmm6",
        "movdqu xmmword ptr [r9 + 0x70], xmm7",
        "movdqu xmmword ptr [r9 + 0x80], xmm8",
        "movdqu xmmword ptr [r9 + 0x90], xmm9",
        "movdqu xmmword ptr [r9 + 0xa0], xmm10",
        "movdqu xmmword ptr [r9 + 0xb0], xmm11",
        "movdqu xmmword ptr [r9 + 0xc0], xmm12",
        "movdqu xmmword ptr [r9 + 0xd0], xmm13",
        "movdqu xmmword ptr [r9 + 0xe0], xmm14",
        "movdqu xmmword ptr [r9 + 0xf0], xmm15",
        // 32 bytes of shadow space, and 8 more to align the stack to 16.
        "sub rsp, 40",
        "mov rax, rcx",
        "mov rcx, rdx",
        "mov rdx, r8",
        "call rax",
        "add rsp, 40",
        "ret",
    )
}

#[cfg(target_arch = "x86_64")]
#[unsafe(naked)]
unsafe extern "efiapi" fn unwind(jump: *const JumpBuffer, status: Status) -> ! {
    core::arch::naked_asm!(
        "mov rbx, [rcx + 0x00]",
        "mov rbp, [rcx + 0x08]",
        "mov rdi, [rcx + 0x10]",
        "mov rsi, [rcx + 0x18]",
        "mov r12, [rcx + 0x20]",
        "mov r13, [rcx + 0x28]",
        "mov r14, [rcx + 0x30]",
        "mov r15, [rcx + 0x38]",
        "ldmxcsr dword ptr [rcx + 0x50]",
        "fldcw word ptr [rcx + 0x54]",
        "movdqu xmm6, xmmword ptr [rcx + 0x60]",
        "movdqu xmm7, xmmword ptr [rcx + 0x70]",
        "movdqu xmm8, xmmword ptr [rcx + 0x80]",
        "movdqu xmm9, xmmword ptr [rcx + 0x90]",
        "movdqu xmm10, xmmword ptr [rcx + 0xa0]",
        "movdqu xmm11, xmmword ptr [rcx + 0xb0]",
        "movdqu xmm12, xmmword ptr [rcx + 0xc0]",
        "movdqu xmm13, xmmword ptr [rcx + 0xd0]",
        "movdqu xmm14, xmmword ptr [rcx + 0xe0]",
        "movdqu xmm15, xmmword ptr [rcx + 0xf0]",
        "cld",
        "mov rsp, [rcx + 0x40]",
        "mov rax, rdx",
        "jmp qword ptr [rcx + 0x48]",
    )
}

// AArch64, AAPCS64 (efiapi): The callee preserves X19 to X29, the link
// register as its return address, SP, and the low halves of V8 to V15. EDK2's
// SetJump saves the same set.
//
// Jump buffer: 0 X19 to 72 X28, 80 X29, 88 X30, 96 SP, 112 D8 to 168 D15.

#[cfg(target_arch = "aarch64")]
#[unsafe(naked)]
unsafe extern "efiapi" fn call_entry(
    entry: EntryFn,
    image: Handle,
    system_table: *mut SystemTable,
    jump: *mut JumpBuffer,
) -> Status {
    core::arch::naked_asm!(
        "stp x19, x20, [x3, #0]",
        "stp x21, x22, [x3, #16]",
        "stp x23, x24, [x3, #32]",
        "stp x25, x26, [x3, #48]",
        "stp x27, x28, [x3, #64]",
        "stp x29, x30, [x3, #80]",
        "mov x9, sp",
        "str x9, [x3, #96]",
        "stp d8, d9, [x3, #112]",
        "stp d10, d11, [x3, #128]",
        "stp d12, d13, [x3, #144]",
        "stp d14, d15, [x3, #160]",
        "stp x29, x30, [sp, #-16]!",
        "mov x29, sp",
        "mov x9, x0",
        "mov x0, x1",
        "mov x1, x2",
        "blr x9",
        "ldp x29, x30, [sp], #16",
        "ret",
    )
}

#[cfg(target_arch = "aarch64")]
#[unsafe(naked)]
unsafe extern "efiapi" fn unwind(jump: *const JumpBuffer, status: Status) -> ! {
    core::arch::naked_asm!(
        "ldp x19, x20, [x0, #0]",
        "ldp x21, x22, [x0, #16]",
        "ldp x23, x24, [x0, #32]",
        "ldp x25, x26, [x0, #48]",
        "ldp x27, x28, [x0, #64]",
        "ldp x29, x30, [x0, #80]",
        "ldr x9, [x0, #96]",
        "mov sp, x9",
        "ldp d8, d9, [x0, #112]",
        "ldp d10, d11, [x0, #128]",
        "ldp d12, d13, [x0, #144]",
        "ldp d14, d15, [x0, #160]",
        "mov x0, x1",
        "ret",
    )
}
