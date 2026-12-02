//! Layer: 3 — Parsers & Shared Types.
//!
//! Native Rust PE loader — SDS-3.
//!
//! Loads a PE/COFF binary from a byte slice into memory, applies
//! base relocations, installs a `LoadedImageProtocol` handle, and
//! returns a ready-to-invoke `LoadedImage`. **Does not call
//! `BS->LoadImage()` / `BS->StartImage()` — that is the whole point.**
//!
//! Trust verification (ShimLock::Verify or equivalent) happens BEFORE
//! `load_pe` is called, in SDS-4's trust-chain layer or in the v0.9.x
//! transitional wrapper inside `boot.rs`. The loader itself treats its
//! input as pre-verified bytes.
//!
//! The pure byte-parsing and relocation-math code lives in
//! `pe_loader_pure.rs` so host tests can include it via `#[path]` and
//! exercise every validation + reloc branch without firmware.

// Some items (LoadedImage accessors like sha256, source_backend) are
// not yet called from boot.rs — they'll be used by PR-4's QEMU
// trust-log assertions. Allow dead_code while those paths round out.
#![allow(dead_code)]

use alloc::boxed::Box;
use core::{ffi::c_void, ptr};

use uefi::{
    boot::{AllocateType, MemoryType},
    Handle,
};
use uefi_raw::{
    protocol::loaded_image::LoadedImageProtocol,
    table::{boot::MemoryType as RawMemoryType, system::SystemTable},
};

use crate::{
    exit_trap::EntryFn,
    pe_loader_pure::{
        apply_relocations_to_slice, hex_encode_32, parse_headers_with_diag, place_aligned,
        placement_alignment, placement_slack_pages, plan_wx, sha256_of, validate_headers,
        PeLoadError, PeSummary, WxPlan,
    },
};

/// Handle to a loaded, ready-to-run PE image.
///
/// Opaque to callers. The only operations are `start_image` (consumes
/// self) and `Drop` (uninstalls the protocol, then frees). Carries all
/// state needed for both.
pub(crate) struct LoadedImage {
    /// Image base in UEFI memory where we copied sections.
    image_base: *mut u8,
    /// Total size in bytes of the image (= SizeOfImage).
    image_size: usize,
    /// Computed entry point = image_base + entry_rva, cast to the EFI
    /// entry-point calling convention.
    entry_point: EntryFn,
    /// UEFI handle returned by `install_protocol_interface`. Non-zero
    /// on success; used at `start_image` time as the child's image
    /// handle argument.
    handle: Handle,
    /// Pages we allocated. Drop frees them.
    pages_allocated: usize,
    /// SHA-256 of the ORIGINAL input bytes (pre-relocation). Passed
    /// back to the caller for the `image_loaded_native` trust-log event.
    sha256: [u8; 32],
    /// Backend tag the bytes came from, for trust-log annotation.
    source_backend: &'static str,
    /// The LoadedImageProtocol struct installed on `handle`. It must
    /// outlive every firmware consumer of the protocol (kernels cache it
    /// through ExitBootServices); Drop frees it only once it's uninstalled.
    protocol_data: Option<Box<LoadedImageProtocol>>,
    /// Heap-leaked load-options buffer (UTF-16). Kept alive in the
    /// struct so firmware's reads of `LoadedImageProtocol.load_options`
    /// don't dangle.
    load_options_guard: Option<Box<[u16]>>,
    /// What the W^X pass did, as a trust-log token.
    wx: &'static str,
}

impl LoadedImage {
    /// SHA-256 of the original bytes (pre-relocation). For trust-log use.
    #[must_use]
    pub(crate) fn sha256(&self) -> &[u8; 32] {
        &self.sha256
    }

    /// Hex-encoded SHA-256 — convenience for `TrustEvent::with_sha256`.
    #[must_use]
    pub(crate) fn sha256_hex(&self) -> alloc::string::String {
        hex_encode_32(&self.sha256)
    }

    /// Backend identifier of the volume the bytes came from.
    #[must_use]
    pub(crate) fn source_backend(&self) -> &'static str {
        self.source_backend
    }

    /// What the W^X pass did with the image (`applied`, `no_protocol`,
    /// `failed_reverted`, or why it was skipped).
    #[must_use]
    pub(crate) fn wx(&self) -> &'static str {
        self.wx
    }
}

impl Drop for LoadedImage {
    fn drop(&mut self) {
        // Reached when the image came back from its entry point, by returning
        // or through the Exit trap, or never started (the SHA-256 check
        // refused it). A kernel that boots never comes back. The firmware
        // drops an image the same way: Uninstall its LoadedImage protocol,
        // then free what the protocol points at.
        let Some(protocol) = self.protocol_data.take() else {
            return;
        };
        let interface = ptr::from_ref::<LoadedImageProtocol>(&protocol).cast::<c_void>();
        // SAFETY: `handle` and `interface` are exactly what
        // install_loaded_image_protocol installed, and the image isn't running.
        let uninstalled = unsafe {
            uefi::boot::uninstall_protocol_interface(
                self.handle,
                &LoadedImageProtocol::GUID,
                interface,
            )
        };
        if let Err(e) = uninstalled {
            // The firmware still lists the image, so everything the protocol
            // points at has to stay where it is.
            log::warn!(
                "native image: LoadedImage not uninstalled ({:?}); keeping its memory",
                e.status()
            );
            Box::leak(protocol);
            if let Some(options) = self.load_options_guard.take() {
                Box::leak(options);
            }
            return;
        }
        drop(protocol);
        self.load_options_guard = None;
        if let Some(base) = ptr::NonNull::new(self.image_base) {
            // SAFETY: image_base / pages_allocated are the exact values
            // allocate_pages returned during load_pe, and with the protocol
            // gone nothing refers to the range.
            unsafe {
                let _ = uefi::boot::free_pages(base, self.pages_allocated);
            }
        }
    }
}

/// Parse, allocate, copy, relocate, install — returns a ready
/// `LoadedImage`. Does NOT invoke the entry point. SDS-3 §2.2.
///
/// `load_options` is the kernel cmdline, already encoded as UTF-16
/// with NUL terminator. `None` for images that don't need options
/// (chainload, diagnostic modules).
///
/// `source_backend` is the `BackendTag` of the volume the bytes came
/// from — for trust-log annotation.
pub(crate) fn load_pe(
    bytes: &[u8],
    load_options: Option<Box<[u16]>>,
    source_backend: &'static str,
    diag_esp: Option<&mut crate::fs::Volume>,
) -> Result<LoadedImage, PeLoadError> {
    let mut diag = diag_esp;
    macro_rules! diag {
        ($msg:expr) => {
            if let Some(ref mut e) = diag {
                crate::diag::append(e, $msg);
            }
        };
    }
    diag!("PE1 enter_load_pe\n");

    // Build a closure that forwards to the diag esp. We CAN'T capture
    // `diag` (the &mut Option<&mut Volume>) into a FnMut and use it
    // both inside parse_headers_with_diag AND afterward without
    // lifetime acrobatics; so we just split into a brief scope.
    let summary = {
        let mut cb_diag = |msg: &str| {
            if let Some(ref mut e) = diag {
                crate::diag::append(e, msg);
            }
        };
        parse_headers_with_diag(bytes, Some(&mut cb_diag))?
    };
    diag!("PE2 after_parse_headers\n");
    validate_headers(&summary, bytes)?;
    diag!("PE3 after_validate_headers\n");

    let sha256 = sha256_of(bytes);
    diag!("PE4 after_sha256\n");

    diag!("PE5 before_allocate_image_pages\n");
    let (image_base, pages_allocated, actual_base) = allocate_image_pages(&summary)?;
    if let Some(ref mut e) = diag {
        crate::diag::append_fmt(
            e,
            format_args!("PE6 after_allocate_image_pages pages={pages_allocated}\n"),
        );
    }

    diag!("PE7 before_write_bytes_zero\n");
    // SAFETY: allocate_image_pages returned pages_allocated whole pages at
    // image_base, so zeroing pages_allocated * 4096 bytes stays inside the
    // allocation, which nothing else references yet.
    unsafe {
        ptr::write_bytes(image_base, 0, pages_allocated * 4096);
    }
    diag!("PE8 after_write_bytes_zero\n");

    // 5. Copy each section.
    // SAFETY: summary.sections came from validate_headers which
    // bounds-checked every (raw_offset, copy_len) against bytes.len()
    // and every (virt_addr, virt_size) against size_of_image. The
    // destination range is inside our allocation.
    diag!("PE9 before_copy_sections\n");
    for plan in &summary.sections {
        if plan.copy_len == 0 {
            continue;
        }
        unsafe {
            let src = bytes.as_ptr().add(plan.raw_offset as usize);
            let dst = image_base.add(plan.virt_addr as usize);
            ptr::copy_nonoverlapping(src, dst, plan.copy_len as usize);
        }
    }
    diag!("PE10 after_copy_sections\n");

    // 6. Apply relocations, unless we got the preferred base.
    diag!("PE11 before_relocation_decision\n");
    if actual_base != summary.preferred_base {
        let Some(reloc_dir) = summary.reloc_dir.filter(|d| d.size > 0) else {
            // No relocation directory AND we didn't get preferred base.
            //
            // For EFI applications and drivers this would be a fatal
            // error. For **Linux EFI-stub kernels**, though, it is
            // the normal case: the kernel's PE has no .reloc table
            // because the EFI stub is position-independent and
            // performs its own internal relocation (KASLR+) after
            // entry via `image_base` from LoadedImageProtocol.
            //
            // Rather than refuse, proceed with the any-address
            // allocation. The kernel's EFI stub will handle
            // relocation itself. Firmware's own `BS->LoadImage` does
            // the same — it doesn't require a reloc table for
            // kernels with DYNAMIC_BASE + self-relocation. Every
            // established Linux-EFI bootloader (sd-boot, GRUB,
            // rEFInd) behaves this way.
            diag!("PE12 EFI_stub_no_reloc_path\n");
            // Fall through — skip to install + entry-point compute.
            // Borrow `diag` again — diag was moved into the macro; need
            // to pass into finish_load_without_relocs.
            return finish_load_without_relocs(
                image_base,
                pages_allocated,
                &summary,
                sha256,
                source_backend,
                load_options,
                diag,
            );
        };

        // SAFETY: reloc_dir.virtual_address + size bounds are checked
        // inside apply_relocations_to_slice against the image slice's
        // len. We pass the full allocated range as the image slice.
        let image_slice =
            unsafe { core::slice::from_raw_parts_mut(image_base, summary.size_of_image as usize) };
        let reloc_start = reloc_dir.virtual_address as usize;
        let reloc_end = reloc_start.saturating_add(reloc_dir.size as usize);
        if reloc_end > image_slice.len() {
            // SAFETY: image_base and pages_allocated are what allocate_image_pages
            // returned above, and nothing else refers to the range: the load failed,
            // so the image never ran.
            unsafe {
                if let Some(nn) = core::ptr::NonNull::new(image_base) {
                    let _ = uefi::boot::free_pages(nn, pages_allocated);
                }
            }
            return Err(PeLoadError::RelocationMalformed(
                "reloc directory outside image bounds",
            ));
        }
        // Snapshot the reloc bytes before mutating image (aliasing-
        // safe since we clone the few kB into a Vec).
        let reloc_bytes = image_slice[reloc_start..reloc_end].to_vec();
        if let Err(e) = apply_relocations_to_slice(
            image_slice,
            summary.preferred_base,
            actual_base,
            &reloc_bytes,
        ) {
            // SAFETY: image_base and pages_allocated are what allocate_image_pages
            // returned above, and nothing else refers to the range: the load failed,
            // so the image never ran.
            unsafe {
                if let Some(nn) = core::ptr::NonNull::new(image_base) {
                    let _ = uefi::boot::free_pages(nn, pages_allocated);
                }
            }
            return Err(e);
        }
    }

    diag!("PE14r before_install_loaded_image_protocol_reloc_path\n");
    let (handle, protocol_data, load_options_guard) =
        match install_loaded_image_protocol(image_base, summary.size_of_image, load_options) {
            Ok(triple) => {
                diag!("PE15r after_install_loaded_image_protocol_ok\n");
                triple
            }
            Err(e) => {
                diag!("PE15r_err install_loaded_image_protocol_failed\n");
                // SAFETY: image_base and pages_allocated are what allocate_image_pages
                // returned above, and nothing else refers to the range: the load failed,
                // so the image never ran.
                unsafe {
                    if let Some(nn) = core::ptr::NonNull::new(image_base) {
                        let _ = uefi::boot::free_pages(nn, pages_allocated);
                    }
                }
                return Err(e);
            }
        };

    // Apply W^X page attributes before the image can be executed.
    let wx = apply_wx_memory_attributes(image_base, pages_allocated * 4096, &summary, &mut diag);

    // 8. Compute entry point.
    // SAFETY: validate_headers ensured entry_rva < size_of_image and
    // points into an executable section. Casting a function pointer
    // from a raw byte ptr is UB unless the ABI matches; we require
    // efiapi, which is exactly what UEFI boot images are compiled
    // against. The resulting fn ptr is only invoked by start_image
    // after the caller has verified trust (e.g. ShimLock::Verify).
    let entry_point: EntryFn = unsafe {
        let entry_ptr = image_base.add(summary.entry_rva as usize);
        core::mem::transmute::<*const u8, EntryFn>(entry_ptr)
    };

    Ok(LoadedImage {
        image_base,
        image_size: summary.size_of_image as usize,
        entry_point,
        handle,
        pages_allocated,
        sha256,
        source_backend,
        protocol_data: Some(protocol_data),
        load_options_guard,
        wx,
    })
}

/// Invoke the entry point. Consumes the `LoadedImage`.
///
/// # Safety
///
/// Caller MUST have verified the bytes (via ShimLock::Verify or
/// equivalent) before `load_pe` was called. The loader does not
/// verify signatures itself.
///
/// If the image comes back, by returning from its entry point or by
/// calling `BS->Exit` (a Linux EFI stub that fails does), the
/// `LoadedImage` Drop runs and the status is returned. If it boots, it
/// never comes back, and the pages stay allocated: The kernel owns all
/// firmware memory after ExitBootServices.
pub(crate) unsafe fn start_image(image: LoadedImage) -> uefi::Status {
    let entry = image.entry_point;
    let handle = image.handle;
    let system_table = system_table_raw_ptr();

    // v0.11.0: log::info! here was the last ConOut emission before
    // entry() and hung mid-message on ASUS G10AJ (only "[" reached
    // the screen). Same firmware-coupling issue we've hit elsewhere
    // with log:: macros at post-selection depth. Removed entirely;
    // a successful handoff leaves no time to print anyway.

    // SAFETY: entry is an efiapi function pointer constructed from a
    // validated in-range address (§5.1 check) of the image LamBoot loaded
    // and verified on handle. system_table is the raw pointer UEFI hands
    // our own entry — re-passing it is correct. Native starts don't nest.
    let status = unsafe { crate::exit_trap::start(entry, handle, system_table) };

    drop(image);
    status
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

/// Allocate `size_of_image` bytes as UEFI pages, preferring the PE's
/// preferred base. Returns (base, pages, actual_base). On address-
/// allocation failure, falls back to AnyPages.
/// Finish load_pe on the "no-reloc + non-preferred base" path.
/// Install the LoadedImageProtocol and build the LoadedImage without
/// touching the image bytes further. Used by Linux EFI-stub kernels.
fn finish_load_without_relocs(
    image_base: *mut u8,
    pages_allocated: usize,
    summary: &PeSummary,
    sha256: [u8; 32],
    source_backend: &'static str,
    load_options: Option<Box<[u16]>>,
    mut diag: Option<&mut crate::fs::Volume>,
) -> Result<LoadedImage, PeLoadError> {
    macro_rules! diag {
        ($msg:expr) => {
            if let Some(ref mut e) = diag {
                crate::diag::append(e, $msg);
            }
        };
    }
    diag!("PE13 finish_load_without_relocs_enter\n");
    diag!("PE14 before_install_loaded_image_protocol\n");
    let (handle, protocol_data, load_options_guard) =
        match install_loaded_image_protocol(image_base, summary.size_of_image, load_options) {
            Ok(t) => {
                diag!("PE15 after_install_loaded_image_protocol_ok\n");
                t
            }
            Err(e) => {
                diag!("PE15_err install_loaded_image_protocol_failed\n");
                if let Some(nn) = core::ptr::NonNull::new(image_base) {
                    // SAFETY: image_base and pages_allocated are what allocate_image_pages
                    // returned above, and nothing else refers to the range: the load failed,
                    // so the image never ran.
                    unsafe {
                        let _ = uefi::boot::free_pages(nn, pages_allocated);
                    }
                }
                return Err(e);
            }
        };
    // Apply W^X page attributes before the image can be executed.
    let wx = apply_wx_memory_attributes(image_base, pages_allocated * 4096, summary, &mut diag);

    diag!("PE16 before_compute_entry_point\n");

    // SAFETY: validate_headers ensured entry_rva is within image
    // bounds and in an executable section. The target OS's EFI stub
    // is position-independent by contract when no reloc table is
    // present (otherwise this code path wouldn't run) — it consults
    // LoadedImageProtocol::image_base to discover where it actually
    // lives and relocates itself from there.
    let entry_point: EntryFn = unsafe {
        let entry_ptr = image_base.add(summary.entry_rva as usize);
        core::mem::transmute::<*const u8, EntryFn>(entry_ptr)
    };

    Ok(LoadedImage {
        image_base,
        image_size: summary.size_of_image as usize,
        entry_point,
        handle,
        pages_allocated,
        sha256,
        source_backend,
        protocol_data: Some(protocol_data),
        load_options_guard,
        wx,
    })
}

/// Apply W^X memory attributes to the freshly loaded image via the UEFI
/// Memory Attribute Protocol, mirroring what firmware `BS->LoadImage` does for
/// images it loads.
///
/// Microsoft UEFI signing requirements v9.0 (2025-10-20) require an external
/// loader to maintain write/execute exclusivity on memory it stages code into.
/// LamBoot's native loader bypasses firmware `LoadImage`, so it sets these
/// attributes itself.
///
/// Strategy: mark the whole allocation non-executable, then re-enable
/// execution and deny writes on the executable sections only. Result: code is
/// read-execute, everything else (data, BSS, headers, inter-section padding)
/// is read-write-noexec. No region is both writable and executable.
///
/// Best-effort and never fatal. It changes nothing when the image doesn't
/// declare `NX_COMPAT` or its layout can't take page attributes (`plan_wx`),
/// or when the firmware has no memory-attribute protocol. A failure part way
/// through puts the firmware's original attributes back, so the image runs as
/// it would have without the pass. Returns the token the caller records in
/// the trust log: `applied`, `no_protocol`, `failed_reverted`, or the
/// `plan_wx` skip reason.
fn apply_wx_memory_attributes(
    image_base: *mut u8,
    total_bytes: usize,
    summary: &PeSummary,
    diag: &mut Option<&mut crate::fs::Volume>,
) -> &'static str {
    use uefi::{mem::memory_map::MemoryAttribute, proto::security::MemoryProtection};

    let ranges = match plan_wx(summary) {
        WxPlan::Apply(ranges) => ranges,
        WxPlan::Skip(reason) => {
            if let Some(esp) = diag.as_deref_mut() {
                crate::diag::append_fmt(esp, format_args!("WX skip {reason}\n"));
            }
            log::info!("W^X: not applied ({reason}); leaving firmware mapping");
            return reason;
        }
    };

    let Ok(handle) = uefi::boot::get_handle_for_protocol::<MemoryProtection>() else {
        // Firmware exposes no per-page W^X control here; nothing to enforce.
        log::info!("W^X: memory-attribute protocol unavailable; firmware enforces no per-page NX");
        return "no_protocol";
    };
    let Ok(mp) = uefi::boot::open_protocol_exclusive::<MemoryProtection>(handle) else {
        return "no_protocol";
    };

    let base = image_base as usize as u64;
    let whole = base..base + total_bytes as u64;
    let managed = MemoryAttribute::EXECUTE_PROTECT | MemoryAttribute::READ_ONLY;
    // The firmware's attributes for the allocation, so a failure can restore
    // them exactly. Unknown when they differ across the range.
    let original = mp.get_memory_attributes(whole.clone()).ok();

    let applied = (|| -> uefi::Result {
        // 1. Whole allocation -> no-execute (headers, padding, data, BSS).
        mp.set_memory_attributes(whole.clone(), MemoryAttribute::EXECUTE_PROTECT)?;
        // 2. Executable sections -> read-execute (re-enable exec, deny writes).
        for &(offset, len) in &ranges {
            let range = base + offset..base + offset + len;
            mp.clear_memory_attributes(range.clone(), MemoryAttribute::EXECUTE_PROTECT)?;
            mp.set_memory_attributes(range, MemoryAttribute::READ_ONLY)?;
        }
        Ok(())
    })();

    if let Err(e) = applied {
        // A half-applied policy can leave code non-executable or data
        // read-only, so put back what the firmware had.
        let _ = mp.clear_memory_attributes(whole.clone(), managed);
        if let Some(orig) = original.map(|a| a & managed).filter(|a| !a.is_empty()) {
            let _ = mp.set_memory_attributes(whole, orig);
        }
        if let Some(esp) = diag.as_deref_mut() {
            crate::diag::append_fmt(esp, format_args!("WX_err reverted {e:?}\n"));
        }
        log::warn!(
            "W^X: attribute call failed ({:?}); restored the firmware mapping",
            e.status()
        );
        return "failed_reverted";
    }

    if let Some(esp) = diag.as_deref_mut() {
        crate::diag::append(esp, "WX ok wx_attributes_applied\n");
    }
    log::info!(
        "W^X: applied to image ({total_bytes} bytes); {} executable section(s) RO+X, remainder NX",
        ranges.len()
    );
    "applied"
}

fn allocate_image_pages(summary: &PeSummary) -> Result<(*mut u8, usize, u64), PeLoadError> {
    // SizeOfImage is page-aligned per PE spec, but defensive:
    let size = summary.size_of_image as usize;
    let pages = size.div_ceil(4096);
    let align = placement_alignment(summary.section_alignment);

    // Try preferred-base allocation first.
    if summary.preferred_base > 0 && summary.preferred_base.is_multiple_of(align) {
        if let Ok(addr) = uefi::boot::allocate_pages(
            AllocateType::Address(summary.preferred_base),
            MemoryType::LOADER_CODE,
            pages,
        ) {
            return Ok((addr.as_ptr(), pages, summary.preferred_base));
        }
    }

    // Preferred base unavailable (or zero). Fall back to anywhere, with
    // enough slack to put the image on its SectionAlignment.
    let slack = placement_slack_pages(align) as usize;
    let addr = uefi::boot::allocate_pages(
        AllocateType::AnyPages,
        MemoryType::LOADER_CODE,
        pages + slack,
    )
    .map_err(|_e| {
        // Wrap UEFI error as a generic "parse failed" placeholder.
        // We don't have PeLoadError::AllocationFailed per v1.1 — the
        // error taxonomy stays pure-friendly.
        PeLoadError::ParseFailed("allocate_pages failed")
    })?;
    let place = place_aligned(addr.as_ptr() as u64, align);
    let base = place.base as *mut u8;
    // SAFETY: Both ranges are whole pages of the allocation just made, outside
    // the image's place in it, and nothing refers to them.
    unsafe {
        if place.head_pages > 0 {
            let _ = uefi::boot::free_pages(addr, place.head_pages as usize);
        }
        if let Some(tail) = ptr::NonNull::new(base.add(pages * 4096)) {
            if place.tail_pages > 0 {
                let _ = uefi::boot::free_pages(tail, place.tail_pages as usize);
            }
        }
    }
    Ok((base, pages, place.base))
}

/// The handle plus the leaked allocations an installed `LoadedImageProtocol`
/// must outlive `start_image` on: the boxed protocol data and the optional
/// load-options buffer. Returned together so the caller owns their lifetime.
type InstalledImage = (Handle, Box<LoadedImageProtocol>, Option<Box<[u16]>>);

/// Install a raw `LoadedImageProtocol` on a new handle. Returns the
/// handle, the leaked Box holding the protocol data, and the leaked
/// load-options buffer (if any).
///
/// Safety rationale documented inline.
fn install_loaded_image_protocol(
    image_base: *mut u8,
    image_size: u64,
    load_options: Option<Box<[u16]>>,
) -> Result<InstalledImage, PeLoadError> {
    // Compute load-options pointer + size. We hold the Box to prevent
    // it from being dropped before the child reads it; LoadedImage
    // keeps it alive in `load_options_guard`.
    let (lo_ptr, lo_size_bytes) = match &load_options {
        Some(buf) => {
            let size = buf.len() * core::mem::size_of::<u16>();
            #[expect(
                clippy::cast_possible_truncation,
                reason = "UEFI LoadedImageProtocol.load_options_size is u32 by spec; callers never pass options larger than 4 GiB"
            )]
            let size32 = size as u32;
            (buf.as_ptr().cast::<core::ffi::c_void>(), size32)
        }
        None => (core::ptr::null(), 0),
    };

    // Parent handle + system table come from the firmware.
    let parent_handle = uefi::boot::image_handle();
    let sys_table = system_table_raw_ptr();

    // Build the raw protocol struct on the heap. Boxed so the pointer
    // we hand to firmware is stable for the protocol's lifetime.
    let proto = Box::new(LoadedImageProtocol {
        revision: 0x1000, // EFI_LOADED_IMAGE_PROTOCOL_REVISION
        parent_handle: raw_handle_of(parent_handle),
        system_table: sys_table.cast_const(),
        device_handle: core::ptr::null_mut(),
        file_path: core::ptr::null(),
        reserved: core::ptr::null(),
        load_options_size: lo_size_bytes,
        load_options: lo_ptr,
        image_base: image_base.cast(),
        image_size,
        image_code_type: RawMemoryType::LOADER_CODE,
        image_data_type: RawMemoryType::LOADER_DATA,
        unload: None,
    });

    // SAFETY: GUID is the canonical EFI_LOADED_IMAGE_PROTOCOL GUID.
    // The interface pointer points to a heap-owned struct that lives
    // for as long as the returned LoadedImage (we stash the Box in
    // LoadedImage.protocol_data). The firmware may read but must not
    // free this memory.
    let proto_ptr =
        core::ptr::from_ref::<LoadedImageProtocol>(proto.as_ref()).cast::<core::ffi::c_void>();
    let handle = unsafe {
        uefi::boot::install_protocol_interface(None, &LoadedImageProtocol::GUID, proto_ptr)
    }
    .map_err(|_e| PeLoadError::ParseFailed("install_protocol_interface failed"))?;

    Ok((handle, proto, load_options))
}

/// Get the raw pointer to the UEFI SystemTable. uefi-rs stores this
/// behind a guarded accessor; we cast it to the raw type firmware
/// wants when we pass it to the child image's entry point.
fn system_table_raw_ptr() -> *mut SystemTable {
    uefi::table::system_table_raw()
        .map_or(core::ptr::null_mut(), core::ptr::NonNull::as_ptr)
        .cast()
}

/// Convert `uefi::Handle` to the raw `uefi_raw::Handle` that the
/// `LoadedImageProtocol` struct takes. Both types are thin NonNull
/// wrappers around the same pointer.
fn raw_handle_of(h: Handle) -> uefi_raw::Handle {
    h.as_ptr().cast()
}
