#!/usr/bin/env bats
#
# --package-upgrade, the one line every package's script calls, and the options
# an update takes from the installation.
#
# flexibility: an upgrade updates the LamBoot this system installed, keeping how
#   it was installed.
# security: it installs nothing, leaves BootOrder alone, never replaces a signed
#   loader with an unsigned one and never fails the package's script.

load helper
load cli_helper

setup() {
    cli_setup
    # A kernel update reaches LamBoot here, so a run has no open issue.
    mkdir -p "${ROOT}/etc/kernel/postinst.d" "${ROOT}/etc/kernel/postrm.d"
    echo 0123456789abcdef0123456789abcdef > "${ROOT}/etc/machine-id"
    OPTIONS="${ROOT}/etc/lamboot/install-options"
    MANIFEST="${ESP_PATH}/EFI/LamBoot/.install-manifest"
    [ -n "${MANIFEST_NAME:-}" ] || MANIFEST="${ESP_PATH}/EFI/LamBoot/$(sed -n 's/^readonly MANIFEST_FILE="\(.*\)"/\1/p' "$LAMBOOT_INSTALL")"
}

# The wrapper with the running system's answers given, and its child run against
# the fake root.
upgrade() {
    [ -e "$EBM_LOG.keep" ] || cat > "${MOCK_BIN}/efibootmgr" <<'EOM'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$EBM_LOG"
echo "BootOrder: 0002,0001"
echo "Boot0001* debian"
echo "Boot0002* LamBoot"
EOM
    # shellcheck disable=SC2016 # The script is for the child shell to expand.
    run bash -c '
        source "$1"; ROOT=$2 ESP_PATH=$3
        detect_secure_boot() { SECURE_BOOT="${LB_TEST_SB:-0}"; }
        efi_runtime_present() { [ -z "${LB_NO_EFI:-}" ]; }
        in_foreign_root() { [ -n "${LB_CHROOT:-}" ]; }
        in_container() { [ -n "${LB_CONTAINER:-}" ]; }
        installed_by_this_system() { [ -f "$ROOT/etc/lamboot/install-options" ] || [ -n "${LB_OLD:-}" ]; }
        mounted_lamboot_esp() { [ -z "${LB_UNMOUNTED:-}" ] && [ -f "$ESP_PATH/$MANIFEST_PATH" ] && echo "$ESP_PATH"; }
        target_machine_id() { cat "$ROOT/etc/machine-id"; }
        run_unattended_update() { ( PACKAGE_UPGRADE=1; OPT_PACKAGE_UPGRADE=0; main --root "$ROOT" --no-fallback --update --no-prompt --esp "$1" ); }
        # A running system, not --root: The firmware and systemd are mocks.
        detect_chroot() { IS_CHROOT=0; }
        detect_firmware_mode() { FIRMWARE_MODE=uefi; }
        check_efi_prerequisites() { return 0; }
        systemctl() { return 0; }
        NO_UPGRADE_MARKER="$ROOT/etc/lamboot/no-update-on-upgrade"
        main --package-upgrade' _ "$LAMBOOT_INSTALL" "$ROOT" "$ESP_PATH"
}

# A PE with a certificate table.
signed_pe() {
    head -c 40000 /dev/zero > "$1"
    printf 'MZ' | dd of="$1" conv=notrunc status=none
    printf '\x80\0\0\0' | dd of="$1" bs=1 seek=60 conv=notrunc status=none
    printf 'PE\0\0' | dd of="$1" bs=1 seek=128 conv=notrunc status=none
    printf '\x0b\x02' | dd of="$1" bs=1 seek=152 conv=notrunc status=none
    printf '\x10\0\0\0' | dd of="$1" bs=1 seek=260 conv=notrunc status=none
    printf '\x00\x80\0\0\x10\0\0\0' | dd of="$1" bs=1 seek=296 conv=notrunc status=none
}

new_release() { pe_stub "${DIST}/EFI/LamBoot/lambootx64.efi" V; pe_stub "${DIST}/EFI/LamBoot/lambootx64-signed.efi" W; }

@test "flex: an upgrade puts the new loader on the ESP and says so" {
    cli
    new_release
    upgrade
    [ "$status" -eq 0 ]
    [ "$(loader_kind "$(installed_loader)")" = V ]
    [[ "$output" != *WARNING* ]]
}

@test "flex: with nothing new it says nothing" {
    cli
    upgrade
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "sec: a system that never installed LamBoot is left alone, silently" {
    upgrade
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -e "$(installed_loader)" ]
}

@test "sec: another installation's LamBoot on a shared ESP isn't touched" {
    cli
    new_release
    echo ffffffffffffffffffffffffffffffff > "${ROOT}/etc/machine-id"
    upgrade
    [ "$status" -eq 0 ]
    [ "$(loader_kind "$(installed_loader)")" = U ]
    [[ "$output" == *"Another installation"* ]]
}

@test "sec: a chroot, a container and the switch-off file leave the ESP alone" {
    cli
    new_release
    LB_CHROOT=1 upgrade
    [ -z "$output" ]
    LB_CONTAINER=1 upgrade
    [ -z "$output" ]
    touch "${ROOT}/etc/lamboot/no-update-on-upgrade"
    upgrade
    [[ "$output" == *no-update-on-upgrade* ]]
    [ "$(loader_kind "$(installed_loader)")" = U ]
}

@test "flex: an unmounted ESP and a transaction are named, and exit 0" {
    cli
    LB_UNMOUNTED=1 upgrade
    [ "$status" -eq 0 ]
    [[ "$output" == *"isn't mounted"* ]]
    TRANSACTIONAL_UPDATE=1 upgrade
    [ "$status" -eq 0 ]
    [[ "$output" == *lamboot-update.service* ]]
}

@test "sec: a failed update is one warning with the command, and exit 0" {
    cli
    new_release
    cli --update --allow-downgrade
    rm "${DIST}/EFI/LamBoot/lambootx64.efi"
    upgrade
    [ "$status" -eq 0 ]
    [ "$(grep -c WARNING <<< "$output")" -eq 1 ]
    [[ "$output" == *"Run: lamboot-install --update"* ]]
}

@test "sec: a signed loader isn't replaced by an unsigned one" {
    cli
    signed_pe "$(installed_loader)"
    cp "$(installed_loader)" "${BATS_TEST_TMPDIR}/owner-signed"
    rm "${DIST}/EFI/LamBoot/lambootx64-signed.efi"
    cli --update
    cmp "$(installed_loader)" "${BATS_TEST_TMPDIR}/owner-signed"
    [[ "$output" == *"was kept"* ]]
    # As after an older release, which the manifest names.
    perl -pi -e 's/^# Version: .*/# Version: 0.17.1/' "$MANIFEST"
    upgrade
    cmp "$(installed_loader)" "${BATS_TEST_TMPDIR}/owner-signed"
    [[ "$output" == *"signed loader on ${ESP_PATH} was kept"* ]]
    [[ "$output" != *"0.17.1 -> "* ]]
}

@test "sec: an upgrade leaves BootOrder alone and puts a vanished entry last" {
    cli
    : > "$EBM_LOG"
    cat > "${MOCK_BIN}/efibootmgr" <<'EOM'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$EBM_LOG"
case "$*" in *--create*) touch "$EBM_LOG.made" ;; esac
echo "BootOrder: 0001,0002"
echo "Boot0001* debian"
[ ! -e "$EBM_LOG.made" ] || echo "Boot0002* LamBoot"
EOM
    touch "$EBM_LOG.keep"
    upgrade
    [ "$status" -eq 0 ]
    [[ "$output" == *"at the end of BootOrder"* ]]
    # The one write of BootOrder puts the new entry behind the others.
    [ "$(grep -c -- --bootorder "$EBM_LOG")" -eq 1 ]
    grep -qE -- "--bootorder 0001,0002,0002" "$EBM_LOG"
}

@test "flex: the options of the installation are recorded and used again" {
    cli --no-efi-entry --signed
    grep -qx no_efi_entry=1 "$OPTIONS"
    grep -qx signed=1 "$OPTIONS"
    new_release
    : > "$EBM_LOG"
    cli --update
    [ "$(loader_kind "$(installed_loader)")" = W ]
    run grep -- --create "$EBM_LOG"
    [ -z "$output" ]
}

@test "flex: an installation from before the record, without an entry, gets none" {
    cli --no-efi-entry
    rm "$OPTIONS"
    : > "$EBM_LOG"
    cli --update
    run grep -- --create "$EBM_LOG"
    [ -z "$output" ]
}

@test "sec: --update with no LamBoot installs none and names the command" {
    cli --update
    [ "$status" -eq 7 ]
    [[ "$output" == *"run: lamboot-install"* ]]
    [ ! -e "$(installed_loader)" ]
}

# sbctl as the installer uses it: A database that names the loader, and a
# signature appended in place of a real one.
sbctl_owner() {
    cat > "${MOCK_BIN}/sbctl" <<'EOM'
#!/usr/bin/env bash
case "$1" in
    list-files) printf '[ { "file": "%s", "output_file": "%s" } ]\n' "$LB_SBCTL_FILE" "$LB_SBCTL_FILE" ;;
    sign) [ -z "${LB_SBCTL_FAIL:-}" ] || exit 1
          cp "$4" "$3"; printf 'owner' >> "$3"; echo signed >> "$LB_SBCTL_LOG" ;;
    remove-file) [ -f "$2" ] || exit 1; echo "forgot $2" >> "$LB_SBCTL_LOG" ;;
esac
EOM
    chmod +x "${MOCK_BIN}/sbctl"
    export LB_SBCTL_FILE="$(installed_loader)" LB_SBCTL_LOG="${BATS_TEST_TMPDIR}/sbctl.log"
}

@test "sec: a loader sbctl signs is replaced by a new one sbctl has signed" {
    signed_pe "${DIST}/EFI/LamBoot/lambootx64-signed.efi"
    cli
    sbctl_owner
    printf 'release-2' >> "${DIST}/EFI/LamBoot/lambootx64-signed.efi"
    cli --update --signed
    [[ "$output" == *"signed with sbctl"* ]]
    [ "$(tail -c 14 "$(installed_loader)")" = release-2owner ]
    # A second run with the same release signs nothing again.
    cli --update --signed
    [ "$(grep -c signed "$LB_SBCTL_LOG")" -eq 1 ]
}

@test "sec: --remove takes a loader the owner signed since, and has sbctl forget it" {
    signed_pe "${DIST}/EFI/LamBoot/lambootx64-signed.efi"
    cli
    sbctl_owner
    printf 'owner' >> "$(installed_loader)"
    cli --remove
    [ ! -e "$(installed_loader)" ]
    grep -qx "forgot $(installed_loader)" "$LB_SBCTL_LOG"
}

@test "sec: when sbctl can't sign, the old loader stays" {
    signed_pe "${DIST}/EFI/LamBoot/lambootx64-signed.efi"
    cli
    sbctl_owner
    cp "$(installed_loader)" "${BATS_TEST_TMPDIR}/before"
    printf 'release-2' >> "${DIST}/EFI/LamBoot/lambootx64-signed.efi"
    LB_SBCTL_FAIL=1 cli --update --signed
    cmp "$(installed_loader)" "${BATS_TEST_TMPDIR}/before"
    [[ "$output" == *"couldn't sign"* ]]
}
