# Harness for driving lamboot-install's real main() from a bats test.
#
# The installer refuses to run unless EUID is 0, and bash won't let a test
# fake EUID. main() has no such check, so the harness sources the script and
# calls main() the way the executed script would, against a fake target root
# (--root), a fake distribution tree (LAMBOOT_DIST) and mock commands. Nothing
# here needs root, a real ESP or real efivars.
#
# What stays out of reach: efibootmgr and mokutil are mocks, so what they would
# do to the firmware is checked through the arguments the installer passes them.

load helper

# cli_setup — a fake target root with one kernel, a fake distribution and the
# mocks. Call from setup().
cli_setup() {
    setup_mock_path
    ROOT="${BATS_TEST_TMPDIR}/root"
    ESP_PATH="${ROOT}/boot/efi"
    DIST="${BATS_TEST_TMPDIR}/dist"
    EBM_LOG="${BATS_TEST_TMPDIR}/efibootmgr.log"
    mkdir -p "${ESP_PATH}/EFI" "${ROOT}/boot" "${ROOT}/etc/kernel" "${ROOT}/usr/lib/systemd/system"
    : > "$EBM_LOG"
    export LAMBOOT_DIST="$DIST" EBM_LOG
    export MOCK_UNAME=x86_64
    mock_stdout_var uname MOCK_UNAME

    cat > "${MOCK_BIN}/efibootmgr" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$EBM_LOG"
exit 0
EOF
    chmod +x "${MOCK_BIN}/efibootmgr"

    make_dist
    printf 'ID=debian\nPRETTY_NAME="Debian GNU/Linux"\n' > "${ROOT}/etc/os-release"
    printf 'root=/dev/vda2 ro quiet\n' > "${ROOT}/etc/kernel-cmdline"
    # A plain directory: Its fstab is all that can name its root.
    printf 'UUID=5f1d7c1a-0000-4000-8000-0000000000aa / ext4 defaults 0 1\n' > "${ROOT}/etc/fstab"
    add_kernel 6.1.0-test
}

# The distribution layout of the -bin tarball, with the repository's own hooks,
# units and tools and stub loaders in place of the built ones. A loader has to
# be big enough to pass validate_efi_binary; the signed one ends in a different
# byte so a test can tell which of the two reached the ESP.
make_dist() {
    local repo="${BATS_TEST_DIRNAME}/../../.."
    local d="${DIST}/EFI/LamBoot"
    mkdir -p "$d" "${DIST}/systemd"
    pe_stub "${d}/lambootx64.efi" U
    pe_stub "${d}/lambootx64-signed.efi" S
    cp "${repo}"/systemd/*.service "${repo}"/systemd/*.timer "${DIST}/systemd/"
    cp -r "${repo}/kernel-hooks" "${repo}/kernel-install" "${repo}/pacman-hooks" \
        "${repo}/apt-hooks" "$DIST/"
    cp "${repo}"/tools/lamboot-{kernel-hook,trust-rotate,bootorder-guard,host-sampler} "$DIST/"
}

pe_stub() {
    { printf 'MZ'; head -c 40000 /dev/zero | tr '\0' 'x'; printf '%s' "$2"; } > "$1"
}

add_kernel() {
    : > "${ROOT}/boot/vmlinuz-$1"
    : > "${ROOT}/boot/initrd.img-$1"
}

# cli ARG... — main ARG... against the fake root. The ESP is passed explicitly
# and so is --root, because every test of an installed layout needs both; a test
# of how either flag is read uses cli_bare. Secure Boot is off unless the test
# sets LB_TEST_SB=1, so the host's own firmware state never decides the result.
cli() {
    cli_bare --root "$ROOT" --esp "$ESP_PATH" --no-prompt "$@"
}

# CLI_RUN, when set, is a bats run flag: '!' for a run that must fail, or an
# exact status such as -127 (bash exits 127 on a missing ${2:?} argument).
cli_bare() {
    # shellcheck disable=SC2016 # The script is for the child shell to expand.
    run ${CLI_RUN:+"$CLI_RUN"} bash -c '
        source "$1"; shift
        detect_secure_boot() { SECURE_BOOT="${LB_TEST_SB:-0}"; }
        main "$@"' _ "$LAMBOOT_INSTALL" "$@"
}

installed_loader() { printf '%s' "${ESP_PATH}/EFI/LamBoot/lambootx64.efi"; }
fallback_loader()  { printf '%s' "${ESP_PATH}/EFI/BOOT/BOOTX64.EFI"; }

# The last byte of a loader stub: U (unsigned) or S (signed).
loader_kind() { tail -c 1 "$1"; }

# Every file under the fake root, relative, sorted. A dry run must leave this
# exactly as it was. The installer's own lock file, and the directories made
# for it, are left out: Any run that writes takes the lock first, so a refusal
# made after that leaves the lock behind and nothing else.
tree_listing() {
    (cd "$ROOT" && find . | sort) \
        | grep -vxE '\./run|\./run/lock|\./run/lock/lamboot-install\.lock|\./var/lock/lamboot-install\.lock'
}

# A Proxmox VE root: the signals is_proxmox_host reads, GRUB's custom-entry file
# and defaults, and findmnt/blkid doubles that give the ESP a device and a UUID.
pve_root() {
    mkdir -p "${ROOT}/etc/pve" "${ROOT}/etc/grub.d" "${ROOT}/etc/default" "${ROOT}/boot/grub"
    printf '#!/bin/sh\n' > "${ROOT}/etc/grub.d/40_custom"
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\nGRUB_CMDLINE_LINUX=""\n' > "${ROOT}/etc/default/grub"
    printf '#!/bin/sh\necho /dev/vda1\n' > "${MOCK_BIN}/findmnt"
    printf '#!/bin/sh\necho ABCD-1234\n' > "${MOCK_BIN}/blkid"
    chmod +x "${MOCK_BIN}/findmnt" "${MOCK_BIN}/blkid"
}

# A lamboot-kernel-hook that records how it was called. --refresh and
# --repair-bls delegate all entry writing to it, so the arguments and the
# LAMBOOT_BLS_FORCE it's given are what those two flags control.
mock_kernel_hook() {
    HOOK_LOG="${BATS_TEST_TMPDIR}/kernel-hook.log"
    : > "$HOOK_LOG"
    export HOOK_LOG
    cat > "${MOCK_BIN}/lamboot-kernel-hook" <<'EOF'
#!/usr/bin/env bash
printf 'force=%s %s\n' "${LAMBOOT_BLS_FORCE:-unset}" "$*" >> "$HOOK_LOG"
EOF
    chmod +x "${MOCK_BIN}/lamboot-kernel-hook"
}
