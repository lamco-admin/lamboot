//! `version.rs` reads `LAMBOOT_NATIVE_FS` with `env!`. lamboot-core's build
//! script derives the real value from its enabled features; the host tests only
//! need the module to compile, so a fixed stand-in is enough here.

fn main() {
    println!("cargo:rustc-env=LAMBOOT_NATIVE_FS=host-tests");
    println!("cargo:rerun-if-changed=build.rs");
}
