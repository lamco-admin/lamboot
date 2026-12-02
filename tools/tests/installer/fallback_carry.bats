#!/usr/bin/env bats
#
# A plain --update keeps the fallback loader an earlier --fallback or --root
# install recorded.
#
# flexibility: the pacman hook and the first-boot script run --update without
#   --fallback; the fallback copy stays in the manifest (so the guard and
#   --remove still know it) and is refreshed with the loader.
# security: a fallback path another loader has taken since is left alone and
#   keeps its old manifest line, which --remove matches by hash and so never
#   deletes the other loader; --no-fallback and an untracked path aren't taken.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    ARCH=x86_64
    ESP="${BATS_TEST_TMPDIR}/esp"
    mkdir -p "${ESP}/${EFI_DIR}" "${ESP}/${FALLBACK_DIR}"
    LOADER="${ESP}/${EFI_DIR}/$(efi_binary)"
    FB="${ESP}/${FALLBACK_DIR}/$(fallback_name)"
    echo "LamBoot new build" > "$LOADER"
    OPT_FALLBACK=0
    OPT_FALLBACK_EXPLICIT=0
    OPT_FALLBACK_AUTO=0
    MANIFEST_ENTRIES=()
}

# A previous manifest recording the fallback with the old loader's hash.
old_manifest() {
    echo "LamBoot old build" > "${BATS_TEST_TMPDIR}/old"
    local h
    h=$(file_sha256 "${BATS_TEST_TMPDIR}/old")
    printf '# LamBoot Install Manifest\nsha256:%s  %s\nsha256:%s  %s\n' \
        "$h" "${EFI_DIR}/$(efi_binary)" "$h" "${FALLBACK_DIR}/$(fallback_name)" \
        > "${ESP}/${MANIFEST_PATH}"
    OLD_HASH="$h"
}

@test "flex: a recorded LamBoot fallback is refreshed and stays in the manifest" {
    old_manifest
    cp "${BATS_TEST_TMPDIR}/old" "$FB"
    carry_over_fallback >/dev/null 2>&1
    [ "$OPT_FALLBACK" -eq 1 ]
    install_fallback >/dev/null 2>&1
    [ "$(file_sha256 "$FB")" = "$(file_sha256 "$LOADER")" ]
    [[ " ${MANIFEST_ENTRIES[*]} " == *"  ${FALLBACK_DIR}/$(fallback_name)"* ]]
    [ ! -e "${FB}.lamboot-backup" ]
}

@test "sec: a foreign fallback replaced under --replace-fallback is still backed up" {
    printf 'grub\n' > "$FB"
    identify_bootloader() { echo grub; }
    OPT_FALLBACK=1
    OPT_REPLACE_FALLBACK=1
    install_fallback >/dev/null 2>&1
    [ "$(cat "${FB}.lamboot-backup")" = "grub" ]
}

@test "flex: a recorded fallback that was deleted is put back" {
    old_manifest
    carry_over_fallback >/dev/null 2>&1
    [ "$OPT_FALLBACK" -eq 1 ]
}

@test "sec: a recorded path another loader holds now is left alone, line unchanged" {
    old_manifest
    printf 'shim\x00UEFI SHIM\n' > "$FB"
    identify_bootloader() { echo shim; }
    carry_over_fallback > "${BATS_TEST_TMPDIR}/out" 2>&1
    out=$(cat "${BATS_TEST_TMPDIR}/out")
    [ "$OPT_FALLBACK" -eq 0 ]
    [ "${MANIFEST_ENTRIES[0]}" = "sha256:${OLD_HASH}  ${FALLBACK_DIR}/$(fallback_name)" ]
    [[ "$out" == *'\EFI\BOOT\BOOTX64.EFI'* ]]
}

@test "sec: --no-fallback stops tracking it" {
    old_manifest
    cp "${BATS_TEST_TMPDIR}/old" "$FB"
    OPT_FALLBACK_EXPLICIT=1
    carry_over_fallback >/dev/null 2>&1
    [ "$OPT_FALLBACK" -eq 0 ]
    [ "${#MANIFEST_ENTRIES[@]}" -eq 0 ]
}

@test "sec: a fallback the manifest doesn't record isn't taken" {
    echo "# LamBoot Install Manifest" > "${ESP}/${MANIFEST_PATH}"
    echo "LamBoot someone copied" > "$FB"
    carry_over_fallback >/dev/null 2>&1
    [ "$OPT_FALLBACK" -eq 0 ]
    [ "${#MANIFEST_ENTRIES[@]}" -eq 0 ]
}
