#!/usr/bin/env bats
#
# Dual contract for a system whose entries openSUSE's sdbootutil keeps.
#
# flexibility: an entry of the running snapshot covers its kernel, whatever
#   number it carries, and other tools' versions are read as before.
# security: LamBoot never adds a second entry there, never counts an older
#   snapshot as the running system, and takes back the entry older versions
#   added without touching sdbootutil's or one a person edited.

bats_require_minimum_version 1.5.0

load cli_helper

VER=6.1.0-test

setup() {
    cli_setup
    CONF_DIR="${ESP_PATH}/loader/entries"
    mkdir -p "$CONF_DIR"
    printf 'ID="opensuse-tumbleweed"\nPRETTY_NAME="openSUSE Tumbleweed"\n' > "${ROOT}/etc/os-release"
    printf 'c91ba99509a14dc78eadeba4afbfe208\n' > "${ROOT}/etc/machine-id"
    printf '#!/bin/sh\nexit 0\n' > "${MOCK_BIN}/sdbootutil"
    export MOCK_FSROOT="/@/.snapshots/1/snapshot"
    cat > "${MOCK_BIN}/findmnt" <<'EOF'
#!/usr/bin/env bash
case " $* " in *" FSROOT "*) printf '%s\n' "$MOCK_FSROOT"; exit 0 ;; esac
exec /usr/bin/findmnt "$@"
EOF
    chmod +x "${MOCK_BIN}/sdbootutil" "${MOCK_BIN}/findmnt"
}

# sdb_entry NUMBER [SEPARATOR] — an entry as sdbootutil writes it.
sdb_entry() {
    local key=snapper-opensuse-tumbleweed; [ "$1" = 1 ] && key=opensuse-tumbleweed
    mkdir -p "${ESP_PATH}/opensuse-tumbleweed/${VER}"
    : > "${ESP_PATH}/opensuse-tumbleweed/${VER}/linux-1"; : > "${ESP_PATH}/opensuse-tumbleweed/${VER}/initrd-1"
    printf 'title      openSUSE Tumbleweed\nversion    %s%s%s\nsort-key   %s\noptions    root=UUID=2c0574c2-088b-4e3d-85d0-123d6c54bc8e quiet rootflags=subvol=@/.snapshots/%s/snapshot\nlinux      /opensuse-tumbleweed/%s/linux-1\ninitrd     /opensuse-tumbleweed/%s/initrd-1\n' \
        "$1" "${2:-_}" "$VER" "$key" "$1" "$VER" "$VER" > "${CONF_DIR}/opensuse-tumbleweed-${VER}-$1.conf"
}

# sdb_uki_entry COMMIT NUMBER — its entry for a UKI, made with "bootctl link".
sdb_uki_entry() {
    mkdir -p "${ESP_PATH}/opensuse-tumbleweed"
    : > "${ESP_PATH}/opensuse-tumbleweed/${VER}-c0d66eceb039fd92.efi"
    printf 'title openSUSE Tumbleweed 20261226\nuki /opensuse-tumbleweed/%s-c0d66eceb039fd92.efi\nversion %s.%s.%s\nsort-key opensuse-tumbleweed\nmachine-id c91ba99509a14dc78eadeba4afbfe208\nextra /opensuse-tumbleweed/cmdline-9dda38fa8868c0cf.addon.efi\n' \
        "$VER" "$1" "$2" "$VER" > "${CONF_DIR}/opensuse-tumbleweed-commit_$1.$2.${VER}.conf"
}

# The entry 0.17.1 added beside them.
our_old_entry() {
    printf 'title      openSUSE Tumbleweed (%s)\nversion    %s\nmachine-id c91ba99509a14dc78eadeba4afbfe208\nsort-key   opensuse-tumbleweed\nlinux      /boot/vmlinuz-%s\ninitrd     /boot/initrd.img-%s\noptions    root=/dev/sda2 quiet\n' \
        "$VER" "$VER" "$VER" "$VER" > "${CONF_DIR}/opensuse-tumbleweed-${VER}.conf"
}

@test "sec: no entry is added beside sdbootutil's for the running snapshot" {
    sdb_entry 1; sdb_entry 2
    cli
    [ "$(ls "$CONF_DIR" | wc -l)" -eq 2 ]
    [[ "$output" != *"NO boot entry"* ]]
}

@test "flex: its UKI entry of the running snapshot covers the kernel" {
    sdb_uki_entry 21 1; sdb_uki_entry 20 2
    cli
    [ "$(ls "$CONF_DIR" | wc -l)" -eq 2 ]
    [[ "$output" != *"NO boot entry"* ]]
}

@test "sec: another tool's UKI entry with a plain version isn't taken for a snapshot's" {
    load_installer
    printf 'title Arch\nuki /EFI/Linux/arch.efi\nversion 7.3.10.1-arch\n' > "${CONF_DIR}/arch.conf"
    ! snapshot_entry_version "${CONF_DIR}/arch.conf"
    [ "$(entry_covers "${CONF_DIR}/arch.conf")" = 7.3.10.1-arch ]
}

@test "flex: the older 1@version spelling covers the kernel too" {
    sdb_entry 1 @
    cli
    [ "$(ls "$CONF_DIR" | wc -l)" -eq 1 ]
}

@test "sec: only older snapshots have entries, so it says so and still adds none" {
    sdb_entry 2; sdb_entry 3
    cli
    [ "$(ls "$CONF_DIR" | wc -l)" -eq 2 ]
    [[ "$output" == *"sdbootutil add-all-kernels"* ]]
    [ "$status" -eq 2 ]
}

@test "flex: a system that isn't in a snapshot counts what it can't tell apart" {
    export MOCK_FSROOT="/"
    sdb_entry 4
    cli
    [ "$(ls "$CONF_DIR" | wc -l)" -eq 1 ]
}

@test "flex: --update takes back the entry 0.17.1 added and keeps a copy" {
    sdb_entry 1
    cli
    our_old_entry
    cli --update
    [ ! -e "${CONF_DIR}/opensuse-tumbleweed-${VER}.conf" ]
    [ -f "${CONF_DIR}/opensuse-tumbleweed-${VER}-1.conf" ]
    [ -n "$(ls "${ESP_PATH}/EFI/LamBoot/entry-backup")" ]
}

@test "sec: --update leaves an entry that isn't LamBoot's" {
    sdb_entry 1
    printf 'title Mine\nversion %s\nlinux /boot/vmlinuz-%s\ninitrd /boot/initrd.img-%s\noptions root=UUID=abc rw\n' "$VER" "$VER" "$VER" > "${CONF_DIR}/opensuse-tumbleweed-${VER}.conf"
    cli --update
    [ -f "${CONF_DIR}/opensuse-tumbleweed-${VER}.conf" ]
}

# After the first kernel update, openSUSE has no kernel in /boot any more.
only_in_modules() {
    rm "${ROOT}"/boot/vmlinuz-*
    ln -sf "vmlinuz-${VER}" "${ROOT}/boot/vmlinuz"
    mkdir -p "${ROOT}/usr/lib/modules/${VER}" "${ROOT}/etc/sysconfig"
    : > "${ROOT}/usr/lib/modules/${VER}/vmlinuz"
    echo 'LOADER_TYPE="systemd-boot"' > "${ROOT}/etc/sysconfig/bootloader"
}

@test "flex: kernels that are only in /usr/lib/modules and on the ESP are found, without a warning" {
    sdb_entry 1; sdb_entry 2
    only_in_modules
    cli
    [[ "$output" != *"No kernels found"* ]]
    [[ "$output" == *"all 1 kernel(s) found have an entry"* ]]
    [[ "$output" == *"Future kernels covered (sdbootutil)"* ]]
    [ "$(ls "$CONF_DIR" | wc -l)" -eq 2 ]
}

@test "sec: such a kernel without an entry for the running snapshot is named" {
    sdb_entry 2
    only_in_modules
    cli
    [[ "$output" == *"NO boot entry: ${VER}"* ]]
}

@test "sec: no kernel in /boot and nobody who keeps entries is still a warning" {
    only_in_modules
    cli
    [[ "$output" == *"No kernels found in /boot"* ]]
}

@test "flex: without sdbootutil's entries a kernel still gets one from LamBoot" {
    cli
    [ -f "${CONF_DIR}/opensuse-tumbleweed-${VER}.conf" ]
}

@test "sec: a version that starts with a number but names no snapshot is read whole" {
    load_installer
    set +u
    printf 'version 6_1.0\noptions root=UUID=abc rootflags=subvol=@\n' > "${BATS_TEST_TMPDIR}/a.conf"
    ! snapshot_entry_version "${BATS_TEST_TMPDIR}/a.conf"
    printf 'version 6_1.0\noptions root=UUID=abc rootflags=subvol=@/.snapshots/7/snapshot\n' > "${BATS_TEST_TMPDIR}/b.conf"
    ! snapshot_entry_version "${BATS_TEST_TMPDIR}/b.conf"
}

# The kernel hook on such a system: $1 is the version it's called for.
hook_add() {
    (
        # shellcheck disable=SC1091
        source "${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"
        set +u +o pipefail
        find_esp() { ESP="$ESP_PATH"; }
        resolve_bls_dir() { BLS_DIR="$CONF_DIR"; }
        do_add "$1"
    )
}

@test "sec: the kernel hook writes no entry where sdbootutil keeps them" {
    sdb_entry 1
    run hook_add 6.2.0-test
    [ "$status" -eq 0 ]
    [[ "$output" == *"sdbootutil keeps the entries here"* ]]
    [ "$(ls "$CONF_DIR" | wc -l)" -eq 1 ]
}

@test "flex: the kernel hook goes on where sdbootutil has written nothing" {
    printf 'version 6.1.0-test\noptions root=UUID=abc rootflags=subvol=@\n' > "${CONF_DIR}/a.conf"
    run hook_add 6.2.0-test
    [[ "$output" != *"sdbootutil keeps the entries here"* ]]
}
