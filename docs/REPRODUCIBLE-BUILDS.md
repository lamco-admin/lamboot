# Reproducible builds

Two builds of one LamBoot commit with one compiler give the same unsigned EFI binaries: the loader for x86_64 and
aarch64 and the four diagnostic modules for each. It doesn't matter where the checkout is, where the cargo and rustup
homes are, when it's built, or whether the toolchain has the `rust-src` component.

## Check a release

With a release tarball and a checkout of its tag:

```bash
tools/verify-reproducible.sh lamboot-0.18.0-x86_64.tar.gz
```

The tarball's component list names the compiler it was built with, by version and commit, and the script has rustup
install exactly that one. It builds the committed files of the checkout in a temporary directory with an empty cargo
home, and compares every EFI binary in the tarball with what it built. An unsigned binary must be identical. A signed
one must be the rebuilt program plus a certificate table and the `.sbat` section, with nothing else changed or hidden
(`tools/compare-efi.py`). You need no key and no signing tool.

It ends with `REPRODUCED` (exit 0), `NOT REPRODUCED` (exit 1), or `CAN'T VERIFY` with the reason (exit 3), for example
when rustup has no toolchain with the recorded commit.

## What makes it so

- `Cargo.lock` is committed, and every build passes `--locked`.
- `build.sh` records the compiler it used, and the component list names it.
- `tools/repro-env.sh`, which `build.sh` sources:
  - remaps the checkout, the cargo registry and the toolchain's paths, which panic messages carry;
  - links with `/Brepro`, so the PE header holds a hash of the content instead of the time;
  - links with `/DEBUG:NONE`, because the identifier of the unshipped `.pdb` depended on temporary file names.
- The release tarball has its entries sorted, owned by root and dated with `SOURCE_DATE_EPOCH` (the commit's time
  unless you set it), and gzip records no name or time.

A build with plain `cargo build` isn't reproducible: It has the builder's paths and the link time in it.

## What isn't covered

- **Another compiler.** A different rustc version gives different code. So does a distribution's own build of the same
  version, for example Debian's, which builds `core` and `alloc` itself. Packages built from source aren't compared with
  the release binaries.
- **Signatures.** A signature records when it was made and needs the private key, so a signed file is never rebuilt.
  Packaging the same signed files twice gives the same tarball; signing again doesn't.
- **`OVMF_VARS_lamboot.fd`.** The pre-enrolled firmware variable store is made from a distribution's OVMF template. It
  isn't compared.
- **The rest of the tarball.** The scripts, hooks and documents are copies of files in the repository; the script
  doesn't compare them.
- **The build machine.** Only x86_64 Linux hosts have been tried. `RUSTFLAGS` or cargo profile settings you add change
  the output; the verification script clears them.

## The component list

Each release tarball carries `lamboot-<version>-<arch>.spdx.json` (SPDX 2.3) and `.cdx.json` (CycloneDX 1.5), made by
`tools/gen-sbom.py`. For each unsigned `.efi` they name the crates cargo links into it on that target with the features
it's built with, with version, license, the crates.io checksum and the source; the Rust standard library and the two
Terminus fonts; and, apart from those, the proc macros and build dependencies that ran while building. The verification
script regenerates the SPDX list and compares it. The EFI binaries carry no `.sbom` PE section.
