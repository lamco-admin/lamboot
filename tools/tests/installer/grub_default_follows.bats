#!/usr/bin/env bats
#
# 90-lamboot.install names a new kernel as GRUB's default where lamboot-install
# set layout=bls, which stops Fedora's own 20-grub.install from doing it.
#
# flexibility: Fedora's 95-set-boot-entry.install takes the name over; releases
#   without it get the default directly.
# security: UPDATEDEFAULT=no, a layout someone else chose, and the debug and
#   real-time kernels Fedora leaves out change nothing.

load helper

PLUGIN="${BATS_TEST_DIRNAME}/../../../kernel-install/90-lamboot.install"

setup() {
    setup_mock_path
    export LAMBOOT_ETC="${BATS_TEST_TMPDIR}/etc" LAMBOOT_KERNEL_PLUGINS="${BATS_TEST_TMPDIR}/plugins"
    export SAID="${BATS_TEST_TMPDIR}/editenv" MOCK_SETTINGS
    mkdir -p "${LAMBOOT_ETC}/kernel" "${LAMBOOT_ETC}/default" "$LAMBOOT_KERNEL_PLUGINS"
    printf '# layout=bls set by lamboot-install\nlayout=bls\n' > "${LAMBOOT_ETC}/kernel/install.conf"
    printf 'GRUB_DEFAULT=saved\nGRUB_ENABLE_BLSCFG=true\n' > "${LAMBOOT_ETC}/default/grub"
    : > "${LAMBOOT_KERNEL_PLUGINS}/95-set-boot-entry.install"
    # grub2-get-kernel-settings on Fedora 45.
    MOCK_SETTINGS=$'GRUB_DEFAULT_KERNEL_TYPE=kernel\nexport GRUB_DEFAULT_KERNEL_TYPE\nGRUB_DEFAULT_TO_DEBUG=false\nexport GRUB_DEFAULT_TO_DEBUG\nGRUB_UPDATE_DEFAULT_KERNEL=true\nexport GRUB_UPDATE_DEFAULT_KERNEL'
    mock_stdout_var grub2-get-kernel-settings MOCK_SETTINGS
    printf '#!/bin/sh\necho "$@" >> "$SAID"\n' > "${MOCK_BIN}/grub2-editenv"
    printf '#!/bin/sh\nexit 0\n' > "${MOCK_BIN}/lamboot-kernel-hook"
    chmod +x "${MOCK_BIN}"/{grub2-editenv,lamboot-kernel-hook}
    export KERNEL_INSTALL_LAYOUT=bls KERNEL_INSTALL_BOOT_ROOT=/boot KERNEL_INSTALL_ENTRY_TOKEN=a994
}

install_kernel() { sh "$PLUGIN" add "$1" /boot/a994/"$1" /lib/modules/"$1"/vmlinuz; }
unchanged() { [ ! -e "$SAID" ]; }

@test "flex: the new kernel is named for Fedora's own plugin" {
    install_kernel 7.3.11-300.fc45.x86_64
    [ "$(cat "$SAID")" = "- set tmp_saved_entry=a994-7.3.11-300.fc45.x86_64" ]
}

@test "flex: without that plugin the default is set directly" {
    rm "${LAMBOOT_KERNEL_PLUGINS}/95-set-boot-entry.install"
    install_kernel 5.14.0-611.el9.x86_64
    [ "$(cat "$SAID")" = "- set saved_entry=a994-5.14.0-611.el9.x86_64" ]
}

@test "sec: UPDATEDEFAULT=no is kept" {
    MOCK_SETTINGS=$'GRUB_DEFAULT_KERNEL_TYPE=kernel\nGRUB_DEFAULT_TO_DEBUG=false'
    install_kernel 7.3.11-300.fc45.x86_64
    unchanged
}

@test "sec: a layout LamBoot didn't set, or another one, is left to the system" {
    printf 'layout=bls\n' > "${LAMBOOT_ETC}/kernel/install.conf"
    install_kernel 7.3.11-300.fc45.x86_64
    unchanged
    printf '# layout=bls set by lamboot-install\nlayout=bls\n' > "${LAMBOOT_ETC}/kernel/install.conf"
    KERNEL_INSTALL_LAYOUT=other install_kernel 7.3.11-300.fc45.x86_64
    unchanged
}

@test "sec: debug and real-time kernels don't become the default" {
    install_kernel 7.3.11-300.fc45.x86_64+debug
    install_kernel 5.14.0-611.el9.x86_64+rt
    unchanged
}

@test "flex: where real-time kernels are the default type, only they are named" {
    MOCK_SETTINGS=$'GRUB_NON_STANDARD_KERNEL=true\nGRUB_DEFAULT_KERNEL_TYPE=rt\nGRUB_DEFAULT_TO_DEBUG=false\nGRUB_UPDATE_DEFAULT_KERNEL=true'
    install_kernel 5.14.0-611.el9.x86_64
    unchanged
    install_kernel 5.14.0-611.el9.x86_64+rt
    grep -q 'x86_64+rt$' "$SAID"
}

@test "flex: removing a kernel names nothing" {
    sh "$PLUGIN" remove 7.3.11-300.fc45.x86_64 /boot/a994/7.3.11-300.fc45.x86_64
    unchanged
}
