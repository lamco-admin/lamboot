#!/usr/bin/env bats
#
# MOK enrollment is staged only where shim doesn't already trust LamBoot. Up
# to 0.16.5 only the MOK lists were asked, so a machine trusting LamBoot
# through firmware db (every Proxmox VM made from LamBoot's OVMF vars) had an
# enrollment staged on each install or update, and its next boot stopped at
# the blue MokManager screen for a key it never needed.
#
# flexibility: LamBoot's cert in firmware db, the older April cert as well as
#   the current one, means no enrollment, whether the install runs on the
#   machine or the first-boot script decides after a --root install.
# security: a machine whose db doesn't hold LamBoot's cert still gets the
#   enrollment, and under --root the live system's db never decides for the
#   target, which may boot on another machine.
#
# The installer runs under pipefail, which helper.bash turns off for bats, so
# install_mok_enrollment runs here with it back on, and the mock prints the
# rest of a certificate dump after each list, as mokutil does. On VM 120 a
# check piping mokutil into grep -q failed that way: grep stopped at the match
# and mokutil died of SIGPIPE.

load helper

# What mokutil 0.7.2 prints for --db on a VM made from LamBoot's OVMF vars
# (VM 120, 2026-10-17), trimmed to the lines it prints per key.
MS_KEYS='[key 1]
SHA1 Fingerprint: 58:0a:6f:4c:c4:e4:b6:69:b9:eb:dc:1b:2b:3e:08:7b:80:d0:67:8d
        Subject: C=US, ST=Washington, L=Redmond, O=Microsoft Corporation, CN=Microsoft Windows Production PCA 2011
[key 2]
SHA1 Fingerprint: 46:de:f6:3b:5c:e6:1c:f8:ba:0d:e2:e6:63:9c:10:19:d0:ed:14:f3
        Subject: C=US, ST=Washington, L=Redmond, O=Microsoft Corporation, CN=Microsoft Corporation UEFI CA 2011'
APRIL_KEY='[key 3]
SHA1 Fingerprint: ea:ce:83:d7:ad:ef:24:b2:46:22:f9:e3:14:d6:70:b2:d0:e4:4f:dc
        Subject: C=US, ST=IL, O=Lamco Development, OU=LamBoot, CN=LamBoot Release Signing Key 2026/emailAddress=office@lamco.io'
LLC_KEY='[key 3]
        Subject: C=US, ST=IL, O=Lamco Development LLC, OU=LamBoot, CN=LamBoot Release Signing Key 2026/emailAddress=office@lamco.io'
CANONICAL_MOK='[key 1]
        Subject: C=GB, ST=Isle of Man, L=Douglas, O=Canonical Ltd., CN=Canonical Ltd. Master Certificate Authority'

setup() {
    setup_mock_path
    load_installer
    set +u
    TARGET="${BATS_TEST_TMPDIR}/target"
    SRC_DIR="${BATS_TEST_TMPDIR}/src"
    mkdir -p "${SRC_DIR}/EFI/LamBoot" "${TARGET}"
    printf 'cert' > "${SRC_DIR}/EFI/LamBoot/db.der"
    ESP="${BATS_TEST_TMPDIR}/esp"
    mkdir -p "${ESP}/${EFI_DIR}"
    OPT_ROOT=""
    OPT_NO_SHIM=0
    OPT_NO_MOK=0
    OPT_NO_PROMPT=0
    OPT_SIGNED=1
    OPT_DRY_RUN=0
    OPT_JSON=1
    SECURE_BOOT=1
    MANIFEST_ENTRIES=()

    MOKUTIL_LOG="${BATS_TEST_TMPDIR}/mokutil.log"
    : > "$MOKUTIL_LOG"
    MOCK_DB="$MS_KEYS"
    MOCK_ENROLLED="$CANONICAL_MOK"
    MOCK_NEW=""
    export MOKUTIL_LOG MOCK_DB MOCK_ENROLLED MOCK_NEW
    cat > "${MOCK_BIN}/mokutil" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$MOKUTIL_LOG"
# The rest of each certificate dump: more than a pipe holds, so a reader that
# stops early leaves mokutil writing into a closed pipe.
rest_of_dump() {
    local i
    for ((i = 0; i < 2000; i++)); do
        echo "        Signature Algorithm: sha256WithRSAEncryption"
    done
}
case "$1" in
    --db) printf '%s\n' "$MOCK_DB"; rest_of_dump ;;
    --list-enrolled) printf '%s\n' "$MOCK_ENROLLED"; rest_of_dump ;;
    --list-new) [ -n "$MOCK_NEW" ] && printf '%s\n' "$MOCK_NEW" ;;
    --test-key) echo "$2 is not enrolled" ;;
    --import)
        cat > /dev/null
        # Keep the hash a --hash-file request carried; the installer deletes the file.
        prev=""
        for a in "$@"; do
            [ "$prev" = "--hash-file" ] && cp "$a" "${MOKUTIL_LOG}.hash"
            prev="$a"
        done
        exit "${MOCK_IMPORT_RC:-0}" ;;
esac
exit 0
EOF
    chmod +x "${MOCK_BIN}/mokutil"
}

imported() {
    grep -q -- '--import' "$MOKUTIL_LOG"
}

# mok_enroll — run install_mok_enrollment under pipefail, as the installer does.
mok_enroll() {
    # mokutil --import reads its password from the terminal, so the mock drains
    # stdin; close it here, or the test hangs whenever bats' stdin stays open.
    set -o pipefail
    lbq install_mok_enrollment < /dev/null
    set +o pipefail
}

# not_imported — a plain `! imported` would never fail a test: errexit ignores
# a negated command.
not_imported() {
    if imported; then return 1; fi
}

# ===========================================================================
# install_mok_enrollment on the machine itself
# ===========================================================================

@test "flex: a machine whose firmware db holds LamBoot's cert gets no MOK enrollment" {
    MOCK_DB="${MS_KEYS}"$'\n'"${LLC_KEY}"
    mok_enroll
    not_imported
    [ -f "${ESP}/${EFI_DIR}/db.der" ]
}

@test "flex: the April cert in firmware db counts as well as the current one" {
    MOCK_DB="${MS_KEYS}"$'\n'"${APRIL_KEY}"
    mok_enroll
    not_imported
}

@test "sec: a machine whose db holds only Microsoft's keys still gets the enrollment" {
    mok_enroll
    imported
}

@test "flex: LamBoot's cert already in MOK still means no enrollment" {
    MOCK_ENROLLED="${CANONICAL_MOK}"$'\n'"${APRIL_KEY}"
    mok_enroll
    not_imported
}

@test "sec: under --root the live system's db doesn't decide; the cert is staged for first boot" {
    OPT_ROOT="$TARGET"
    ESP="${TARGET}/boot/efi"
    mkdir -p "${ESP}/${EFI_DIR}"
    MOCK_DB="${MS_KEYS}"$'\n'"${APRIL_KEY}"
    mok_enroll
    [ -f "${TARGET}/var/lib/lamboot/pending-mok.der" ]
    not_imported
}

# ===========================================================================
# The first-boot script, which decides for a --root install on the target
# ===========================================================================

# run_first_boot — stage the first-boot script into $TARGET, point its fixed
# paths into $FW, and run it once.
run_first_boot() {
    OPT_ROOT="$TARGET"
    stage_first_boot_script > /dev/null 2>&1
    FW="${BATS_TEST_TMPDIR}/fw"
    mkdir -p "${FW}/sys/firmware/efi/efivars" "${FW}/var/lib/lamboot" "${FW}/var/log"
    : > "${FW}/tty"
    printf 'cert' > "${FW}/var/lib/lamboot/pending-mok.der"
    local s
    s=$(<"${TARGET}/etc/lamboot/first-boot-nvram.sh")
    [ -n "$s" ]
    s=${s//\/sys\/firmware\/efi/${FW}/sys/firmware/efi}
    s=${s//\/var\/lib\/lamboot/${FW}/var/lib/lamboot}
    s=${s//\/var\/log/${FW}/var/log}
    s=${s//\/dev\/tty/${FW}/tty}
    printf '%s\n' "$s" > "${BATS_TEST_TMPDIR}/first-boot.sh"
    printf '#!/usr/bin/env bash\nprintf "Boot0001* LamBoot\\tHD(1,GPT)\\n"\n' > "${MOCK_BIN}/efibootmgr"
    printf '#!/usr/bin/env bash\nexit 0\n' > "${MOCK_BIN}/systemctl"
    chmod +x "${MOCK_BIN}/efibootmgr" "${MOCK_BIN}/systemctl"
    bash "${BATS_TEST_TMPDIR}/first-boot.sh"
}

@test "flex: at first boot, LamBoot's cert in the target's db drops the staged enrollment" {
    MOCK_DB="${MS_KEYS}"$'\n'"${APRIL_KEY}"
    run_first_boot
    not_imported
    [ ! -e "${FW}/var/lib/lamboot/pending-mok.der" ]
    grep -qF "already in firmware db" "${FW}/var/log/lamboot-first-boot.log"
}

@test "sec: at first boot, a target whose db lacks LamBoot's cert still gets the enrollment" {
    run_first_boot
    imported
    [ -e "${FW}/var/lib/lamboot/pending-mok.der" ]
    # The password goes to the console only, never into the persistent log.
    [ -s "${FW}/tty" ]
    if grep -qF "ONE-TIME PASSWORD" "${FW}/var/log/lamboot-first-boot.log"; then return 1; fi
}

# ===========================================================================
# Unattended runs where shim doesn't trust LamBoot's cert yet
# ===========================================================================

unattended_update() {
    OPT_UPDATE=1
    OPT_NO_PROMPT=1
    ARCH=x86_64
    : > "${ESP}/${EFI_DIR}/lambootx64.efi"
}

@test "sec: an unattended update is refused when shim wouldn't start the new LamBoot" {
    unattended_update
    lb refuse_unattended_update_shim_would_reject
    [ "$status" -eq 7 ]
    OPT_JSON=0
    msg=$( (refuse_unattended_update_shim_would_reject) 2>&1 || true)
    [[ "$msg" == *"mokutil --import"* ]]
}

@test "flex: the same update goes ahead once the cert is enrolled as a MOK" {
    unattended_update
    MOCK_ENROLLED="${CANONICAL_MOK}"$'\n'"${LLC_KEY}"
    lb refuse_unattended_update_shim_would_reject
    [ "$status" -eq 0 ]
}

@test "flex: and when firmware db holds the cert" {
    unattended_update
    MOCK_DB="${MS_KEYS}"$'\n'"${LLC_KEY}"
    lb refuse_unattended_update_shim_would_reject
    [ "$status" -eq 0 ]
}

@test "sec: a request that is only pending doesn't count as trust" {
    unattended_update
    MOCK_NEW="$LLC_KEY"
    lb refuse_unattended_update_shim_would_reject
    [ "$status" -eq 7 ]
}

@test "flex: an attended update, a fresh install, --no-mok and --root are never refused" {
    unattended_update; OPT_NO_PROMPT=0
    lb refuse_unattended_update_shim_would_reject
    [ "$status" -eq 0 ]
    unattended_update; rm -f "${ESP}/${EFI_DIR}/lambootx64.efi"
    lb refuse_unattended_update_shim_would_reject
    [ "$status" -eq 0 ]
    unattended_update; OPT_NO_MOK=1
    lb refuse_unattended_update_shim_would_reject
    [ "$status" -eq 0 ]
    OPT_NO_MOK=0; OPT_ROOT="$TARGET"
    lb refuse_unattended_update_shim_would_reject
    [ "$status" -eq 0 ]
}

@test "sec: an unattended fresh install doesn't put an entry shim refuses first" {
    OPT_NO_PROMPT=1
    OPT_SET_DEFAULT=1
    OPT_SET_DEFAULT_EXPLICIT=0
    PARTIAL_FAILURE=0
    set -o pipefail
    install_mok_enrollment < /dev/null > "${BATS_TEST_TMPDIR}/out" 2>&1
    set +o pipefail
    [ "$OPT_SET_DEFAULT" -eq 0 ]
    [ "$PARTIAL_FAILURE" -eq 1 ]
    not_imported
    if grep -q 'first-boot-nvram.sh' "${BATS_TEST_TMPDIR}/out"; then return 1; fi
}

@test "sec: a failed MOK import doesn't put an entry shim refuses first either" {
    # A run from a script: no --no-prompt, no terminal, no password on stdin.
    export MOCK_IMPORT_RC=1
    OPT_NO_PROMPT=0
    OPT_SET_DEFAULT=1
    OPT_SET_DEFAULT_EXPLICIT=0
    PARTIAL_FAILURE=0
    set -o pipefail
    install_mok_enrollment < /dev/null > "${BATS_TEST_TMPDIR}/out" 2>&1
    set +o pipefail
    imported
    [ "$OPT_SET_DEFAULT" -eq 0 ]
    [ "$PARTIAL_FAILURE" -eq 1 ]
    grep -q 'mokutil --import failed' "${BATS_TEST_TMPDIR}/out"
}

@test "flex: a MOK import that works leaves the default alone" {
    OPT_NO_PROMPT=0
    OPT_SET_DEFAULT=1
    OPT_SET_DEFAULT_EXPLICIT=0
    set -o pipefail
    install_mok_enrollment < /dev/null > /dev/null 2>&1
    set +o pipefail
    imported
    [ "$OPT_SET_DEFAULT" -eq 1 ]
}

@test "flex: --make-default by name is still honoured there" {
    OPT_NO_PROMPT=1
    OPT_SET_DEFAULT=1
    OPT_SET_DEFAULT_EXPLICIT=1
    set -o pipefail
    install_mok_enrollment < /dev/null > /dev/null 2>&1
    set +o pipefail
    [ "$OPT_SET_DEFAULT" -eq 1 ]
}

@test "flex: MokManager is copied beside LamBoot's copy of shim" {
    mkdir -p "${ESP}/EFI/fedora"
    printf 'shim' > "${ESP}/EFI/fedora/shimx64.efi"
    printf 'mm' > "${ESP}/EFI/fedora/mmx64.efi"
    lbq install_mokmanager "${ESP}/EFI/fedora/shimx64.efi"
    [ "$(cat "${ESP}/${EFI_DIR}/mmx64.efi")" = "mm" ]
}

@test "flex: the package directory's mmx64.efi.signed is taken under its plain name" {
    mkdir -p "${BATS_TEST_TMPDIR}/usr/lib/shim"
    printf 'shim' > "${BATS_TEST_TMPDIR}/usr/lib/shim/shimx64.efi.signed"
    printf 'mm2' > "${BATS_TEST_TMPDIR}/usr/lib/shim/mmx64.efi.signed"
    lbq install_mokmanager "${BATS_TEST_TMPDIR}/usr/lib/shim/shimx64.efi.signed"
    [ "$(cat "${ESP}/${EFI_DIR}/mmx64.efi")" = "mm2" ]
}

@test "sec: beside an unsigned build of the same name the signed MokManager wins" {
    # Debian's shim-signed: /usr/lib/shim has mmx64.efi (unsigned) and
    # mmx64.efi.signed. Shim refuses the unsigned one before the enrollment.
    mkdir -p "${BATS_TEST_TMPDIR}/usr/lib/shim"
    printf 'shim' > "${BATS_TEST_TMPDIR}/usr/lib/shim/shimx64.efi.signed"
    printf 'unsigned' > "${BATS_TEST_TMPDIR}/usr/lib/shim/mmx64.efi"
    printf 'signed' > "${BATS_TEST_TMPDIR}/usr/lib/shim/mmx64.efi.signed"
    lbq install_mokmanager "${BATS_TEST_TMPDIR}/usr/lib/shim/shimx64.efi.signed"
    [ "$(cat "${ESP}/${EFI_DIR}/mmx64.efi")" = "signed" ]
}

@test "sec: a shim with no MokManager beside it is not an error" {
    mkdir -p "${ESP}/EFI/x"
    printf 'shim' > "${ESP}/EFI/x/shimx64.efi"
    lbq install_mokmanager "${ESP}/EFI/x/shimx64.efi"
    [ "$status" -eq 0 ]
    [ ! -e "${ESP}/${EFI_DIR}/mmx64.efi" ]
}

@test "flex: the refused update still puts MokManager beside LamBoot's shim" {
    unattended_update
    OPT_JSON=0
    printf 'shim' > "${ESP}/${EFI_DIR}/shimx64.efi"
    find_distro_shim() { SHIM_SOURCE="${ESP}/EFI/fedora/shimx64.efi"; }
    mkdir -p "${ESP}/EFI/fedora"
    printf 'shim' > "${ESP}/EFI/fedora/shimx64.efi"
    printf 'mm' > "${ESP}/EFI/fedora/mmx64.efi"
    (refuse_unattended_update_shim_would_reject) > /dev/null 2>&1 || true
    [ "$(cat "${ESP}/${EFI_DIR}/mmx64.efi")" = "mm" ]
}
