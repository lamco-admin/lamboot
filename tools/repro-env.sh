# shellcheck shell=bash
# Sourced by build.sh, package-release.sh and tools/verify-reproducible.sh: The
# settings that make two builds of one commit give the same bytes. The argument
# is the checkout being built.
#
# docs/REPRODUCIBLE-BUILDS.md says what this covers and what it doesn't.

repro_env() {
    local repo sysroot commit cargo_home sep=$'\x1f' flag
    local -a flags=()
    repo="$(cd "$1" && pwd -P)" || return 1

    # The one clock a build may read. A checkout without git (an unpacked source
    # archive) has no commit time, so its builder names one.
    if [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
        SOURCE_DATE_EPOCH="$(git -C "$repo" log -1 --format=%ct 2>/dev/null)" || SOURCE_DATE_EPOCH=0
    fi
    export SOURCE_DATE_EPOCH

    # rustc, cargo and the sysroot have to be asked from inside the checkout,
    # where rust-toolchain.toml picks them.
    sysroot="$(cd "$repo" && rustc --print sysroot)" || return 1
    commit="$(cd "$repo" && rustc -vV | awk '/^commit-hash:/ {print $2}')"
    cargo_home="${CARGO_HOME:-$HOME/.cargo}"

    # Source locations in panic messages are compiled in. Without remapping them
    # the loader differs between two users and names its builder. Later prefixes
    # win. The standard library's sources are named /rustc/<commit> by a
    # toolchain without the rust-src component and by their real path with it,
    # so the second is mapped onto the first.
    flags+=("--remap-path-prefix=${sysroot}=/rustc-sysroot")
    flags+=("--remap-path-prefix=${sysroot}/lib/rustlib/src/rust=/rustc/${commit}")
    flags+=("--remap-path-prefix=${cargo_home}/registry/src=/cargo/registry")
    flags+=("--remap-path-prefix=${repo}=/lamboot")
    # The linker writes the current time into the PE header; /Brepro puts a hash
    # of the content there instead. rustc also asks for a .pdb, whose identifier
    # lld takes from the PDB itself, temporary file names included, and writes
    # into the image. Nothing ships that .pdb, so there is none.
    flags+=("-Clink-arg=/Brepro" "-Clink-arg=/DEBUG:NONE")

    # Cargo ignores RUSTFLAGS when the encoded form is set, so carry over
    # whatever the caller set. The encoded form survives a path with a space.
    local encoded="${CARGO_ENCODED_RUSTFLAGS:-}"
    if [ -z "$encoded" ]; then
        local -a caller=()
        read -r -a caller <<< "${RUSTFLAGS:-}"
        for flag in "${caller[@]}"; do
            encoded+="${encoded:+$sep}${flag}"
        done
    fi
    for flag in "${flags[@]}"; do
        encoded+="${encoded:+$sep}${flag}"
    done
    export CARGO_ENCODED_RUSTFLAGS="$encoded"
}
