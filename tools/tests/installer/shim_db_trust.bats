#!/usr/bin/env bats
#
# A shim is copied into \EFI\LamBoot only if firmware db trusts a CA that
# signed it. Up to 0.17.0 the installer checked only that the file was a
# genuine shim, so a distribution's shim signed by "Microsoft UEFI CA 2023"
# alone was copied onto a machine whose db holds only the 2011 CA, the
# firmware refused it at boot, and LamBoot's entry stopped booting.
#
# flexibility: a shim with a signature db's CAs issued is used, whichever CA
#   (2011, 2023, both, an owner's own); without mokutil the db variable is read;
#   when db can't be asked (no openssl, nothing listed, --root) the installer does what it did before;
#   a db dump past 64 KB is read in full under the installer's pipefail.
# security: a shim db doesn't trust is never copied. Another shim the
#   distribution provides that db trusts is used instead, or the shim LamBoot
#   installed before stays, or the entry points at LamBoot directly; the
#   Option ROM 2023 CA doesn't stand in for the UEFI CA 2023, and an unsigned
#   shim counts as untrusted.
#
# The fixtures are minimal PE32+ files whose security directory holds real
# PKCS#7 SignedData made by openssl from throwaway CAs named as Microsoft's
# are. Nothing verifies the signatures; only who issued them is read.

load helper

# --- fixture builders -------------------------------------------------------

le16() { printf "$(printf '\\%03o\\%03o' $(( $1 & 255 )) $(( ($1 >> 8) & 255 )))"; }
le32() { le16 $(( $1 & 65535 )); le16 $(( ($1 >> 16) & 65535 )); }
zeros() { head -c "$1" /dev/zero; }

# make_sig NAME CA_SUBJECT LEAF_SUBJECT — $FX/NAME.p7, a DER PKCS#7 SignedData
# signed by a leaf certificate that a self-signed CA named CA_SUBJECT issued.
make_sig() {
    local d="${FX}/$1"
    mkdir -p "$d"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$d/ca.key" -out "$d/ca.crt" -days 30 -subj "$2" 2>/dev/null
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$d/leaf.key" -out "$d/leaf.csr" -subj "$3" 2>/dev/null
    openssl x509 -req -in "$d/leaf.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" \
        -set_serial 1 -days 30 -out "$d/leaf.crt" 2>/dev/null
    printf 'image digest' > "$d/content"
    openssl smime -sign -binary -nodetach -in "$d/content" -signer "$d/leaf.crt" \
        -inkey "$d/leaf.key" -outform DER -out "${FX}/$1.p7" 2>/dev/null
    [ -s "${FX}/$1.p7" ]
}

# build_shim OUT TAG SIG... — a minimal PE32+ that is_genuine_shim accepts (it
# carries shim's SBAT row), with each SIG as one WIN_CERTIFICATE entry in its
# security directory, padded to 8 bytes as signing tools pad them. TAG makes
# the bytes differ between fixtures.
build_shim() {
    local out="$1" tag="$2"; shift 2
    local table="${out}.table" sig len size
    : > "$table"
    for sig in "$@"; do
        len=$(( $(stat -c %s "$sig") + 8 ))
        { le32 "$len"; le16 512; le16 2; cat "$sig"; zeros $(( (8 - len % 8) % 8 )); } >> "$table"
    done
    size=$(stat -c %s "$table")
    {
        printf 'MZ'; zeros 58; le32 128      # e_lfanew = 128
        zeros 64; printf 'PE\0\0'            # PE signature at 128
        zeros 20                             # COFF header
        le16 523                             # optional header at 152: PE32+
        zeros 106
        le32 16                              # NumberOfRvaAndSizes
        zeros 32                             # directories 0-3
        if (( size )); then le32 512; else le32 0; fi
        le32 "$size"                         # directory 4: security
        zeros 88                             # directories 5-15
        printf 'shim,4,UEFI shim,shim,15.8,https://github.com/rhboot/shim\n%s\n' "$tag"
    } > "$out"
    zeros $(( 512 - $(stat -c %s "$out") )) >> "$out"
    cat "$table" >> "$out"
    rm -f "$table"
}

setup_file() {
    export FX="${BATS_FILE_TMPDIR}/fx"
    mkdir -p "$FX"
    make_sig ca2011 "/C=US/ST=Washington/L=Redmond/O=Microsoft Corporation/CN=Microsoft Corporation UEFI CA 2011" \
        "/C=US/ST=Washington/L=Redmond/O=Microsoft Corporation/CN=Microsoft Windows UEFI Driver Publisher"
    make_sig ca2023 "/C=US/O=Microsoft Corporation/CN=Microsoft UEFI CA 2023" \
        "/C=US/ST=Washington/L=Redmond/O=Microsoft Corporation/CN=Microsoft UEFI CA 2023 signer"
    make_sig owner "/O=Example Homelab/CN=Homelab Secure Boot CA" "/O=Example Homelab/CN=Homelab shim signer"
    build_shim "${FX}/shim-2011.efi" 2011 "${FX}/ca2011.p7"
    build_shim "${FX}/shim-2023.efi" 2023 "${FX}/ca2023.p7"
    build_shim "${FX}/shim-dual.efi" dual "${FX}/ca2011.p7" "${FX}/ca2023.p7"
    build_shim "${FX}/shim-2011-older.efi" older "${FX}/ca2011.p7"
    build_shim "${FX}/shim-owner.efi" owner "${FX}/owner.p7"
    build_shim "${FX}/shim-unsigned.efi" unsigned
    make_sig lamboot "/C=US/ST=IL/O=Lamco Development/OU=LamBoot/CN=LamBoot Release Signing Key 2026" \
        "/C=US/ST=IL/O=Lamco Development/OU=LamBoot/CN=LamBoot release build"
    build_shim "${FX}/lamboot-signed.efi" lamboot "${FX}/lamboot.p7"
    build_shim "${FX}/lamboot-owner.efi" lamboot-owner "${FX}/owner.p7"
    build_shim "${FX}/lamboot-next.efi" lamboot-next "${FX}/lamboot.p7"
    # The release's two certificates have one name (make_sig's CN), so a loader has the same line twice.
    build_shim "${FX}/lamboot-twice.efi" lamboot-twice "${FX}/lamboot.p7" "${FX}/lamboot.p7"
    build_shim "${FX}/lamboot-both.efi" lamboot-both "${FX}/lamboot.p7" "${FX}/owner.p7"
    build_shim "${FX}/lamboot-both-turned.efi" lamboot-both-turned "${FX}/owner.p7" "${FX}/lamboot.p7"
}

# What mokutil 0.7.2 prints per key for --db, trimmed (two
# machines, one with the 2023 CAs, 2026-10). Each Issuer line names who signed that
# db certificate, which db itself needn't hold.
DB_2011='[key 1]
SHA1 Fingerprint: 58:0a:6f:4c:c4:e4:b6:69:b9:eb:dc:1b:2b:3e:08:7b:80:d0:67:8d
        Issuer: C=US, ST=Washington, L=Redmond, O=Microsoft Corporation, CN=Microsoft Root Certificate Authority 2010
        Subject: C=US, ST=Washington, L=Redmond, O=Microsoft Corporation, CN=Microsoft Windows Production PCA 2011
[key 2]
SHA1 Fingerprint: 46:de:f6:3b:5c:e6:1c:f8:ba:0d:e2:e6:63:9c:10:19:d0:ed:14:f3
        Issuer: C=US, ST=Washington, L=Redmond, O=Microsoft Corporation, CN=Microsoft Corporation Third Party Marketplace Root
        Subject: C=US, ST=Washington, L=Redmond, O=Microsoft Corporation, CN=Microsoft Corporation UEFI CA 2011'
DB_2023='[key 3]
        Issuer: C=US, O=Microsoft Corporation, CN=Microsoft RSA Devices Root CA 2021
        Subject: C=US, O=Microsoft Corporation, CN=Microsoft UEFI CA 2023'
DB_OPTION_ROM_2023='[key 4]
        Issuer: C=US, O=Microsoft Corporation, CN=Microsoft RSA Devices Root CA 2021
        Subject: C=US, O=Microsoft Corporation, CN=Microsoft Option ROM UEFI CA 2023'
DB_OWNER='[key 1]
        Issuer: O=Example Homelab, CN=Homelab Secure Boot CA
        Subject: O=Example Homelab, CN=Homelab Secure Boot CA'

setup() {
    setup_mock_path
    export MOCK_FILE='shimx64.efi: PE32+ executable (EFI application) x86-64'
    mock_stdout_var file MOCK_FILE
    load_installer
    set +u
    # The real one writes the host's efivars.
    set_shim_retain_protocol() { :; }
    ARCH="x86_64"
    ESP="${BATS_TEST_TMPDIR}/esp"
    LB="${ESP}/${EFI_DIR}"
    mkdir -p "$LB" "${ESP}/EFI/ubuntu"
    printf 'lamboot' > "${LB}/lambootx64.efi"
    SHIM_PACKAGE_DIR="${BATS_TEST_TMPDIR}/usr-lib-shim"
    mkdir -p "$SHIM_PACKAGE_DIR"
    OPT_ROOT=""
    IS_CHROOT=0
    OPT_NO_SHIM=0
    OPT_DRY_RUN=0
    OPT_JSON=0
    OPT_VERBOSE=0
    SECURE_BOOT=1
    PARTIAL_FAILURE=0
    SHIM_SOURCE=""
    LAMBOOT_EFIVARS_DIR="${BATS_TEST_TMPDIR}/efivars"
    mkdir -p "$LAMBOOT_EFIVARS_DIR"
    MANIFEST_ENTRIES=()
    OPT_SET_DEFAULT=1
    OPT_SET_DEFAULT_EXPLICIT=0
    OPT_NO_EFI_ENTRY=0
    # NVRAM without a LamBoot entry, unless a test gives it one; never the
    # host's.
    MOCK_EFIBOOT=$'BootCurrent: 0002\nBootOrder: 0002'
    export MOCK_EFIBOOT
    mock_stdout_var efibootmgr MOCK_EFIBOOT

    MOKUTIL_LOG="${BATS_TEST_TMPDIR}/mokutil.log"
    : > "$MOKUTIL_LOG"
    MOCK_DB="$DB_2011"
    MOCK_DB_TAIL=0
    export MOKUTIL_LOG MOCK_DB MOCK_DB_TAIL
    cat > "${MOCK_BIN}/mokutil" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$MOKUTIL_LOG"
if [ "$1" = "--db" ]; then
    printf '%s\n' "$MOCK_DB"
    # The rest of each certificate dump, as mokutil prints it.
    for ((i = 0; i < MOCK_DB_TAIL; i++)); do
        echo "        Signature Algorithm: sha256WithRSAEncryption"
    done
fi
exit 0
EOF
    chmod +x "${MOCK_BIN}/mokutil"
}

# distro_shim FIXTURE — the distribution's shim on the ESP.
distro_shim() { cp "${FX}/$1" "${ESP}/EFI/ubuntu/shimx64.efi"; }

# chain — install_secure_boot_chain under the installer's pipefail. stdin is
# closed so nothing can wait on a terminal.
chain() {
    set -o pipefail
    lbq install_secure_boot_chain < /dev/null
    set +o pipefail
}

# same A B — byte-identical files. sha256sum, not cmp, because the tests that
# take tools away leave only the toolbox restrict_tools_excluding builds.
same() {
    [ -f "$1" ] && [ -f "$2" ] || return 1
    [ "$(sha256sum < "$1")" = "$(sha256sum < "$2")" ]
}
db_asked() { grep -q -- '--db' "$MOKUTIL_LOG"; }
db_not_asked() { if db_asked; then return 1; fi; }

# ===========================================================================
# Which shim gets installed
# ===========================================================================

@test "flex: a 2011-signed shim is used when db holds the 2011 CA" {
    distro_shim shim-2011.efi
    chain
    same "${FX}/shim-2011.efi" "${LB}/shimx64.efi"
    [ "$SHIM_SOURCE" = "${ESP}/EFI/ubuntu/shimx64.efi" ]
    [ "$PARTIAL_FAILURE" -eq 0 ]
    [ "$(efi_loader_path)" = '\EFI\LamBoot\shimx64.efi' ]
}

@test "sec: a 2023-only shim is refused when db holds only the 2011 CA" {
    distro_shim shim-2023.efi
    chain
    [ ! -e "${LB}/shimx64.efi" ]
    [ -z "$SHIM_SOURCE" ]
    [ "$(efi_loader_path)" = '\EFI\LamBoot\lambootx64.efi' ]
    [ "$PARTIAL_FAILURE" -eq 1 ]
}

@test "flex: a dual-signed shim is used when db holds only the 2011 CA" {
    distro_shim shim-dual.efi
    chain
    same "${FX}/shim-dual.efi" "${LB}/shimx64.efi"
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

@test "flex: a dual-signed shim is used when db holds only the 2023 CA" {
    MOCK_DB="$DB_2023"
    distro_shim shim-dual.efi
    chain
    same "${FX}/shim-dual.efi" "${LB}/shimx64.efi"
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

@test "flex: a 2023-only shim is used when db holds the 2023 CA" {
    MOCK_DB="${DB_2011}"$'\n'"${DB_2023}"
    distro_shim shim-2023.efi
    chain
    same "${FX}/shim-2023.efi" "${LB}/shimx64.efi"
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

@test "flex: a shim signed by the owner's own CA in db is used" {
    MOCK_DB="$DB_OWNER"
    distro_shim shim-owner.efi
    chain
    same "${FX}/shim-owner.efi" "${LB}/shimx64.efi"
}

@test "sec: a refused shim gives way to a 2011-signed one the distribution also ships" {
    distro_shim shim-2023.efi
    cp "${FX}/shim-2011-older.efi" "${SHIM_PACKAGE_DIR}/shimx64.efi.signed.previous"
    chain
    same "${FX}/shim-2011-older.efi" "${LB}/shimx64.efi"
    [ "$SHIM_SOURCE" = "${SHIM_PACKAGE_DIR}/shimx64.efi.signed.previous" ]
    [ "$PARTIAL_FAILURE" -eq 0 ]
    [ "$(efi_loader_path)" = '\EFI\LamBoot\shimx64.efi' ]
    [ -e "${LB}/grubx64.efi" ]
}

@test "sec: with no trusted alternative, the shim LamBoot installed before stays" {
    cp "${FX}/shim-2011.efi" "${LB}/shimx64.efi"
    distro_shim shim-2023.efi
    chain
    same "${FX}/shim-2011.efi" "${LB}/shimx64.efi"
    [ "$SHIM_SOURCE" = "${LB}/shimx64.efi" ]
    [ "$PARTIAL_FAILURE" -eq 1 ]
    [ "$(efi_loader_path)" = '\EFI\LamBoot\shimx64.efi' ]
    # The chain behind it is still refreshed and recorded.
    same "${LB}/lambootx64.efi" "${LB}/grubx64.efi"
    printf '%s\n' "${MANIFEST_ENTRIES[@]}" | grep -q "  ${EFI_DIR}/shimx64.efi$"
}

@test "sec: a kept shim db doesn't trust either is reported as one that won't boot" {
    # An earlier run, before the check, copied the same 2023-only shim.
    OPT_JSON=1
    cp "${FX}/shim-2023.efi" "${LB}/shimx64.efi"
    distro_shim shim-2023.efi
    lb install_secure_boot_chain < /dev/null
    grep -q "which db doesn't trust either" <<< "$output"
    grep -q '"action":"kept_previous"' <<< "$output"
    same "${FX}/shim-2023.efi" "${LB}/shimx64.efi"
}

@test "sec: the Option ROM 2023 CA in db doesn't stand in for the UEFI CA 2023" {
    MOCK_DB="${DB_2011}"$'\n'"${DB_OPTION_ROM_2023}"
    distro_shim shim-2023.efi
    chain
    [ ! -e "${LB}/shimx64.efi" ]
    [ "$PARTIAL_FAILURE" -eq 1 ]
}

@test "sec: an unsigned shim is refused when db can be read" {
    distro_shim shim-unsigned.efi
    chain
    [ ! -e "${LB}/shimx64.efi" ]
    [ "$PARTIAL_FAILURE" -eq 1 ]
}

@test "sec: a refused shim is reported as a shim_not_trusted_by_db event" {
    OPT_JSON=1
    distro_shim shim-2023.efi
    cp "${FX}/shim-2011-older.efi" "${SHIM_PACKAGE_DIR}/shimx64.efi.signed"
    lb install_secure_boot_chain < /dev/null
    local ev
    ev=$(grep '"event":"shim_not_trusted_by_db"' <<< "$output")
    [ -n "$ev" ]
    [[ $ev == *'"signed_by":"Microsoft UEFI CA 2023"'* ]]
    [[ $ev == *'"firmware_db":"Microsoft Windows Production PCA 2011, Microsoft Corporation UEFI CA 2011"'* ]]
    [[ $ev == *'"action":"used_alternative"'* ]]
    [[ $ev == *"\"alternative\":\"${SHIM_PACKAGE_DIR}/shimx64.efi.signed\""* ]]
}

@test "flex: --dry-run with a refused shim leaves the ESP as it was" {
    OPT_DRY_RUN=1
    cp "${FX}/shim-2011.efi" "${LB}/shimx64.efi"
    distro_shim shim-2023.efi
    cp "${FX}/shim-2011-older.efi" "${SHIM_PACKAGE_DIR}/shimx64.efi.signed"
    chain
    same "${FX}/shim-2011.efi" "${LB}/shimx64.efi"
    [ ! -e "${LB}/grubx64.efi" ]
}

# ===========================================================================
# When db can't be asked, the installer does what it did before
# ===========================================================================

@test "flex: without openssl the check is skipped and the shim is copied as before" {
    restrict_tools_excluding openssl
    distro_shim shim-2023.efi
    chain
    same "${FX}/shim-2023.efi" "${LB}/shimx64.efi"
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

# db_variable CERT...: The db variable as efivarfs gives it: attributes, a SHA-256
# list, which holds no certificate, and one X.509 list for each CERT.
db_variable() {
    local cert der="${BATS_TEST_TMPDIR}/db.der" n
    {
        printf '\047\0\0\0'
        printf '\046\026\304\301\114\120\222\100\254\251\101\371\066\223\103\050'
        le32 76; le32 0; le32 48; zeros 48
        for cert in "$@"; do
            openssl x509 -in "$cert" -outform DER -out "$der"
            n=$(( $(stat -c %s "$der") + 16 ))
            printf '\241\131\300\245\344\224\247\112\207\265\253\025\134\053\360\162'
            le32 $(( n + 28 )); le32 0; le32 "$n"; zeros 16; cat "$der"
        done
    } > "${LAMBOOT_EFIVARS_DIR}/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
}

@test "flex: without mokutil db is read from its variable" {
    rm -f "${MOCK_BIN}/mokutil"
    restrict_tools_excluding mokutil
    db_variable "${FX}/ca2011/ca.crt" "${FX}/owner/ca.crt"
    lb firmware_db_cas
    [ "$output" = $'Microsoft Corporation UEFI CA 2011\nHomelab Secure Boot CA' ]
    distro_shim shim-2023.efi
    chain
    [ ! -e "${LB}/shimx64.efi" ]
}

@test "sec: a db variable cut short gives what could be read and never hangs" {
    rm -f "${MOCK_BIN}/mokutil"
    restrict_tools_excluding mokutil
    db_variable "${FX}/ca2011/ca.crt" "${FX}/owner/ca.crt"
    f="${LAMBOOT_EFIVARS_DIR}/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    head -c $(( $(stat -c %s "$f") - 10 )) "$f" > "${f}.cut"; mv "${f}.cut" "$f"
    lb firmware_db_cas
    [ "$output" = "Microsoft Corporation UEFI CA 2011" ]
}

@test "flex: with no mokutil and no variable the check is skipped and the shim is copied as before" {
    rm -f "${MOCK_BIN}/mokutil"
    restrict_tools_excluding mokutil
    distro_shim shim-2023.efi
    chain
    same "${FX}/shim-2023.efi" "${LB}/shimx64.efi"
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

@test "flex: when mokutil --db lists no certificates the check is skipped" {
    MOCK_DB=""
    distro_shim shim-2023.efi
    chain
    same "${FX}/shim-2023.efi" "${LB}/shimx64.efi"
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

@test "flex: under --root the live machine's db isn't asked and the shim is copied as before" {
    OPT_ROOT="${BATS_TEST_TMPDIR}/target"
    IS_CHROOT=1
    mkdir -p "$OPT_ROOT"
    distro_shim shim-2023.efi
    chain
    db_not_asked
    same "${FX}/shim-2023.efi" "${LB}/shimx64.efi"
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

@test "flex: a db dump past 64 KB is read in full under the installer's pipefail" {
    # The CA the shim needs comes first and 150 KB follow it, so a reader
    # that stopped at the match would leave mokutil writing into a closed
    # pipe, and the check would fail although db holds the CA.
    MOCK_DB="${DB_2023}"$'\n'"${DB_2011}"
    MOCK_DB_TAIL=3000
    distro_shim shim-2023.efi
    chain
    db_asked
    same "${FX}/shim-2023.efi" "${LB}/shimx64.efi"
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

# ===========================================================================
# The readers underneath
# ===========================================================================

@test "flex: pe_signers lists both CAs of a dual-signed shim, in order" {
    lb pe_signers "${FX}/shim-dual.efi"
    [ "$status" -eq 0 ]
    [ "$(cut -f1 <<< "$output")" = "Microsoft Corporation UEFI CA 2011
Microsoft UEFI CA 2023" ]
}

@test "flex: pe_signers prints nothing for an unsigned PE and says it read it" {
    lb pe_signers "${FX}/shim-unsigned.efi"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "sec: a security directory running past the end of the file is 'can't tell', not 'unsigned'" {
    head -c 700 "${FX}/shim-2023.efi" > "${BATS_TEST_TMPDIR}/cut.efi"
    lb pe_signers "${BATS_TEST_TMPDIR}/cut.efi"
    [ "$status" -eq 1 ]
    MOCK_DB="$DB_2011"
    lbq shim_db_trust "${BATS_TEST_TMPDIR}/cut.efi"
    [ "$status" -eq 2 ]
}

@test "sec: firmware_db_cas lists what db holds, not who issued it" {
    MOCK_DB="${DB_2011}"$'\n''[key 3]
        Issuer: C=US, ST=IL, O=Lamco Development, OU=LamBoot, CN=LamBoot Release Signing Key 2026/emailAddress=office@lamco.io
        Subject: C=US, ST=IL, O=Lamco Development, OU=LamBoot, CN=LamBoot Release Signing Key 2026/emailAddress=office@lamco.io'
    lb firmware_db_cas
    [ "$output" = "Microsoft Windows Production PCA 2011
Microsoft Corporation UEFI CA 2011
LamBoot Release Signing Key 2026" ]
}

# ===========================================================================
# A direct entry firmware won't load isn't made the default
# ===========================================================================
# With no shim db trusts, LamBoot's entry starts LamBoot itself, and firmware
# loads it only if db trusts LamBoot's own signature; a cert that's only in MOK
# doesn't count without shim. Up to 0.17.0 that entry was still made the
# default and guarded there, so every boot started with an entry firmware
# refuses.

DB_LAMBOOT='[key 5]
        Issuer: C=US, ST=IL, O=Lamco Development, OU=LamBoot, CN=LamBoot Release Signing Key 2026/emailAddress=office@lamco.io
        Subject: C=US, ST=IL, O=Lamco Development, OU=LamBoot, CN=LamBoot Release Signing Key 2026/emailAddress=office@lamco.io'

# signed_lamboot — LamBoot's binary on the ESP, signed by a CA named as
# LamBoot's release key is.
signed_lamboot() { cp "${FX}/lamboot-signed.efi" "${LB}/lambootx64.efi"; }

# lamboot_entry LOADER — NVRAM holds a LamBoot entry that starts LOADER, first
# in BootOrder.
lamboot_entry() {
    local hd='HD(1,GPT,26ee4f6c-be7b-4356-8a62-a1e2c9e3eebd,0x800,0x100000)'
    MOCK_EFIBOOT="BootCurrent: 0001"$'\n'"BootOrder: 0001,0002"$'\n'
    MOCK_EFIBOOT+="Boot0001* LamBoot"$'\t'"${hd}/File($1)"$'\n'
    MOCK_EFIBOOT+="Boot0002* debian"$'\t'"${hd}/File(\\EFI\\debian\\shimx64.efi)"
}

# chain_out — chain, with its messages in $out. Not a command substitution,
# which would lose what chain sets.
chain_out() {
    chain > "${BATS_TEST_TMPDIR}/out" 2>&1
    out=$(< "${BATS_TEST_TMPDIR}/out")
}

@test "sec: a direct entry db doesn't trust isn't made the default or guarded" {
    distro_shim shim-2023.efi
    signed_lamboot
    chain_out
    [ -z "$SHIM_SOURCE" ]
    [ "$OPT_SET_DEFAULT" -eq 0 ]
    if bootorder_guard_wanted; then echo "guard still wanted"; return 1; fi
    [[ $out == *"(signed by LamBoot Release Signing Key 2026; db holds Microsoft Windows Production PCA 2011, Microsoft Corporation UEFI CA 2011)"* ]]
    [[ $out == *"isn't made the default boot entry"* ]]
}

@test "flex: a direct entry db trusts is still made the default" {
    MOCK_DB="${DB_2011}"$'\n'"${DB_LAMBOOT}"
    distro_shim shim-2023.efi
    signed_lamboot
    chain_out
    [ -z "$SHIM_SOURCE" ]
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    [[ $out != *"isn't made the default"* ]]
}

@test "sec: with no shim at all, a direct entry db doesn't trust isn't made the default" {
    signed_lamboot
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 0 ]
}

@test "sec: an unsigned LamBoot on a direct entry isn't made the default" {
    distro_shim shim-2023.efi
    cp "${FX}/shim-unsigned.efi" "${LB}/lambootx64.efi"
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 0 ]
    [[ $out == *"lambootx64.efi isn't signed"* ]]
}

@test "sec: an --update doesn't put an existing direct entry db doesn't trust back in front" {
    # The Arch pacman hook runs --update on every kernel upgrade.
    lamboot_entry '\EFI\LamBoot\lambootx64.efi'
    distro_shim shim-2023.efi
    signed_lamboot
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 0 ]
}

@test "flex: an existing entry that starts LamBoot's shim copy keeps its place" {
    lamboot_entry '\EFI\LamBoot\shimx64.efi'
    cp "${FX}/shim-2011.efi" "${LB}/shimx64.efi"
    signed_lamboot
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    db_not_asked
}

@test "flex: --make-default still makes a direct entry db doesn't trust the default, and says it won't boot" {
    OPT_SET_DEFAULT_EXPLICIT=1
    distro_shim shim-2023.efi
    signed_lamboot
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    [[ $out == *"It's still made the default, as --make-default asked."* ]]
}

@test "flex: in a chroot the live machine's db isn't asked and the entry is made the default" {
    IS_CHROOT=1
    signed_lamboot
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    db_not_asked
}

@test "flex: with --no-efi-entry there's no entry to hold back" {
    OPT_NO_EFI_ENTRY=1
    signed_lamboot
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    db_not_asked
}

@test "sec: holding the default back is reported as a lamboot_not_trusted_by_db event" {
    OPT_JSON=1
    distro_shim shim-2023.efi
    signed_lamboot
    chain_out
    local ev
    ev=$(grep '"event":"lamboot_not_trusted_by_db"' <<< "$out")
    [ -n "$ev" ]
    [[ $ev == *'"signed_by":"LamBoot Release Signing Key 2026"'* ]]
    [[ $ev == *'"action":"not_made_default"'* ]]
}

# An owner who signs LamBoot with their own db key: On Arch, sbctl's pacman
# hook (zz-sbctl.hook) runs after LamBoot's (95-lamboot.hook), so each
# --update first replaces the owner-signed copy with the release-signed one,
# and sbctl signs it again afterwards. What db made of the copy being replaced
# is what tells this setup apart.

# update_over FIXTURE — the ESP holds FIXTURE, as the last run left it; the
# installer notes its trust, then puts the release-signed binary in its place.
update_over() {
    cp "${FX}/$1" "${LB}/lambootx64.efi"
    lbq note_prev_lamboot_trust < /dev/null
    signed_lamboot
}

@test "flex: an owner who signs LamBoot with their own db key keeps it the default across updates" {
    MOCK_DB="$DB_OWNER"
    lamboot_entry '\EFI\LamBoot\lambootx64.efi'
    update_over lamboot-owner.efi
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    if ! bootorder_guard_wanted; then echo "guard not wanted"; return 1; fi
    [[ $out == *"this run replaced was signed by Homelab Secure Boot CA, which db trusts, and the new one isn't signed by it yet. Sign it again before the next boot."* ]]
    [[ $out != *"isn't made the default"* ]]
}

@test "flex: with sbctl installed, the re-sign warning names its command" {
    MOCK_DB="$DB_OWNER"
    mock_rc sbctl MOCK_SBCTL_RC
    update_over lamboot-owner.efi
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    [[ $out == *"Sign it again before the next boot (with sbctl: sbctl sign -s ${LB}/lambootx64.efi)."* ]]
}

@test "sec: replacing a copy db didn't trust either still holds the default back" {
    lamboot_entry '\EFI\LamBoot\lambootx64.efi'
    update_over lamboot-signed.efi
    chain_out
    [ "$PREV_LAMBOOT_DB_TRUSTED" -eq 0 ]
    [ "$OPT_SET_DEFAULT" -eq 0 ]
}

@test "flex: before an owner first signs LamBoot, the warning says how sbctl does it" {
    MOCK_DB="$DB_OWNER"
    signed_lamboot
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 0 ]
    [[ $out == *"signed with a key db holds, as sbctl sign -s does), lamboot-install --update makes it the default."* ]]
}

# With no shim at all, the entry starts LamBoot directly, and whether the
# install is complete is whether db trusts LamBoot. The Arch pacman hook runs
# --update on every kernel update, and a partial exit there is a failed hook.

@test "flex: with no shim, a LamBoot db trusts is a complete install" {
    MOCK_DB="${DB_2011}"$'\n'"${DB_LAMBOOT}"
    signed_lamboot
    chain_out
    [ "$PARTIAL_FAILURE" -eq 0 ]
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    [[ $out != *"no genuine shim"* ]]
}

@test "flex: an sbctl owner's update with no shim isn't a partial install" {
    MOCK_DB="$DB_OWNER"
    lamboot_entry '\EFI\LamBoot\lambootx64.efi'
    update_over lamboot-owner.efi
    chain_out
    [ "$PARTIAL_FAILURE" -eq 0 ]
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    [[ $out == *"isn't signed by it yet"* ]]
    [[ $out != *"no genuine shim"* ]]
}

@test "flex: the same with efibootmgr 18, which prints the loader path bare" {
    MOCK_DB="$DB_OWNER"
    lamboot_entry '\EFI\LamBoot\lambootx64.efi'
    MOCK_EFIBOOT=$(printf '%s' "$MOCK_EFIBOOT" | awk '{ gsub(/File\(/, ""); sub(/\.efi\)/, ".efi"); print }')
    [[ "$MOCK_EFIBOOT" == *')/\EFI\LamBoot\lambootx64.efi'* ]]
    update_over lamboot-owner.efi
    chain_out
    [ "$PARTIAL_FAILURE" -eq 0 ]
    [[ $out != *"no genuine shim"* ]]
}

@test "flex: an owner's direct entry with no shim has nothing to do with MOK" {
    MOCK_DB="$DB_OWNER"
    lamboot_entry '\EFI\LamBoot\lambootx64.efi'
    no_shim_in_use
    OPT_UPDATE=1 OPT_NO_PROMPT=1 OPT_SIGNED=1 OPT_NO_MOK=0
    lb refuse_unattended_update_shim_would_reject
    [ "$status" -eq 0 ]
    : > "$MOKUTIL_LOG"
    install_mok_enrollment < /dev/null > /dev/null 2>&1
    [ ! -s "$MOKUTIL_LOG" ]
}

# sbctl with its keys made and enrolled, as a new owner has it.
sbctl_keys() {
    printf '#!/usr/bin/env bash\n[ "$1" != status ] || echo '"'"'{"installed": true}'"'"'\n' > "${MOCK_BIN}/sbctl"
    chmod +x "${MOCK_BIN}/sbctl"
}

@test "flex: a new owner with sbctl's keys is told to sign, and nothing about shim or MOK" {
    MOCK_DB="$DB_OWNER"
    sbctl_keys
    signed_lamboot
    chain_out
    [ "$OPT_SET_DEFAULT" -eq 0 ]
    [ "$PARTIAL_FAILURE" -eq 1 ]
    [ "$DIRECT_ENTRY_REFUSED" -eq 1 ]
    [[ $out == *"sbctl sign -s ${LB}/lambootx64.efi"* ]]
    [[ $out != *"genuine shim"* && $out != *"shim-signed"* && $out != *"--no-shim"* ]]
    : > "$MOKUTIL_LOG"
    OPT_SIGNED=1 OPT_NO_MOK=0
    install_mok_enrollment < /dev/null > /dev/null 2>&1
    [ ! -s "$MOKUTIL_LOG" ]
}

@test "sec: with a shim, an entry that starts it, or under --root, MOK is still asked for" {
    no_shim_in_use
    OPT_ROOT="${BATS_TEST_TMPDIR}/target"
    ! no_shim_in_use
    OPT_ROOT=""
    lamboot_entry '\EFI\LamBoot\shimx64.efi'
    ! no_shim_in_use
    lamboot_entry '\EFI\LamBoot\lambootx64.efi'
    distro_shim shim-2011.efi
    ! no_shim_in_use
}

@test "sec: sbctl signs a loader it doesn't track only when its key is one db holds" {
    MOCK_DB="$DB_OWNER"
    export FX SBCTL_SIGNS=lamboot-owner.efi
    cat > "${MOCK_BIN}/sbctl" <<'EOS'
#!/usr/bin/env bash
case "$1" in
    status) echo '{"installed": true, "secure_boot": true}' ;;
    sign) cp "${FX}/${SBCTL_SIGNS}" "$3" ;;
esac
EOS
    chmod +x "${MOCK_BIN}/sbctl"
    update_over lamboot-owner.efi
    sbctl_replaces_signature "${FX}/lamboot-signed.efi"
    ! sbctl_replaces_signature "${FX}/lamboot-owner.efi"
    SBCTL_SIGNS=lamboot-signed.efi
    ! sbctl_replaces_signature "${FX}/lamboot-signed.efi"
    SBCTL_SIGNS=lamboot-owner.efi PREV_LAMBOOT_DB_TRUSTED=0
    ! sbctl_replaces_signature "${FX}/lamboot-signed.efi"
}

@test "sec: with no shim, a LamBoot db doesn't trust is still a partial install" {
    signed_lamboot
    chain_out
    [ "$PARTIAL_FAILURE" -eq 1 ]
    [[ $out == *"no genuine shim"* ]]
}

@test "sec: with no shim and db unreadable, the install is still partial" {
    rm -f "${MOCK_BIN}/mokutil"
    restrict_tools_excluding mokutil
    signed_lamboot
    chain_out
    [ "$PARTIAL_FAILURE" -eq 1 ]
    [ "$OPT_SET_DEFAULT" -eq 1 ]
}

# ===========================================================================
# Refreshing LamBoot's copy of shim (--refresh-shim and its hooks)
# ===========================================================================

# refresh_out — do_refresh_shim on the test ESP, with its messages in $out.
refresh_out() {
    detect_arch() { :; }
    detect_chroot() { :; }
    detect_firmware_mode() { :; }
    find_esp() { :; }
    SHIM_REFRESH_REFUSED="${BATS_TEST_TMPDIR}/state/shim-refresh.refused"
    set -o pipefail
    lbq do_refresh_shim > "${BATS_TEST_TMPDIR}/out" 2>&1 < /dev/null
    set +o pipefail
    out=$(< "${BATS_TEST_TMPDIR}/out")
}

# manifest_with REL... — an install manifest on the ESP recording each REL as
# it is now.
manifest_with() {
    local rel
    for rel in "$@"; do
        printf 'sha256:%s  %s\n' "$(file_sha256 "${ESP}/${rel}")" "$rel"
    done > "${ESP}/${MANIFEST_PATH}"
}

manifest_hash() { awk -v r="$1" '$2 == r { sub(/^sha256:/, "", $1); print $1 }' "${ESP}/${MANIFEST_PATH}"; }

@test "flex: a changed distribution shim db trusts replaces LamBoot's copy, and the manifest follows" {
    cp "${FX}/shim-2011-older.efi" "${LB}/shimx64.efi"
    cp "${LB}/lambootx64.efi" "${LB}/grubx64.efi"
    manifest_with "${EFI_DIR}/lambootx64.efi" "${EFI_DIR}/shimx64.efi" "${EFI_DIR}/grubx64.efi"
    distro_shim shim-2011.efi
    refresh_out
    same "${FX}/shim-2011.efi" "${LB}/shimx64.efi"
    [ "$(manifest_hash "${EFI_DIR}/shimx64.efi")" = "$(file_sha256 "${LB}/shimx64.efi")" ]
    [ "$(manifest_hash "${EFI_DIR}/lambootx64.efi")" = "$(file_sha256 "${LB}/lambootx64.efi")" ]
    [ "$(wc -l < "${ESP}/${MANIFEST_PATH}")" -eq 3 ]
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

@test "flex: an unchanged shim is left alone without asking db" {
    distro_shim shim-2011.efi
    cp "${FX}/shim-2011.efi" "${LB}/shimx64.efi"
    refresh_out
    same "${FX}/shim-2011.efi" "${LB}/shimx64.efi"
    db_not_asked
}

@test "flex: without a copy of shim, there's nothing to refresh" {
    distro_shim shim-2011.efi
    refresh_out
    [ ! -e "${LB}/shimx64.efi" ]
    db_not_asked
}

@test "sec: a changed shim db doesn't trust doesn't replace LamBoot's copy, and is reported once" {
    cp "${FX}/shim-2011-older.efi" "${LB}/shimx64.efi"
    distro_shim shim-2023.efi
    refresh_out
    same "${FX}/shim-2011-older.efi" "${LB}/shimx64.efi"
    [ "$PARTIAL_FAILURE" -eq 1 ]
    [[ $out == *"will refuse"* ]]
    PARTIAL_FAILURE=0
    : > "$MOKUTIL_LOG"
    refresh_out
    same "${FX}/shim-2011-older.efi" "${LB}/shimx64.efi"
    [ "$PARTIAL_FAILURE" -eq 0 ]
    [[ $out != *"will refuse"* ]]
    db_not_asked
}

@test "flex: once the distribution ships a shim db trusts, it's used and the refusal is forgotten" {
    cp "${FX}/shim-2011-older.efi" "${LB}/shimx64.efi"
    distro_shim shim-2023.efi
    refresh_out
    distro_shim shim-dual.efi
    refresh_out
    same "${FX}/shim-dual.efi" "${LB}/shimx64.efi"
    [ ! -e "$SHIM_REFRESH_REFUSED" ]
}

@test "sec: a dry run changes nothing" {
    cp "${FX}/shim-2011-older.efi" "${LB}/shimx64.efi"
    manifest_with "${EFI_DIR}/shimx64.efi"
    local before
    before=$(< "${ESP}/${MANIFEST_PATH}")
    distro_shim shim-2011.efi
    OPT_DRY_RUN=1
    refresh_out
    same "${FX}/shim-2011-older.efi" "${LB}/shimx64.efi"
    [ "$(< "${ESP}/${MANIFEST_PATH}")" = "$before" ]
}

# shim_root — a target root for the hooks, with lamboot-install at /usr/bin as
# LamBoot's packages put it, and LamBoot's entry starting its shim copy.
shim_root() {
    ROOT="${BATS_TEST_TMPDIR}/root"
    mkdir -p "${ROOT}/usr/bin" "${ROOT}/etc"
    printf '#!/bin/sh\n' > "${ROOT}/usr/bin/lamboot-install"
    chmod +x "${ROOT}/usr/bin/lamboot-install"
    OPT_ROOT="$ROOT"
    SYSTEMD_UNIT_DIR="${ROOT}/usr/lib/systemd/system"
    IS_CHROOT=1
    cp "${FX}/shim-2011.efi" "${LB}/shimx64.efi"
    lamboot_entry '\EFI\LamBoot\shimx64.efi'
}

hooks_out() {
    lbq install_shim_refresh_hooks > "${BATS_TEST_TMPDIR}/out" 2>&1 < /dev/null
    out=$(< "${BATS_TEST_TMPDIR}/out")
}

@test "flex: on the Debian family, an apt hook runs --refresh-shim after every dpkg run" {
    shim_root
    mkdir -p "${ROOT}/etc/apt/apt.conf.d" "${ROOT}/var/lib/dpkg"
    hooks_out
    grep -qF '/usr/bin/lamboot-install --refresh-shim --quiet || true' "${ROOT}${SHIM_REFRESH_APT_CONF}"
    grep -q '^DPkg::Post-Invoke' "${ROOT}${SHIM_REFRESH_APT_CONF}"
    [ ! -e "${SYSTEMD_UNIT_DIR}/${SHIM_REFRESH_PATH_UNIT}" ]
}

@test "flex: elsewhere, a path unit watches the distribution's shim as the running system mounts it" {
    shim_root
    mkdir -p "$SYSTEMD_UNIT_DIR"
    DISTRO_SHIM="${ROOT}/boot/efi/EFI/fedora/shimx64.efi"
    hooks_out
    grep -qx 'PathChanged=/boot/efi/EFI/fedora/shimx64.efi' "${SYSTEMD_UNIT_DIR}/${SHIM_REFRESH_PATH_UNIT}"
    grep -qx "Unit=${SHIM_REFRESH_SERVICE}" "${SYSTEMD_UNIT_DIR}/${SHIM_REFRESH_PATH_UNIT}"
    grep -qx 'ExecStart=/usr/bin/lamboot-install --refresh-shim --quiet' "${SYSTEMD_UNIT_DIR}/${SHIM_REFRESH_SERVICE}"
    [ -L "${ROOT}/etc/systemd/system/paths.target.wants/${SHIM_REFRESH_PATH_UNIT}" ]
}

@test "flex: an entry that starts LamBoot directly gets no refresh hook, and an old one goes" {
    shim_root
    mkdir -p "${ROOT}/etc/apt/apt.conf.d" "${ROOT}/var/lib/dpkg"
    hooks_out
    [ -e "${ROOT}${SHIM_REFRESH_APT_CONF}" ]
    lamboot_entry '\EFI\LamBoot\lambootx64.efi'
    hooks_out
    [ ! -e "${ROOT}${SHIM_REFRESH_APT_CONF}" ]
}

@test "flex: without /usr/bin/lamboot-install no hook is installed, and the warning says what to do" {
    shim_root
    rm -f "${ROOT}/usr/bin/lamboot-install"
    mkdir -p "${ROOT}/etc/apt/apt.conf.d" "${ROOT}/var/lib/dpkg"
    hooks_out
    [ ! -e "${ROOT}${SHIM_REFRESH_APT_CONF}" ]
    [[ $out == *"run lamboot-install --update after each shim update"* ]]
    [ "$PARTIAL_FAILURE" -eq 0 ]
}

@test "flex: --remove takes the hooks away" {
    shim_root
    mkdir -p "$SYSTEMD_UNIT_DIR"
    DISTRO_SHIM="${ROOT}/boot/efi/EFI/fedora/shimx64.efi"
    hooks_out
    lbq remove_shim_refresh_hooks < /dev/null
    [ ! -e "${SYSTEMD_UNIT_DIR}/${SHIM_REFRESH_PATH_UNIT}" ]
    [ ! -e "${SYSTEMD_UNIT_DIR}/${SHIM_REFRESH_SERVICE}" ]
    [ ! -L "${ROOT}/etc/systemd/system/paths.target.wants/${SHIM_REFRESH_PATH_UNIT}" ]
}

# ===========================================================================
# The order while LamBoot's key is only requested
# ===========================================================================

# pending_env: LamBoot and the distribution's shim on one ESP, a request staged.
pending_env() {
    lamboot_entry '\EFI\LamBoot\shimx64.efi'
    MOCK_EFIBOOT="${MOCK_EFIBOOT/BootOrder: 0001,0002/BootOrder: 0003,0002,0001}"$'\n'"Boot0003* PXE"
    export NEW_ORDER="${BATS_TEST_TMPDIR}/order"
    printf '#!/usr/bin/env bash\n[ "$1" = --bootorder ] && { echo "$2" > "$NEW_ORDER"; exit 0; }\n[ "$1" = --bootnext ] && { echo "$2" > "${NEW_ORDER}.next"; exit 0; }\nprintf "%%s\\n" "$MOCK_EFIBOOT"\n' > "${MOCK_BIN}/efibootmgr"
    mkdir -p "${ESP}/EFI/debian"
    cp "${FX}/shim-2011.efi" "${ESP}/EFI/debian/shimx64.efi"
    : > "${ESP}/EFI/debian/mmx64.efi"
    mounted_source() { echo /dev/sda1; }
    lsblk() { echo 26ee4f6c-be7b-4356-8a62-a1e2c9e3eebd; }
    EXISTING_BLS=(x.conf)
    MOK_REQUEST_OPEN=1
    LAMBOOT_EFIVARS_DIR="${BATS_TEST_TMPDIR}/efivars"
    mkdir -p "$LAMBOOT_EFIVARS_DIR"
}
order_and_next() { cat "$NEW_ORDER"; cat "${NEW_ORDER}.next" 2>/dev/null || echo none; }

@test "flex: while the key is requested, LamBoot is first and only the next start goes through the distribution's shim" {
    pending_env
    set_default_entry 0001 > /dev/null 2>&1
    [ "$(order_and_next)" = $'0001,0003,0002\n0002' ]
    # As installers call it.
    rm "$NEW_ORDER" "${NEW_ORDER}.next"
    parse_options --replace
    set_default_entry 0001 > /dev/null 2>&1
    [ "$(order_and_next)" = $'0001,0003,0002\n0002' ]
}

@test "sec: no start goes through that shim if it can't show the request, or without a request" {
    pending_env
    rm "${ESP}/EFI/debian/mmx64.efi"
    set_default_entry 0001 > /dev/null 2>&1
    [ "$(order_and_next)" = $'0001,0003,0002\nnone' ]
    : > "${ESP}/EFI/debian/mmx64.efi"
    MOK_REQUEST_OPEN=0
    set_default_entry 0001 > /dev/null 2>&1
    [ "$(order_and_next)" = $'0001,0003,0002\nnone' ]
}

@test "flex: the closing line doesn't call it a success when the firmware won't start LamBoot" {
    DIRECT_ENTRY_REFUSED=1
    out=$(say_install_result 0)
    [[ "$out" == *"won't start it until it's signed"* && "$out" != *successfully* ]]
    DIRECT_ENTRY_REFUSED=0
    out=$(say_install_result 0)
    [[ "$out" == *"installed successfully"* ]]
    out=$(say_install_result 2)
    [[ "$out" == *"2 issue(s)"* && "$out" != *successfully* ]]
}

# --- a package upgrade and the signatures of the loader it finds ------------

@test "flex: a package upgrade replaces a loader whose every signature the new one has" {
    PACKAGE_UPGRADE=1
    lb keeps_signed_loader "${FX}/lamboot-signed.efi" "${FX}/lamboot-next.efi"
    [ "$status" -ne 0 ]
    # 0.16.5 had one signature, 0.17.0 and later have two.
    lb keeps_signed_loader "${FX}/lamboot-signed.efi" "${FX}/lamboot-twice.efi"
    [ "$status" -ne 0 ]
    lb keeps_signed_loader "${FX}/lamboot-signed.efi" "${FX}/lamboot-both.efi"
    [ "$status" -ne 0 ]
    lb keeps_signed_loader "${FX}/lamboot-both.efi" "${FX}/lamboot-both-turned.efi"
    [ "$status" -ne 0 ]
    lb keeps_signed_loader "${FX}/shim-unsigned.efi" "${FX}/lamboot-signed.efi"
    [ "$status" -ne 0 ]
}

@test "sec: a package upgrade keeps a loader with a signature the new one lacks" {
    PACKAGE_UPGRADE=1
    lb keeps_signed_loader "${FX}/lamboot-owner.efi" "${FX}/lamboot-signed.efi"
    [ "$status" -eq 0 ]
    lb keeps_signed_loader "${FX}/lamboot-both.efi" "${FX}/lamboot-signed.efi"
    [ "$status" -eq 0 ]
    lb keeps_signed_loader "${FX}/lamboot-twice.efi" "${FX}/lamboot-next.efi"
    [ "$status" -eq 0 ]
    lb keeps_signed_loader "${FX}/lamboot-signed.efi" "${FX}/shim-unsigned.efi"
    [ "$status" -eq 0 ]
}
