#!/usr/bin/env bats
#
# Dual contract for the sort-key fix for BLS entries older LamBoot kernel hooks
# wrote (procedure bug 3acf249c).
#
# flexibility: an entry tools/lamboot-kernel-hook wrote up to v0.11.20 gains the
#   sort-key the current writers use, and its manifest hash is refreshed.
# security: entries another tool or another machine wrote are never touched,
#   every other byte of a fixed entry stays as it was, and --dry-run writes
#   nothing.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    ROOT="${BATS_TEST_TMPDIR}/root"
    mkdir -p "${ROOT}/etc"
}

# ===========================================================================
# add_missing_sort_keys (bug 3acf249c)
# ===========================================================================

MID=7392810849e348a2aa0eaf6f54cca0c3

sortkey_env() {
    OPT_ROOT="$ROOT"
    printf '%s\n' "$MID" > "${ROOT}/etc/machine-id"
    ESP="${BATS_TEST_TMPDIR}/esp"
    mkdir -p "${ESP}/${BLS_DIR}" "${ESP}/${EFI_DIR}"
    BLS_INSTALL_DIR="${ESP}/${BLS_DIR}"
    ENTRY_TOKEN=ubuntu
    DISTRO_ID=ubuntu
}

# The entry tools/lamboot-kernel-hook wrote up to v0.11.20 (VM 120's
# ubuntu-7.0.0-27-generic.conf, verbatim).
old_hook_entry() {
    printf 'title      Ubuntu 26.04 LTS (%s)\nversion    %s\nmachine-id %s\nlinux      /vmlinuz-%s\ninitrd     /initrd.img-%s\noptions    root=UUID=bea1190c ro quiet splash\n' \
        "$1" "$1" "${2:-$MID}" "$1" "$1"
}

@test "flex: an old hook-written entry gains sort-key after machine-id, nothing else changes" {
    sortkey_env
    old_hook_entry 7.0.0-27-generic > "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf"
    lbq add_missing_sort_keys
    expected=$(printf 'title      Ubuntu 26.04 LTS (7.0.0-27-generic)\nversion    7.0.0-27-generic\nmachine-id %s\nsort-key   ubuntu\nlinux      /vmlinuz-7.0.0-27-generic\ninitrd     /initrd.img-7.0.0-27-generic\noptions    root=UUID=bea1190c ro quiet splash\n' "$MID" | sha256sum)
    [ "$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf")" = "$expected" ]
}

@test "flex: the manifest hash of a fixed entry is refreshed" {
    sortkey_env
    old_hook_entry 7.0.0-27-generic > "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf"
    printf '# LamBoot Install Manifest\nsha256:%s  EFI/LamBoot/lambootx64.efi\nsha256:%s  loader/entries/ubuntu-7.0.0-27-generic.conf\n' \
        aaaa "$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf" | cut -d' ' -f1)" > "${ESP}/${MANIFEST_PATH}"
    lbq add_missing_sort_keys
    want="sha256:$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf" | cut -d' ' -f1)  loader/entries/ubuntu-7.0.0-27-generic.conf"
    grep -qxF "$want" "${ESP}/${MANIFEST_PATH}"
    grep -qxF 'sha256:aaaa  EFI/LamBoot/lambootx64.efi' "${ESP}/${MANIFEST_PATH}"
}

@test "sec: an entry that already has a sort-key is left byte-identical" {
    sortkey_env
    printf 'title      Ubuntu (7.0.0-30-generic)\nversion    7.0.0-30-generic\nmachine-id %s\nsort-key   ubuntu\nlinux      /boot/vmlinuz-7.0.0-30-generic\n' "$MID" \
        > "${ESP}/${BLS_DIR}/ubuntu-7.0.0-30-generic.conf"
    before=$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-7.0.0-30-generic.conf")
    lbq add_missing_sort_keys
    [ "$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-7.0.0-30-generic.conf")" = "$before" ]
}

@test "sec: another machine's entry is left alone" {
    sortkey_env
    old_hook_entry 7.0.0-27-generic 0000000000000000000000000000000f > "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf"
    before=$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf")
    lbq add_missing_sort_keys
    [ "$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf")" = "$before" ]
}

@test "sec: a GRUB-style BLS entry (no machine-id line) is left alone" {
    sortkey_env
    printf 'title Fedora (6.19.0)\nversion 6.19.0\nlinux /vmlinuz-6.19.0\noptions root=x\nid fedora-6.19.0\ngrub_users $grub_users\n' \
        > "${ESP}/${BLS_DIR}/ubuntu-6.19.0.conf"
    before=$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-6.19.0.conf")
    lbq add_missing_sort_keys
    [ "$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-6.19.0.conf")" = "$before" ]
}

@test "sec: an entry whose name doesn't follow token-version is left alone" {
    sortkey_env
    old_hook_entry 7.0.0-27-generic > "${ESP}/${BLS_DIR}/custom-rescue.conf"
    before=$(sha256sum < "${ESP}/${BLS_DIR}/custom-rescue.conf")
    lbq add_missing_sort_keys
    [ "$(sha256sum < "${ESP}/${BLS_DIR}/custom-rescue.conf")" = "$before" ]
}

@test "sec: --dry-run reports and changes nothing" {
    sortkey_env
    OPT_DRY_RUN=1
    old_hook_entry 7.0.0-27-generic > "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf"
    before=$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf")
    lbq add_missing_sort_keys
    [ "$(sha256sum < "${ESP}/${BLS_DIR}/ubuntu-7.0.0-27-generic.conf")" = "$before" ]
}
