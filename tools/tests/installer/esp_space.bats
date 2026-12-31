#!/usr/bin/env bats
#
# The free-space check is sized to what a run is about to write: the files it
# will copy (the loader, its fallback and shim-chain copies, drivers, modules,
# policy) plus the copy of the old loader it will keep, each rounded up to the
# ESP's cluster size. It used to be a fixed 2 MiB, which refused a 1.5 MiB
# install that fit and passed a 6 MiB one that didn't, and it ran on --remove,
# where a full ESP is exactly when someone wants to free it.
#
# flexibility: a small ESP that holds the payload is fine, an unchanged file
#   needs no room, and --remove never asks.
# security: a payload that won't fit is refused before anything is written, and
#   --force goes ahead only by saying that it's doing so.

load cli_helper

setup() {
    cli_setup
}

# free KIB — df reports KIB KiB free on the ESP.
free() {
    printf '#!/bin/sh\nprintf "Avail\\n  %s\\n"\n' "$1" > "${MOCK_BIN}/df"
    chmod +x "${MOCK_BIN}/df"
}

big_loader() {  # BYTES
    { printf 'MZ'; head -c "$1" /dev/zero | tr '\0' 'x'; printf 'LamBoot big'; } > "${DIST}/EFI/LamBoot/lambootx64.efi"
}

@test "flex: a small ESP that holds the payload is accepted, not turned away at 2 MiB" {
    free 1000
    cli --no-fallback
    [ -f "$(installed_loader)" ]
    [[ "$output" != *"free and this run needs"* ]]
}

@test "sec: a payload that won't fit is refused before anything is written" {
    big_loader 3145728
    free 4000
    before=$(tree_listing)
    # The loader and the fallback copy of it make 6 MiB.
    cli
    [ "$status" -eq 1 ]
    [[ "$output" == *"4000 KiB free and this run needs about "* ]]
    [ "$before" = "$(tree_listing)" ]
    [ ! -e "$(installed_loader)" ]
}

@test "flex: the same loader fits without the fallback copy, so the count follows the files written" {
    big_loader 3145728
    free 4000
    cli --no-fallback
    [ -f "$(installed_loader)" ]
}

@test "sec: --force goes ahead past the check and says that it did" {
    big_loader 3145728
    free 4000
    cli --force
    [ -f "$(installed_loader)" ]
    [[ "$output" == *"--force"*"4000 KiB free"* ]]
}

@test "flex: a file already on the ESP with the same bytes needs no room" {
    big_loader 3145728
    cli --no-fallback
    free 100
    cli --update --no-fallback
    [[ "$output" != *"free and this run needs"* ]]
}

@test "flex: the kept copy of the old loader counts toward the room needed" {
    big_loader 3145728
    cli --no-fallback
    big_loader 3145728
    printf 'second' >> "${DIST}/EFI/LamBoot/lambootx64.efi"
    # Room for the new loader (3 MiB) but not the old one beside it: The update
    # goes ahead and the kept copy is the part that's dropped.
    free 3500
    cli --update --no-fallback
    [[ "$output" != *"free and this run needs"* ]]
    [[ "$output" == *"no room to keep"* ]]
}

@test "flex: --remove isn't held up by a full ESP" {
    cli
    free 0
    cli --remove
    [ ! -e "$(installed_loader)" ]
}

@test "sec: --dry-run reports the same refusal and writes nothing" {
    big_loader 3145728
    free 4000
    before=$(tree_listing)
    cli --dry-run
    [ "$status" -eq 1 ]
    [ "$before" = "$(tree_listing)" ]
}

@test "flex: sizes round up to the ESP's cluster size" {
    load_installer
    set +u
    run_kib() { output=$(kib_on_disk "$@") ; }
    run_kib 1 4096;     [ "$output" -eq 4 ]
    run_kib 4096 4096;  [ "$output" -eq 4 ]
    run_kib 4097 4096;  [ "$output" -eq 8 ]
    run_kib 40000 32768; [ "$output" -eq 64 ]
    run_kib 0 4096;     [ "$output" -eq 0 ]
}
