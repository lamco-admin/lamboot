//! Layer: 2 (pure)
//!
//! The random seed systemd-boot v263 makes from `\loader\random-seed`
//! (`src/boot/random-seed.c`): the same inputs in the same order with the same
//! domain separation, so the two loaders can take turns on one ESP. From one
//! hash key come the file's next content and the seed handed to the kernel;
//! neither can be computed from the other.

#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use sha2::{Digest, Sha256};

pub const SEED_SIZE: usize = 32;
/// A shorter file is what a power cut left while the file was being made.
pub const FILE_SIZE_MIN: usize = 32;
pub const FILE_SIZE_MAX: usize = 32 * 1024;

const LABEL: &[u8] = b"systemd-boot random seed label v1";

/// What is at `\loader\random-seed`.
#[derive(Debug, Clone, Copy)]
pub enum SeedFile<'a> {
    Missing,
    Content(&'a [u8]),
}

#[derive(Debug, Clone, Copy)]
pub struct SeedInputs<'a> {
    /// The seed an earlier loader installed, empty without one
    pub previous: &'a [u8],
    /// From the firmware's RNG protocol
    pub firmware: Option<&'a [u8; SEED_SIZE]>,
    /// `LoaderSystemToken`, written once by the OS installer
    pub token: Option<&'a [u8]>,
    pub file: SeedFile<'a>,
    pub secure_boot: bool,
    pub monotonic_count: Option<u64>,
    pub time: Option<[u8; 16]>,
}

/// The file's next content, which has to be on the disk before `table` is used.
pub struct Seeds {
    pub file: [u8; SEED_SIZE],
    pub table: [u8; SEED_SIZE],
}

/// Why there's no seed. Nothing is written and the kernel gets none from this.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoSeed {
    /// Secure Boot is on and only the ESP, which can be changed, is a source
    OnlyTheEsp,
    /// No firmware entropy and no system token of 32 bytes
    NoSystemToken,
    NoFile,
    FileTooLarge,
    NoMonotonicCount,
}

impl NoSeed {
    pub fn reason(self) -> &'static str {
        match self {
            Self::OnlyTheEsp => "secure_boot_without_firmware_entropy",
            Self::NoSystemToken => "no_entropy_and_no_system_token",
            Self::NoFile => "no_seed_file",
            Self::FileTooLarge => "seed_file_too_large",
            Self::NoMonotonicCount => "no_monotonic_count",
        }
    }
}

/// One input, preceded by its length, as a `size_t` on a 64-bit machine.
fn add(hash: &mut Sha256, input: &[u8]) {
    hash.update((input.len() as u64).to_le_bytes());
    hash.update(input);
}

fn derive_one(key: &[u8], branch: u8) -> [u8; SEED_SIZE] {
    let mut hash = Sha256::new();
    hash.update(key);
    hash.update([branch]);
    hash.finalize().into()
}

pub fn derive(inputs: &SeedInputs<'_>) -> Result<Seeds, NoSeed> {
    let mut hash = Sha256::new();
    hash.update(LABEL);
    add(&mut hash, inputs.previous);

    let seeded_by_efi = inputs.previous.len() >= SEED_SIZE || inputs.firmware.is_some();
    if !seeded_by_efi && inputs.secure_boot {
        return Err(NoSeed::OnlyTheEsp);
    }
    add(&mut hash, inputs.firmware.map_or(&[], |f| f.as_slice()));

    let token = inputs.token.filter(|t| !t.is_empty());
    if !seeded_by_efi && token.is_none_or(|t| t.len() < SEED_SIZE) {
        return Err(NoSeed::NoSystemToken);
    }
    add(&mut hash, token.unwrap_or(&[]));

    match inputs.file {
        SeedFile::Missing if seeded_by_efi => add(&mut hash, &[]),
        SeedFile::Missing => return Err(NoSeed::NoFile),
        SeedFile::Content(c) if c.len() < FILE_SIZE_MIN => add(&mut hash, &[]),
        SeedFile::Content(c) if c.len() > FILE_SIZE_MAX => return Err(NoSeed::FileTooLarge),
        SeedFile::Content(c) => add(&mut hash, c),
    }

    // Keeps the seeds of two boots apart even if the ESP forgot the write.
    if inputs.monotonic_count.is_none() && !seeded_by_efi {
        return Err(NoSeed::NoMonotonicCount);
    }
    add(
        &mut hash,
        &inputs.monotonic_count.unwrap_or(0).to_le_bytes(),
    );
    add(
        &mut hash,
        inputs.time.as_ref().map_or(&[], |t| t.as_slice()),
    );

    let key: [u8; SEED_SIZE] = hash.finalize().into();
    Ok(Seeds {
        file: derive_one(&key, 0),
        table: derive_one(&key, 1),
    })
}
