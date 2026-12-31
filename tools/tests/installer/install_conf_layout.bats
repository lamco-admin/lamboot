#!/usr/bin/env bats
#
# layout=bls in /etc/kernel/install.conf, which the installer sets where kernel-install would write no entries.
#
# flexibility: a system whose kernels come through kernel-install gets it.
# security: a system whose package manager never calls kernel-install, one with a layout of its own, and Fedora, whose
#   GRUB plugin writes the entries, keep their file. Taking the line back never clears a default the user keeps by hand.

load helper

setup() {
    setup_mock_path
    load_installer
    OPT_ROOT="${BATS_TEST_TMPDIR}/root"
    CONF="${OPT_ROOT}/etc/kernel/install.conf"
    mkdir -p "${OPT_ROOT}/etc/kernel"
    NATIVE_ENTRY_MANAGER=systemd-kernel-install KERNEL_INSTALL_LAYOUT_DETECTED=other
}

@test "flex: kernel-install without a layout gets layout=bls" {
    normalize_kernel_install_layout
    grep -qx 'layout=bls' "$CONF"
}

@test "sec: under pacman the file is left alone, unless a hook calls kernel-install" {
    mkdir -p "${OPT_ROOT}/usr/share/libalpm/hooks" "${OPT_ROOT}/etc/pacman.d/hooks"
    normalize_kernel_install_layout
    [ ! -e "$CONF" ]
    echo 'Exec = /usr/bin/kernel-install add-all' > "${OPT_ROOT}/etc/pacman.d/hooks/90-kernel-install.hook"
    normalize_kernel_install_layout
    grep -qx 'layout=bls' "$CONF"
}

@test "sec: a layout that's set stays" {
    echo 'layout=uki' > "$CONF"
    normalize_kernel_install_layout
    [ "$(cat "$CONF")" = "layout=uki" ]
}

fedora() {
    mkdir -p "${OPT_ROOT}/usr/lib/kernel/install.d" "${OPT_ROOT}/etc/default"
    echo '#!/usr/bin/bash' > "${OPT_ROOT}/usr/lib/kernel/install.d/20-grub.install"
    echo "GRUB_ENABLE_BLSCFG=${1:-true}" > "${OPT_ROOT}/etc/default/grub"
}

@test "sec: Fedora's layout is left alone, because its GRUB plugin writes the entries" {
    fedora
    normalize_kernel_install_layout
    [ ! -e "$CONF" ]
}

@test "flex: where that plugin is masked or writes none, layout=bls is set" {
    fedora false
    normalize_kernel_install_layout
    grep -qx 'layout=bls' "$CONF"
    rm "$CONF"
    fedora
    mkdir -p "${OPT_ROOT}/etc/kernel/install.d"
    ln -s /dev/null "${OPT_ROOT}/etc/kernel/install.d/20-grub.install"
    normalize_kernel_install_layout
    grep -qx 'layout=bls' "$CONF"
}

@test "flex: taking LamBoot's line back asks for GRUB's default to be cleared, a user's own line doesn't" {
    clear_grub_saved_default() { echo cleared >> "${BATS_TEST_TMPDIR}/asked"; }
    printf 'layout=bls\n' > "$CONF"
    restore_kernel_install_layout
    [ ! -e "${BATS_TEST_TMPDIR}/asked" ]
    printf '%s\nlayout=bls\n' "$LAYOUT_MARK" > "$CONF"
    restore_kernel_install_layout
    [ -e "${BATS_TEST_TMPDIR}/asked" ]
    [ ! -e "$CONF" ]
}
