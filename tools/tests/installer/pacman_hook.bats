#!/usr/bin/env bats
#
# The Arch pacman hook on hosts where the package owns it.
#
# flexibility: an AUR install, whose package ships 95-lamboot.hook and no
#   pacman-hooks/ source, isn't reported as a packaging defect on every
#   kernel upgrade.
# security: the installer never rewrites a hook it can't source, and a host
#   with neither the hook nor its source is still reported partial.

load helper

REPO="${BATS_TEST_DIRNAME}/../../.."

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    OPT_ROOT="${BATS_TEST_TMPDIR}/root"
    HOOK="${OPT_ROOT}/usr/share/libalpm/hooks/95-lamboot.hook"
    mkdir -p "$(dirname "$HOOK")" "${OPT_ROOT}/usr/bin" "${OPT_ROOT}/usr/lib/systemd/system"
    MARK="${OPT_ROOT}/usr/lib/systemd/system/lamboot-mark-success.service"
    touch "$MARK"
    PARTIAL_FAILURE=0
    find_dist_file() { return 1; }
}

@test "flex: a hook the package installed counts as installed" {
    echo "package copy" > "$HOOK"
    install_arch_pacman_hook >/dev/null 2>&1
    [ "$PARTIAL_FAILURE" -eq 0 ]
    [ "$(cat "$HOOK")" = "package copy" ]
}

@test "sec: no hook and no source is still a packaging defect" {
    install_arch_pacman_hook >/dev/null 2>&1
    [ "$PARTIAL_FAILURE" -eq 1 ]
    [ ! -e "$HOOK" ]
}

@test "flex: a hook that's gone comes back from the package's second copy" {
    echo "second copy" > "${BATS_TEST_TMPDIR}/aur.hook"
    find_dist_file() { [ "$1" = aur/95-lamboot.hook ] && echo "${BATS_TEST_TMPDIR}/aur.hook"; }
    printf '#!/bin/sh\n' > "${OPT_ROOT}/usr/bin/lamboot-install"
    chmod +x "${OPT_ROOT}/usr/bin/lamboot-install"
    install_arch_pacman_hook >/dev/null 2>&1
    [ "$PARTIAL_FAILURE" -eq 0 ]
    [ "$(cat "$HOOK")" = "second copy" ]
}

# pacman as the removal asks it: Says whether a package owns the hook.
pacman_says() {
    printf '#!/bin/sh\n[ "$*" = "--root %s -Qqo %s" ] || exit 9\nexit %s\n' "$OPT_ROOT" "$HOOK" "$1" > "${MOCK_BIN}/pacman"
    chmod +x "${MOCK_BIN}/pacman"
}

@test "flex: --remove leaves the hook to the package that owns it" {
    pacman_says 0
    echo "package copy" > "$HOOK"
    mkdir -p "${OPT_ROOT}/etc/lamboot"
    echo 0.18.0 > "${OPT_ROOT}/etc/lamboot/installed-version"
    remove_arch_pacman_hook >/dev/null 2>&1
    [ "$(cat "$HOOK")" = "package copy" ]
    [ ! -e "${OPT_ROOT}/etc/lamboot/installed-version" ]
}

@test "sec: --remove takes away a hook that no package owns" {
    pacman_says 1
    echo "from the tarball" > "$HOOK"
    remove_arch_pacman_hook >/dev/null 2>&1
    [ ! -e "$HOOK" ]
}

@test "flex: --remove --dry-run deletes neither the hook nor the version" {
    pacman_says 1
    echo "from the tarball" > "$HOOK"
    mkdir -p "${OPT_ROOT}/etc/lamboot"
    echo 0.18.0 > "${OPT_ROOT}/etc/lamboot/installed-version"
    OPT_DRY_RUN=1
    remove_arch_pacman_hook >/dev/null 2>&1
    [ -e "$HOOK" ]
    [ -e "${OPT_ROOT}/etc/lamboot/installed-version" ]
}

@test "flex: a host without libalpm is skipped quietly" {
    rm -rf "${OPT_ROOT}/usr/share/libalpm"
    install_arch_pacman_hook >/dev/null 2>&1
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

# What the hook runs, with its fixed paths moved into the test's root. The
# installer in it is a stub that says it ran.
hook_command() {
    local exec_line
    exec_line=$(grep '^Exec = /bin/sh -c ' "${REPO}/${HOOK_FILE:-pacman-hooks/95-lamboot.hook}")
    exec_line="${exec_line#Exec = /bin/sh -c \'}"
    exec_line="${exec_line%\'}"
    exec_line="${exec_line//\/usr\/bin\/lamboot-install/${OPT_ROOT}/usr/bin/lamboot-install}"
    exec_line="${exec_line//\/usr\/lib\/systemd\/system/${OPT_ROOT}/usr/lib/systemd/system}"
    printf '%s' "${exec_line//\/etc\/lamboot/${OPT_ROOT}/etc/lamboot}"
}

hook_with() {
    local recorded="$1" line="$2" rc="${3:-0}"
    printf '#!/bin/sh\n%s\necho "RAN $*"\nexit %s\n' "$line" "$rc" > "${OPT_ROOT}/usr/bin/lamboot-install"
    chmod +x "${OPT_ROOT}/usr/bin/lamboot-install"
    mkdir -p "${OPT_ROOT}/etc/lamboot"
    rm -f "${OPT_ROOT}/etc/lamboot/installed-version"
    [ -z "$recorded" ] || echo "$recorded" > "${OPT_ROOT}/etc/lamboot/installed-version"
    # Not bats' run: The installer, which setup loads, has a function by that name.
    status=0
    # pacman writes the matched targets to the hook: Paths or package names.
    output=$(printf '%s\n' ${TARGETS:-usr/lib/modules/7.0/vmlinuz} | /bin/sh -c "$(hook_command)" 2>&1) || status=$?
}

@test "sec: an older installer in /usr/bin isn't run at a kernel update" {
    local line
    for line in 'LAMBOOT_VERSION="0.16.1"' 'readonly LAMBOOT_VERSION="0.16.1"' 'LAMBOOT_VERSION="0.9.9"'; do
        hook_with 0.18.0 "$line"
        [ "$status" -eq 0 ]
        [[ "$output" != *RAN* ]]
        [[ "$output" == *"0.18.0 is installed"* ]]
    done
}

@test "flex: the same, a newer and an unrecorded installer run as before" {
    hook_with 0.18.0 'readonly LAMBOOT_VERSION="0.18.0"'
    [[ "$output" == "RAN --update --signed --quiet" ]]
    hook_with 0.9.0 'readonly LAMBOOT_VERSION="0.18.0"'
    [[ "$output" == RAN* ]]
    hook_with "" 'LAMBOOT_VERSION="0.16.1"'
    [[ "$output" == RAN* ]]
}

@test "flex: already current is success for pacman, a real failure isn't" {
    hook_with 0.18.0 'LAMBOOT_VERSION="0.18.0"' 3
    [ "$status" -eq 0 ]
    hook_with 0.18.0 'LAMBOOT_VERSION="0.18.0"' 1
    [ "$status" -eq 1 ]
}

@test "flex: the installed version is recorded, and a dry run records nothing" {
    echo "package copy" > "$HOOK"
    OPT_DRY_RUN=1
    install_arch_pacman_hook >/dev/null 2>&1
    [ ! -e "${OPT_ROOT}/etc/lamboot/installed-version" ]
    OPT_DRY_RUN=0
    install_arch_pacman_hook >/dev/null 2>&1
    [ "$(cat "${OPT_ROOT}/etc/lamboot/installed-version")" = "${LAMBOOT_VERSION%%-*}" ]
}

@test "every package's hook has the guard, and the source package's asks for no signed loader" {
    [ -d "${REPO}/packaging" ] || skip "the package recipes aren't in the published tree"
    cmp "${REPO}/packaging/aur/lamboot-bin/95-lamboot.hook" "${REPO}/pacman-hooks/95-lamboot.hook"
    HOOK_FILE=packaging/aur/lamboot/95-lamboot.hook
    hook_with 0.18.0 'LAMBOOT_VERSION="0.16.1"'
    [[ "$output" != *RAN* ]]
    hook_with 0.18.0 'LAMBOOT_VERSION="0.18.0"' 3
    [ "$status" -eq 0 ]
    [[ "$output" == "RAN --update --quiet" ]]
}

@test "sec: a kernel update doesn't run the installer where LamBoot was never installed" {
    rm "$MARK"
    for HOOK_FILE in pacman-hooks/95-lamboot.hook packaging/aur/lamboot/95-lamboot.hook; do
        hook_with "" 'LAMBOOT_VERSION="0.17.1"'
        [ "$status" -eq 0 ]
        [ -z "$output" ]
    done
}

@test "flex: an upgrade of the package runs --package-upgrade, a kernel change --update" {
    TARGETS=lamboot-bin hook_with "" 'LAMBOOT_VERSION="0.18.0"'
    [ "$status" -eq 0 ]
    [ "$output" = "RAN --package-upgrade" ]
    TARGETS="lamboot usr/lib/modules/7.0/vmlinuz" hook_with "" 'LAMBOOT_VERSION="0.18.0"'
    [ "$output" = "$(printf 'RAN --package-upgrade\nRAN --update --signed --quiet')" ]
    rm "$MARK"
    TARGETS="lamboot-bin usr/lib/modules/7.0/vmlinuz" hook_with "" 'LAMBOOT_VERSION="0.18.0"'
    [ "$output" = "RAN --package-upgrade" ]
}
