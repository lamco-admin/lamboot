#!/usr/bin/env bats
#
# An --update that finds everything already as it would make it changes nothing,
# says "already current" and exits 3 (EXIT_NOOP, "nothing to do"), which the
# protocol has documented since v1 and the installer never returned. A file
# whose bytes already match the new one isn't rewritten, so a repeat run
# doesn't touch the ESP at all.
#
# flexibility: only --update reports it, a dry run still exits 0, --json names
#   it, and the packaged hooks treat 3 as success.
# security: a run that changed anything, or that failed at a step, is never
#   reported as having nothing to do.

bats_require_minimum_version 1.5.0

load cli_helper

setup() {
    cli_setup
    LOADER_DIR="${ESP_PATH}/EFI/LamBoot"
    # A system with kernel-install, as the ones this runs on have: Without a
    # kernel-event hook the installer reports a partial install on every run.
    mkdir -p "${ROOT}/usr/lib/kernel/install.d"
}

@test "flex: an --update with nothing to change says it's already current and exits 3" {
    cli
    cli --update
    [ "$status" -eq 3 ]
    [[ "$output" == *"already current"* ]]
}

@test "flex: the same run without --update isn't a no-op" {
    cli
    cli
    [ "$status" -eq 2 ]
    [[ "$output" != *"already current"* ]]
}

@test "flex: a new loader makes the update a normal one" {
    cli
    pe_stub "${DIST}/EFI/LamBoot/lambootx64.efi" N
    cli --update
    [ "$status" -eq 2 ]
    [ "$(loader_kind "$(installed_loader)")" = N ]
}

@test "flex: files that already match are left alone, the fallback copy included" {
    cli
    touch -d '2020-01-01 00:00:00' "$(installed_loader)" "$(fallback_loader)" "${LOADER_DIR}/.install-manifest"
    cli --update
    [ "$(stat -c %Y "$(installed_loader)")" -eq "$(date -d '2020-01-01 00:00:00' +%s)" ]
    [ "$(stat -c %Y "$(fallback_loader)")" -eq "$(date -d '2020-01-01 00:00:00' +%s)" ]
    [ "$(stat -c %Y "${LOADER_DIR}/.install-manifest")" -eq "$(date -d '2020-01-01 00:00:00' +%s)" ]
}

@test "sec: a file the update has to put back means it changed something" {
    cli
    rm "${ROOT}/usr/lib/systemd/system/lamboot-mark-success.service"
    cli --update
    [ "$status" -eq 2 ]
    [ -f "${ROOT}/usr/lib/systemd/system/lamboot-mark-success.service" ]
}

@test "sec: a BLS entry the update has to write means it changed something" {
    cli
    rm -f "${ESP_PATH}"/loader/entries/*.conf
    cli --update
    [ "$status" -eq 2 ]
    [ -n "$(ls "${ESP_PATH}/loader/entries")" ]
}

@test "sec: a step that failed is not reported as nothing to do" {
    cli
    rm "${DIST}/lamboot-kernel-hook"
    cli --update
    [ "$status" -eq 2 ]
}

@test "flex: --dry-run --update exits 0 and says nothing was changed" {
    cli
    cli --update --dry-run
    [ "$status" -eq 0 ]
}

@test "flex: --json names it in the done event" {
    cli
    cli --update --json
    [ "$status" -eq 3 ]
    printf '%s\n' "$output" | jq -s -e '.[-1].exit_code == 3 and .[-1].exit_name == "noop"' >/dev/null
}

@test "flex: --quiet says nothing but still exits 3" {
    cli
    cli --update --quiet
    [ "$status" -eq 3 ]
    [[ "$output" != *"already current"* ]]
}

@test "flex: the pacman hook turns exit 3 into success and passes the other codes on" {
    [ -d "${BATS_TEST_DIRNAME}/../../../packaging" ] || skip "the package recipes aren't in the published tree"
    for hook in pacman-hooks/95-lamboot.hook packaging/aur/lamboot-bin/95-lamboot.hook; do
        cmd=$(grep '^Exec = ' "${BATS_TEST_DIRNAME}/../../../${hook}")
        cmd=${cmd#Exec = }
        for rc in 0 2 3 4; do
            printf '#!/bin/sh\nexit %s\n' "$rc" > "${BATS_TEST_TMPDIR}/lamboot-install"
            chmod +x "${BATS_TEST_TMPDIR}/lamboot-install"
            # The stub also stands in for the unit that says LamBoot is installed.
            cmd=${cmd//\/usr\/lib\/systemd\/system\/lamboot-mark-success.service/${BATS_TEST_TMPDIR}\/lamboot-install}
            run bash -c "${cmd//\/usr\/bin\/lamboot-install/${BATS_TEST_TMPDIR}/lamboot-install}" \
                <<< usr/lib/modules/7.0/vmlinuz
            if [ "$rc" -eq 3 ]; then [ "$status" -eq 0 ]; else [ "$status" -eq "$rc" ]; fi
        done
    done
}
