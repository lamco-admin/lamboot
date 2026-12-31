#!/usr/bin/env bats
#
# esp_remove_by_manifest (T1-37). The manifest sits on the ESP, a FAT volume
# anyone with a boot stick can write, and each line names a file to remove. A
# line with a dot-dot, an absolute path or a path through a symlink to
# somewhere else must never make rm leave the ESP.

bats_require_minimum_version 1.5.0

LIB="${BATS_TEST_DIRNAME}/../../../lib/esp-deploy.sh"

setup() {
    ESP="${BATS_TEST_TMPDIR}/esp"
    OUTSIDE="${BATS_TEST_TMPDIR}/outside"
    mkdir -p "$ESP/EFI/LamBoot" "$ESP/loader/entries" "$OUTSIDE"
    printf 'loader' > "$ESP/EFI/LamBoot/lambootx64.efi"
    printf 'victim' > "$OUTSIDE/victim"
    printf 'kept' > "$ESP/loader/entries/keep.conf"
}

sum() { sha256sum "$1" | cut -d' ' -f1; }

manifest() {
    {
        echo "# LamBoot Install Manifest"
        for line in "$@"; do echo "$line"; done
    } > "$ESP/EFI/LamBoot/.install-manifest"
}

remove() { run --separate-stderr bash -c 'source "$1"; esp_remove_by_manifest "$2" "${3:-0}"' _ "$LIB" "$ESP" "${1:-0}"; }

@test "a listed file is removed and reported" {
    manifest "sha256:$(sum "$ESP/EFI/LamBoot/lambootx64.efi")  EFI/LamBoot/lambootx64.efi"
    remove
    [ "$status" -eq 0 ]
    [[ "$output" == *"EFI/LamBoot/lambootx64.efi"* ]]
    [ ! -e "$ESP/EFI/LamBoot/lambootx64.efi" ]
}

@test "a dot-dot path never reaches a file outside the ESP, even with force" {
    manifest "sha256:$(sum "$OUTSIDE/victim")  ../outside/victim" \
             "sha256:$(sum "$OUTSIDE/victim")  EFI/../../outside/victim"
    remove 1
    [ -e "$OUTSIDE/victim" ]
    [[ "$stderr" == *"skipping unsafe manifest path"* ]]
}

@test "an absolute path is skipped" {
    manifest "sha256:$(sum "$OUTSIDE/victim")  $OUTSIDE/victim"
    remove 1
    [ -e "$OUTSIDE/victim" ]
    [[ "$stderr" == *"skipping absolute manifest path"* ]]
}

@test "a doubled slash is skipped" {
    manifest "sha256:$(sum "$ESP/loader/entries/keep.conf")  loader//entries/keep.conf"
    remove 1
    [ -e "$ESP/loader/entries/keep.conf" ]
    [[ "$stderr" == *"skipping unsafe manifest path"* ]]
}

@test "a path through a symlink that leaves the ESP is skipped" {
    ln -s "$OUTSIDE" "$ESP/EFI/link"
    manifest "sha256:$(sum "$OUTSIDE/victim")  EFI/link/victim"
    remove 1
    [ -e "$OUTSIDE/victim" ]
    [[ "$stderr" == *"resolves outside the ESP"* ]]
}

@test "a bad line doesn't stop the good ones" {
    manifest "sha256:$(sum "$OUTSIDE/victim")  ../outside/victim" \
             "sha256:$(sum "$ESP/EFI/LamBoot/lambootx64.efi")  EFI/LamBoot/lambootx64.efi"
    remove
    [ -e "$OUTSIDE/victim" ]
    [ ! -e "$ESP/EFI/LamBoot/lambootx64.efi" ]
}

@test "a modified file is still kept without force, and removed with it" {
    manifest "sha256:$(printf 'other' | sha256sum | cut -d' ' -f1)  EFI/LamBoot/lambootx64.efi"
    remove
    [ -e "$ESP/EFI/LamBoot/lambootx64.efi" ]
    manifest "sha256:$(printf 'other' | sha256sum | cut -d' ' -f1)  EFI/LamBoot/lambootx64.efi"
    remove 1
    [ ! -e "$ESP/EFI/LamBoot/lambootx64.efi" ]
}
