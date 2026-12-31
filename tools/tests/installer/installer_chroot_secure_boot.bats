#!/usr/bin/env bats
#
# An installer that runs lamboot-install in the target's chroot under Secure
# Boot (Calamares' bootloader module runs `lamboot-install --esp /boot/efi
# --no-prompt` there). Its first test on 2026-12-03 failed three ways: The
# run stopped because --signed wasn't given, nothing had put shim on the new
# ESP so the entry named LamBoot directly, and nobody could type the MOK
# password, so the run exited 2 with LamBoot last in the boot order.
#
# flexibility: The signed binary is taken under Secure Boot, shim comes from
#   shim-signed's files when the ESP has none, and the enrollment request uses
#   the password the installer passes with --mok-password-stdin (Calamares: The
#   one its user chose), so the install finishes and the first boot shows
#   MokManager.
# security: --force still installs unsigned, --root still leaves the choice to
#   the installer, only a shim that passes the authenticity check is taken from
#   the package directory, the enrollment is staged only with a password the
#   caller gave on standard input, and that password never reaches a log.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    ARCH=x86_64
    EFI_SUFFIX=x64
    SRC_DIR="${BATS_TEST_TMPDIR}/src"
    mkdir -p "${SRC_DIR}/EFI/LamBoot"
    : > "${SRC_DIR}/EFI/LamBoot/lambootx64.efi"
    : > "${SRC_DIR}/EFI/LamBoot/lambootx64-signed.efi"
    printf 'cert' > "${SRC_DIR}/EFI/LamBoot/db.der"
    ESP="${BATS_TEST_TMPDIR}/esp"
    mkdir -p "${ESP}/${EFI_DIR}"
    OPT_ROOT=""
    OPT_SIGNED=0
    OPT_FORCE=0
    SECURE_BOOT=1
    OPT_DRY_RUN=0
    OPT_JSON=1
    MANIFEST_ENTRIES=()
}

# --- the signed binary --------------------------------------------------

@test "flex: under Secure Boot the signed binary is chosen without --signed" {
    choose_signed_binary
    [ "$OPT_SIGNED" -eq 1 ]
    [ "$(efi_source_binary)" = lambootx64-signed.efi ]
}

@test "sec: --force keeps the unsigned binary" {
    OPT_FORCE=1
    choose_signed_binary
    [ "$OPT_SIGNED" -eq 0 ]
}

@test "sec: under --root the installer still decides" {
    OPT_ROOT="${BATS_TEST_TMPDIR}/target"
    choose_signed_binary
    [ "$OPT_SIGNED" -eq 0 ]
}

@test "flex: without Secure Boot, or without a signed binary, nothing changes" {
    SECURE_BOOT=0
    choose_signed_binary
    [ "$OPT_SIGNED" -eq 0 ]
    SECURE_BOOT=1
    rm "${SRC_DIR}/EFI/LamBoot/lambootx64-signed.efi"
    choose_signed_binary
    [ "$OPT_SIGNED" -eq 0 ]
}

# --- shim from the package directory -------------------------------------

shim_file_mock() { export MOCK_FILE='shimx64.efi: PE32+ executable (EFI application) x86-64'; mock_stdout_var file MOCK_FILE; }

build_pe() {
    {
        printf 'MZ'; printf '\0%.0s' $(seq 1 58); printf '\200\0\0\0'
        printf '\0%.0s' $(seq 1 64); printf 'PE\0\0'
    } > "$1"
}

@test "flex: shim-signed's file is used when the ESP has no shim" {
    shim_file_mock
    OPT_ROOT="${BATS_TEST_TMPDIR}/target"
    mkdir -p "${OPT_ROOT}/usr/lib/shim"
    build_pe "${OPT_ROOT}/usr/lib/shim/shimx64.efi.signed"
    printf 'shim,4,UEFI shim,shim,16.1,url\n' >> "${OPT_ROOT}/usr/lib/shim/shimx64.efi.signed"
    find_distro_shim
    [ "$SHIM_SOURCE" = "${OPT_ROOT}/usr/lib/shim/shimx64.efi.signed" ]
}

@test "flex: a shim on the ESP still comes first" {
    shim_file_mock
    OPT_ROOT="${BATS_TEST_TMPDIR}/target"
    mkdir -p "${OPT_ROOT}/usr/lib/shim" "${ESP}/EFI/debian"
    for f in "${OPT_ROOT}/usr/lib/shim/shimx64.efi.signed" "${ESP}/EFI/debian/shimx64.efi"; do
        build_pe "$f"; printf 'shim,4,UEFI shim,shim,16.1,url\n' >> "$f"
    done
    find_distro_shim
    [ "$SHIM_SOURCE" = "${ESP}/EFI/debian/shimx64.efi" ]
}

@test "flex: RHEL's shim is found in EFI/redhat, where its MokManager is, not in EFI/BOOT" {
    shim_file_mock
    mkdir -p "${ESP}/EFI/redhat" "${ESP}/EFI/BOOT"
    for f in "${ESP}/EFI/redhat/shimx64.efi" "${ESP}/EFI/BOOT/BOOTX64.EFI"; do
        build_pe "$f"; printf 'shim,4,UEFI shim,shim,16.1,url\n' >> "$f"
    done
    find_distro_shim
    [ "$SHIM_SOURCE" = "${ESP}/EFI/redhat/shimx64.efi" ]
}

@test "sec: a file in the package directory that isn't a shim isn't taken" {
    shim_file_mock
    OPT_ROOT="${BATS_TEST_TMPDIR}/target"
    mkdir -p "${OPT_ROOT}/usr/lib/shim"
    build_pe "${OPT_ROOT}/usr/lib/shim/shimx64.efi.signed"
    printf 'grub,4,Free Software Foundation,grub,2.12,url\n' >> "${OPT_ROOT}/usr/lib/shim/shimx64.efi.signed"
    lb find_distro_shim
    [ "$status" -eq 1 ]
}

# --- the enrollment request with the installer's password -------------

mokutil_mock() {
    # The machines here start LamBoot through shim.
    no_shim_in_use() { return 1; }
    MOKUTIL_LOG="${BATS_TEST_TMPDIR}/mokutil.log"
    : > "$MOKUTIL_LOG"
    export MOKUTIL_LOG
    cat > "${MOCK_BIN}/mokutil" <<'MOCK'
#!/usr/bin/env bash
echo "$*" >> "$MOKUTIL_LOG"
[ "$1" = "--import" ] && cat > "${MOKUTIL_LOG}.stdin"
exit "${MOCK_IMPORT_RC:-0}"
MOCK
    chmod +x "${MOCK_BIN}/mokutil"
}

enroll() {
    mokutil_lists_lamboot() { return 1; }
    OPT_SIGNED=1 OPT_NO_PROMPT=1 OPT_NO_SHIM=0 OPT_NO_MOK=0
    OPT_SET_DEFAULT=1 OPT_SET_DEFAULT_EXPLICIT=0 PARTIAL_FAILURE=0
    install_mok_enrollment < /dev/null > /dev/null 2>&1
}

@test "flex: --mok-password-stdin stages the request and keeps LamBoot the default" {
    mokutil_mock
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='Login Pass 1'
    enroll
    grep -q -- '--import .*db.der' "$MOKUTIL_LOG"
    [ "$(cat "${MOKUTIL_LOG}.stdin")" = $'Login Pass 1\nLogin Pass 1' ]
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

@test "sec: without the option an unattended install stages nothing" {
    mokutil_mock
    OPT_MOK_PASSWORD_STDIN=0 MOK_PASSWORD=''
    enroll
    ! grep -q -- '--import' "$MOKUTIL_LOG"
    [ "$OPT_SET_DEFAULT" -eq 0 ]
    [ "$PARTIAL_FAILURE" -eq 1 ]
}

@test "sec: a password mokutil refuses leaves the fresh-install behaviour" {
    mokutil_mock
    export MOCK_IMPORT_RC=1
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD=''
    enroll
    [ "$OPT_SET_DEFAULT" -eq 0 ]
    [ "$PARTIAL_FAILURE" -eq 1 ]
}

@test "sec: under --root the option doesn't import on this machine" {
    mokutil_mock
    OPT_ROOT="${BATS_TEST_TMPDIR}/target"
    mkdir -p "$OPT_ROOT"
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='Login Pass 1'
    enroll
    ! grep -q -- '--import' "$MOKUTIL_LOG"
}

@test "sec: the password never reaches the JSON events" {
    mokutil_mock
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='Login Pass 1' OPT_JSON=1
    mokutil_lists_lamboot() { return 1; }
    OPT_SIGNED=1 OPT_NO_PROMPT=1 OPT_NO_SHIM=0 OPT_NO_MOK=0
    out=$(install_mok_enrollment < /dev/null 2>&1)
    [[ "$out" != *"Login Pass 1"* ]]
}

@test "flex: the option reads the password from standard input at parsing" {
    printf 'Typed pw\n' > "${BATS_TEST_TMPDIR}/pw"
    parse_options --mok-password-stdin < "${BATS_TEST_TMPDIR}/pw"
    [ "$OPT_MOK_PASSWORD_STDIN" -eq 1 ]
    [ "$MOK_PASSWORD" = "Typed pw" ]
}
