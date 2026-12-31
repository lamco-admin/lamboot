#!/usr/bin/env bats
#
# Dual contract for a machine whose EFI variables Linux can't change (U-Boot).
#
# flexibility: a new installation says what to add, and that works; an update,
#   a removal and the good-start unit go on without an error.
# security: a new installation without a boot entry is refused before anything
#   is written; machines with writable variables are treated as before.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    ARCH=x86_64
    IS_CHROOT=0
    OPT_NO_EFI_ENTRY=0
    OPT_UPDATE=0
    OPT_DRY_RUN=0
    OPT_REPLACE_FALLBACK=0
    OPT_FALLBACK_AUTO=0
    OPT_ROOT=""
    ESP="${BATS_TEST_TMPDIR}/esp"
    mkdir -p "${ESP}/${FALLBACK_DIR}"
    mock_stdout_var findmnt MOCK_OPTIONS
    mock_stdout_var efibootmgr MOCK_EBM
    export MOCK_OPTIONS='ro,nosuid,nodev,noexec,relatime' MOCK_EBM='BootOrder: 0000'
}

@test "flex: read-only is told from the mount's own options" {
    efivars_read_only
    MOCK_OPTIONS='rw,nosuid,nodev,noexec,relatime'
    ! efivars_read_only
    MOCK_OPTIONS='rw,errors=remount-ro'
    ! efivars_read_only
    MOCK_OPTIONS=''
    ! efivars_read_only
}

@test "sec: a new installation is refused, with the flags to add" {
    if out=$(refuse_unwritable_boot_entry 2>&1); then false; fi
    [[ "$out" == *"Nothing was changed"* ]]
    [[ "$out" == *"BOOTX64.EFI, by adding"* ]]
    [[ "$out" == *"--fallback --no-efi-entry"* ]]
    [[ "$out" != *"--replace-fallback"* ]]
}

@test "flex: another loader at the fallback path adds --replace-fallback" {
    identify_bootloader() { echo shim; }
    : > "${ESP}/${FALLBACK_DIR}/$(fallback_name)"
    if out=$(refuse_unwritable_boot_entry 2>&1); then false; fi
    [[ "$out" == *"--fallback --replace-fallback --no-efi-entry"* ]]
}

@test "flex: nothing is refused with the flags, for an update, or with writable variables" {
    ( OPT_NO_EFI_ENTRY=1; refuse_unwritable_boot_entry )
    ( OPT_UPDATE=1; refuse_unwritable_boot_entry )
    ( IS_CHROOT=1; refuse_unwritable_boot_entry )
    MOCK_OPTIONS='rw,relatime'
    ( refuse_unwritable_boot_entry )
}

@test "flex: the refusal comes before the first write" {
    refuse=$(grep -n '^    refuse_unwritable_boot_entry$' "${BATS_TEST_DIRNAME}/../../lamboot-install" | cut -d: -f1)
    write=$(grep -n '^    run_phase install     phase4_install_files$' "${BATS_TEST_DIRNAME}/../../lamboot-install" | cut -d: -f1)
    backup=$(grep -n '^        run_phase backup  phase3b_backup_and_migrate$' "${BATS_TEST_DIRNAME}/../../lamboot-install" | cut -d: -f1)
    [ "$refuse" -lt "$write" ]
    [ "$refuse" -lt "$backup" ]
}

@test "flex: phase 6 skips the entry instead of failing" {
    lb phase6_efi_boot_entry
    [ "$status" -eq 0 ]
}

@test "flex: --remove leaves variables alone it can't delete, without a warning" {
    LAMBOOT_EFIVARS_DIR="${BATS_TEST_TMPDIR}/efivars"
    mkdir -p "$LAMBOOT_EFIVARS_DIR"
    var="${LAMBOOT_EFIVARS_DIR}/LamBootState-${LAMBOOT_EFI_VENDOR_GUID}"
    : > "$var"
    out=$(remove_lamboot_efi_variables 2>&1)
    [ -z "$out" ]
    [ -e "$var" ]
}

# The unit's ExecStart lines the way systemd runs them ($$ is a plain $), on
# directories of the test's own.
run_unit() {
    unit="${BATS_TEST_DIRNAME}/../../../systemd/lamboot-mark-success.service"
    [ -e "$unit" ] || skip "systemd isn't in this tree"
    local line
    while IFS= read -r line; do
        line=${line#ExecStart=}
        line=${line//'$$'/'$'}
        line=${line//'/sys/firmware/efi/efivars'/"${BATS_TEST_TMPDIR}/efivars"}
        line=${line//' /boot/efi /efi /boot;'/" ${BATS_TEST_TMPDIR}/none ${ESP} ${BATS_TEST_TMPDIR}/other;"}
        line=${line//'exec /usr/bin/chattr'/true}
        eval "$line"
    done < <(grep '^ExecStart=' "$unit")
}

@test "flex: where the variables can't be written, the good start is a file" {
    mkdir -p "${ESP}/EFI/LamBoot/reports" "${BATS_TEST_TMPDIR}/other/EFI/LamBoot/reports"
    run_unit
    [ -f "${ESP}/EFI/LamBoot/reports/good-start" ]
    [ ! -e "${BATS_TEST_TMPDIR}/other/EFI/LamBoot/reports/good-start" ]
}

@test "flex: without an ESP to find, the unit doesn't fail" {
    run_unit
}

@test "sec: with writable variables there's no file, and both variables are written" {
    mkdir -p "${ESP}/EFI/LamBoot/reports" "${BATS_TEST_TMPDIR}/efivars"
    run_unit
    [ ! -e "${ESP}/EFI/LamBoot/reports/good-start" ]
    [ "$(od -An -tu1 "${BATS_TEST_TMPDIR}/efivars/LamBootState-4c414d42-4f4f-5400-0000-000000000001" | xargs)" = "7 0 0 0 2" ]
    [ "$(od -An -tu1 "${BATS_TEST_TMPDIR}/efivars/LamBootCrashCount-4c414d42-4f4f-5400-0000-000000000001" | xargs)" = "7 0 0 0 0" ]
}
