//! Layer: 4 — Policy & State.
//!
//! Pass the kernel a random seed, as systemd-boot does: mix
//! `\loader\random-seed`, `LoaderSystemToken`, the firmware's RNG and what an
//! earlier loader left (`random_seed_pure`), write the file's next content, and
//! only then install `LINUX_EFI_RANDOM_SEED_TABLE_GUID`. A seed that can't be
//! replaced on the disk would be the same at every boot, so it isn't passed on.
//!
//! The file is replaced through `esp_replace_pure` and not written in place:
//! a cut then leaves a whole old or new seed, and nothing needs the file to
//! stay where it was.
//!
//! Nothing here logs to the console: a caller sits where some firmware hangs
//! on it.

#![expect(
    unsafe_code,
    reason = "reads and installs a configuration table, and calls GetNextMonotonicCount"
)]

use core::ptr::NonNull;

use uefi::{
    boot::{self, MemoryType, OpenProtocolAttributes, OpenProtocolParams},
    cstr16, guid,
    proto::rng::Rng,
    runtime::{self, VariableVendor},
    Guid,
};

use crate::{
    fs::Volume,
    fs_types::PathBuf,
    fs_writer::EspWriter,
    random_seed_pure::{derive, SeedFile, SeedInputs, FILE_SIZE_MAX, SEED_SIZE},
    secure::SecureBootState,
    trust_log::{TrustEvent, TrustLog},
};

const TABLE_GUID: Guid = guid!("1ce1e5bc-7ceb-42f2-81e5-8aadf180f57b");
const FILE: &str = "\\loader\\random-seed";
/// Linux takes at most this much from the table; a larger size field is junk.
const PREVIOUS_MAX: usize = 64 * 1024;

pub(crate) fn pass_to_os(esp: &mut Volume, sb_state: SecureBootState, trust_log: &mut TrustLog) {
    match seed(esp, sb_state) {
        Ok(true) => trust_log.record(TrustEvent::new("random_seed_passed").with_path(FILE)),
        // Read-only marks a seed that mustn't be updated, so it isn't used.
        Ok(false) => {}
        Err(why) => trust_log.record(
            TrustEvent::new("random_seed_skipped")
                .with_path(FILE)
                .with_note(why),
        ),
    }
}

fn seed(esp: &mut Volume, sb_state: SecureBootState) -> Result<bool, &'static str> {
    let path = PathBuf::from_str("/loader/random-seed").map_err(|_| "path")?;
    // Without a new seed in the file the next start would hand on the same one.
    if esp.is_mirror_half() {
        return Err("esp_on_raid_mirror");
    }
    let mut content = match esp.metadata(path.as_path()) {
        Ok(meta) if meta.read_only => return Ok(false),
        Ok(meta) if meta.size > FILE_SIZE_MAX as u64 => return Err("seed_file_too_large"),
        Ok(_) => Some(esp.read_str(FILE).map_err(|_| "seed_file_unreadable")?),
        Err(_) if esp.exists_str(FILE) => return Err("seed_file_unreadable"),
        Err(_) => None,
    };

    let table = previous_table();
    // SAFETY: the table stays allocated until it's replaced below, and `size`
    // was bounded to what an installer of this table writes.
    let previous: &[u8] = table.map_or(&[], |(ptr, size)| unsafe {
        core::slice::from_raw_parts(ptr.as_ptr().add(4), size)
    });
    let mut firmware = firmware_entropy();
    let mut token = runtime::get_variable_boxed(
        cstr16!("LoaderSystemToken"),
        &VariableVendor(guid!("4a67b082-0a4c-41cf-b6c7-440b29bb8c4f")),
    )
    .ok()
    .map(|(data, _)| data);

    let seeds = derive(&SeedInputs {
        previous,
        firmware: firmware.as_ref(),
        token: token.as_deref(),
        file: content
            .as_deref()
            .map_or(SeedFile::Missing, SeedFile::Content),
        secure_boot: !matches!(sb_state, SecureBootState::Disabled),
        monotonic_count: monotonic_count(),
        time: time_bytes(),
    });
    if let Some(bytes) = &mut firmware {
        wipe(bytes);
    }
    if let Some(bytes) = &mut token {
        wipe(bytes);
    }
    if let Some(bytes) = &mut content {
        wipe(bytes);
    }
    let mut seeds = seeds.map_err(crate::random_seed_pure::NoSeed::reason)?;

    // The file first: the seed handed on must not be one a next boot repeats.
    let dir = PathBuf::from_str("/loader").map_err(|_| "path")?;
    let mut writer = EspWriter::new(esp).ok_or("esp_is_not_fat")?;
    if content.is_none() {
        writer
            .ensure_dir(dir.as_path())
            .map_err(|_| "loader_directory_not_made")?;
    }
    writer
        .write(path.as_path(), &seeds.file)
        .map_err(|_| "seed_file_not_written")?;

    install(&seeds.table)?;
    wipe(&mut seeds.table);
    if let Some((ptr, size)) = table {
        // SAFETY: the new table is installed, so nothing refers to the old one,
        // which its installer allocated from the pool with `size + 4` bytes.
        unsafe {
            wipe(core::slice::from_raw_parts_mut(ptr.as_ptr(), size + 4));
            let _ = boot::free_pool(ptr);
        }
    }
    Ok(true)
}

/// Zero a secret in a way the compiler keeps.
fn wipe(bytes: &mut [u8]) {
    bytes.fill(0);
    core::hint::black_box(bytes);
}

/// The table an earlier stage installed, and the length of its seed.
fn previous_table() -> Option<(NonNull<u8>, usize)> {
    let address = uefi::system::with_config_table(|tables| {
        tables
            .iter()
            .find(|t| t.guid == TABLE_GUID)
            .map(|t| t.address.cast::<u8>().cast_mut())
    })?;
    let ptr = NonNull::new(address)?;
    // SAFETY: the table starts with its seed length, a u32.
    let size = unsafe { ptr.as_ptr().cast::<u32>().read_unaligned() } as usize;
    (size <= PREVIOUS_MAX).then_some((ptr, size))
}

fn install(seed: &[u8; SEED_SIZE]) -> Result<(), &'static str> {
    // ACPI reclaim memory, so the kernel still finds it after boot services.
    let table =
        boot::allocate_pool(MemoryType::ACPI_RECLAIM, 4 + SEED_SIZE).map_err(|_| "no_memory")?;
    // SAFETY: the allocation is 36 bytes: the u32 length, then the seed.
    unsafe {
        table
            .as_ptr()
            .cast::<u32>()
            .write_unaligned(SEED_SIZE as u32);
        table
            .as_ptr()
            .add(4)
            .copy_from_nonoverlapping(seed.as_ptr(), SEED_SIZE);
    }
    // SAFETY: the table is in ACPI reclaim memory, filled in, and never freed
    // by LamBoot once installed.
    unsafe { boot::install_configuration_table(&TABLE_GUID, table.as_ptr().cast()) }.map_err(|_| {
        // SAFETY: the firmware didn't take the pointer.
        let _ = unsafe { boot::free_pool(table) };
        "table_not_installed"
    })
}

fn firmware_entropy() -> Option<[u8; SEED_SIZE]> {
    let handle = boot::get_handle_for_protocol::<Rng>().ok()?;
    // SAFETY: GetProtocol leaves other users of the protocol in place; it's
    // used for one call, with nothing that could uninstall it in between.
    let mut rng = unsafe {
        boot::open_protocol::<Rng>(
            OpenProtocolParams {
                handle,
                agent: boot::image_handle(),
                controller: None,
            },
            OpenProtocolAttributes::GetProtocol,
        )
    }
    .ok()?;
    let mut bytes = [0u8; SEED_SIZE];
    rng.get_rng(None, &mut bytes).ok()?;
    Some(bytes)
}

fn monotonic_count() -> Option<u64> {
    let system_table = uefi::table::system_table_raw()?;
    let mut count = 0u64;
    // SAFETY: the system table and its boot services are valid until
    // ExitBootServices, which LamBoot never calls itself.
    let status = unsafe {
        let services = (*system_table.as_ptr()).boot_services;
        ((*services).get_next_monotonic_count)(&raw mut count)
    };
    status.is_success().then_some(count)
}

fn time_bytes() -> Option<[u8; 16]> {
    let now = runtime::get_time().ok()?;
    let mut bytes = [0u8; 16];
    bytes[..2].copy_from_slice(&now.year().to_le_bytes());
    bytes[2..7].copy_from_slice(&[
        now.month(),
        now.day(),
        now.hour(),
        now.minute(),
        now.second(),
    ]);
    bytes[8..12].copy_from_slice(&now.nanosecond().to_le_bytes());
    Some(bytes)
}
