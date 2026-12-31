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
    --list-enrolled) [ -n "${MOCK_MOK_ENROLLED-}" ] && printf '%b\n' "$MOCK_MOK_ENROLLED" ;;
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
# LamBoot's certificate once its files are gone
# ===========================================================================

# A certificate of a distribution or an owner, which only its fingerprint names.
stage_other_cert() {
    mkdir -p "${ESP}/${EFI_DIR}"
    printf 'not the release certificate' > "${ESP}/${EFI_DIR}/db.der"
    CERT_SUM=$(sha1sum < "${ESP}/${EFI_DIR}/db.der" | cut -c1-40 | sed 's/../&:/g; s/:$//')
    export TMPDIR="${BATS_TEST_TMPDIR}"
}

kept_cert() { find "${BATS_TEST_TMPDIR}" -path '*lamboot-cert.*' -name db.der; }

@test "flex: --remove says that LamBoot's key stays enrolled, and its command has the file" {
    mock_mokutil
    stage_other_cert
    export MOCK_MOK_ENROLLED="[key 1]\nSHA1 Fingerprint: ${CERT_SUM}\n        Subject: CN=Some distribution"
    keep_cert_for_removal
    rm "${ESP}/${EFI_DIR}/db.der"
    lb say_key_stays_enrolled
    [[ "$output" == *"mokutil --delete $(kept_cert)"* ]]
    [ "$(cat "$(kept_cert)")" = "not the release certificate" ]
}

@test "flex: nothing is said and no copy stays where the key isn't enrolled" {
    mock_mokutil
    stage_other_cert
    export MOCK_MOK_ENROLLED='[key 1]\n        Subject: CN=DKMS module signing'
    keep_cert_for_removal
    [ -n "$(kept_cert)" ]
    lb say_key_stays_enrolled
    [ -z "$output" ]
    [ -z "$(find "${BATS_TEST_TMPDIR}" -name 'lamboot-cert.*')" ]
}

@test "flex: an enrolled release key is mentioned without a certificate on the ESP" {
    mock_mokutil
    export MOCK_MOK_ENROLLED='[key 1]\n        Subject: CN=LamBoot Release Signing'
    keep_cert_for_removal
    lb say_key_stays_enrolled
    [[ "$output" == *"mokutil --export"* ]]
}

@test "flex: a pending import of a distribution's key is withdrawn after its file is gone" {
    mock_mokutil
    stage_other_cert
    export MOCK_MOK_NEW="[key 1]\nSHA1 Fingerprint: ${CERT_SUM}\n        Subject: CN=Some distribution"
    keep_cert_for_removal
    rm "${ESP}/${EFI_DIR}/db.der"
    lbq revoke_pending_mok_import
    [ -e "$MOCK_MOK_REVOKED" ]
}

@test "sec: a dry run and a chroot keep no copy of the certificate" {
    mock_mokutil
    stage_other_cert
    OPT_DRY_RUN=1
    keep_cert_for_removal
    OPT_DRY_RUN=0
    IS_CHROOT=1
    keep_cert_for_removal
    [ -z "$(kept_cert)" ]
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

@test "flex: a volatile variable the firmware won't delete is no warning, a stored one is" {
    efivars_setup
    printf '\006\000\000\000x' > "${LAMBOOT_EFIVARS_DIR}/LamBootTelemetry-${G}"
    printf '\007\000\000\000x' > "${LAMBOOT_EFIVARS_DIR}/LamBootState-${G}"
    local out
    out="$(rm() { return 1; }; remove_lamboot_efi_variables 2>&1)"
    [[ "$out" == *"Couldn't delete EFI variable LamBootState-"* ]]
    [[ "$out" != *"Couldn't delete EFI variable LamBootTelemetry-"* ]]
}

# ===========================================================================
# The loader that starts the machine after --remove
# ===========================================================================

# grub_first [TRUST]: Boot0000 is a GRUB on this ESP; db's verdict is TRUST.
grub_first() {
    SECURE_BOOT=1
    mkdir -p "${ESP}/EFI/GRUB"
    printf 'shim_lock\ngrub_efi_init\n' > "${ESP}/EFI/GRUB/grubx64.efi"
    ebm 'BootOrder: 0000\nBoot0000* GRUB\tHD(1,GPT,26ee4f6c-be7b-4356-8a62-a1e2c9e3eebd,0x800,0x100000)/\\EFI\\GRUB\\grubx64.efi'
    mounted_source() { echo /dev/sda1; }
    lsblk() { echo 26ee4f6c-be7b-4356-8a62-a1e2c9e3eebd; }
    TRUST=${1:-0}
    shim_db_trust() { return "$TRUST"; }
}

@test "flex: with Secure Boot on, a GRUB without shim that starts next is named" {
    grub_first
    out=$(warn_if_restored_loader_is_refused 0000 2>&1)
    [[ "$out" == *"GRUB without shim"* && "$out" == *"Turn Secure Boot off"* ]]
    # grub-install on Arch can leave an entry that is only the path.
    ebm 'BootOrder: 0000\nBoot0000* file grubx64.efi\t\\EFI\\GRUB\\grubx64.efi'
    out=$(warn_if_restored_loader_is_refused 0000 2>&1)
    [[ "$out" == *"GRUB without shim"* ]]
}

@test "flex: a loader the firmware doesn't trust is named" {
    grub_first 1
    out=$(warn_if_restored_loader_is_refused 0000 2>&1)
    [[ "$out" == *"\EFI\GRUB\grubx64.efi"* && "$out" == *"doesn't trust"* ]]
}

@test "sec: no word with Secure Boot off, for a shim, or for a loader on another disk" {
    grub_first
    SECURE_BOOT=0
    [ -z "$(warn_if_restored_loader_is_refused 0000 2>&1)" ]
    SECURE_BOOT=1
    printf 'shim,4,UEFI shim\nMokManager\n' > "${ESP}/EFI/GRUB/grubx64.efi"
    [ -z "$(warn_if_restored_loader_is_refused 0000 2>&1)" ]
    grub_first
    lsblk() { echo 00000000-be7b-4356-8a62-a1e2c9e3eebd; }
    [ -z "$(warn_if_restored_loader_is_refused 0000 2>&1)" ]
}

@test "flex: an entry's loader is read in both of efibootmgr's spellings" {
    ebm 'Boot0001* a\tHD(1,GPT,x)/File(\\EFI\\A\\a.efi)\nBoot0002* b\tHD(1,GPT,x)/\\EFI\\B\\b.EFI57494e\nBoot0003* c\tPciRoot(0x0)/Pci(0x1,0x0)'
    [ "$(efi_entry_loader 0001)" = '\EFI\A\a.efi' ]
    [ "$(efi_entry_loader 0002)" = '\EFI\B\b.EFI' ]
    [ -z "$(efi_entry_loader 0003)" ]
}

# ===========================================================================
# The random seed
# ===========================================================================

@test "flex: --remove takes the random seed when nothing else on the ESP uses it" {
    printf seed > "${ESP}/loader/random-seed"
    lbq remove_random_seed
    [ ! -e "${ESP}/loader/random-seed" ]
}

@test "sec: the random seed stays for systemd-boot and for a UKI" {
    printf seed > "${ESP}/loader/random-seed"
    mkdir -p "${ESP}/EFI/systemd"
    lbq remove_random_seed
    [ -e "${ESP}/loader/random-seed" ]
    rmdir "${ESP}/EFI/systemd"
    mkdir -p "${ESP}/EFI/Linux"
    : > "${ESP}/EFI/Linux/a.efi"
    lbq remove_random_seed
    [ -e "${ESP}/loader/random-seed" ]
}

# ===========================================================================
# Whether anything can still start Linux
# ===========================================================================

loader_file() {
    mkdir -p "${ESP}/$(dirname "$1")"
    printf '%s\n' "$2" > "${ESP}/$1"
}

@test "flex: a boot loader left on the ESP can start the system" {
    loader_file EFI/debian/grubx64.efi 'GRUB version 2.12'
    lb another_linux_loader_remains
    [ "$status" -eq 0 ]
}

@test "flex: a loader LamBoot doesn't know counts, so nobody is warned for nothing" {
    loader_file EFI/BOOT/BOOTX64.EFI 'Limine 9'
    lb another_linux_loader_remains
    [ "$status" -eq 0 ]
}

@test "sec: Windows, shim alone, MokManager, a UKI and LamBoot's own copies don't start this system" {
    loader_file EFI/Microsoft/Boot/bootmgfw.efi 'Windows Boot Manager'
    loader_file EFI/arch/shimx64.efi 'MokManager'
    loader_file EFI/arch/mmx64.efi 'something'
    loader_file EFI/Linux/arch-linux.efi 'systemd-stub'
    loader_file EFI/LamBoot/lambootx64.efi 'LamBoot'
    loader_file EFI/BOOT/BOOTX64.EFI 'LamBoot'
    lb another_linux_loader_remains
    [ "$status" -ne 0 ]
}

@test "sec: an empty ESP and no firmware entry for a loader is no way to start" {
    IS_CHROOT=0
    ebm 'BootOrder: 0000,0001\nBoot0000* UiApp\tFvVol(7cb8bdc9)/FvFile(462caa21)\nBoot0001* UEFI QEMU HARDDISK\tPciRoot(0x0)/SCSI(0,0)'
    lb another_linux_loader_remains
    [ "$status" -ne 0 ]
}

@test "flex: a firmware entry for a UKI or a kernel on this ESP starts the system" {
    IS_CHROOT=0
    loader_file EFI/Linux/arch-linux.efi 'systemd-stub'
    ebm 'BootOrder: 0003\nBoot0003* Arch\tFile(\\\\EFI\\\\Linux\\\\arch-linux.efi)'
    lb another_linux_loader_remains
    [ "$status" -eq 0 ]
    ebm 'BootOrder: 0004\nBoot0004* Arch\tHD(1,GPT,000bc7be-4368-4290-8854-b363da30e2d6,0x800,0x200000)/\\\\vmlinuz-linux'
    lb another_linux_loader_remains
    [ "$status" -eq 0 ]
}

@test "sec: a firmware entry whose loader is gone doesn't count" {
    IS_CHROOT=0
    ebm 'BootOrder: 0003\nBoot0003* Arch\tFile(\\\\EFI\\\\GRUB\\\\grubx64.efi)'
    lb another_linux_loader_remains
    [ "$status" -ne 0 ]
}
