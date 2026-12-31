#!/usr/bin/env bats
#
# An installer older than what's on the ESP won't replace it: A script or a
# package rollback that runs an old lamboot-install over a newer LamBoot would
# put back a loader that may not read the newer policy, entries or trust log.
# The version already installed comes from the LAMBOOT_VERSION= marker in the
# installed loader itself, and from the install manifest's "# Version:" line
# only for an older loader that has none; the new one comes from the marker in
# the loader being installed, or is this installer's own for one that has none.
#
# flexibility: the same version, an older one on the ESP and an ESP with no
#   manifest all go ahead, versions compare by number (0.9 is below 0.17), and
#   --force or --allow-downgrade does it on purpose.
# security: a newer version on the ESP is refused before anything is written,
#   by install, --update and --dry-run alike, with the unsafe exit code. The
#   binary decides over a stale manifest, and only the first well-formed marker
#   in a file counts, so text elsewhere in a hostile file can't pick the result.

bats_require_minimum_version 1.5.0

load cli_helper

setup() {
    cli_setup
    LOADER_DIR="${ESP_PATH}/EFI/LamBoot"
    MANIFEST="${LOADER_DIR}/.install-manifest"
    LAMBOOT_VERSION=$(awk -F'"' '/^readonly LAMBOOT_VERSION=/ { print $2; exit }' "$LAMBOOT_INSTALL")
}

# installed_version V — pretend the install that's on the ESP was V's.
installed_version() {
    sed -i "s/^# Version: .*/# Version: $1/" "$MANIFEST"
}

# marked_loader FILE VERSION... — a loader stub that carries one marker per
# argument, in order, and ends in N so a test can tell it from the dist's.
marked_loader() {
    local f="$1" v; shift
    { printf 'MZ'; head -c 20000 /dev/zero | tr '\0' 'x'
      for v in "$@"; do printf 'LAMBOOT_VERSION=%s\0' "$v"; done
      head -c 20000 /dev/zero | tr '\0' 'x'; printf 'N'; } > "$f"
}

@test "sec: a newer LamBoot on the ESP is not replaced by an older installer" {
    cli
    installed_version 99.0.0
    pe_stub "${DIST}/EFI/LamBoot/lambootx64.efi" N
    before=$(cd "$ESP_PATH" && find . -type f -exec sha256sum {} + | sort)
    cli --update
    [ "$status" -eq 4 ]
    [[ "$output" == *"99.0.0"* ]]
    [[ "$output" == *"${LAMBOOT_VERSION}"* ]]
    [[ "$output" == *"--allow-downgrade"* ]]
    [ "$before" = "$(cd "$ESP_PATH" && find . -type f -exec sha256sum {} + | sort)" ]
}

@test "sec: a plain install and a dry run are refused the same way" {
    cli
    installed_version 99.0.0
    cli
    [ "$status" -eq 4 ]
    cli --update --dry-run
    [ "$status" -eq 4 ]
}

@test "flex: --json reports it as an error event and a done event named unsafe" {
    cli
    installed_version 99.0.0
    cli --update --json
    [ "$status" -eq 4 ]
    printf '%s\n' "$output" | jq -s -e '.[-1].exit_code == 4 and .[-1].exit_name == "unsafe"' >/dev/null
}

@test "flex: --allow-downgrade and --force both go ahead, and say that it's a downgrade" {
    for flag in --allow-downgrade --force; do
        cli
        installed_version 99.0.0
        pe_stub "${DIST}/EFI/LamBoot/lambootx64.efi" N
        cli --update "$flag"
        [ "$(loader_kind "$(installed_loader)")" = N ]
        [[ "$output" == *"downgrading"* ]]
        cli --remove
    done
}

@test "flex: the same version and an older one go ahead" {
    cli
    cli --update
    [ "$status" -ne 4 ]
    installed_version 0.1.0
    cli --update
    [[ "$output" != *"--allow-downgrade"* ]]
}

@test "flex: versions compare by number, not as text" {
    cli
    installed_version 0.9.0
    cli --update
    [ "$status" -ne 4 ]
    installed_version 0.100.0
    cli --update
    [ "$status" -eq 4 ]
}

@test "flex: with no manifest there's nothing to compare, and the install goes ahead" {
    cli
    rm "$MANIFEST"
    cli --update
    [ "$status" -ne 4 ]
}

@test "flex: a manifest whose version isn't a number is ignored" {
    cli
    installed_version 'not-a-version'
    cli --update
    [ "$status" -ne 4 ]
}

@test "flex: --remove and --refresh don't ask" {
    cli
    installed_version 99.0.0
    cli --refresh
    [ "$status" -ne 4 ]
    cli --remove
    [ "$status" -ne 4 ]
    [ ! -e "$(installed_loader)" ]
}

@test "flex: --help and --capabilities list --allow-downgrade" {
    run bash "$LAMBOOT_INSTALL" --help
    [[ "$output" == *"--allow-downgrade"* ]]
    run bash "$LAMBOOT_INSTALL" --capabilities
    [[ "$output" == *'"--allow-downgrade"'* ]]
}

@test "sec: the loader's marker wins over a stale manifest, and the refusal names it" {
    cli
    installed_version 0.1.0
    marked_loader "$(installed_loader)" 99.0.0
    before=$(cd "$ESP_PATH" && find . -type f -exec sha256sum {} + | sort)
    cli --update
    [ "$status" -eq 4 ]
    [[ "$output" == *"LamBoot 99.0.0 is installed"* ]]
    [[ "$output" == *"the loader says so"* ]]
    [ "$before" = "$(cd "$ESP_PATH" && find . -type f -exec sha256sum {} + | sort)" ]
}

@test "flex: a marker that's older than, or equal to, the new version goes ahead" {
    cli
    marked_loader "$(installed_loader)" 0.1.0
    cli --update
    [ "$status" -ne 4 ]
    marked_loader "$(installed_loader)" "$LAMBOOT_VERSION"
    cli --update
    [ "$status" -ne 4 ]
}

@test "flex: an older marker beats a newer manifest, so a restored older loader isn't refused" {
    cli
    installed_version 99.0.0
    marked_loader "$(installed_loader)" 0.1.0
    cli --update
    [ "$status" -ne 4 ]
}

@test "flex: a loader with no marker falls back to the manifest, and says so" {
    cli
    installed_version 99.0.0
    pe_stub "$(installed_loader)" N
    cli --update --verbose
    [ "$status" -eq 4 ]
    [[ "$output" == *"the manifest says so"* ]]
    [[ "$output" == *"from the manifest"* ]]
}

@test "flex: verbose output and the json event say which source was used" {
    cli
    marked_loader "$(installed_loader)" 0.1.0
    cli --update --verbose
    [[ "$output" == *"Installed version 0.1.0 from the loader, new version ${LAMBOOT_VERSION} from the installer"* ]]
    marked_loader "$(installed_loader)" 0.1.0
    cli --update --json
    printf '%s\n' "$output" | jq -s -e --arg v "$LAMBOOT_VERSION" \
        'any(.[]; .event == "downgrade_guard" and .installed == "0.1.0" and .installed_source == "loader" and .new == $v and .new_source == "installer")' >/dev/null
}

@test "sec: the loader being installed is read by its marker too" {
    cli
    marked_loader "$(installed_loader)" 0.9.0
    marked_loader "${DIST}/EFI/LamBoot/lambootx64.efi" 0.5.0
    cli --update
    [ "$status" -eq 4 ]
    [[ "$output" == *"0.9.0"* && "$output" == *"0.5.0"* ]]
    marked_loader "${DIST}/EFI/LamBoot/lambootx64.efi" 0.9.0
    cli --update
    [ "$status" -ne 4 ]
}

@test "sec: a malformed marker is ignored and the manifest decides" {
    cli
    for bad in 99.0 99 99.x.0 v99.0.0 ''; do
        installed_version 0.1.0
        marked_loader "$(installed_loader)" "$bad"
        cli --update
        [ "$status" -ne 4 ]
    done
    installed_version 99.0.0
    marked_loader "$(installed_loader)" 99.0
    cli --update
    [ "$status" -eq 4 ]
    [[ "$output" == *"the manifest says so"* ]]
}

@test "sec: a file with two markers is read by the first" {
    cli
    installed_version 0.1.0
    marked_loader "$(installed_loader)" 0.1.0 99.0.0
    cli --update
    [ "$status" -ne 4 ]
    marked_loader "$(installed_loader)" 99.0.0 0.1.0
    cli --update
    [ "$status" -eq 4 ]
}

@test "flex: a pre-release suffix on the marker doesn't change the order" {
    cli
    marked_loader "$(installed_loader)" "${LAMBOOT_VERSION}-rc1"
    cli --update
    [ "$status" -ne 4 ]
    marked_loader "$(installed_loader)" 99.0.0-rc1
    cli --update
    [ "$status" -eq 4 ]
    [[ "$output" == *"99.0.0-rc1"* ]]
}
