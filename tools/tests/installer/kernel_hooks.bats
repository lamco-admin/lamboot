#!/usr/bin/env bats
#
# Dual contract for the kernel-event hooks lamboot-install puts on a host.
#
# flexibility: under --root the Debian kernel hooks and lamboot-kernel-hook go
#   into the target tree, and --remove takes them back out, along with the
#   Proxmox trigger, marker and observability units.
# security: removal takes only LamBoot's own files (the distro's other kernel
#   hooks stay), a dry run removes nothing, and under --root the host's
#   systemd is never asked to disable anything.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    ROOT="${BATS_TEST_TMPDIR}/root"
    OPT_ROOT="$ROOT"
    KERNEL_INSTALL_DIR="${ROOT}/usr/lib/kernel/install.d"
    SRC_DIR="${BATS_TEST_TMPDIR}/dist"
    mkdir -p "${SRC_DIR}/kernel-hooks" "${ROOT}/etc/kernel/postinst.d" "${ROOT}/etc/kernel/postrm.d"
    printf '#!/bin/sh\necho postinst\n' > "${SRC_DIR}/kernel-hooks/zz-lamboot-postinst"
    printf '#!/bin/sh\necho postrm\n' > "${SRC_DIR}/kernel-hooks/zz-lamboot-postrm"
    printf '#!/bin/sh\necho hook\n' > "${SRC_DIR}/lamboot-kernel-hook"
    # Records every systemctl call, so a test can check the host's was never used.
    SYSTEMCTL_LOG="${BATS_TEST_TMPDIR}/systemctl.log"
    export SYSTEMCTL_LOG
    cat > "${MOCK_BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$SYSTEMCTL_LOG"
EOF
    chmod +x "${MOCK_BIN}/systemctl"
}

@test "flex: under --root the Debian hooks and lamboot-kernel-hook go into the root" {
    lbq install_kernel_hook_tool
    lbq install_debian_kernel_hooks
    [ -x "${ROOT}/usr/local/bin/lamboot-kernel-hook" ]
    [ -x "${ROOT}/etc/kernel/postinst.d/zz-lamboot" ]
    [ -x "${ROOT}/etc/kernel/postrm.d/zz-lamboot" ]
    grep -q postinst "${ROOT}/etc/kernel/postinst.d/zz-lamboot"
}

@test "flex: a root without postinst.d gets neither the hooks nor the tool" {
    rm -rf "${ROOT}/etc/kernel"
    lbq install_kernel_hook_tool
    lbq install_debian_kernel_hooks
    [ ! -e "${ROOT}/usr/local/bin/lamboot-kernel-hook" ]
    [ ! -e "${ROOT}/etc/kernel/postinst.d/zz-lamboot" ]
}

# What install_kernel_hook_tool and install_debian_kernel_hooks leave in a root.
lay_out_kernel_hooks() {
    mkdir -p "${ROOT}/usr/local/bin"
    printf '#!/bin/sh\n' > "${ROOT}/usr/local/bin/lamboot-kernel-hook"
    printf '#!/bin/sh\n' > "${ROOT}/etc/kernel/postinst.d/zz-lamboot"
    printf '#!/bin/sh\n' > "${ROOT}/etc/kernel/postrm.d/zz-lamboot"
}

@test "flex: --remove takes out the Debian hooks and lamboot-kernel-hook" {
    lay_out_kernel_hooks
    lbq remove_kernel_hooks
    [ ! -e "${ROOT}/usr/local/bin/lamboot-kernel-hook" ]
    [ ! -e "${ROOT}/etc/kernel/postinst.d/zz-lamboot" ]
    [ ! -e "${ROOT}/etc/kernel/postrm.d/zz-lamboot" ]
}

@test "sec: removal leaves the distro's other kernel hooks alone" {
    lay_out_kernel_hooks
    printf '#!/bin/sh\n' > "${ROOT}/etc/kernel/postinst.d/zz-update-grub"
    printf '#!/bin/sh\n' > "${ROOT}/etc/kernel/postinst.d/initramfs-tools"
    lbq remove_kernel_hooks
    [ -f "${ROOT}/etc/kernel/postinst.d/zz-update-grub" ]
    [ -f "${ROOT}/etc/kernel/postinst.d/initramfs-tools" ]
}

@test "sec: --remove --dry-run removes no hook" {
    lay_out_kernel_hooks
    OPT_DRY_RUN=1
    lbq remove_kernel_hooks
    [ -f "${ROOT}/usr/local/bin/lamboot-kernel-hook" ]
    [ -f "${ROOT}/etc/kernel/postinst.d/zz-lamboot" ]
    [ -f "${ROOT}/etc/kernel/postrm.d/zz-lamboot" ]
}

# Lay out what proxmox_install_marker, proxmox_install_observability and
# proxmox_enable_units leave in a root.
lay_out_proxmox_install() {
    local f
    for f in /etc/systemd/system/timers.target.wants/lamboot-host-sampler.timer \
             /etc/systemd/system/multi-user.target.wants/lamboot-bls-amend.service \
             /usr/lib/systemd/system/lamboot-host-sampler.timer \
             /usr/lib/systemd/system/lamboot-host-sampler.service \
             /usr/lib/systemd/system/lamboot-bls-amend.service \
             /usr/bin/lamboot-host-sampler \
             /etc/kernel/postinst.d/zzzz-lamboot-proxmox \
             /etc/lamboot/proxmox-host.conf; do
        mkdir -p "$(dirname "${ROOT}${f}")"
        : > "${ROOT}${f}"
    done
    # The enable links point at the absolute unit path, which doesn't exist on
    # the host running the test: Removal must not need to follow them.
    rm -f "${ROOT}/etc/systemd/system/timers.target.wants/lamboot-host-sampler.timer"
    ln -s /usr/lib/systemd/system/lamboot-host-sampler.timer \
        "${ROOT}/etc/systemd/system/timers.target.wants/lamboot-host-sampler.timer"
}

@test "flex: Proxmox removal takes out the trigger, marker, units and sampler" {
    lay_out_proxmox_install
    lbq proxmox_remove_observability
    [ ! -e "${ROOT}/etc/kernel/postinst.d/zzzz-lamboot-proxmox" ]
    [ ! -e "${ROOT}/etc/lamboot/proxmox-host.conf" ]
    [ ! -e "${ROOT}/usr/lib/systemd/system/lamboot-bls-amend.service" ]
    [ ! -e "${ROOT}/usr/lib/systemd/system/lamboot-host-sampler.service" ]
    [ ! -e "${ROOT}/usr/lib/systemd/system/lamboot-host-sampler.timer" ]
    [ ! -e "${ROOT}/usr/bin/lamboot-host-sampler" ]
    [ ! -L "${ROOT}/etc/systemd/system/timers.target.wants/lamboot-host-sampler.timer" ]
    [ ! -e "${ROOT}/etc/systemd/system/multi-user.target.wants/lamboot-bls-amend.service" ]
}

@test "sec: Proxmox removal under --root never calls the host's systemctl" {
    lay_out_proxmox_install
    lbq proxmox_remove_observability
    [ ! -s "$SYSTEMCTL_LOG" ]
}

@test "sec: Proxmox removal leaves proxmox-boot-tool's hook and other /etc/lamboot files" {
    lay_out_proxmox_install
    printf '#!/bin/sh\n' > "${ROOT}/etc/kernel/postinst.d/zz-proxmox-boot"
    printf 'x\n' > "${ROOT}/etc/lamboot/lamboot.toml"
    lbq proxmox_remove_observability
    [ -f "${ROOT}/etc/kernel/postinst.d/zz-proxmox-boot" ]
    [ -f "${ROOT}/etc/lamboot/lamboot.toml" ]
}

@test "sec: Proxmox removal --dry-run removes nothing" {
    lay_out_proxmox_install
    OPT_DRY_RUN=1
    lbq proxmox_remove_observability
    [ -e "${ROOT}/etc/kernel/postinst.d/zzzz-lamboot-proxmox" ]
    [ -e "${ROOT}/etc/lamboot/proxmox-host.conf" ]
    [ -e "${ROOT}/usr/bin/lamboot-host-sampler" ]
}
