//! The random seed derivation, against values computed outside LamBoot from
//! systemd-boot v263's `random-seed.c` (label, then each input behind its
//! 64-bit length; the file is `SHA256(key || 0)`, the kernel's `key || 1`).

use lamboot_fs_tests::random_seed_pure::{derive, NoSeed, SeedFile, SeedInputs, Seeds};

const PREVIOUS: [u8; 64] = [1; 64];
const FIRMWARE: [u8; 32] = [2; 32];
const TOKEN: [u8; 32] = [3; 32];
const FILE: [u8; 32] = [4; 32];
const TIME: [u8; 16] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];

fn all() -> SeedInputs<'static> {
    SeedInputs {
        previous: &PREVIOUS,
        firmware: Some(&FIRMWARE),
        token: Some(&TOKEN),
        file: SeedFile::Content(&FILE),
        secure_boot: true,
        monotonic_count: Some(5),
        time: Some(TIME),
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn refusal(inputs: SeedInputs<'_>) -> Option<NoSeed> {
    derive(&inputs).err()
}

#[test]
fn every_input_as_systemd_boot_hashes_it() {
    let Ok(Seeds { file, table }) = derive(&all()) else {
        panic!("refused");
    };
    assert_eq!(
        hex(&file),
        "e696629a79d05f8b589b8b7c6ac75cde2d13e2c0b8fa80d7adbcedfc862e6242"
    );
    assert_eq!(
        hex(&table),
        "2fc5117cb57fbe64af9856d859ae9d6bedab047e0345d56596d3252eab084ce0"
    );
}

#[test]
fn missing_inputs_count_as_empty() {
    let inputs = SeedInputs {
        previous: &[],
        token: None,
        file: SeedFile::Missing,
        monotonic_count: None,
        time: None,
        ..all()
    };
    let Ok(seeds) = derive(&inputs) else {
        panic!("refused");
    };
    assert_eq!(
        hex(&seeds.file),
        "6b3a152fbbf2a8ba03ff8e971a500fb2eb2522449db6fe8a377854248e6fd292"
    );
    assert_eq!(
        hex(&seeds.table),
        "11027cdfc5e2724d317db1ca686ce3cc7f8f33afa9e940577794f5983466d4be"
    );
}

#[test]
fn without_firmware_entropy_secure_boot_refuses_the_esp_alone() {
    let esp_only = SeedInputs {
        previous: &[],
        firmware: None,
        ..all()
    };
    assert_eq!(refusal(esp_only), Some(NoSeed::OnlyTheEsp));
    let off = SeedInputs {
        secure_boot: false,
        ..esp_only
    };
    assert_eq!(refusal(off), None);
    let short_token = SeedInputs {
        token: Some(&TOKEN[..31]),
        ..off
    };
    assert_eq!(refusal(short_token), Some(NoSeed::NoSystemToken));
    let no_file = SeedInputs {
        file: SeedFile::Missing,
        ..off
    };
    assert_eq!(refusal(no_file), Some(NoSeed::NoFile));
    let no_count = SeedInputs {
        monotonic_count: None,
        ..off
    };
    assert_eq!(refusal(no_count), Some(NoSeed::NoMonotonicCount));
}

#[test]
fn a_short_file_counts_as_new_and_a_huge_one_is_refused() {
    let with = |file| derive(&SeedInputs { file, ..all() });
    let new = with(SeedFile::Missing).ok().map(|s| s.file);
    assert_eq!(
        with(SeedFile::Content(&FILE[..31])).ok().map(|s| s.file),
        new
    );
    let huge = vec![0; 32 * 1024 + 1];
    assert_eq!(
        with(SeedFile::Content(&huge)).err(),
        Some(NoSeed::FileTooLarge)
    );
}
