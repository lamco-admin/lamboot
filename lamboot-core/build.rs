//! Build script: stamp the compiled native-FS backend set into the binary.
//!
//! lamboot-core's XFS, exFAT, and ZFS backends are cargo-feature-gated
//! (`Cargo.toml [features]`); the reduced Debian build (`--no-default-features`)
//! drops them. The host-side installer (`tools/lamboot-install`) must not claim
//! native coverage the paired binary lacks — otherwise it configures
//! read-in-place for, say, an XFS `/boot` that a reduced binary cannot read.
//!
//! Rather than a second hand-maintained list that can drift from the features,
//! emit the actual feature-resolved set here — the cargo features are the
//! single source — as `LAMBOOT_NATIVE_FS`. `version.rs` bakes it into the .efi
//! as a greppable marker the installer reads back out of the binary it installs.
//!
//! It also stamps the resolved version of each filesystem reader crate, read
//! from the workspace `Cargo.lock`, as `LAMBOOT_DEP_<CRATE>` (dashes become
//! underscores). The backends build their trust-log tags (`lamxfs@0.1.3`) from
//! these, because hand-written tags went stale with every crate move. A build
//! with no lockfile entry for a crate stamps `unknown`.

use std::{env, path::PathBuf};

const READER_CRATES: &[&str] = &[
    "ext4-view",
    "lambutter",
    "lamexfat",
    "lamfat",
    "lamfold-cramfs",
    "lamfold-erofs",
    "lamfold-iso",
    "lamfold-romfs",
    "lamfold-squash",
    "lamfold-udf",
    "lamxfs",
    "lamzfs",
];

/// Every version of `name` in a Cargo.lock, joined by `/` in the rare case
/// there is more than one.
fn locked_version(lock: &str, name: &str) -> String {
    let wanted = format!("name = \"{name}\"");
    let mut versions = Vec::new();
    let mut lines = lock.lines();
    while let Some(line) = lines.next() {
        if line.trim() != wanted {
            continue;
        }
        if let Some(v) = lines
            .next()
            .and_then(|l| l.trim().strip_prefix("version = "))
        {
            versions.push(v.trim_matches('"').to_owned());
        }
    }
    if versions.is_empty() {
        "unknown".to_owned()
    } else {
        versions.join("/")
    }
}

fn stamp_reader_versions() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap_or_default());
    let lock_path = manifest_dir.join("..").join("Cargo.lock");
    let lock = std::fs::read_to_string(&lock_path).unwrap_or_default();
    for name in READER_CRATES {
        let var = name.replace('-', "_").to_uppercase();
        println!(
            "cargo:rustc-env=LAMBOOT_DEP_{var}={}",
            locked_version(&lock, name)
        );
    }
    // A rerun-if directive replaces Cargo's default of rerunning on any change
    // in this package, so name the package's own inputs as well as the lockfile,
    // whose changes the default never sees. A feature change reruns the script
    // regardless, since features are part of its fingerprint.
    println!("cargo:rerun-if-changed={}", lock_path.display());
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=Cargo.toml");
    println!("cargo:rerun-if-changed=src");
}

fn main() {
    stamp_reader_versions();
    // ext / fat / btrfs are the always-on base: their backends (ext4-view,
    // FatRo, lambutter) are non-optional deps and remain in the reduced set.
    // xfs / exfat / zfs mirror the Cargo.toml feature names 1:1 — cargo sets
    // CARGO_FEATURE_<NAME> for each active feature.
    let mut native = vec!["fat", "ext2", "ext3", "ext4", "btrfs"];
    if env::var_os("CARGO_FEATURE_XFS").is_some() {
        native.push("xfs");
    }
    if env::var_os("CARGO_FEATURE_EXFAT").is_some() {
        native.push("exfat");
    }
    if env::var_os("CARGO_FEATURE_ZFS").is_some() {
        native.push("zfs");
    }
    println!("cargo:rustc-env=LAMBOOT_NATIVE_FS={}", native.join(","));
}
