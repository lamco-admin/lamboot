#!/bin/bash
# Check a LamBoot release tarball against its source: Rebuild the EFI binaries
# from a checkout of the release's tag, with the compiler the release's
# component list names, and compare them with the released ones,
# signatures and .sbat set aside (tools/compare-efi.py), then regenerate the
# component list and compare that too. No key and no signing tool is needed.
#
#   tools/verify-reproducible.sh TARBALL [CHECKOUT]
#
# CHECKOUT defaults to the one this script is in; its committed files are what
# gets built, in a temporary directory with an empty cargo home, so local
# changes and cargo settings play no part. Needs rustup, git, python3 (3.11 or
# newer), a C linker and the network (the release's toolchain, if rustup
# doesn't have it, and the crates in Cargo.lock are downloaded). About 6 GB of
# disk. The toolchain stays installed.
#
#   LAMBOOT_VERIFY_DIR    where to work (default: a new directory in /var/tmp)
#   LAMBOOT_VERIFY_KEEP=1 leave the work directory behind
#
# Exit 0: every EFI binary in the tarball is what the source builds.
# Exit 1: something differs. Exit 3: it couldn't be checked, for one because
# the release's compiler can't be had here.
# docs/REPRODUCIBLE-BUILDS.md says what this doesn't cover.

set -euo pipefail

if [ $# -lt 1 ] || [ $# -gt 2 ] || [ ! -f "$1" ]; then
    awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
    exit 2
fi
tarball="$(realpath "$1")"
checkout="$(git -C "${2:-$(dirname "${BASH_SOURCE[0]}")}" rev-parse --show-toplevel)"

if [ -n "${LAMBOOT_VERIFY_DIR:-}" ]; then
    mkdir -p "$LAMBOOT_VERIFY_DIR"
    work="$(mktemp -d "$(realpath "$LAMBOOT_VERIFY_DIR")/verify.XXXXXX")"
else
    work="$(mktemp -d /var/tmp/lamboot-verify.XXXXXX)"
fi
cleanup() {
    if [ "${LAMBOOT_VERIFY_KEEP:-0}" = 1 ]; then
        echo "work directory kept: $work"
    else
        rm -rf -- "${work:?}"
    fi
}
trap cleanup EXIT

mkdir "$work/release" "$work/source" "$work/cargo-home"
tar -xzf "$tarball" -C "$work/release"
tree="$(find "$work/release" -mindepth 1 -maxdepth 1 -type d)"
[ -d "$tree/EFI/LamBoot" ] || { echo "FAIL: not a LamBoot release tarball" >&2; exit 1; }

cant() {
    echo "CAN'T VERIFY: $*" >&2
    exit 3
}

version="$(awk -F'"' '/^version/ {print $2; exit}' "$checkout/Cargo.toml")"
case "$(basename "$tree")" in
    "lamboot-$version") ;;
    *) echo "FAIL: the tarball holds $(basename "$tree"), the checkout is $version" >&2; exit 1 ;;
esac
# The compiler the release was built with. The same source gives other bytes
# from another one, so it comes from the release and not from the checkout.
shipped="$(find "$tree" -maxdepth 1 -name '*.spdx.json' | head -1)"
[ -n "$shipped" ] || cant "the tarball carries no component list, so it doesn't say which compiler built it"
read -r release commit created < <(python3 -I - "$shipped" <<'PY'
import datetime, json, re, sys
try:
    doc = json.load(open(sys.argv[1]))
    std = next(p for p in doc["packages"] if p["name"] == "rust-standard-library")
    release = std["versionInfo"]
    commit = std["externalRefs"][0]["referenceLocator"].rsplit("@", 1)[1]
    date = datetime.datetime.strptime(doc["creationInfo"]["created"], "%Y-%m-%dT%H:%M:%SZ")
    # Both come from the tarball and go to rustup and the shell.
    assert re.fullmatch(r"\d+\.\d+\.\d+(-[a-z0-9.]+)?", release)
    assert re.fullmatch(r"[0-9a-f]{40}", commit)
    print(release, commit, int(date.replace(tzinfo=datetime.timezone.utc).timestamp()))
except Exception:
    pass
PY
) || cant "the component list doesn't name a compiler release and commit"
wanted="rustc $release, commit $commit"
echo "The release was built with $wanted"
# The programs carry the commit in their standard library paths. A list that
# names another compiler is wrong, and building with it would show differences
# that say nothing about the source.
others="$(find "$tree" -name '*.efi' -exec grep -ahoE '/rustc/[0-9a-f]{40}/' {} + |
    cut -d/ -f3 | grep -vx "$commit" | sort -u | tr '\n' ' ' || true)"
[ -z "$others" ] || cant "the component list says $wanted, but its programs were built by commit ${others% }"

command -v rustup >/dev/null || cant "it takes rustup to install $wanted"
targets=(x86_64-unknown-uefi aarch64-unknown-uefi)
have="$(rustup target list --installed --toolchain "$release" 2>/dev/null || true)"
for target in "${targets[@]}"; do
    if ! grep -qx "$target" <<< "$have"; then
        rustup toolchain install "$release" --profile minimal --no-self-update \
            --target "$(IFS=,; echo "${targets[*]}")" ||
            cant "rustup can't install toolchain $release with both UEFI targets"
        break
    fi
done
rustc_path="$(rustup which --toolchain "$release" rustc)" || cant "rustup has no rustc for toolchain $release"
got="$("$rustc_path" -vV | awk '/^commit-hash:/ {print $2}')"
if [ "$got" != "$commit" ]; then
    cant "rustup's $release is commit ${got:-unknown}, the release was built with $wanted." \
         "A distribution's own compiler with the same number is not the same compiler."
fi

echo "Building $(git -C "$checkout" describe --tags --always) of $checkout"
if [ -n "$(git -C "$checkout" status --porcelain)" ]; then
    echo "note: the checkout has uncommitted changes; they are not built"
fi
git -C "$checkout" archive HEAD | tar -x -C "$work/source"

# Anything that would change what the compiler does.
while IFS='=' read -r name _; do
    case "$name" in
        RUSTFLAGS|CARGO_ENCODED_RUSTFLAGS|CARGO_BUILD_*|CARGO_PROFILE_*|CARGO_TARGET_*|\
        RUSTC|RUSTC_WRAPPER|RUSTC_WORKSPACE_WRAPPER|RUSTC_BOOTSTRAP|RUSTUP_TOOLCHAIN)
            unset "$name" ;;
    esac
done < <(env)
export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
# Over rust-toolchain.toml. The toolchain's own directory goes first in PATH,
# so that a cargo or rustc from the distribution isn't picked instead.
export RUSTUP_TOOLCHAIN="$release"
PATH="$(dirname "$rustc_path"):$PATH"
export PATH
export CARGO_HOME="$work/cargo-home"
SOURCE_DATE_EPOCH="$(git -C "$checkout" log -1 --format=%ct)"
export SOURCE_DATE_EPOCH

if ! (cd "$work/source" && ./build.sh) > "$work/build.log" 2>&1; then
    tail -30 "$work/build.log" >&2
    cant "the source doesn't build"
fi

arch=x86_64
[ -f "$tree/EFI/LamBoot/lambootaa64.efi" ] && [ ! -f "$tree/EFI/LamBoot/lambootx64.efi" ] && arch=aarch64

built="$work/source/target"
sbat=(--version "$version")
[ -f "$work/source/packaging/sbat.csv" ] && sbat=(--sbat "$work/source/packaging/sbat.csv")

failed=0
checked=0
while IFS= read -r -d '' released; do
    rel="${released#"$tree"/}"
    name="$(basename "$rel" .efi)"
    name="${name%-signed}"
    case "$rel" in
        EFI/LamBoot/lambootx64*) source="$built/x86_64-unknown-uefi/release/lambootx64.efi" ;;
        EFI/LamBoot/lambootaa64*) source="$built/aarch64-unknown-uefi/release/lambootx64.efi" ;;
        EFI/LamBoot/modules/*) source="$built/$arch-unknown-uefi/release/$name.efi" ;;
        *) source="" ;;
    esac
    if [ -z "$source" ] || [ ! -f "$source" ]; then
        echo "FAIL  $rel: the source builds no such program"
        failed=1
    elif python3 -I "$work/source/tools/compare-efi.py" "$source" "$released" "${sbat[@]}"; then
        echo "ok    $rel"
    else
        echo "FAIL  $rel"
        failed=1
    fi
    checked=$((checked + 1))
done < <(find "$tree" -name '*.efi' -print0 | sort -z)
[ "$checked" -gt 0 ] || { echo "FAIL: no .efi files in the tarball"; failed=1; }

# The component list names the hashes of the unsigned programs, so it has to
# come out the same from the rebuilt tree. Its date is the shipped one's: A
# tag's commit time needn't be the one the release was packaged with.
if (cd "$work/source" &&
        SOURCE_DATE_EPOCH="$created" \
        tools/gen-sbom.py --tree "$tree" --arch "$arch" --spdx "$work/sbom.spdx.json" >/dev/null) &&
    cmp -s "$shipped" "$work/sbom.spdx.json"; then
    echo "ok    $(basename "$shipped")"
else
    echo "FAIL  $(basename "$shipped") isn't what the source gives"
    failed=1
fi

if [ "$failed" != 0 ]; then
    echo "NOT REPRODUCED"
    exit 1
fi
echo "REPRODUCED: $checked EFI binaries match the source"
