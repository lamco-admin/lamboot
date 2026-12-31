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
    printf 'cert of LamBoot Release Signing Key 2026' > "${SRC_DIR}/EFI/LamBoot/db.der"
    ESP="${BATS_TEST_TMPDIR}/esp"
    mkdir -p "${ESP}/${EFI_DIR}"
    OPT_ROOT=""
    ENROLLMENT_PENDING="${BATS_TEST_TMPDIR}/enrollment-pending.der"
    OPT_NO_SHIM=0
    OPT_NO_MOK=0
    OPT_NO_PROMPT=0
    OPT_SIGNED=1
    OPT_DRY_RUN=0
    OPT_JSON=1
    SECURE_BOOT=1
    MANIFEST_ENTRIES=()

    # The machines here start LamBoot through shim.
    no_shim_in_use() { return 1; }

    MOKUTIL_LOG="${BATS_TEST_TMPDIR}/mokutil.log"
    : > "$MOKUTIL_LOG"
    MOCK_DB="$MS_KEYS"
    MOCK_ENROLLED="$CANONICAL_MOK"
    MOCK_NEW=""
    OPT_MOK_PASSWORD_STDIN=0
    MOK_PASSWORD=""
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
    --timeout) exit "${MOCK_TIMEOUT_RC:-0}" ;;
    --revoke-import) exit "${MOCK_REVOKE_RC:-0}" ;;
    --import)
        cat > /dev/null
        [ -n "$MOCK_IMPORT_OUT" ] && echo "$MOCK_IMPORT_OUT"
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
    mok_enroll_capture
    set +o pipefail
}

# mok_enroll_capture — mok_enroll, keeping what the installer printed in
# $output, in this shell so the mock's log and the functions' state carry over.
mok_enroll_capture() {
    set -o pipefail
    output="$(install_mok_enrollment < /dev/null 2>&1)" && status=0 || status=$?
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
    if [ "${1:-}" = service ]; then
        # What /dev/tty is to a service: test -w says yes, opening it fails.
        python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "${FW}/tty"
    else
        : > "${FW}/tty"
    fi
    printf '%s' "${STAGED_CERT:-cert of LamBoot Release Signing Key 2026}" > "${FW}/var/lib/lamboot/pending-mok.der"
    local s
    s=$(<"${TARGET}/etc/lamboot/first-boot-nvram.sh")
    [ -n "$s" ]
    s=${s//\/sys\/firmware\/efi/${FW}/sys/firmware/efi}
    s=${s//\/var\/lib\/lamboot/${FW}/var/lib/lamboot}
    s=${s//\/var\/log/${FW}/var/log}
    s=${s//\/dev\/tty/${FW}/tty}
    s=${s//\/dev\/console/${FW}/console}
    printf '%s\n' "$s" > "${BATS_TEST_TMPDIR}/first-boot.sh"
    printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n' "${BATS_TEST_TMPDIR}/lbi" > "${MOCK_BIN}/lamboot-install"
    chmod +x "${MOCK_BIN}/lamboot-install"
    printf '#!/usr/bin/env bash\nprintf "Boot0001* LamBoot\\tHD(1,GPT)\\n"\n' > "${MOCK_BIN}/efibootmgr"
    printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n' "${BATS_TEST_TMPDIR}/systemctl.log" > "${MOCK_BIN}/systemctl"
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
    # The password never goes into the persistent log.
    [ -s "${FW}/tty" ]
    if grep -qF "ONE-TIME PASSWORD" "${FW}/var/log/lamboot-first-boot.log"; then return 1; fi
}

@test "flex: a service without a terminal still tells the person the enrollment password" {
    local code
    run_first_boot service
    imported
    code=$(<"${FW}/var/lib/lamboot/enrollment-password")
    [ "${#code}" -eq 16 ]
    [ "$(stat -c %a "${FW}/var/lib/lamboot/enrollment-password")" = 600 ]
    grep -qF "ONE-TIME PASSWORD: ${code}" "${FW}/console"
    grep -qF "enrollment-password" "${FW}/var/log/lamboot-first-boot.log"
    if grep -qF "$code" "${FW}/var/log/lamboot-first-boot.log"; then return 1; fi
    # The guard tells a missed prompt by this copy.
    cmp "${FW}/var/lib/lamboot/enrollment-pending.der" "${FW}/var/lib/lamboot/pending-mok.der"
}

next_start() { bash "${BATS_TEST_TMPDIR}/first-boot.sh"; }
switched_off() { grep -q 'disable lamboot-first-boot' "${BATS_TEST_TMPDIR}/systemctl.log" 2>/dev/null; }

@test "flex: once the key is enrolled, the next start makes LamBoot the default and forgets the password" {
    run_first_boot
    if switched_off; then return 1; fi
    # mokutil's answer for an enrolled key.
    awk '{ sub(/is not enrolled/, "is already enrolled"); print }' "${MOCK_BIN}/mokutil" > "${BATS_TEST_TMPDIR}/m"
    cat "${BATS_TEST_TMPDIR}/m" > "${MOCK_BIN}/mokutil"
    next_start
    grep -q -- '--update .*--no-prompt' "${BATS_TEST_TMPDIR}/lbi"
    [ ! -e "${FW}/var/lib/lamboot/enrollment-password" ]
    [ ! -e "${FW}/var/lib/lamboot/pending-mok.der" ]
    switched_off
}

@test "flex: a missed prompt is asked for again with the same password, three times in all" {
    local code n
    run_first_boot
    code=$(<"${FW}/var/lib/lamboot/enrollment-password")
    : > "${FW}/tty"
    next_start
    grep -qF "wasn't enrolled at the last start" "${FW}/tty"
    grep -qF "ONE-TIME PASSWORD: ${code}" "${FW}/tty"
    if switched_off; then return 1; fi
    next_start
    next_start
    n=$(grep -c -- '--import' "$MOKUTIL_LOG")
    [ "$n" -eq 3 ]
    switched_off
}

# The state after an installation from outside, with no lamboot-install inside.
without_the_tool() {
    run_first_boot
    rm -f "${MOCK_BIN}/lamboot-install" "${FW}/var/lib/lamboot/first-boot-done"
    restrict_tools_excluding lamboot-install
    mkdir -p "${FW}/esp/EFI/LamBoot"
    : > "${FW}/esp/EFI/LamBoot/shimx64.efi"
    : > "${FW}/esp/EFI/LamBoot/lambootx64.efi"
    awk -v e="${FW}/esp" '/^ESP=/ { print "ESP=\"" e "\""; next } { print }' "${BATS_TEST_TMPDIR}/first-boot.sh" > "${BATS_TEST_TMPDIR}/fb"
    cat "${BATS_TEST_TMPDIR}/fb" > "${BATS_TEST_TMPDIR}/first-boot.sh"
    printf '#!/usr/bin/env bash\necho /dev/sda1\n' > "${MOCK_BIN}/findmnt"
    printf '#!/usr/bin/env bash\ncase "$*" in *PKNAME*) echo /dev/sda ;; *PARTN*) echo 1 ;; *PARTUUID*) echo aaaa-bbbb ;; esac\n' > "${MOCK_BIN}/lsblk"
    export NV="${BATS_TEST_TMPDIR}/nv"
    printf 'BootCurrent: 0004\nBootOrder: 0004,0001\nBoot0001* PXE\nBoot0004* neon\tHD(1,GPT,AAAA-BBBB,0x800,0x1)\n' > "$NV"
    cat > "${MOCK_BIN}/efibootmgr" <<'EOS'
#!/usr/bin/env bash
case "$1" in
    --create) echo "$*" > "${NV}.create"; { echo "BootOrder: 0005,0004,0001"; grep -v BootOrder "$NV"; echo "Boot0005* LamBoot"; } > "${NV}.n"; cat "${NV}.n" > "$NV" ;;
    --bootnext) echo "$2" > "${NV}.next" ;;
    --bootorder) { echo "BootOrder: $2"; grep -v BootOrder "$NV"; } > "${NV}.n"; cat "${NV}.n" > "$NV" ;;
    *) cat "$NV" ;;
esac
EOS
    chmod +x "${MOCK_BIN}"/{findmnt,lsblk,efibootmgr}
}

@test "flex: a system without lamboot-install gets its entry from efibootmgr, and the next start goes through the one that works" {
    without_the_tool
    next_start
    grep -qF -- '--disk /dev/sda --part 1 --loader \EFI\LamBoot\shimx64.efi' "${NV}.create"
    grep -qx 'BootOrder: 0005,0004,0001' "$NV"
    [ "$(cat "${NV}.next")" = 0004 ]
    # A start from a live medium isn't repeated.
    rm "${NV}.next"
    awk '{ sub(/AAAA-BBBB/, "CCCC"); print }' "$NV" > "${NV}.n"; cat "${NV}.n" > "$NV"
    next_start
    [ ! -e "${NV}.next" ]
    awk '{ sub(/is not enrolled/, "is already enrolled"); print }' "${MOCK_BIN}/mokutil" > "${BATS_TEST_TMPDIR}/m"
    cat "${BATS_TEST_TMPDIR}/m" > "${MOCK_BIN}/mokutil"
    next_start
    grep -qx 'BootOrder: 0005,0004,0001' "$NV"
}

@test "flex: without a key to enroll, that entry is first at once, unless --no-make-default was chosen" {
    without_the_tool
    cp "$NV" "${NV}.start"
    rm "${FW}/var/lib/lamboot/pending-mok.der"
    next_start
    grep -qx 'BootOrder: 0005,0004,0001' "$NV"
    cat "${NV}.start" > "$NV"
    rm -f "${FW}/var/lib/lamboot/first-boot-done"
    awk -v m="/etc/lamboot/no-make-default" -v n="${FW}/no-default" '{ while (i = index($0, m)) $0 = substr($0, 1, i - 1) n substr($0, i + length(m)); print }' "${BATS_TEST_TMPDIR}/first-boot.sh" > "${BATS_TEST_TMPDIR}/fb"
    cat "${BATS_TEST_TMPDIR}/fb" > "${BATS_TEST_TMPDIR}/first-boot.sh"
    : > "${FW}/no-default"
    next_start
    grep -qx 'BootOrder: 0004,0005,0001' "$NV"
}

@test "sec: a request that's still waiting isn't made again" {
    run_first_boot
    export MOCK_NEW="$LLC_KEY"
    next_start
    [ "$(grep -c -- '--import' "$MOKUTIL_LOG")" -eq 1 ]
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

@test "flex: openSUSE's MokManager.efi keeps the name its shim asks for" {
    mkdir -p "${BATS_TEST_TMPDIR}/usr/share/efi/x86_64"
    printf 'shim' > "${BATS_TEST_TMPDIR}/usr/share/efi/x86_64/shim.efi"
    printf 'suse' > "${BATS_TEST_TMPDIR}/usr/share/efi/x86_64/MokManager.efi"
    lbq install_mokmanager "${BATS_TEST_TMPDIR}/usr/share/efi/x86_64/shim.efi"
    [ "$(cat "${ESP}/${EFI_DIR}/MokManager.efi")" = "suse" ]
    [ ! -e "${ESP}/${EFI_DIR}/mmx64.efi" ]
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

# The refusal says LamBoot was left as it is, so nothing may be written before
# it: not phase 3b's backup (--replace) and not phase 4's directories. The only
# thing a refused update does is put MokManager beside LamBoot's shim.

# refused_update ARG... — main with Secure Boot on, no --root, the phases that
# only look around stubbed, and phase 3b replaced by a marker so a real run
# can't write into the host's /root. No --root, so the lock would be the host's
# own and shared by every test that runs at once.
refused_update() {
    export LB_SRC="$SRC_DIR" LB_ESP="$ESP" LB_ROOTDIR="${BATS_TEST_TMPDIR}/rootdir" \
           LB_SHIM="${ESP}/EFI/fedora/shimx64.efi"
    mkdir -p "$LB_ROOTDIR"
    output=$(bash -c '
        source "$1"; shift
        phase1_detect_environment() { ARCH=x86_64; EFI_SUFFIX=x64; SRC_DIR="$LB_SRC"; ESP="$LB_ESP"; SECURE_BOOT=1; }
        phase2_assess_drivers() { :; }
        phase3_discover_entries() { :; }
        phase3b_backup_and_migrate() { : > "$LB_ROOTDIR/phase3b-ran"; }
        is_proxmox_host() { return 1; }
        warn_other_installer_copies() { :; }
        acquire_esp_lock() { :; }
        find_distro_shim() { SHIM_SOURCE="$LB_SHIM"; }
        main "$@"' _ "$LAMBOOT_INSTALL" "$@" 2>&1) && status=0 || status=$?
}

# The bytes and layout under DIR, for a before and after comparison.
tree_hash() {
    (cd "$1" && find . | sort && find . -type f -exec sha256sum {} + | sort)
}

@test "sec: a refused update writes nothing, not even the --replace backup or the empty directories" {
    : > "${ESP}/${EFI_DIR}/lambootx64.efi"
    before=$(tree_hash "$ESP")
    refused_update --update --replace --no-prompt --signed --esp "$ESP"
    [ "$status" -eq 7 ]
    [[ "$output" == *"LamBoot itself was left as it is"* ]]
    [ ! -e "${LB_ROOTDIR}/phase3b-ran" ]
    [ "$before" = "$(tree_hash "$ESP")" ]
    [ ! -e "${ESP}/${EFI_DIR}/drivers" ]
    [ ! -e "${ESP}/loader" ]
}

@test "sec: a refused update's only change is MokManager beside LamBoot's shim" {
    : > "${ESP}/${EFI_DIR}/lambootx64.efi"
    printf 'shim' > "${ESP}/${EFI_DIR}/shimx64.efi"
    mkdir -p "${ESP}/EFI/fedora"
    printf 'shim' > "${ESP}/EFI/fedora/shimx64.efi"
    printf 'mm' > "${ESP}/EFI/fedora/mmx64.efi"
    before=$(tree_hash "$ESP")
    refused_update --update --replace --no-prompt --signed --esp "$ESP"
    [ "$status" -eq 7 ]
    [ ! -e "${LB_ROOTDIR}/phase3b-ran" ]
    [ "$(cat "${ESP}/${EFI_DIR}/mmx64.efi")" = "mm" ]
    rm "${ESP}/${EFI_DIR}/mmx64.efi"
    [ "$before" = "$(tree_hash "$ESP")" ]
}

# ===========================================================================
# MokManager waits for a key, and a new password replaces a staged request
#
# MokManager shows "Press any key to perform MOK management" for 10 seconds,
# and when nobody presses one it drops every pending request and boots on.
# Shim then refuses LamBoot, and an install with no other loader doesn't boot
# without live media (0.17.1 testing, Calamares run E). `mokutil --timeout -1`
# skips the countdown.
#
# A second install in the same session with a different password kept the
# first staged request, because a staged request counted as done. MokManager
# then asked for the first password (Calamares run D, third install).
# ===========================================================================

# before A B — whether the first mokutil call matching A comes before the first
# matching B in the log.
before() {
    local a b
    a=$(grep -n -m1 -- "$1" "$MOKUTIL_LOG" | cut -d: -f1)
    b=$(grep -n -m1 -- "$2" "$MOKUTIL_LOG" | cut -d: -f1)
    [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}

called() {
    grep -q -- "$1" "$MOKUTIL_LOG"
}

not_called() {
    if called "$1"; then return 1; fi
}

@test "flex: staging with the password from standard input makes MokManager wait" {
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='Login Pass 1'
    mok_enroll
    imported
    before '--import' '--timeout -1'
}

@test "flex: the interactive import makes MokManager wait too" {
    mok_enroll
    imported
    before '--import' '--timeout -1'
}

@test "sec: a failed import doesn't set the timeout, since nothing is staged" {
    MOCK_IMPORT_RC=1
    export MOCK_IMPORT_RC
    mok_enroll
    not_called '--timeout'
}

@test "flex: a mokutil that refuses --timeout doesn't fail the install, and the install says so" {
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='Login Pass 1' OPT_JSON=0
    MOCK_TIMEOUT_RC=1
    export MOCK_TIMEOUT_RC
    mok_enroll_capture
    [ "$status" -eq 0 ]
    imported
    [[ "$output" == *"times out after 10 seconds"* ]]
}

@test "sec: a request staged earlier is withdrawn and staged again with the new password" {
    MOCK_NEW="$LLC_KEY"
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='New Pass 2'
    mok_enroll
    called '--revoke-import'
    before '--revoke-import' '--import'
    before '--import' '--timeout -1'
}

@test "flex: with no password handed over, a staged request is still left alone" {
    MOCK_NEW="$LLC_KEY"
    mok_enroll
    not_imported
    not_called '--revoke-import'
}

@test "sec: a staged request that holds other keys is left, with a warning, even for a new password" {
    MOCK_NEW="${CANONICAL_MOK}"$'\n'"${LLC_KEY}"
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='New Pass 2' OPT_JSON=0
    mok_enroll_capture
    [ "$status" -eq 0 ]
    not_called '--revoke-import'
    not_imported
    [[ "$output" == *"mokutil can only withdraw the whole request"* ]]
}

@test "sec: a request that can't be withdrawn is left, and nothing is imported over it" {
    MOCK_NEW="$LLC_KEY"
    MOCK_REVOKE_RC=1
    export MOCK_REVOKE_RC
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='New Pass 2' OPT_JSON=0
    mok_enroll_capture
    [ "$status" -eq 0 ]
    called '--revoke-import'
    not_imported
    [[ "$output" == *"Couldn't withdraw the staged MOK request"* ]]
}

@test "sec: a dry run withdraws, imports and sets nothing" {
    MOCK_NEW="$LLC_KEY"
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='New Pass 2' OPT_DRY_RUN=1
    mok_enroll
    not_called '--revoke-import'
    not_called '--timeout'
    not_imported
}

@test "flex: at first boot, the staged import makes MokManager wait as well" {
    run_first_boot
    imported
    before '--import' '--timeout -1'
}

@test "flex: a staged request is recorded for the guard, and the certificate is named at the ESP's root" {
    MOCK_ENROLLED=""
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='Pass 1'
    # Not in a subshell: The manifest rows have to be seen.
    install_mok_enrollment < /dev/null > /dev/null 2>&1
    cmp "$ENROLLMENT_PENDING" "${ESP}/${EFI_DIR}/db.der"
    cmp "${ESP}/lamboot-certificate.der" "${ESP}/${EFI_DIR}/db.der"
    [[ " ${MANIFEST_ENTRIES[*]} " == *"lamboot-certificate.der"* ]]
}

@test "sec: nothing is recorded as pending when nothing was staged" {
    MOCK_DB="${MS_KEYS}"$'\n'"${LLC_KEY}"
    MOCK_ENROLLED=""
    mok_enroll
    [ ! -e "$ENROLLMENT_PENDING" ]
}

@test "sec: an import that mokutil skips because the cert is already staged isn't reported as staged" {
    MOCK_IMPORT_OUT='SKIP: /boot/efi/EFI/LamBoot/db.der is already in the enrollment request'
    export MOCK_IMPORT_OUT
    OPT_MOK_PASSWORD_STDIN=1 MOK_PASSWORD='New Pass 2' OPT_JSON=0
    mok_enroll_capture
    [ "$status" -eq 0 ]
    [[ "$output" == *"left the staged request as it was"* ]]
    [[ "$output" != *"MOK enrollment staged with the password"* ]]
    called '--timeout'
    [ "$(grep -c -- '--import' "$MOKUTIL_LOG")" -eq 1 ]
}

# ===========================================================================
# A LamBoot signed by somebody else: a distribution, or the owner
# ===========================================================================

# own_cert: the package ships another signer's certificate. Sets OWN_KEY to what
# mokutil lists for it.
own_cert() {
    printf 'certificate of Some Distribution' > "${SRC_DIR}/EFI/LamBoot/db.der"
    local sum
    sum=$(sha1sum < "${SRC_DIR}/EFI/LamBoot/db.der" | sed 's/ .*//; s/../&:/g; s/:$//')
    OWN_KEY="[key 2]
SHA1 Fingerprint: ${sum}
        Subject: CN=Some Distribution Secure Boot"
}

@test "flex: another signer's enrolled certificate is recognized by its fingerprint" {
    own_cert
    export MOCK_ENROLLED="${CANONICAL_MOK}
${OWN_KEY}"
    lamboot_cert_trusted_by_shim
    mok_enroll
    [ "$status" -eq 0 ]
    not_imported
}

@test "sec: an enrolled release certificate doesn't vouch for another signer's LamBoot" {
    own_cert
    export MOCK_ENROLLED="$LLC_KEY"
    ! lamboot_cert_trusted_by_shim || return 1
}

@test "flex: an unattended update of an enrolled own-key LamBoot isn't refused" {
    own_cert
    export MOCK_DB="$OWN_KEY"
    ARCH=x86_64 OPT_UPDATE=1 OPT_NO_PROMPT=1
    printf 'loader' > "${ESP}/${EFI_DIR}/$(efi_binary)"
    refuse_unattended_update_shim_would_reject
}

@test "sec: at first boot, the release cert in db doesn't drop another signer's staged enrollment" {
    MOCK_DB="${MS_KEYS}"$'\n'"${APRIL_KEY}"
    STAGED_CERT="certificate of Some Distribution" run_first_boot
    imported
}

@test "flex: an update that enrolls nothing keeps the published certificate in the manifest" {
    local how rel
    printf 'cert' > "${ESP}/${EFI_DIR}/db.der"
    printf 'cert' > "${ESP}/${ENROLL_CERT_NAME}"
    printf 'sha256:x  %s\nsha256:x  %s\n' "${EFI_DIR}/db.der" "$ENROLL_CERT_NAME" > "${ESP}/${MANIFEST_PATH}"
    for how in "OPT_NO_MOK=1" "SECURE_BOOT=0" "OPT_NO_SHIM=1"; do
        OPT_NO_MOK=0 SECURE_BOOT=1 OPT_NO_SHIM=0 MANIFEST_ENTRIES=()
        declare -g "$how"
        install_mok_enrollment
        [ "${#MANIFEST_ENTRIES[@]}" -eq 2 ]
    done
}

@test "sec: a certificate the installer didn't put there isn't claimed" {
    printf 'mine' > "${ESP}/${EFI_DIR}/db.der"
    printf '# none\n' > "${ESP}/${MANIFEST_PATH}"
    OPT_NO_MOK=1
    install_mok_enrollment
    [ "${#MANIFEST_ENTRIES[@]}" -eq 0 ]
}
