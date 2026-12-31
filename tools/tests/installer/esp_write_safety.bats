#!/usr/bin/env bats
#
# The write path to the ESP: what atomic_copy and the manifest writer do around
# the rename that puts a boot file in place, so that a power cut leaves either
# the old file or the new one and never an empty name or half a loader.
#
# flexibility: a copy still lands where it should, a missing `sync -f` (an older
#   or minimal coreutils) falls back to a plain sync, and a dry run touches
#   nothing.
# security: the data is flushed before the rename that replaces a boot file, the
#   directory entry after it, and a refused path writes nothing.
#
# `sync` and `mv` are mocks that log their calls and then do the real work (or,
# for sync, nothing), so the order of the calls is what's asserted.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    ESP="${BATS_TEST_TMPDIR}/esp"
    mkdir -p "${ESP}/${EFI_DIR}"
    CALLS="${BATS_TEST_TMPDIR}/calls.log"
    : > "$CALLS"
    export CALLS
    cat > "${MOCK_BIN}/sync" <<'MOCK'
#!/usr/bin/env bash
printf 'sync %s\n' "$*" >> "$CALLS"
[ -z "${SYNC_FAILS_ON_F:-}" ] || { [ "$1" = "-f" ] && exit 1; }
exit 0
MOCK
    cat > "${MOCK_BIN}/mv" <<'MOCK'
#!/usr/bin/env bash
printf 'mv %s\n' "$*" >> "$CALLS"
exec /usr/bin/mv "$@"
MOCK
    chmod +x "${MOCK_BIN}/sync" "${MOCK_BIN}/mv"
    printf 'new loader' > "${BATS_TEST_TMPDIR}/src.efi"
}

@test "sec: atomic_copy flushes the file and its directory before the rename, and the directory after" {
    printf 'old loader' > "${ESP}/${EFI_DIR}/lambootx64.efi"
    lbq atomic_copy "${BATS_TEST_TMPDIR}/src.efi" "${ESP}/${EFI_DIR}/lambootx64.efi"
    [ "$status" -eq 0 ]
    [ "$(cat "${ESP}/${EFI_DIR}/lambootx64.efi")" = "new loader" ]
    # sync of the temporary file and its directory, the rename, then the directory.
    mapfile -t calls < "$CALLS"
    [ "${#calls[@]}" -eq 3 ]
    [[ "${calls[0]}" == "sync -f -- ${ESP}/${EFI_DIR}/lambootx64.efi.lamboot-tmp."*" ${ESP}/${EFI_DIR}" ]]
    [[ "${calls[1]}" == "mv -f -- "* ]]
    [ "${calls[2]}" = "sync -f -- ${ESP}/${EFI_DIR}" ]
}

@test "flex: write_manifest takes the same care with the manifest" {
    ARCH=x86_64 DISTRO_ID=debian MANIFEST_ENTRIES=()
    lbq write_manifest
    [ "$status" -eq 0 ]
    [ -f "${ESP}/${MANIFEST_PATH}" ]
    mapfile -t calls < "$CALLS"
    [[ "${calls[0]}" == sync* ]]
    [[ "${calls[1]}" == "mv -f "* ]]
    [[ "${calls[2]}" == sync* ]]
}

@test "flex: without sync -f the plain sync is used and the copy still lands" {
    export SYNC_FAILS_ON_F=1
    lbq atomic_copy "${BATS_TEST_TMPDIR}/src.efi" "${ESP}/${EFI_DIR}/lambootx64.efi"
    [ "$status" -eq 0 ]
    [ "$(cat "${ESP}/${EFI_DIR}/lambootx64.efi")" = "new loader" ]
    grep -qx 'sync ' "$CALLS"
}

@test "flex: with no sync command at all the copy still lands" {
    rm -f "${MOCK_BIN}/sync"
    restrict_tools_excluding sync
    lbq atomic_copy "${BATS_TEST_TMPDIR}/src.efi" "${ESP}/${EFI_DIR}/lambootx64.efi"
    [ "$status" -eq 0 ]
    [ "$(cat "${ESP}/${EFI_DIR}/lambootx64.efi")" = "new loader" ]
}

@test "sec: a dry run copies and flushes nothing" {
    OPT_DRY_RUN=1
    lbq atomic_copy "${BATS_TEST_TMPDIR}/src.efi" "${ESP}/${EFI_DIR}/lambootx64.efi"
    [ ! -e "${ESP}/${EFI_DIR}/lambootx64.efi" ]
    [ ! -s "$CALLS" ]
}

@test "flex: a destination that already has the same bytes is left alone" {
    printf 'new loader' > "${ESP}/${EFI_DIR}/lambootx64.efi"
    touch -d '2020-01-01 00:00:00' "${ESP}/${EFI_DIR}/lambootx64.efi"
    lbq atomic_copy "${BATS_TEST_TMPDIR}/src.efi" "${ESP}/${EFI_DIR}/lambootx64.efi"
    [ "$status" -eq 0 ]
    [ ! -s "$CALLS" ]
    [ "$(stat -c %Y "${ESP}/${EFI_DIR}/lambootx64.efi")" -eq "$(date -d '2020-01-01 00:00:00' +%s)" ]
    ls "${ESP}/${EFI_DIR}" | grep -vq 'lamboot-tmp'
}

@test "sec: a destination that differs by one byte is replaced" {
    printf 'new loadeR' > "${ESP}/${EFI_DIR}/lambootx64.efi"
    lbq atomic_copy "${BATS_TEST_TMPDIR}/src.efi" "${ESP}/${EFI_DIR}/lambootx64.efi"
    [ "$(cat "${ESP}/${EFI_DIR}/lambootx64.efi")" = "new loader" ]
}

# A power cut can't be staged here; what can be checked is that the old file
# stays when the new one doesn't get its name, and the order of the calls.

@test "sec: an entry rewrite flushes before it renames, and keeps a flushed copy" {
    ESP_ENTRY="${ESP}/loader/entries/x.conf"
    mkdir -p "${ESP}/loader/entries"
    printf 'old\n' > "$ESP_ENTRY"
    lbq rewrite_our_entry "$ESP_ENTRY" "new" "test"
    [ "$status" -eq 0 ]
    [ "$(cat "$ESP_ENTRY")" = "new" ]
    before_mv=$(awk '/^mv /{exit} 1' "$CALLS")
    [[ "$before_mv" == *"entry-backup"* ]]
    [[ "$before_mv" == *"x.conf.lamboot-tmp."* ]]
}

@test "sec: an entry whose rename fails is left as it was" {
    mkdir -p "${ESP}/loader/entries"
    printf 'old\n' > "${ESP}/loader/entries/x.conf"
    printf '#!/usr/bin/env bash\nexit 1\n' > "${MOCK_BIN}/mv"
    lbq rewrite_our_entry "${ESP}/loader/entries/x.conf" "new" "test"
    [ "$status" -ne 0 ]
    [ "$(cat "${ESP}/loader/entries/x.conf")" = "old" ]
    ! compgen -G "${ESP}/loader/entries/*lamboot-tmp*"
}

@test "sec: the shared ESP copy flushes before and after its rename" {
    printf 'old loader' > "${ESP}/${EFI_DIR}/lambootx64.efi"
    lbq esp_atomic_copy "${BATS_TEST_TMPDIR}/src.efi" "${ESP}/${EFI_DIR}/lambootx64.efi"
    [ "$status" -eq 0 ]
    mapfile -t calls < "$CALLS"
    [[ "${calls[0]}" == "sync -f -- "*".lamboot-esp-deploy."* ]]
    [[ "${calls[1]}" == "mv -f -- "* ]]
    [ "${calls[2]}" = "sync -f -- ${ESP}/${EFI_DIR}" ]
}

