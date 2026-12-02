#!/usr/bin/env bats
#
# Dual contract for what --remove takes back beyond the manifest's files.
#
# flexibility: BootOrder goes back to the order recorded at install, read
#   against the firmware's entries as they are now; every entry labelled
#   LamBoot goes; the first-boot unit, its script and its state go; entries the
#   kernel hook wrote go; the layout=bls line the installer added goes; a
#   pending MOK import of LamBoot's certificate is withdrawn.
# security: BootOrder never names an entry that no longer exists and never
#   drops one created since the install; another vendor's entries and files are
#   never touched; an operator's own layout=bls and other people's pending MOK
#   keys stay; a debconf value that couldn't be restored isn't forgotten.

load helper

HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    OPT_KEEP_ENTRIES=0
    OPT_KEEP_LOGS=0
    IS_CHROOT=1
    ROOT="${BATS_TEST_TMPDIR}/root"
    OPT_ROOT="$ROOT"
    ESP="${ROOT}/boot/efi"
    mkdir -p "${ESP}/${BLS_DIR}" "${ROOT}/boot/${BLS_DIR}" "${ROOT}/etc/kernel"
    mock_stdout_var efibootmgr MOCK_EBM
}

ebm() {
    MOCK_EBM=$(printf '%b' "$1")
    export MOCK_EBM
}

# ===========================================================================
# BootOrder
# ===========================================================================

@test "flex: with nothing changed since install, the recorded order is restored as it was" {
    ebm 'BootCurrent: 0001\nBootOrder: 0001,0000,0002\nBoot0000* debian\nBoot0001* Windows Boot Manager\nBoot0002* UEFI PXE'
    lb bootorder_to_restore "0000,0001,0002"
    [ "$output" = "0000,0001,0002" ]
}

@test "sec: an entry deleted since install is left out of the restored order" {
    ebm 'BootOrder: 0000,0002\nBoot0000* debian\nBoot0002* UEFI PXE'
    lb bootorder_to_restore "0000,0001,0002"
    [ "$output" = "0000,0002" ]
}

@test "sec: an entry created since install keeps a place, after the recorded ones" {
    ebm 'BootOrder: 0005,0000,0001\nBoot0000* debian\nBoot0001* Windows Boot Manager\nBoot0005* Fedora'
    lb bootorder_to_restore "0001,0000"
    [ "$output" = "0001,0000,0005" ]
}

@test "flex: hex digits compare whatever their case" {
    ebm 'BootOrder: 000A,0000\nBoot0000* debian\nBoot000A* Fedora'
    lb bootorder_to_restore "000a,0000"
    [ "$output" = "000A,0000" ]
}

@test "sec: an inactive entry still counts as existing" {
    ebm 'BootOrder: 0000\nBoot0000* debian\nBoot0003  old disk'
    lb bootorder_to_restore "0003,0000"
    [ "$output" = "0003,0000" ]
}

@test "sec: when the firmware's entries can't be read, nothing is offered" {
    ebm ''
    lb bootorder_to_restore "0000,0001"
    [ -z "$output" ]
}

@test "flex: every entry labelled LamBoot is listed, active or not" {
    ebm "BootOrder: 0004,0000\nBoot0000* debian\nBoot0003  ${LAMBOOT_LABEL}\tHD(1,GPT)/File(\\\\EFI\\\\LamBoot\\\\shimx64.efi)\nBoot0004* ${LAMBOOT_LABEL}"
    lb find_lamboot_entries
    [ "$output" = "$(printf '0003\n0004')" ]
}

@test "sec: an entry whose path only mentions LamBoot isn't listed" {
    ebm 'BootOrder: 0000\nBoot0000* debian\tHD(1,GPT)/File(\\\\EFI\\\\LamBoot\\\\shimx64.efi)'
    lb find_lamboot_entries
    [ -z "$output" ]
}

# ===========================================================================
# debconf grub2/update_nvram
# ===========================================================================

@test "sec: a debconf value that couldn't be restored keeps its record" {
    cat > "${MOCK_BIN}/debconf-communicate" <<'EOF'
#!/usr/bin/env bash
read -r cmd q rest
case "$cmd" in
    GET) echo "0 false" ;;
    METAGET) echo "0 grub-efi-amd64" ;;
esac
EOF
    printf '#!/usr/bin/env bash\nexit 1\n' > "${MOCK_BIN}/debconf-set-selections"
    printf '#!/usr/bin/env bash\nshift\nexec "$@"\n' > "${MOCK_BIN}/chroot"
    chmod +x "${MOCK_BIN}/debconf-communicate" "${MOCK_BIN}/debconf-set-selections" "${MOCK_BIN}/chroot"
    mkdir -p "$(dirname "${ROOT}${GRUB_NVRAM_PRIOR}")"
    printf 'OWNER=grub-efi-amd64\nVALUE=true\n' > "${ROOT}${GRUB_NVRAM_PRIOR}"
    lbq restore_grub_update_nvram
    grep -qx 'VALUE=true' "${ROOT}${GRUB_NVRAM_PRIOR}"
}

# ===========================================================================
# Entries the kernel hook wrote
# ===========================================================================

@test "flex: the hook marks the entries it writes" {
    grep -qF "echo \"${HOOK_ENTRY_MARK}\"" "$HOOK"
}

@test "flex: hook-written entries go, on the ESP and on /boot" {
    printf '%s\ntitle Debian\n' "$HOOK_ENTRY_MARK" > "${ESP}/${BLS_DIR}/debian-6.12.conf"
    printf '%s\ntitle Debian\n' "$HOOK_ENTRY_MARK" > "${ROOT}/boot/${BLS_DIR}/debian-6.13.conf"
    lbq remove_hook_written_entries
    [ ! -e "${ESP}/${BLS_DIR}/debian-6.12.conf" ]
    [ ! -e "${ROOT}/boot/${BLS_DIR}/debian-6.13.conf" ]
}

@test "sec: an entry without the hook's first line stays" {
    printf 'title Fedora\n%s\n' "$HOOK_ENTRY_MARK" > "${ROOT}/boot/${BLS_DIR}/abc-6.17.conf"
    printf 'title Arch\n' > "${ESP}/${BLS_DIR}/arch.conf"
    lbq remove_hook_written_entries
    [ -f "${ROOT}/boot/${BLS_DIR}/abc-6.17.conf" ]
    [ -f "${ESP}/${BLS_DIR}/arch.conf" ]
}

@test "flex: --keep-entries keeps the hook's entries too" {
    printf '%s\ntitle Debian\n' "$HOOK_ENTRY_MARK" > "${ESP}/${BLS_DIR}/debian-6.12.conf"
    OPT_KEEP_ENTRIES=1
    lbq remove_hook_written_entries
    [ -f "${ESP}/${BLS_DIR}/debian-6.12.conf" ]
}

@test "sec: a dry run removes no entry" {
    printf '%s\ntitle Debian\n' "$HOOK_ENTRY_MARK" > "${ESP}/${BLS_DIR}/debian-6.12.conf"
    OPT_DRY_RUN=1
    lbq remove_hook_written_entries
    [ -f "${ESP}/${BLS_DIR}/debian-6.12.conf" ]
}

# ===========================================================================
# First-boot unit, script and state
# ===========================================================================

stage_first_boot_files() {
    mkdir -p "${ROOT}/etc/lamboot" "${ROOT}/var/lib/lamboot" "${ROOT}/var/log" \
        "${ROOT}${SYSTEMD_UNIT_DIR_BASE}" "${ROOT}/etc/systemd/system/multi-user.target.wants"
    : > "${ROOT}/etc/lamboot/first-boot-nvram.sh"
    : > "${ROOT}${SYSTEMD_UNIT_DIR_BASE}/lamboot-first-boot.service"
    ln -s "${SYSTEMD_UNIT_DIR_BASE}/lamboot-first-boot.service" \
        "${ROOT}/etc/systemd/system/multi-user.target.wants/lamboot-first-boot.service"
    : > "${ROOT}/var/lib/lamboot/first-boot-attempts"
    : > "${ROOT}/var/lib/lamboot/pending-mok.der"
    : > "${ROOT}/var/log/lamboot-first-boot.log"
}

@test "flex: the first-boot unit, its link, its script and its state all go" {
    stage_first_boot_files
    lbq remove_first_boot_artifacts
    [ ! -e "${ROOT}/etc/lamboot/first-boot-nvram.sh" ]
    [ ! -e "${ROOT}${SYSTEMD_UNIT_DIR_BASE}/lamboot-first-boot.service" ]
    [ ! -L "${ROOT}/etc/systemd/system/multi-user.target.wants/lamboot-first-boot.service" ]
    [ ! -d "${ROOT}/var/lib/lamboot" ]
    [ ! -d "${ROOT}/etc/lamboot" ]
    [ ! -e "${ROOT}/var/log/lamboot-first-boot.log" ]
}

@test "sec: a file LamBoot didn't put in /etc/lamboot keeps the directory" {
    stage_first_boot_files
    : > "${ROOT}/etc/lamboot/grub-update-nvram.prior"
    lbq remove_first_boot_artifacts
    [ -f "${ROOT}/etc/lamboot/grub-update-nvram.prior" ]
}

@test "flex: --keep-logs keeps the first-boot log" {
    stage_first_boot_files
    OPT_KEEP_LOGS=1
    lbq remove_first_boot_artifacts
    [ -f "${ROOT}/var/log/lamboot-first-boot.log" ]
}

@test "sec: a dry run leaves the first-boot files" {
    stage_first_boot_files
    OPT_DRY_RUN=1
    lbq remove_first_boot_artifacts
    [ -f "${ROOT}/etc/lamboot/first-boot-nvram.sh" ]
    [ -d "${ROOT}/var/lib/lamboot" ]
}

# ===========================================================================
# layout=bls
# ===========================================================================

@test "flex: the layout=bls line the installer added is taken back, and an emptied file goes" {
    NATIVE_ENTRY_MANAGER="systemd-kernel-install"
    KERNEL_INSTALL_LAYOUT_DETECTED="other"
    lbq normalize_kernel_install_layout
    grep -qx 'layout=bls' "${ROOT}/etc/kernel/install.conf"
    lbq restore_kernel_install_layout
    [ ! -e "${ROOT}/etc/kernel/install.conf" ]
}

@test "flex: the rest of install.conf survives" {
    printf 'initrd_generator=dracut\n%s\nlayout=bls\nuki_generator=ukify\n' "$LAYOUT_MARK" \
        > "${ROOT}/etc/kernel/install.conf"
    lbq restore_kernel_install_layout
    [ "$(cat "${ROOT}/etc/kernel/install.conf")" = "$(printf 'initrd_generator=dracut\nuki_generator=ukify')" ]
}

@test "sec: an operator's own layout=bls stays" {
    printf 'layout=bls\n' > "${ROOT}/etc/kernel/install.conf"
    lbq restore_kernel_install_layout
    grep -qx 'layout=bls' "${ROOT}/etc/kernel/install.conf"
}

@test "sec: a dry run leaves install.conf" {
    printf '%s\nlayout=bls\n' "$LAYOUT_MARK" > "${ROOT}/etc/kernel/install.conf"
    OPT_DRY_RUN=1
    lbq restore_kernel_install_layout
    grep -qx 'layout=bls' "${ROOT}/etc/kernel/install.conf"
}

# ===========================================================================
# Pending MOK import
# ===========================================================================

mock_mokutil() {
    cat > "${MOCK_BIN}/mokutil" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    --list-new) [ -n "${MOCK_MOK_NEW-}" ] && printf '%b\n' "$MOCK_MOK_NEW" ;;
    --revoke-import) : > "$MOCK_MOK_REVOKED" ;;
esac
exit 0
EOF
    chmod +x "${MOCK_BIN}/mokutil"
    MOCK_MOK_REVOKED="${BATS_TEST_TMPDIR}/revoked"
    export MOCK_MOK_REVOKED
    IS_CHROOT=0
}

@test "flex: a pending import that is only LamBoot's certificate is withdrawn" {
    mock_mokutil
    export MOCK_MOK_NEW='[key 1]\nSHA1 Fingerprint: aa\n        Subject: CN=LamBoot Release Signing'
    lbq revoke_pending_mok_import
    [ -e "$MOCK_MOK_REVOKED" ]
}

@test "sec: a pending import holding someone else's key too is left alone" {
    mock_mokutil
    export MOCK_MOK_NEW='[key 1]\n        Subject: CN=LamBoot Release Signing\n\n[key 2]\n        Subject: CN=DKMS module signing'
    lbq revoke_pending_mok_import
    [ ! -e "$MOCK_MOK_REVOKED" ]
}

@test "sec: a pending import without LamBoot's certificate is left alone" {
    mock_mokutil
    export MOCK_MOK_NEW='[key 1]\n        Subject: CN=DKMS module signing'
    lbq revoke_pending_mok_import
    [ ! -e "$MOCK_MOK_REVOKED" ]
}

@test "sec: in a chroot the live machine's MOK request isn't touched" {
    mock_mokutil
    IS_CHROOT=1
    export MOCK_MOK_NEW='[key 1]\n        Subject: CN=LamBoot Release Signing'
    lbq revoke_pending_mok_import
    [ ! -e "$MOCK_MOK_REVOKED" ]
}

@test "sec: a dry run withdraws nothing" {
    mock_mokutil
    OPT_DRY_RUN=1
    export MOCK_MOK_NEW='[key 1]\n        Subject: CN=LamBoot Release Signing'
    lbq revoke_pending_mok_import
    [ ! -e "$MOCK_MOK_REVOKED" ]
}

# ===========================================================================
# Files on the ESP that the manifest doesn't list
# ===========================================================================

stage_esp_side_files() {
    mkdir -p "${ESP}/${EFI_DIR}/reports"
    : > "${ESP}/${EFI_DIR}/policy.toml.new"
    : > "${ESP}/${EFI_DIR}/policy.toml.bak-watchdog-period"
    : > "${ESP}/${EFI_DIR}/policy.toml.bak-2026-05-25"
    : > "${ESP}/${EFI_DIR}/reports/trust.log"
    : > "${ESP}/loader/boot-trust.log"
}

@test "flex: the policy template, the watchdog backup and the trust log go" {
    stage_esp_side_files
    lbq remove_esp_side_files
    [ ! -e "${ESP}/${EFI_DIR}/policy.toml.new" ]
    [ ! -e "${ESP}/${EFI_DIR}/policy.toml.bak-watchdog-period" ]
    [ ! -e "${ESP}/loader/boot-trust.log" ]
    [ ! -e "${ESP}/${EFI_DIR}/reports/trust.log" ]
}

@test "sec: a backup the operator made by hand stays" {
    stage_esp_side_files
    lbq remove_esp_side_files
    [ -f "${ESP}/${EFI_DIR}/policy.toml.bak-2026-05-25" ]
}

@test "flex: --keep-logs keeps the trust log and still takes the installer's files" {
    stage_esp_side_files
    OPT_KEEP_LOGS=1
    lbq remove_esp_side_files
    [ -f "${ESP}/loader/boot-trust.log" ]
    [ -f "${ESP}/${EFI_DIR}/reports/trust.log" ]
    [ ! -e "${ESP}/${EFI_DIR}/policy.toml.new" ]
}

@test "sec: a dry run leaves every one of them" {
    stage_esp_side_files
    OPT_DRY_RUN=1
    lbq remove_esp_side_files
    [ -f "${ESP}/${EFI_DIR}/policy.toml.new" ]
    [ -f "${ESP}/loader/boot-trust.log" ]
}

# ---------------------------------------------------------------------------
# LamBoot's EFI variables
# ---------------------------------------------------------------------------

efivars_setup() {
    OPT_ROOT=""
    IS_CHROOT=0
    LAMBOOT_EFIVARS_DIR="${BATS_TEST_TMPDIR}/efivars"
    mkdir -p "$LAMBOOT_EFIVARS_DIR"
    G=4c414d42-4f4f-5400-0000-000000000001
    : > "${LAMBOOT_EFIVARS_DIR}/LamBootState-${G}"
    : > "${LAMBOOT_EFIVARS_DIR}/LamBootCrashCount-${G}"
    : > "${LAMBOOT_EFIVARS_DIR}/LamBootSuccessSeen-${G}"
    : > "${LAMBOOT_EFIVARS_DIR}/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"
    : > "${LAMBOOT_EFIVARS_DIR}/BootOrder-8be4df61-93ca-11d2-aa0d-00e098032b8c"
    : > "${LAMBOOT_EFIVARS_DIR}/LamBootState-00000000-0000-0000-0000-000000000000"
}

@test "flex: --remove deletes LamBoot's own EFI variables" {
    efivars_setup
    lbq remove_lamboot_efi_variables
    [ "$(ls "$LAMBOOT_EFIVARS_DIR" | grep -c "4c414d42")" -eq 0 ]
}

@test "sec: variables under any other GUID are left alone" {
    efivars_setup
    lbq remove_lamboot_efi_variables
    [ -e "${LAMBOOT_EFIVARS_DIR}/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f" ]
    [ -e "${LAMBOOT_EFIVARS_DIR}/BootOrder-8be4df61-93ca-11d2-aa0d-00e098032b8c" ]
    [ -e "${LAMBOOT_EFIVARS_DIR}/LamBootState-00000000-0000-0000-0000-000000000000" ]
}

@test "sec: a dry run and a --root removal delete no variable" {
    efivars_setup
    OPT_DRY_RUN=1
    lbq remove_lamboot_efi_variables
    [ "$(ls "$LAMBOOT_EFIVARS_DIR" | grep -c "4c414d42")" -eq 3 ]
    OPT_DRY_RUN=0
    OPT_ROOT="${BATS_TEST_TMPDIR}/root"
    lbq remove_lamboot_efi_variables
    [ "$(ls "$LAMBOOT_EFIVARS_DIR" | grep -c "4c414d42")" -eq 3 ]
}
