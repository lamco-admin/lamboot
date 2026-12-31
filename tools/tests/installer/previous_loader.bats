#!/usr/bin/env bats
#
# An --update keeps the LamBoot loader it replaces beside the new one as
# lambootx64.efi.previous, so a bad release can be backed out from a rescue
# shell with one mv. Only a file the installer owns is kept: It has to sit at
# the loader's own name, be listed in the install manifest, and be LamBoot by
# its content. --remove takes the kept copy away with everything else.
#
# flexibility: the first install keeps nothing, an unchanged loader keeps
#   nothing new, and the copy is listed in the manifest like any installed file.
# security: a foreign loader at the same name, or one the manifest doesn't list,
#   is never copied or touched, and a full ESP loses the kept copy, not the
#   update.

load cli_helper

setup() {
    cli_setup
    LOADER_DIR="${ESP_PATH}/EFI/LamBoot"
}

# lamboot_stub FILE TAG [BYTES] — a loader that identify_bootloader recognizes as LamBoot.
lamboot_stub() {
    { printf 'MZ'; head -c "${3:-40000}" /dev/zero | tr '\0' 'x'; printf 'LamBoot %s' "$2"; } > "$1"
}

# A first install of the loader tagged v1, then a new release tagged v2.
install_v1_then_stage_v2() {
    lamboot_stub "${DIST}/EFI/LamBoot/lambootx64.efi" v1
    cli
    lamboot_stub "${DIST}/EFI/LamBoot/lambootx64.efi" v2
}

@test "flex: an update keeps the loader it replaces as lambootx64.efi.previous" {
    install_v1_then_stage_v2
    cli --update
    [[ "$(tail -c 10 "${LOADER_DIR}/lambootx64.efi")" == *"LamBoot v2" ]]
    [[ "$(tail -c 10 "${LOADER_DIR}/lambootx64.efi.previous")" == *"LamBoot v1" ]]
    grep -q 'EFI/LamBoot/lambootx64.efi.previous$' "${LOADER_DIR}/.install-manifest"
}

@test "flex: the first install and a repeat of the same release keep nothing" {
    lamboot_stub "${DIST}/EFI/LamBoot/lambootx64.efi" v1
    cli
    [ ! -e "${LOADER_DIR}/lambootx64.efi.previous" ]
    cli --update
    [ ! -e "${LOADER_DIR}/lambootx64.efi.previous" ]
}

@test "flex: a second update replaces the kept copy with the loader it just replaced" {
    install_v1_then_stage_v2
    cli --update
    lamboot_stub "${DIST}/EFI/LamBoot/lambootx64.efi" v3
    cli --update
    [[ "$(tail -c 10 "${LOADER_DIR}/lambootx64.efi.previous")" == *"LamBoot v2" ]]
}

@test "flex: the kept copy stays listed when a later update changes nothing" {
    install_v1_then_stage_v2
    cli --update
    cli --update
    [ -f "${LOADER_DIR}/lambootx64.efi.previous" ]
    grep -q 'lambootx64.efi.previous$' "${LOADER_DIR}/.install-manifest"
}

@test "sec: a foreign loader at the loader's name is replaced without being kept" {
    mkdir -p "$LOADER_DIR"
    { printf 'MZ'; head -c 40000 /dev/zero | tr '\0' 'x'; printf 'GRUB version 2.12'; } > "${LOADER_DIR}/lambootx64.efi"
    lamboot_stub "${DIST}/EFI/LamBoot/lambootx64.efi" v2
    cli --update
    [ ! -e "${LOADER_DIR}/lambootx64.efi.previous" ]
}

@test "sec: a LamBoot loader the manifest doesn't list is replaced without being kept" {
    install_v1_then_stage_v2
    rm "${LOADER_DIR}/.install-manifest"
    cli --update
    [ ! -e "${LOADER_DIR}/lambootx64.efi.previous" ]
}

@test "sec: a full ESP loses the kept copy, not the update" {
    # Two 3 MiB loaders. 5000 KiB free passes the installer's own space gate and
    # holds the new loader, but not the new one and a copy of the old as well.
    lamboot_stub "${DIST}/EFI/LamBoot/lambootx64.efi" v1 3145728
    cli
    lamboot_stub "${DIST}/EFI/LamBoot/lambootx64.efi" v2 3145728
    printf '#!/bin/sh\nprintf "Avail\\n  5000\\n"\n' > "${MOCK_BIN}/df"
    chmod +x "${MOCK_BIN}/df"
    cli --update
    [ "$status" -eq 2 ]
    [[ "$(tail -c 10 "${LOADER_DIR}/lambootx64.efi")" == *"LamBoot v2" ]]
    [ ! -e "${LOADER_DIR}/lambootx64.efi.previous" ]
    [[ "$output" == *"no room to keep"* ]]
}

@test "sec: --dry-run keeps nothing" {
    install_v1_then_stage_v2
    cli --update --dry-run
    [ ! -e "${LOADER_DIR}/lambootx64.efi.previous" ]
    [[ "$(tail -c 10 "${LOADER_DIR}/lambootx64.efi")" == *"LamBoot v1" ]]
}

@test "flex: --remove takes the kept copy away, listed or not" {
    install_v1_then_stage_v2
    cli --update
    cli --remove
    [ ! -e "${LOADER_DIR}/lambootx64.efi.previous" ]
    install_v1_then_stage_v2
    cli --update
    printf 'other' > "${LOADER_DIR}/stray.txt"
    sed -i 's/lambootx64\.efi\.previous/gone/g' "${LOADER_DIR}/.install-manifest"
    cli --remove --force
    [ ! -e "${LOADER_DIR}/lambootx64.efi.previous" ]
}

@test "sec: --remove leaves a foreign file that has a similar name" {
    install_v1_then_stage_v2
    cli --update
    printf 'mine' > "${LOADER_DIR}/lambootx64.efi.mine"
    cli --remove
    [ -f "${LOADER_DIR}/lambootx64.efi.mine" ]
}
