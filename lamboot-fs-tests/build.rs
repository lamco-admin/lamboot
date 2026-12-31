//! Two things the code included from lamboot-core reads with `env!`.
//!
//! `version.rs` reads `LAMBOOT_NATIVE_FS`. lamboot-core's build script derives
//! the real value from its enabled features; the host tests only need the module
//! to compile, so a fixed stand-in is enough here.
//!
//! The backend wrappers build their trust-log tags from `LAMBOOT_DEP_*`, the
//! reader crates' locked versions, which lamboot-core's build script stamps from
//! Cargo.lock. This does the same. Keep READER_CRATES in step with
//! lamboot-core/build.rs.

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

fn locked_version(lock: &str, name: &str) -> String {
    let wanted = format!("name = \"{name}\"");
    let mut versions = Vec::new();
    let mut lines = lock.lines();
    while let Some(line) = lines.next() {
        if line.trim() != wanted {
            continue;
        }
        if let Some(version) = lines
            .next()
            .and_then(|l| l.trim().strip_prefix("version = "))
        {
            versions.push(version.trim_matches('"').to_owned());
        }
    }
    if versions.is_empty() {
        "unknown".to_owned()
    } else {
        versions.join("/")
    }
}

fn main() {
    println!("cargo:rustc-env=LAMBOOT_NATIVE_FS=host-tests");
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
    println!("cargo:rerun-if-changed={}", lock_path.display());
    println!("cargo:rerun-if-changed=build.rs");
}
