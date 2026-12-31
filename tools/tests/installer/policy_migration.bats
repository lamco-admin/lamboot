#!/usr/bin/env bats
#
# Dual contract for the one edit the installer makes to an existing
# policy.toml: the watchdog period.
#
# flexibility: the grace_seconds = 15 every install up to 0.16 shipped, which
#   the bootloader never read, becomes the 0.17 default of 300 on --update, so
#   a machine that kept the shipped file keeps the watchdog it has always had.
# security: a value the operator chose is never rewritten; the rest of the
#   file is byte for byte what it was; a backup is left; a dry run changes
#   nothing.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    P="${BATS_TEST_TMPDIR}/policy.toml"
}

shipped() {
    printf '%s\n' 'version = 1' 'default_timeout_ms = 5000' '' '[watchdog]' \
        '# Enable UEFI watchdog timer (prevents hangs)' 'enabled = true' '' \
        '# Watchdog grace period in seconds' 'grace_seconds = 15' '' '[loader]' 'native_pe = "auto"'
}

@test "flex: the shipped grace_seconds = 15 becomes 300" {
    shipped > "$P"
    lbq migrate_policy_watchdog_period "$P"
    grep -qx 'grace_seconds = 300' "$P"
    ! grep -qx 'grace_seconds = 15' "$P"
}

@test "sec: every other line of the file is untouched" {
    shipped > "$P"
    lbq migrate_policy_watchdog_period "$P"
    shipped | grep -v "^grace_seconds" > "${P}.want"
    grep -v -e "^grace_seconds" -e "^# .0\\.17" "$P" > "${P}.got"
    diff "${P}.want" "${P}.got"
}

@test "sec: the file as it was is kept beside it" {
    shipped > "$P"
    lbq migrate_policy_watchdog_period "$P"
    shipped > "${P}.orig"
    diff "${P}.orig" "${P}.bak-watchdog-period"
}

@test "flex: a second run changes nothing more" {
    shipped > "$P"
    lbq migrate_policy_watchdog_period "$P"
    cp "$P" "${P}.once"
    lbq migrate_policy_watchdog_period "$P"
    diff "$P" "${P}.once"
}

@test "sec: a 15 the operator wrote themselves stays" {
    printf '%s\n' '[watchdog]' 'enabled = true' 'grace_seconds = 15' > "$P"
    lbq migrate_policy_watchdog_period "$P"
    grep -qx 'grace_seconds = 15' "$P"
    [ ! -e "${P}.bak-watchdog-period" ]
}

@test "sec: another value under the shipped comment stays" {
    printf '%s\n' '[watchdog]' '# Watchdog grace period in seconds' 'grace_seconds = 10' > "$P"
    lbq migrate_policy_watchdog_period "$P"
    grep -qx 'grace_seconds = 10' "$P"
}

@test "flex: a value below the floor is reported, not changed" {
    printf '%s\n' '[watchdog]' 'grace_seconds = 10' > "$P"
    OPT_VERBOSE=1
    lb migrate_policy_watchdog_period "$P"
    grep -qx 'grace_seconds = 10' "$P"
}

@test "sec: a dry run leaves the file" {
    shipped > "$P"
    OPT_DRY_RUN=1
    lbq migrate_policy_watchdog_period "$P"
    grep -qx 'grace_seconds = 15' "$P"
    [ ! -e "${P}.bak-watchdog-period" ]
}

@test "flex: a file without the key is left alone" {
    printf '%s\n' 'version = 1' > "$P"
    lbq migrate_policy_watchdog_period "$P"
    [ "$(cat "$P")" = "version = 1" ]
}

# ===========================================================================
# An unchanged file of an earlier version is replaced, an edited one stays
# ===========================================================================

FIXTURES="${BATS_TEST_DIRNAME}/fixtures"

policy_on_esp() {
    SRC_DIR="${BATS_TEST_TMPDIR}/src"
    ESP="${BATS_TEST_TMPDIR}/esp"
    MANIFEST_ENTRIES=()
    OPT_JSON=0 PARTIAL_FAILURE=0
    mkdir -p "${SRC_DIR}/EFI/LamBoot" "${ESP}/${EFI_DIR}"
    cp "${BATS_TEST_DIRNAME}/../../../examples/policy.toml" "${SRC_DIR}/EFI/LamBoot/policy.toml"
    D="${ESP}/${EFI_DIR}/policy.toml"
    [ -z "${1:-}" ] || cp "$1" "$D"
}

@test "flex: the unchanged file of 0.17.1 is replaced, and an old template beside it goes" {
    policy_on_esp "${FIXTURES}/policy-0.17.1.toml"
    : > "${D}.new"
    lbq install_policy
    cmp "$D" "${SRC_DIR}/EFI/LamBoot/policy.toml"
    [ ! -e "${D}.new" ]
    grep -qx 'bls_ignore_sort_key = false' "$D"
}

@test "flex: so is 0.16.5's, as shipped and with the period an update has rewritten" {
    policy_on_esp "${FIXTURES}/policy-0.16.5.toml"
    lbq install_policy
    cmp "$D" "${SRC_DIR}/EFI/LamBoot/policy.toml"
    policy_on_esp "${FIXTURES}/policy-0.16.5.toml"
    lbq migrate_policy_watchdog_period "$D"
    grep -qx 'grace_seconds = 300' "$D"
    lbq install_policy
    cmp "$D" "${SRC_DIR}/EFI/LamBoot/policy.toml"
}

@test "sec: a file with one line added stays, and the new one is put beside it" {
    policy_on_esp "${FIXTURES}/policy-0.17.1.toml"
    printf '# mine\n' >> "$D"
    cp "$D" "${BATS_TEST_TMPDIR}/mine"
    lbq install_policy
    cmp "$D" "${BATS_TEST_TMPDIR}/mine"
    cmp "${D}.new" "${SRC_DIR}/EFI/LamBoot/policy.toml"
}

@test "sec: a dry run replaces nothing" {
    policy_on_esp "${FIXTURES}/policy-0.17.1.toml"
    OPT_DRY_RUN=1
    : > "${D}.new"
    lbq install_policy
    cmp "$D" "${FIXTURES}/policy-0.17.1.toml"
    [ -e "${D}.new" ]
}

@test "sec: this tree's policy.toml is on the installer's list, and another file isn't" {
    policy_on_esp
    # Not through `run`, which the installer has a function of its own for.
    policy_is_as_shipped "${SRC_DIR}/EFI/LamBoot/policy.toml"
    if policy_is_as_shipped "${BATS_TEST_FILENAME}"; then false; fi
}

# recorded FILE... — a manifest that has the files' hashes as they are now, as
# an installation or --update writes it.
recorded() {
    local f
    MANIFEST_HASHES=()
    for f in "$@"; do MANIFEST_HASHES["$f"]=$(file_sha256 "${ESP}/${f}"); done
}

@test "sec: --remove leaves a changed policy.toml, also after an installation recorded it" {
    policy_on_esp "${FIXTURES}/policy-0.17.1.toml"
    printf '# mine\n' >> "$D"
    cp "$D" "${BATS_TEST_TMPDIR}/mine"
    lbq install_policy
    recorded "${EFI_DIR}/policy.toml"
    lbq remove_manifest_files
    cmp "$D" "${BATS_TEST_TMPDIR}/mine"
    MANIFEST_HASHES["${EFI_DIR}/policy.toml"]=0000
    lbq remove_manifest_files
    cmp "$D" "${BATS_TEST_TMPDIR}/mine"
}

@test "flex: --remove deletes a policy.toml that nobody changed, whatever the manifest says" {
    local f
    for f in "${FIXTURES}/policy-0.16.5.toml" "${FIXTURES}/policy-0.17.1.toml" "${BATS_TEST_DIRNAME}/../../../examples/policy.toml"; do
        policy_on_esp "$f"
        recorded "${EFI_DIR}/policy.toml"
        lbq remove_manifest_files
        [ ! -e "$D" ]
        policy_on_esp "$f"
        MANIFEST_HASHES["${EFI_DIR}/policy.toml"]=0000
        lbq remove_manifest_files
        [ ! -e "$D" ]
    done
}

@test "flex: --remove --force deletes a changed policy.toml too, and a dry run nothing" {
    policy_on_esp "${FIXTURES}/policy-0.17.1.toml"
    OPT_DRY_RUN=1
    recorded "${EFI_DIR}/policy.toml"
    lbq remove_manifest_files
    [ -e "$D" ]
    OPT_DRY_RUN=0
    printf '# mine\n' >> "$D"
    OPT_FORCE=1
    lbq remove_manifest_files
    [ ! -e "$D" ]
}

@test "sec: --remove leaves any other file that changed since the manifest recorded it" {
    policy_on_esp "${FIXTURES}/policy-0.17.1.toml"
    echo one > "${ESP}/${EFI_DIR}/a.efi"
    echo two > "${ESP}/${EFI_DIR}/b.efi"
    recorded "${EFI_DIR}/a.efi" "${EFI_DIR}/b.efi"
    echo changed > "${ESP}/${EFI_DIR}/b.efi"
    lbq remove_manifest_files
    [ ! -e "${ESP}/${EFI_DIR}/a.efi" ]
    [ -e "${ESP}/${EFI_DIR}/b.efi" ]
}

@test "flex: --remove takes LamBoot's loader under every name, also signed with the owner's key" {
    policy_on_esp "${FIXTURES}/policy-0.17.1.toml"
    local f
    for f in lambootx64.efi grubx64.efi grub.efi; do echo "LamBoot loader" > "${ESP}/${EFI_DIR}/$f"; done
    echo "UEFI shim" > "${ESP}/${EFI_DIR}/shimx64.efi"
    recorded "${EFI_DIR}/lambootx64.efi" "${EFI_DIR}/grubx64.efi" "${EFI_DIR}/grub.efi" "${EFI_DIR}/shimx64.efi"
    for f in lambootx64.efi grubx64.efi grub.efi shimx64.efi; do echo "owner's signature" >> "${ESP}/${EFI_DIR}/$f"; done
    lbq remove_manifest_files
    for f in lambootx64.efi grubx64.efi grub.efi; do [ ! -e "${ESP}/${EFI_DIR}/$f" ]; done
    # Not LamBoot's own, and changed: It stays.
    [ -e "${ESP}/${EFI_DIR}/shimx64.efi" ]
}
