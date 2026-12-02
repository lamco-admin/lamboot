#!/usr/bin/env bats
#
# Dual contract for a second lamboot-install on the system.
#
# flexibility: a different copy that would be found first is named in a
#   warning with its version, and --remove takes away the hand-installed
#   copies under /usr/local.
# security: a file that isn't lamboot-install is never touched or reported,
#   the running file never counts as another copy, a packaged copy in /usr/bin
#   or /usr/sbin is left for the package manager, and a dry run removes
#   nothing.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    ROOT="${BATS_TEST_TMPDIR}/root"
    OPT_ROOT="$ROOT"
    mkdir -p "${ROOT}/usr/local/sbin" "${ROOT}/usr/local/bin" "${ROOT}/usr/sbin" "${ROOT}/usr/bin"
}

old_copy() {  # PATH VERSION
    printf '%s\n' '#!/bin/bash' '# lamboot-install — Install, update, or remove the LamBoot UEFI bootloader.' \
        "readonly LAMBOOT_VERSION=\"$2\"" > "$1"
}

@test "flex: an old copy in /usr/local/sbin is found, with its version" {
    old_copy "${ROOT}/usr/local/sbin/lamboot-install" 0.8.4
    lb other_installer_copies
    [ "$output" = "${ROOT}/usr/local/sbin/lamboot-install" ]
    lb installer_copy_version "${ROOT}/usr/local/sbin/lamboot-install"
    [ "$output" = "0.8.4" ]
}

@test "flex: the warning names the path and both versions" {
    old_copy "${ROOT}/usr/local/sbin/lamboot-install" 0.8.4
    warn_other_installer_copies > "${BATS_TEST_TMPDIR}/out" 2>&1 || true
    out=$(cat "${BATS_TEST_TMPDIR}/out")
    [[ "$out" == *"/usr/local/sbin/lamboot-install"* ]]
    [[ "$out" == *"0.8.4"* ]]
    [[ "$out" == *"${LAMBOOT_VERSION}"* ]]
}

@test "flex: a copy of the same version draws no warning" {
    old_copy "${ROOT}/usr/local/sbin/lamboot-install" "$LAMBOOT_VERSION"
    warn_other_installer_copies > "${BATS_TEST_TMPDIR}/out" 2>&1 || true
    [ ! -s "${BATS_TEST_TMPDIR}/out" ]
}

@test "sec: a file of that name that isn't lamboot-install is not reported" {
    printf '%s\n' '#!/bin/sh' 'echo something else' > "${ROOT}/usr/local/sbin/lamboot-install"
    lb other_installer_copies
    [ -z "$output" ]
}

@test "flex: --remove takes the copies under /usr/local" {
    old_copy "${ROOT}/usr/local/sbin/lamboot-install" 0.8.4
    old_copy "${ROOT}/usr/local/bin/lamboot-install" 0.9.3
    lbq remove_other_installer_copies
    [ ! -e "${ROOT}/usr/local/sbin/lamboot-install" ]
    [ ! -e "${ROOT}/usr/local/bin/lamboot-install" ]
}

@test "sec: --remove leaves a packaged copy in /usr/bin and /usr/sbin" {
    old_copy "${ROOT}/usr/bin/lamboot-install" 0.16.5
    old_copy "${ROOT}/usr/sbin/lamboot-install" 0.16.5
    lbq remove_other_installer_copies
    [ -f "${ROOT}/usr/bin/lamboot-install" ]
    [ -f "${ROOT}/usr/sbin/lamboot-install" ]
}

@test "sec: --remove leaves a file that isn't lamboot-install" {
    printf '%s\n' '#!/bin/sh' 'echo something else' > "${ROOT}/usr/local/sbin/lamboot-install"
    lbq remove_other_installer_copies
    [ -f "${ROOT}/usr/local/sbin/lamboot-install" ]
}

@test "sec: a dry run removes nothing" {
    old_copy "${ROOT}/usr/local/sbin/lamboot-install" 0.8.4
    OPT_DRY_RUN=1
    lbq remove_other_installer_copies
    [ -f "${ROOT}/usr/local/sbin/lamboot-install" ]
}

@test "flex: one file reachable as /usr/sbin and /usr/bin is reported once" {
    old_copy "${ROOT}/usr/bin/lamboot-install" 0.16.1
    rmdir "${ROOT}/usr/sbin"
    ln -s bin "${ROOT}/usr/sbin"
    lb other_installer_copies
    [ "$(printf '%s\n' "$output" | grep -c lamboot-install)" -eq 1 ]
}
