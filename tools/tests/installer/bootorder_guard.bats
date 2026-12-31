#!/usr/bin/env bats
#
# Dual contract for the BootOrder guard (apt hook on the Debian family, a
# boot-time systemd unit wherever systemd is present).
#
# flexibility: the guard puts LamBoot back first after a GRUB/shim upgrade (or
#   any other takeover) moved it, keeping every other entry in order, and puts
#   LamBoot's fallback loader back when something replaced it; debconf
#   grub2/update_nvram is set to false and restored to the operator's own value
#   on --remove.
# security: the guard never creates or deletes an entry, never points firmware
#   at a missing or changed loader, never touches a fallback loader LamBoot
#   doesn't own or the backup of the one that was there before, and does
#   nothing without its settings file.

load helper

GUARD="${BATS_TEST_DIRNAME}/../../lamboot-bootorder-guard"
REPO="${BATS_TEST_DIRNAME}/../../.."

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    OPT_SET_DEFAULT=1
    OPT_NO_EFI_ENTRY=0
    ARCH="x86_64"
    OPT_SIGNED=0
    SECURE_BOOT=0
    SHIM_SOURCE=""
    OPT_NO_SHIM=0
    ROOT="${BATS_TEST_TMPDIR}/root"
    mkdir -p "${ROOT}/etc/apt/apt.conf.d" "${ROOT}/var/lib/dpkg" "${ROOT}/etc"
    DEBCONF_STATE="${BATS_TEST_TMPDIR}/debconf"
    export DEBCONF_STATE
    # As under --root: unit paths inside the fake root, and never the host's
    # systemctl. A root has systemd only when a test creates its unit dir.
    SYSTEMD_UNIT_DIR="${ROOT}/usr/lib/systemd/system"
    IS_CHROOT=1
}

# A debconf stand-in: the question's value lives in $DEBCONF_STATE (absent file
# = question doesn't exist), owned by grub-efi-amd64.
mock_debconf() {
    cat > "${MOCK_BIN}/debconf-communicate" <<'EOF'
#!/usr/bin/env bash
read -r cmd q rest
[ -f "$DEBCONF_STATE" ] || { echo "10 $q doesn't exist"; exit 0; }
case "$cmd" in
    GET) echo "0 $(cat "$DEBCONF_STATE")" ;;
    METAGET) echo "0 grub-efi-amd64" ;;
esac
EOF
    cat > "${MOCK_BIN}/debconf-set-selections" <<'EOF'
#!/usr/bin/env bash
read -r owner q type value
[ "$owner" = grub-efi-amd64 ] && [ "$q" = grub2/update_nvram ] || exit 1
printf '%s' "$value" > "$DEBCONF_STATE"
EOF
    cat > "${MOCK_BIN}/chroot" <<'EOF'
#!/usr/bin/env bash
shift
exec "$@"
EOF
    chmod +x "${MOCK_BIN}/debconf-communicate" "${MOCK_BIN}/debconf-set-selections" "${MOCK_BIN}/chroot"
}

# ===========================================================================
# debconf grub2/update_nvram
# ===========================================================================

@test "flex: update_nvram flips to false and the operator's value is recorded" {
    mock_debconf
    printf true > "$DEBCONF_STATE"
    OPT_ROOT="$ROOT"
    lbq set_grub_update_nvram_false
    [ "$(cat "$DEBCONF_STATE")" = false ]
    grep -qx 'OWNER=grub-efi-amd64' "${ROOT}${GRUB_NVRAM_PRIOR}"
    grep -qx 'VALUE=true' "${ROOT}${GRUB_NVRAM_PRIOR}"
}

@test "flex: a second run keeps the first recorded value (first install wins)" {
    mock_debconf
    printf true > "$DEBCONF_STATE"
    OPT_ROOT="$ROOT"
    lbq set_grub_update_nvram_false
    lbq set_grub_update_nvram_false
    grep -qx 'VALUE=true' "${ROOT}${GRUB_NVRAM_PRIOR}"
}

@test "flex: --remove restores the recorded value and drops the record" {
    mock_debconf
    printf true > "$DEBCONF_STATE"
    OPT_ROOT="$ROOT"
    lbq set_grub_update_nvram_false
    lbq restore_grub_update_nvram
    [ "$(cat "$DEBCONF_STATE")" = true ]
    [ ! -e "${ROOT}${GRUB_NVRAM_PRIOR}" ]
}

@test "flex: no question (GRUB's EFI package purged) means nothing is set or recorded" {
    mock_debconf
    OPT_ROOT="$ROOT"
    lbq set_grub_update_nvram_false
    [ "$status" -eq 0 ]
    [ ! -e "$DEBCONF_STATE" ]
    [ ! -e "${ROOT}${GRUB_NVRAM_PRIOR}" ]
}

@test "sec: --dry-run changes neither debconf nor the record" {
    mock_debconf
    printf true > "$DEBCONF_STATE"
    OPT_ROOT="$ROOT"
    OPT_DRY_RUN=1
    lbq set_grub_update_nvram_false
    [ "$(cat "$DEBCONF_STATE")" = true ]
    [ ! -e "${ROOT}${GRUB_NVRAM_PRIOR}" ]
}

# ===========================================================================
# install_bootorder_guard / remove_bootorder_guard
# ===========================================================================

@test "flex: installs the apt hook, the guard and its settings when LamBoot is the default" {
    [ -e "${BATS_TEST_DIRNAME}/../../../apt-hooks" ] || skip "apt-hooks isn't in this tree"
    [ -e "${BATS_TEST_DIRNAME}/../../../systemd" ] || skip "systemd isn't in this tree"
    mock_debconf
    printf true > "$DEBCONF_STATE"
    OPT_ROOT="$ROOT"
    ESP="${ROOT}/boot/efi"
    SRC_DIR="${REPO}/tools"
    lbq install_bootorder_guard
    [ -f "${ROOT}${GUARD_APT_CONF}" ]
    [ -x "${ROOT}${GUARD_TOOL}" ]
    grep -qx 'ESP=/boot/efi' "${ROOT}${GUARD_CONF}"
    grep -qx 'LABEL=LamBoot' "${ROOT}${GUARD_CONF}"
    grep -qx 'LOADERS=EFI/LamBoot/lambootx64.efi' "${ROOT}${GUARD_CONF}"
    [ "$(cat "$DEBCONF_STATE")" = false ]
}

@test "flex: under Secure Boot with shim the settings name the whole loader chain" {
    [ -e "${BATS_TEST_DIRNAME}/../../../apt-hooks" ] || skip "apt-hooks isn't in this tree"
    [ -e "${BATS_TEST_DIRNAME}/../../../systemd" ] || skip "systemd isn't in this tree"
    mock_debconf
    OPT_ROOT="$ROOT"
    ESP="${ROOT}/boot/efi"
    SRC_DIR="${REPO}/tools"
    SECURE_BOOT=1
    SHIM_SOURCE=/usr/lib/shim/shimx64.efi.signed
    lbq install_bootorder_guard
    grep -qx 'LOADERS=EFI/LamBoot/lambootx64.efi EFI/LamBoot/shimx64.efi EFI/LamBoot/grubx64.efi' "${ROOT}${GUARD_CONF}"
}

@test "flex: --no-make-default installs nothing and removes an earlier guard" {
    mock_debconf
    printf true > "$DEBCONF_STATE"
    OPT_ROOT="$ROOT"
    ESP="${ROOT}/boot/efi"
    SRC_DIR="${REPO}/tools"
    lbq install_bootorder_guard
    OPT_SET_DEFAULT=0
    lbq install_bootorder_guard
    [ ! -e "${ROOT}${GUARD_APT_CONF}" ]
    [ ! -e "${ROOT}${GUARD_TOOL}" ]
    [ ! -e "${ROOT}${GUARD_CONF}" ]
    [ "$(cat "$DEBCONF_STATE")" = true ]
}

@test "sec: no guard when the ESP was mounted only for this run" {
    # find_esp mounts an unmounted ESP under /tmp for the run and the exit trap
    # removes it, so a guard recording that path could never act.
    mock_debconf
    OPT_ROOT="$ROOT"
    ESP="${BATS_TEST_TMPDIR}/lamboot-esp-XXXX"
    _LAMBOOT_TMP_ESP_MOUNT="$ESP"
    SRC_DIR="${REPO}/tools"
    out=$(install_bootorder_guard 2>&1)
    [[ "$out" == *"isn't installed"* ]]
    [ ! -e "${ROOT}${GUARD_CONF}" ]
    [ ! -e "${ROOT}${GUARD_TOOL}" ]
    # Phase 8 asks the same question, so it doesn't report the guard missing.
    if bootorder_guard_wanted; then echo "guard still wanted"; return 1; fi
}

@test "flex: with neither apt nor systemd nothing is installed" {
    mock_debconf
    OPT_ROOT="${BATS_TEST_TMPDIR}/fedora"
    mkdir -p "$OPT_ROOT/etc"
    SYSTEMD_UNIT_DIR="${OPT_ROOT}/usr/lib/systemd/system"
    ESP="${OPT_ROOT}/boot/efi"
    SRC_DIR="${REPO}/tools"
    lbq install_bootorder_guard
    [ ! -e "${OPT_ROOT}${GUARD_APT_CONF}" ]
    [ ! -e "${OPT_ROOT}${GUARD_TOOL}" ]
    [ ! -e "${SYSTEMD_UNIT_DIR}/${GUARD_UNIT}" ]
}

@test "flex: with systemd the boot-time unit is installed and enabled too" {
    [ -e "${BATS_TEST_DIRNAME}/../../../apt-hooks" ] || skip "apt-hooks isn't in this tree"
    [ -e "${BATS_TEST_DIRNAME}/../../../systemd" ] || skip "systemd isn't in this tree"
    mock_debconf
    OPT_ROOT="$ROOT"
    mkdir -p "$SYSTEMD_UNIT_DIR"
    ESP="${ROOT}/boot/efi"
    SRC_DIR="${REPO}/tools"
    lbq install_bootorder_guard
    [ -f "${SYSTEMD_UNIT_DIR}/${GUARD_UNIT}" ]
    # Absolute, as systemctl writes it: The relative form this used to write
    # had one `..` too few and pointed at /etc/usr/lib/....
    [ "$(readlink "${ROOT}/etc/systemd/system/multi-user.target.wants/${GUARD_UNIT}")" = "/usr/lib/systemd/system/${GUARD_UNIT}" ]
    [ -f "${ROOT}$(readlink "${ROOT}/etc/systemd/system/multi-user.target.wants/${GUARD_UNIT}")" ]
    [ -f "${ROOT}${GUARD_APT_CONF}" ]
    [ -x "${ROOT}${GUARD_TOOL}" ]
}

@test "flex: a systemd distro outside the Debian family gets the unit, not the apt hook or debconf" {
    [ -e "${BATS_TEST_DIRNAME}/../../../apt-hooks" ] || skip "apt-hooks isn't in this tree"
    [ -e "${BATS_TEST_DIRNAME}/../../../systemd" ] || skip "systemd isn't in this tree"
    mock_debconf
    printf true > "$DEBCONF_STATE"
    OPT_ROOT="${BATS_TEST_TMPDIR}/fedora"
    SYSTEMD_UNIT_DIR="${OPT_ROOT}/usr/lib/systemd/system"
    mkdir -p "$OPT_ROOT/etc" "$SYSTEMD_UNIT_DIR"
    ESP="${OPT_ROOT}/boot/efi"
    SRC_DIR="${REPO}/tools"
    lbq install_bootorder_guard
    [ -f "${SYSTEMD_UNIT_DIR}/${GUARD_UNIT}" ]
    [ -x "${OPT_ROOT}${GUARD_TOOL}" ]
    grep -qx 'LABEL=LamBoot' "${OPT_ROOT}${GUARD_CONF}"
    [ ! -e "${OPT_ROOT}${GUARD_APT_CONF}" ]
    [ "$(cat "$DEBCONF_STATE")" = true ]
}

@test "flex: --no-make-default removes the unit and its wants/ symlink" {
    mock_debconf
    OPT_ROOT="$ROOT"
    mkdir -p "$SYSTEMD_UNIT_DIR"
    ESP="${ROOT}/boot/efi"
    SRC_DIR="${REPO}/tools"
    lbq install_bootorder_guard
    OPT_SET_DEFAULT=0
    lbq install_bootorder_guard
    [ ! -e "${SYSTEMD_UNIT_DIR}/${GUARD_UNIT}" ]
    [ ! -L "${ROOT}/etc/systemd/system/multi-user.target.wants/${GUARD_UNIT}" ]
    [ ! -e "${ROOT}${GUARD_CONF}" ]
}

@test "sec: the boot-time unit can't fail the boot and runs only where the guard is set up" {
    [ -e "${BATS_TEST_DIRNAME}/../../../systemd" ] || skip "systemd isn't in this tree"
    unit="${REPO}/systemd/lamboot-bootorder-guard.service"
    grep -qx 'ExecStart=-/usr/local/bin/lamboot-bootorder-guard --boot' "$unit"
    grep -qx 'ConditionPathExists=/etc/lamboot/bootorder-guard.conf' "$unit"
    grep -qx 'ConditionFirmware=uefi' "$unit"
    grep -qx 'Type=oneshot' "$unit"
    # The first-boot service requests a missed key again before the guard looks.
    grep -q '^After=.*lamboot-first-boot.service' "$unit"
}

@test "sec: the apt hook can't fail an apt run" {
    [ -e "${BATS_TEST_DIRNAME}/../../../apt-hooks" ] || skip "apt-hooks isn't in this tree"
    grep -q 'DPkg::Post-Invoke' "${REPO}/apt-hooks/99lamboot-bootorder-guard"
    grep -q -- '--apt || true; fi' "${REPO}/apt-hooks/99lamboot-bootorder-guard"
}

# ===========================================================================
# lamboot-bootorder-guard
# ===========================================================================

# Fake ESP + settings + efibootmgr whose BootOrder lives in a file and whose
# --bootorder writes are logged.
guard_env() {
    G_ESP="${BATS_TEST_TMPDIR}/esp"
    mkdir -p "${G_ESP}/EFI/LamBoot"
    printf 'LAMBOOT' > "${G_ESP}/EFI/LamBoot/shimx64.efi"
    printf 'LAMBOOT-GRUB' > "${G_ESP}/EFI/LamBoot/grubx64.efi"
    {
        echo "# LamBoot Install Manifest"
        echo "sha256:$(sha256sum "${G_ESP}/EFI/LamBoot/shimx64.efi" | cut -d' ' -f1)  EFI/LamBoot/shimx64.efi"
        echo "sha256:$(sha256sum "${G_ESP}/EFI/LamBoot/grubx64.efi" | cut -d' ' -f1)  EFI/LamBoot/grubx64.efi"
    } > "${G_ESP}/EFI/LamBoot/.install-manifest"
    export LAMBOOT_GUARD_CONF="${BATS_TEST_TMPDIR}/guard.conf"
    printf 'ESP=%s\nLABEL=LamBoot\nMANIFEST=EFI/LamBoot/.install-manifest\nLOADERS=EFI/LamBoot/shimx64.efi EFI/LamBoot/grubx64.efi\n' \
        "$G_ESP" > "$LAMBOOT_GUARD_CONF"
    export LAMBOOT_GUARD_EFIVARS="${BATS_TEST_TMPDIR}/efivars"
    export LAMBOOT_GUARD_PENDING="${BATS_TEST_TMPDIR}/no-pending.der"
    mkdir -p "$LAMBOOT_GUARD_EFIVARS"
    export EBM_ORDER="${BATS_TEST_TMPDIR}/bootorder" EBM_LOG="${BATS_TEST_TMPDIR}/ebm.log"
    printf '0002,0003,0000,0001' > "$EBM_ORDER"
    : > "$EBM_LOG"
    cat > "${MOCK_BIN}/efibootmgr" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --bootorder ]; then echo "$*" >> "$EBM_LOG"; printf '%s' "$2" > "$EBM_ORDER"; exit 0; fi
echo "BootCurrent: ${EBM_CURRENT:-0003}"
echo "BootOrder: $(cat "$EBM_ORDER")"
printf 'Boot0000* BootManagerMenuApp\tFvVol(7cb8)/FvFile(eec2)\n'
printf 'Boot0002* Ubuntu\tHD(1,GPT,ee4f,0x800,0x219800)/\\EFI\\ubuntu\\shimx64.efi\n'
printf 'Boot0003* LamBoot\tHD(1,GPT,ee4f,0x800,0x219800)/\\EFI\\LamBoot\\shimx64.efi\n'
EOF
    chmod +x "${MOCK_BIN}/efibootmgr"
    mock_rc mountpoint MOCK_MOUNTPOINT_RC
    export MOCK_MOUNTPOINT_RC=0
}

@test "flex: guard moves LamBoot back to the front and keeps the rest in order" {
    guard_env
    "$GUARD" --apt 2>/dev/null
    [ "$(cat "$EBM_ORDER")" = "0003,0002,0000,0001" ]
}

@test "flex: guard is silent and writes nothing when LamBoot is already first" {
    guard_env
    printf '0003,0002,0000,0001' > "$EBM_ORDER"
    out=$("$GUARD" --apt 2>&1)
    [ -z "$out" ]
    [ ! -s "$EBM_LOG" ]
}

@test "flex: guard says what it changed" {
    guard_env
    out=$("$GUARD" --apt 2>&1)
    [[ "$out" == *"Boot0002 (Ubuntu) had been moved ahead of LamBoot; restored Boot0003 to first: BootOrder 0002,0003,0000,0001 -> 0003,0002,0000,0001"* ]]
}

@test "sec: guard leaves NVRAM alone when a loader is missing" {
    guard_env
    rm "${G_ESP}/EFI/LamBoot/grubx64.efi"
    "$GUARD" --apt 2>/dev/null
    [ ! -s "$EBM_LOG" ]
}

@test "sec: guard leaves NVRAM alone when a loader doesn't match the manifest" {
    guard_env
    printf 'TAMPERED' > "${G_ESP}/EFI/LamBoot/shimx64.efi"
    "$GUARD" --apt 2>/dev/null
    [ ! -s "$EBM_LOG" ]
}

@test "sec: guard never creates an entry when there's no LamBoot entry" {
    guard_env
    export LAMBOOT_GUARD_CONF="${BATS_TEST_TMPDIR}/guard2.conf"
    printf 'ESP=%s\nLABEL=NotThere\nLOADERS=EFI/LamBoot/shimx64.efi\n' "$G_ESP" > "$LAMBOOT_GUARD_CONF"
    "$GUARD" --apt 2>/dev/null
    [ ! -s "$EBM_LOG" ]
}

@test "sec: guard does nothing without its settings file" {
    guard_env
    rm "$LAMBOOT_GUARD_CONF"
    "$GUARD" --apt 2>/dev/null
    [ ! -s "$EBM_LOG" ]
}

@test "sec: guard does nothing when the ESP isn't mounted" {
    guard_env
    export MOCK_MOUNTPOINT_RC=1
    "$GUARD" --apt 2>/dev/null
    [ ! -s "$EBM_LOG" ]
}

@test "sec: guard --dry-run reports and writes nothing" {
    guard_env
    out=$("$GUARD" --dry-run 2>&1)
    [[ "$out" == *"would restore Boot0003"* ]]
    [ ! -s "$EBM_LOG" ]
}

@test "sec: guard always exits 0, even when efibootmgr can't write" {
    guard_env
    cat > "${MOCK_BIN}/efibootmgr" <<'EOF'
#!/usr/bin/env bash
[ "$1" = --bootorder ] && exit 5
echo "BootOrder: 0002,0003"
printf 'Boot0003* LamBoot\tHD(1)/\\EFI\\LamBoot\\shimx64.efi\n'
EOF
    "$GUARD" --apt 2>/dev/null
}

# ===========================================================================
# A missed MOK enrollment
# ===========================================================================

# A staged request's certificate, and a mokutil that says what became of it.
# EBM_CURRENT names the entry that started the system, LamBoot's unless set.
enrollment_env() {
    guard_env
    export LAMBOOT_GUARD_PENDING="${BATS_TEST_TMPDIR}/pending.der"
    export LAMBOOT_GUARD_NOTICE="${BATS_TEST_TMPDIR}/motd.d/lamboot"
    printf 'cert' > "$LAMBOOT_GUARD_PENDING"
    export MOK_STATE="is not enrolled" MOK_WAITING=""
    cat > "${MOCK_BIN}/mokutil" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    # mokutil 0.7.2's texts: "is not enrolled", "is already enrolled", and "is
    # already in the enrollment request" while a request waits.
    --test-key) echo "$2 $MOK_STATE" ;;
    --list-new) [ -z "$MOK_WAITING" ] || echo "$MOK_WAITING" ;;
esac
EOF
    chmod +x "${MOCK_BIN}/mokutil"
    printf '0003,0002,0000,0001' > "$EBM_ORDER"
}

@test "flex: a missed enrollment puts the loader that did start first" {
    enrollment_env
    export EBM_CURRENT=0002
    out=$("$GUARD" --boot 2>&1)
    [ "$(cat "$EBM_ORDER")" = "0002,0003,0000,0001" ]
    [[ "$out" == *"shim doesn't trust LamBoot's certificate"* ]]
    grep -qF "again: install the lamboot package, then sudo lamboot-install --update" "$LAMBOOT_GUARD_NOTICE"
    printf '#!/bin/sh\n' > "${MOCK_BIN}/lamboot-install"
    chmod +x "${MOCK_BIN}/lamboot-install"
    "$GUARD" --boot 2>/dev/null
    grep -qF "again: sudo lamboot-install --update" "$LAMBOOT_GUARD_NOTICE"
}

@test "flex: after a missed enrollment the loader that did start goes ahead of LamBoot, and a disc stays ahead of both" {
    enrollment_env
    export EBM_CURRENT=0002
    printf '0000,0003,0001,0002' > "$EBM_ORDER"
    "$GUARD" --boot 2>/dev/null
    [ "$(cat "$EBM_ORDER")" = "0000,0002,0003,0001" ]
    : > "$EBM_LOG"
    "$GUARD" --boot 2>/dev/null
    [ ! -s "$EBM_LOG" ]
}

@test "flex: after a missed enrollment LamBoot isn't moved back to the front" {
    enrollment_env
    printf '0002,0003,0000,0001' > "$EBM_ORDER"
    "$GUARD" --apt 2>/dev/null
    [ ! -s "$EBM_LOG" ]
}

@test "sec: the order stays when LamBoot itself started the system" {
    enrollment_env
    "$GUARD" --boot 2>/dev/null
    [ ! -s "$EBM_LOG" ]
    [ ! -e "$LAMBOOT_GUARD_NOTICE" ]
}

@test "flex: once the certificate is enrolled LamBoot goes back to the front" {
    enrollment_env
    printf '0002,0003,0000,0001' > "$EBM_ORDER"
    export MOK_STATE="is already enrolled"
    out=$("$GUARD" --boot 2>&1)
    [ "$(cat "$EBM_ORDER")" = "0003,0002,0000,0001" ]
    [ ! -e "$LAMBOOT_GUARD_PENDING" ]
    [[ "$out" == *"key is enrolled"* && "$out" != *"had been moved"* ]]
}

@test "sec: a request still waiting for MokManager isn't a missed one, and LamBoot stays first" {
    enrollment_env
    export EBM_CURRENT=0002 MOK_WAITING="[key 1]" MOK_STATE="is already in the enrollment request"
    "$GUARD" --boot 2>/dev/null
    [ ! -s "$EBM_LOG" ]
    [ -e "$LAMBOOT_GUARD_PENDING" ]
    [ ! -e "$LAMBOOT_GUARD_NOTICE" ]
    # As after an update of GRUB between the request and the restart.
    printf '0002,0003,0000,0001' > "$EBM_ORDER"
    "$GUARD" --apt 2>/dev/null
    [ "$(cat "$EBM_ORDER")" = "0003,0002,0000,0001" ]
}

# ===========================================================================
# Fallback loader (\EFI\BOOT\BOOTX64.EFI)
# ===========================================================================

# LamBoot owns the fallback path: the installer copied shimx64.efi there and
# recorded it. BootOrder already has LamBoot first, so only the fallback path
# can change.
fallback_env() {
    guard_env
    printf '0003,0002,0000,0001' > "$EBM_ORDER"
    mkdir -p "${G_ESP}/EFI/BOOT"
    cp "${G_ESP}/EFI/LamBoot/shimx64.efi" "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    echo "sha256:$(sha256sum "${G_ESP}/EFI/BOOT/BOOTX64.EFI" | cut -d' ' -f1)  EFI/BOOT/BOOTX64.EFI" \
        >> "${G_ESP}/EFI/LamBoot/.install-manifest"
}

@test "flex: guard restores LamBoot's fallback loader when something replaced it" {
    fallback_env
    printf 'UBUNTU-SHIM' > "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    out=$("$GUARD" --apt 2>&1)
    cmp -s "${G_ESP}/EFI/LamBoot/shimx64.efi" "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    [[ "$out" == *"EFI/BOOT/BOOTX64.EFI had been replaced"*"restored LamBoot's copy from EFI/LamBoot/shimx64.efi"* ]]
    [ ! -s "$EBM_LOG" ]
    [ ! -e "${G_ESP}/EFI/BOOT/BOOTX64.EFI.lamboot-tmp" ]
}

@test "flex: guard puts back a fallback loader that was deleted" {
    fallback_env
    rm "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    "$GUARD" --boot 2>/dev/null
    cmp -s "${G_ESP}/EFI/LamBoot/shimx64.efi" "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
}

@test "flex: guard is silent when LamBoot's fallback loader is intact" {
    fallback_env
    out=$("$GUARD" --boot 2>&1)
    [ -z "$out" ]
}

@test "sec: guard never touches a fallback loader LamBoot doesn't own" {
    guard_env
    printf '0003,0002,0000,0001' > "$EBM_ORDER"
    mkdir -p "${G_ESP}/EFI/BOOT"
    printf 'UBUNTU-SHIM' > "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    out=$("$GUARD" --apt 2>&1)
    [ "$(cat "${G_ESP}/EFI/BOOT/BOOTX64.EFI")" = UBUNTU-SHIM ]
    [ -z "$out" ]
}

@test "sec: guard leaves the fallback alone when no LamBoot binary matches the recorded hash" {
    fallback_env
    # The source changed since install (a hash mismatch on both sides), so
    # there's nothing known-good to restore from.
    printf 'UBUNTU-SHIM' > "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    printf 'CHANGED' > "${G_ESP}/EFI/LamBoot/shimx64.efi"
    out=$("$GUARD" --apt 2>&1)
    [ "$(cat "${G_ESP}/EFI/BOOT/BOOTX64.EFI")" = UBUNTU-SHIM ]
    [[ "$out" == *"no LamBoot binary on the ESP matches"* ]]
}

@test "sec: guard never touches the backup of the loader that was there before" {
    fallback_env
    printf 'ORIGINAL-DISTRO-SHIM' > "${G_ESP}/EFI/BOOT/BOOTX64.EFI.lamboot-backup"
    printf 'UBUNTU-SHIM' > "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    "$GUARD" --apt 2>/dev/null
    [ "$(cat "${G_ESP}/EFI/BOOT/BOOTX64.EFI.lamboot-backup")" = ORIGINAL-DISTRO-SHIM ]
    cmp -s "${G_ESP}/EFI/LamBoot/shimx64.efi" "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
}

@test "sec: guard doesn't restore the fallback when the ESP isn't mounted" {
    fallback_env
    printf 'UBUNTU-SHIM' > "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    export MOCK_MOUNTPOINT_RC=1
    "$GUARD" --boot 2>/dev/null
    [ "$(cat "${G_ESP}/EFI/BOOT/BOOTX64.EFI")" = UBUNTU-SHIM ]
}

@test "sec: guard --dry-run reports the fallback restore and writes nothing" {
    fallback_env
    printf 'UBUNTU-SHIM' > "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    out=$("$GUARD" --dry-run 2>&1)
    [[ "$out" == *"would restore EFI/BOOT/BOOTX64.EFI"* ]]
    [ "$(cat "${G_ESP}/EFI/BOOT/BOOTX64.EFI")" = UBUNTU-SHIM ]
}

@test "flex: one run restores both the fallback loader and BootOrder" {
    fallback_env
    printf '0002,0003,0000,0001' > "$EBM_ORDER"
    printf 'UBUNTU-SHIM' > "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    "$GUARD" --boot 2>/dev/null
    cmp -s "${G_ESP}/EFI/LamBoot/shimx64.efi" "${G_ESP}/EFI/BOOT/BOOTX64.EFI"
    [ "$(cat "$EBM_ORDER")" = "0003,0002,0000,0001" ]
}

@test "flex: under its systemd unit the guard logs each change once" {
    guard_env
    export LOGGER_LOG="${BATS_TEST_TMPDIR}/logger.log"
    printf '#!/usr/bin/env bash\necho "$*" >> "$LOGGER_LOG"\n' > "${MOCK_BIN}/logger"
    chmod +x "${MOCK_BIN}/logger"
    err="${BATS_TEST_TMPDIR}/journal-stream"
    : > "$err"
    JOURNAL_STREAM=$(stat -L -c '%d:%i' "$err") "$GUARD" --boot 2>>"$err"
    [ ! -e "$LOGGER_LOG" ]
    grep -qx "Boot0002 (Ubuntu) had been moved ahead of LamBoot; restored Boot0003 to first: BootOrder 0002,0003,0000,0001 -> 0003,0002,0000,0001" "$err"
}

@test "flex: an inherited JOURNAL_STREAM that isn't stderr still goes to logger" {
    guard_env
    export LOGGER_LOG="${BATS_TEST_TMPDIR}/logger.log"
    printf '#!/usr/bin/env bash\necho "$*" >> "$LOGGER_LOG"\n' > "${MOCK_BIN}/logger"
    chmod +x "${MOCK_BIN}/logger"
    JOURNAL_STREAM="1:1" "$GUARD" --apt 2>/dev/null
    grep -q "restored Boot0003 to first" "$LOGGER_LOG"
}

@test "sec: guard never shrinks BootOrder on an empty read" {
    # A BootOrder read that comes back empty would make LamBoot the only entry.
    guard_env
    cat > "${MOCK_BIN}/efibootmgr" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --bootorder ]; then echo "$*" >> "$EBM_LOG"; exit 0; fi
printf 'Boot0002* Ubuntu\tHD(1)/\\EFI\\ubuntu\\shimx64.efi\n'
printf 'Boot0003* LamBoot\tHD(1)/\\EFI\\LamBoot\\shimx64.efi\n'
EOF
    chmod +x "${MOCK_BIN}/efibootmgr"
    out=$("$GUARD" --apt 2>&1)
    [[ "$out" == *"couldn't read BootOrder"* ]]
    [ ! -s "$EBM_LOG" ]
}

@test "sec: guard promotes the active LamBoot entry, not an inactive duplicate" {
    guard_env
    cat > "${MOCK_BIN}/efibootmgr" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --bootorder ]; then echo "$*" >> "$EBM_LOG"; printf '%s' "$2" > "$EBM_ORDER"; exit 0; fi
echo "BootOrder: $(cat "$EBM_ORDER")"
printf 'Boot0001  LamBoot\tHD(9)/\\EFI\\LamBoot\\old.efi\n'
printf 'Boot0002* Ubuntu\tHD(1)/\\EFI\\ubuntu\\shimx64.efi\n'
printf 'Boot0003* LamBoot\tHD(1)/\\EFI\\LamBoot\\shimx64.efi\n'
EOF
    chmod +x "${MOCK_BIN}/efibootmgr"
    printf '0002,0001,0003' > "$EBM_ORDER"
    "$GUARD" --apt 2>/dev/null
    [ "$(cat "$EBM_ORDER")" = "0003,0002,0001" ]
}

# Two entries named LamBoot: The guard promotes the one that loads this ESP's
# recorded loader, not the first of that name.
two_lamboot_entries() {
    guard_env
    cat > "${MOCK_BIN}/efibootmgr" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --bootorder ]; then echo "$*" >> "$EBM_LOG"; printf '%s' "$2" > "$EBM_ORDER"; exit 0; fi
echo "BootOrder: $(cat "$EBM_ORDER")"
printf 'Boot0001* LamBoot\tHD(1,GPT,%s,0x800,0x100000)/File(%s)\n' "$OTHER_UUID" "$OTHER_PATH"
printf 'Boot0002* Ubuntu\tHD(1,GPT,aaaa,0x800,0x100000)/\\EFI\\ubuntu\\shimx64.efi\n'
printf 'Boot0003* LamBoot\tHD(1,GPT,aaaa,0x800,0x100000)/\\EFI\\LamBoot\\shimx64.efi\n'
EOF
    printf '0002,0001,0003' > "$EBM_ORDER"
    printf '#!/usr/bin/env bash\necho aaaa\n' > "${MOCK_BIN}/findmnt"
    chmod +x "${MOCK_BIN}/findmnt"
    export OTHER_UUID=aaaa OTHER_PATH='\EFI\LamBoot\shimx64.efi.bak'
}

@test "sec: a LamBoot entry that loads another file isn't promoted" {
    two_lamboot_entries
    "$GUARD" --apt 2>/dev/null
    [ "$(cat "$EBM_ORDER")" = "0003,0002,0001" ]
}

@test "sec: a LamBoot entry on another partition isn't promoted" {
    two_lamboot_entries
    export OTHER_UUID=bbbb OTHER_PATH='\EFI\LamBoot\shimx64.efi'
    "$GUARD" --apt 2>/dev/null
    [ "$(cat "$EBM_ORDER")" = "0003,0002,0001" ]
}

@test "sec: with only other disks' LamBoot entries, BootOrder is left alone" {
    two_lamboot_entries
    printf '#!/usr/bin/env bash\necho cccc\n' > "${MOCK_BIN}/findmnt"
    "$GUARD" --apt 2>/dev/null
    [ "$(cat "$EBM_ORDER")" = "0002,0001,0003" ]
}

