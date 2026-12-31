#!/usr/bin/env bats
#
# Systems whose /usr comes from an image: Fedora Atomic and bootc (ostree), openSUSE MicroOS.
#
# flexibility: what LamBoot adds goes to /etc there, and ostree's own entries are enough.
# security: a normal system and a target root keep /usr.

load helper

setup() {
    setup_mock_path
    load_installer
    OPT_ROOT=""
    OPTS=rw,relatime
    findmnt() { echo "$OPTS"; }
    ostree_booted() { [ -n "${OSTREE:-}" ]; }
}

@test "flex: with /usr read-only, units and plugins go to /etc" {
    OPTS=ro,relatime,seclabel
    resolve_target_paths
    [ "$SYSTEMD_UNIT_DIR" = /etc/systemd/system ]
    [ "$SYSTEMD_UNIT_DIR_BASE" = /etc/systemd/system ]
    [ "$KERNEL_INSTALL_DIR" = /etc/kernel/install.d ]
}

@test "flex: on ostree they go to /etc even while /usr is unlocked" {
    OSTREE=1
    resolve_target_paths
    [ "$SYSTEMD_UNIT_DIR" = /etc/systemd/system ]
}

@test "sec: a normal system and a target root keep /usr" {
    resolve_target_paths
    [ "$SYSTEMD_UNIT_DIR" = /usr/lib/systemd/system ]
    OPT_ROOT="${BATS_TEST_TMPDIR}/target" OPTS=ro
    mkdir -p "$OPT_ROOT"
    resolve_target_paths
    [ "$SYSTEMD_UNIT_DIR" = "${OPT_ROOT}/usr/lib/systemd/system" ]
}

@test "flex: ostree keeps the entries, so there's no plugin and later kernels are covered" {
    OSTREE=1
    KERNEL_INSTALL_DIR="${BATS_TEST_TMPDIR}/install.d"
    mkdir -p "$KERNEL_INSTALL_DIR"
    install_kernel_install_plugin
    [ -z "$(ls "$KERNEL_INSTALL_DIR")" ]
    detect_boot_entry_manager
    kernel_event_coverage
    [ "$KERNEL_EVENT" = ostree ]
}
