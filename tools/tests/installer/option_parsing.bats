#!/usr/bin/env bats
#
# How lamboot-install reads its command line: the flags that answer and exit
# before the root check, what each remaining flag sets, which pairs are refused,
# and that --help names every flag the parser accepts.
#
# flexibility: every spelling a script or a person would use is read the same
#   way (--root PATH and --root=PATH, a value as a second word or after =), and
#   the introspection flags work without root.
# security: pairs that would do two incompatible things are refused before
#   anything runs, with a message that names both flags.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    export MOCK_UNAME=x86_64
    mock_stdout_var uname MOCK_UNAME
}

# The script run as a command, with $status and $output set. Not bats' run: the
# sourced installer defines its own run(), which shadows it.
script_out() {
    output=$(bash "$LAMBOOT_INSTALL" "$@" 2>&1) && status=0 || status=$?
}

# parse_options in a subshell, so a refusal (which exits) can't end the test.
# $status and $output are the subshell's.
parse_refused() {
    output=$(parse_options "$@" 2>&1) && status=0 || status=$?
}

# ===========================================================================
# The flags that answer and exit, run as the real script and not as root
# ===========================================================================

@test "flex: --help and -h print the usage and exit 0 without root" {
    script_out --help
    [ "$status" -eq 0 ]
    [[ "$output" == "Usage: lamboot-install [OPTIONS]"* ]]
    help_out="$output"
    script_out -h
    [ "$status" -eq 0 ]
    [ "$output" = "$help_out" ]
}

@test "flex: --version prints the version the script carries" {
    script_out --version
    [ "$status" -eq 0 ]
    [ "$output" = "lamboot-install ${LAMBOOT_VERSION}" ]
    [[ "$LAMBOOT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]
}

@test "flex: --protocol-version prints the protocol version and nothing else" {
    script_out --protocol-version
    [ "$status" -eq 0 ]
    [ "$output" = "$LAMBOOT_INSTALLER_PROTOCOL_VERSION" ]
}

@test "flex: --capabilities prints the capability record as JSON without root" {
    script_out --capabilities
    [ "$status" -eq 0 ]
    printf '%s' "$output" | jq -e --arg v "$LAMBOOT_INSTALLER_PROTOCOL_VERSION" \
        '.protocol_version == ($v | tonumber) and .tool == "lamboot-install" and (.filesystems.native | length > 0)' >/dev/null
}

@test "flex: --capabilities with --json prints the same record" {
    script_out --capabilities
    plain="$output"
    script_out --capabilities --json
    [ "$status" -eq 0 ]
    [ "$output" = "$plain" ]
}

@test "sec: any other run without root is refused before a flag can act" {
    [ "$(id -u)" -ne 0 ] || skip "the refusal is for a user who isn't root"
    script_out --remove --dry-run
    [ "$status" -eq 1 ]
    [[ "$output" == *"This script must be run as root"* ]]
}

# ===========================================================================
# --help names every flag
# ===========================================================================

@test "flex: --help documents every long flag the parser accepts" {
    flags=$(awk '/^parse_options\(\)/,/^    done$/' "$LAMBOOT_INSTALL" \
        | grep -oE -- '^ +--[a-z][a-z-]+' | tr -d ' ' | sort -u)
    [ "$(printf '%s\n' "$flags" | wc -l)" -ge 40 ]
    help=$(bash "$LAMBOOT_INSTALL" --help)
    missing=""
    for f in $flags; do
        [[ "$help" == *"$f"* ]] || missing="${missing} ${f}"
    done
    [ -z "$missing" ] || { echo "not in --help:${missing}"; false; }
}

# ===========================================================================
# What each flag sets
# ===========================================================================

@test "flex: the install-time switches each set their one variable" {
    lbq parse_options --no-bls --keep-entries --keep-logs --force --force-foreign-esp \
        --with-modules --no-shim --no-mok --kernel-firmware-db-signed --signed \
        --no-prompt --json --verbose --dry-run
    [ "$OPT_NO_BLS" -eq 1 ]
    [ "$OPT_KEEP_ENTRIES" -eq 1 ]
    [ "$OPT_KEEP_LOGS" -eq 1 ]
    [ "$OPT_FORCE" -eq 1 ]
    [ "$OPT_FORCE_FOREIGN_ESP" -eq 1 ]
    [ "$OPT_WITH_MODULES" -eq 1 ]
    [ "$OPT_NO_SHIM" -eq 1 ]
    [ "$OPT_NO_MOK" -eq 1 ]
    [ "$OPT_KERNEL_DB_SIGNED" -eq 1 ]
    [ "$OPT_SIGNED" -eq 1 ]
    [ "$OPT_NO_PROMPT" -eq 1 ]
    [ "$OPT_JSON" -eq 1 ]
    [ "$OPT_VERBOSE" -eq 1 ]
    [ "$OPT_DRY_RUN" -eq 1 ]
}

@test "flex: with no flags none of those is on" {
    lbq parse_options
    [ "$OPT_NO_BLS" -eq 0 ]
    [ "$OPT_FORCE" -eq 0 ]
    [ "$OPT_FORCE_FOREIGN_ESP" -eq 0 ]
    [ "$OPT_SIGNED" -eq 0 ]
    [ "$OPT_NO_SHIM" -eq 0 ]
    [ "$OPT_NO_MOK" -eq 0 ]
    [ "$OPT_DRY_RUN" -eq 0 ]
    [ "$OPT_FALLBACK" -eq 0 ]
}

@test "flex: --esp, --root and --root=PATH take their value" {
    lbq parse_options --esp /efi --root /mnt
    [ "$OPT_ESP" = "/efi" ]
    [ "$OPT_ROOT" = "/mnt" ]
    lbq parse_options --root=/target
    [ "$OPT_ROOT" = "/target" ]
}

@test "flex: --set-default and --make-default turn the default on by name" {
    lbq parse_options --no-make-default
    [ "$OPT_SET_DEFAULT" -eq 0 ]
    lbq parse_options --set-default
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    [ "$OPT_SET_DEFAULT_EXPLICIT" -eq 1 ]
    lbq parse_options --no-make-default --make-default
    [ "$OPT_SET_DEFAULT" -eq 1 ]
}

@test "flex: --fallback and --no-fallback are an explicit choice, and the last one wins" {
    lbq parse_options --fallback --no-fallback
    [ "$OPT_FALLBACK" -eq 0 ]
    [ "$OPT_FALLBACK_EXPLICIT" -eq 1 ]
    lbq parse_options --no-fallback --fallback
    [ "$OPT_FALLBACK" -eq 1 ]
}

@test "flex: --replace-fallback is its own switch and --force doesn't set it" {
    lbq parse_options --force
    [ "$OPT_REPLACE_FALLBACK" -eq 0 ]
    lbq parse_options --replace-fallback
    [ "$OPT_REPLACE_FALLBACK" -eq 1 ]
}

@test "flex: --replace asks to be the default as well" {
    lbq parse_options --replace
    [ "$OPT_REPLACE" -eq 1 ]
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    [ "$OPT_SET_DEFAULT_EXPLICIT" -eq 1 ]
}

@test "flex: --with-drivers is --with-drivers-legacy=all, and the other values map to their numbers" {
    lbq parse_options --with-drivers
    [ "$OPT_WITH_DRIVERS" -eq 1 ]
    [ "$OPT_WITH_DRIVERS_LEGACY" = all ]
    lbq parse_options --with-drivers-legacy=none
    [ "$OPT_WITH_DRIVERS" -eq 0 ]
    lbq parse_options --with-drivers-legacy auto
    [ "$OPT_WITH_DRIVERS" -eq -1 ]
}

@test "flex: --install-toolkit and --no-install-toolkit set the three states" {
    lbq parse_options
    [ "$OPT_INSTALL_TOOLKIT" -eq -1 ]
    lbq parse_options --install-toolkit
    [ "$OPT_INSTALL_TOOLKIT" -eq 1 ]
    lbq parse_options --no-install-toolkit
    [ "$OPT_INSTALL_TOOLKIT" -eq 0 ]
}

# ===========================================================================
# What a flag changes downstream: --install-toolkit, --no-install-toolkit,
# --no-prompt
# ===========================================================================

@test "flex: --install-toolkit prints how to get lamboot-tools" {
    lbq parse_options --install-toolkit
    OPT_ROOT=""
    out=$(phase9_toolkit_prompt < /dev/null 2>&1)
    [[ "$out" == *"To install lamboot-tools"* ]]
}

@test "flex: --no-install-toolkit prints nothing" {
    lbq parse_options --no-install-toolkit
    OPT_ROOT=""
    out=$(phase9_toolkit_prompt < /dev/null 2>&1)
    [ -z "$out" ]
}

@test "flex: with neither flag a run with no terminal prints nothing and never waits for a reply" {
    lbq parse_options
    OPT_ROOT=""
    out=$(phase9_toolkit_prompt < /dev/null 2>&1)
    [ -z "$out" ]
}

@test "sec: --no-prompt keeps the toolkit message away from a machine-driven run, even with --install-toolkit" {
    lbq parse_options --install-toolkit --no-prompt
    OPT_ROOT=""
    out=$(phase9_toolkit_prompt < /dev/null 2>&1)
    [ -z "$out" ]
}

@test "sec: --json keeps it away too, and --quiet and --dry-run" {
    for f in --json --quiet --dry-run; do
        lbq parse_options --install-toolkit "$f"
        OPT_ROOT=""
        out=$(phase9_toolkit_prompt < /dev/null 2>&1)
        [ -z "$out" ]
        OPT_JSON=0 OPT_QUIET=0 OPT_DRY_RUN=0
    done
}

# ===========================================================================
# Pairs that are refused
# ===========================================================================

# The guardrail needs the detected Secure Boot state, so it isn't part of
# reading the options (SECURE_BOOT is still 0 then); phase 1 runs it.
@test "sec: --no-shim under Secure Boot needs --kernel-firmware-db-signed" {
    SECURE_BOOT=1
    lbq parse_options --no-shim
    [ "$status" -eq 0 ]
    output=$(refuse_no_shim_with_stock_kernel 2>&1) && status=0 || status=$?
    [ "$status" -eq 1 ]
    [[ "$output" == *"--no-shim under Secure Boot requires a firmware-DB-signed kernel"* ]]
    lbq parse_options --kernel-firmware-db-signed
    output=$(refuse_no_shim_with_stock_kernel 2>&1) && status=0 || status=$?
    [ "$status" -eq 0 ]
}

@test "flex: --no-shim without Secure Boot needs nothing more" {
    SECURE_BOOT=0
    lbq parse_options --no-shim
    [ "$status" -eq 0 ]
    output=$(refuse_no_shim_with_stock_kernel 2>&1) && status=0 || status=$?
    [ "$status" -eq 0 ]
}

@test "sec: --remove is refused with --fallback and with --update" {
    parse_refused --remove --fallback
    [ "$status" -eq 1 ]
    [[ "$output" == *"--remove and --fallback are mutually exclusive"* ]]
    parse_refused --remove --update
    [ "$status" -eq 1 ]
}

@test "sec: --refresh is refused with --remove, --update and --replace" {
    for other in --remove --update --replace; do
        parse_refused --refresh "$other"
        [ "$status" -eq 1 ]
        [[ "$output" == *"--refresh and ${other} are mutually exclusive"* ]]
    done
}

@test "sec: --repair-bls counts as --refresh in those refusals" {
    parse_refused --repair-bls --remove
    [ "$status" -eq 1 ]
    [[ "$output" == *"--refresh and --remove are mutually exclusive"* ]]
}

@test "sec: --refresh-shim is refused with --remove, --update, --replace and --refresh" {
    for other in --remove --update --replace --refresh; do
        parse_refused --refresh-shim "$other"
        [ "$status" -eq 1 ]
        [[ "$output" == *"--refresh-shim and ${other} are mutually exclusive"* ]]
    done
}

@test "sec: --quiet and --verbose are refused together, in either order" {
    parse_refused --quiet --verbose
    [ "$status" -eq 1 ]
    parse_refused --verbose --quiet
    [ "$status" -eq 1 ]
}

@test "sec: an unknown flag is refused by name, and so is a missing value" {
    parse_refused --frobnicate
    [ "$status" -eq 1 ]
    [[ "$output" == *"Unknown option: --frobnicate"* ]]
    parse_refused --esp
    [ "$status" -eq 1 ]
    parse_refused --capcheck-json
    [ "$status" -eq 1 ]
    parse_refused --with-drivers-legacy
    [ "$status" -eq 1 ]
    parse_refused --with-drivers-legacy=sometimes
    [ "$status" -eq 1 ]
}

# ===========================================================================
# The Proxmox-host modes' effect on the rest of the options
# ===========================================================================

@test "flex: --proxmox-host is the coexist mode: no default, no BLS entries, no firmware entry" {
    lbq parse_options --proxmox-host
    [ "$OPT_PROXMOX_HOST" -eq 1 ]
    [ "$OPT_PROXMOX_HOST_REPLACE_GRUB" -eq 0 ]
    [ "$OPT_SET_DEFAULT" -eq 0 ]
    [ "$OPT_NO_BLS" -eq 1 ]
    [ "$OPT_NO_EFI_ENTRY" -eq 1 ]
}

@test "flex: --replace-grub is --proxmox-host plus the BLS entries, still not the default" {
    lbq parse_options --replace-grub
    [ "$OPT_PROXMOX_HOST" -eq 1 ]
    [ "$OPT_PROXMOX_HOST_REPLACE_GRUB" -eq 1 ]
    [ "$OPT_NO_BLS" -eq 0 ]
    [ "$OPT_SET_DEFAULT" -eq 0 ]
}

@test "flex: --replace-grub keeps an explicit --make-default, in either order" {
    lbq parse_options --replace-grub --make-default
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    lbq parse_options --make-default --replace-grub
    [ "$OPT_SET_DEFAULT" -eq 1 ]
}

@test "flex: --refresh keeps the install-mode options out of its way" {
    lbq parse_options --refresh
    [ "$OPT_REFRESH" -eq 1 ]
    [ "$OPT_NO_BLS" -eq 0 ]
    [ "$OPT_NO_EFI_ENTRY" -eq 0 ]
}

@test "flex: --repair-bls is --refresh and --proxmox-host with the forcing on" {
    lbq parse_options --repair-bls
    [ "$OPT_REPAIR_BLS" -eq 1 ]
    [ "$OPT_REFRESH" -eq 1 ]
    [ "$OPT_PROXMOX_HOST" -eq 1 ]
}

# ===========================================================================
# --root's effect on --fallback
# ===========================================================================

@test "flex: --root turns the fallback on unless the run said otherwise" {
    lbq parse_options --root /mnt
    [ "$OPT_FALLBACK" -eq 1 ]
    [ "$OPT_FALLBACK_AUTO" -eq 1 ]
    lbq parse_options --root /mnt --no-fallback
    [ "$OPT_FALLBACK" -eq 0 ]
    lbq parse_options --root /mnt --no-efi-entry
    [ "$OPT_FALLBACK" -eq 0 ]
    lbq parse_options --root /mnt --remove
    [ "$OPT_FALLBACK" -eq 0 ]
    lbq parse_options --root /mnt --proxmox-host
    [ "$OPT_FALLBACK" -eq 0 ]
}

@test "flex: --force-foreign-esp is what lets validate_esp take a vfat partition that isn't an ESP" {
    mock_rc mountpoint MOCK_MP_RC
    mock_stdout_var df MOCK_DF
    export MOCK_MP_RC=0 MOCK_DF=$'Avail\n1048576'
    is_vfat() { return 0; }
    is_esp_partition() { return 1; }
    lbq parse_options --force --dry-run
    OPT_ROOT=""
    lb validate_esp /boot/efi
    [ "$status" -ne 0 ]
    lbq parse_options --force-foreign-esp --dry-run
    OPT_ROOT=""
    lb validate_esp /boot/efi
    [ "$status" -eq 0 ]
}
