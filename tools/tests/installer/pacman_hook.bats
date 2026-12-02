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

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    OPT_ROOT="${BATS_TEST_TMPDIR}/root"
    HOOK="${OPT_ROOT}/usr/share/libalpm/hooks/95-lamboot.hook"
    mkdir -p "$(dirname "$HOOK")" "${OPT_ROOT}/usr/bin"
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

@test "flex: a host without libalpm is skipped quietly" {
    rm -rf "${OPT_ROOT}/usr/share/libalpm"
    install_arch_pacman_hook >/dev/null 2>&1
    [ "$PARTIAL_FAILURE" -eq 0 ]
}
