#!/bin/bash
# CI: Build the committed tree twice, in different directories with different
# cargo homes and at different times, and compare every EFI binary.
#
#   tools/ci/reproducible-build.sh WORKDIR
#
# WORKDIR must not hold an earlier run.

set -euo pipefail

work="${1:?usage: reproducible-build.sh WORKDIR}"
repo="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
mkdir -p "$work"
work="$(realpath "$work")"
SOURCE_DATE_EPOCH="$(git -C "$repo" log -1 --format=%ct)"
export SOURCE_DATE_EPOCH
export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"

first="$work/a"
second="$work/another/deeper/path"
for tree in "$first" "$second"; do
    mkdir -p "$tree/source" "$tree/cargo-home"
    git -C "$repo" archive HEAD | tar -x -C "$tree/source"
    (cd "$tree/source" && CARGO_HOME="$tree/cargo-home" ./build.sh)
done

failed=0
for target in x86_64-unknown-uefi aarch64-unknown-uefi; do
    for name in lambootx64 nvme-diag mem-quick pci-inventory diag-shell; do
        rel="source/target/$target/release/$name.efi"
        if cmp "$first/$rel" "$second/$rel"; then
            echo "same: $target/$name.efi $(sha256sum "$first/$rel" | cut -d' ' -f1)"
        else
            echo "::error::$target/$name.efi differs between two builds of one commit"
            failed=1
        fi
    done
done
exit "$failed"
