#!/usr/bin/env bats
#
# The kernel hook's side of the initrd rules, and the copy of them it shares
# with the installer.
#
# flexibility: a kernel with an initramfs, or one that needs none, gets its entry.
# security: the hook never writes an entry that would panic, and never fails a
#   kernel install over it.

load helper

HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"

setup() {
    # shellcheck disable=SC1090
    source "$HOOK"
    set +u +o pipefail
    SYSROOT="${BATS_TEST_TMPDIR}/root"
    mkdir -p "${SYSROOT}/usr/sbin" "${BATS_TEST_TMPDIR}/esp/loader/entries"
    KERNEL="${BATS_TEST_TMPDIR}/vmlinuz-7.0"
    : > "$KERNEL"
    find_esp() { ESP="${BATS_TEST_TMPDIR}/esp"; BLS_DIR="$ESP/loader/entries"; }
    resolve_bls_dir() { :; }
    refresh_pcrlock() { :; }
    get_kernel_cmdline() { printf 'root=UUID=abc rw'; }
    find_initrd() { printf '%s' "$MOCK_INITRD"; }
    MOCK_INITRD=""
}

entry() { ls "${BATS_TEST_TMPDIR}/esp/loader/entries"; }

@test "the hook writes no entry for a kernel whose initramfs is missing, and exits 0" {
    : > "${SYSROOT}/usr/sbin/update-initramfs"
    do_add 7.0 "$KERNEL"
    [ -z "$(entry)" ]
}

@test "the hook takes microcode alone for no initramfs" {
    : > "${SYSROOT}/usr/sbin/update-initramfs"
    MOCK_INITRD=/intel-ucode.img
    do_add 7.0 "$KERNEL"
    [ -z "$(entry)" ]
}

@test "the hook writes the entry when the initramfs is there" {
    : > "${SYSROOT}/usr/sbin/update-initramfs"
    MOCK_INITRD=/initrd.img-7.0
    do_add 7.0 "$KERNEL"
    [ -n "$(entry)" ]
}

@test "the hook names each microcode image and the initramfs on lines of their own" {
    # shellcheck disable=SC1090
    source "$HOOK"
    set +u +o pipefail
    SYSROOT="${BATS_TEST_TMPDIR}/ucode"
    mkdir -p "${SYSROOT}/boot"
    : > "${SYSROOT}/boot/intel-ucode.img"
    : > "${SYSROOT}/boot/amd-ucode.img"
    PREFIX=/boot
    run find_initrd 7.0 /boot/vmlinuz-7.0
    [ "${lines[0]}" = /boot/intel-ucode.img ]
    [ "${lines[1]}" = /boot/amd-ucode.img ]
}

shared_block() { awk '/^# BEGIN shared initrd rules/,/^# END shared initrd rules/' "$1"; }

@test "the installer and the hook carry the same initrd rules" {
    [ -n "$(shared_block "$HOOK")" ]
    diff <(shared_block "$HOOK") <(shared_block "$LAMBOOT_INSTALL")
}

@test "an odd kernel or pkgbase name is no flavor and no failure" {
    mkdir -p "${SYSROOT}/usr/lib/modules/7.0"
    echo 'odd name;x' > "${SYSROOT}/usr/lib/modules/7.0/pkgbase"
    run bash -ec 'source "$1"; a=$(kernel_flavor "$2" "vmlinuz-a b" 7.0); b=$(kernel_flavor "$2" vmlinuz 7.0); echo "ok[$a$b]"' _ "$HOOK" "$SYSROOT"
    [ "$status" -eq 0 ]
    [ "$output" = "ok[]" ]
    KERNEL="${BATS_TEST_TMPDIR}/vmlinuz-a b"
    : > "$KERNEL"
    MOCK_INITRD=/initrd.img-7.0
    set -e
    do_add 7.0 "$KERNEL"
    [ -n "$(entry)" ]
}

# Nothing calls the hook again when an initramfs appears later. These are the
# two things that write the entry then: The hook run again (dpkg configuring the
# kernel again), and the installer's --update.
@test "an entry refused before the initramfs existed is written by a later hook run" {
    : > "${SYSROOT}/usr/sbin/update-initramfs"
    do_add 7.0 "$KERNEL"
    [ -z "$(entry)" ]
    MOCK_INITRD=/initrd.img-7.0
    do_add 7.0 "$KERNEL"
    [ -n "$(entry)" ]
}

@test "the hook leaves no entry, and no leftover, when the write can't finish" {
    mkdir -p "${BATS_TEST_TMPDIR}/failbin"
    printf '#!/usr/bin/env bash\nexit 1\n' > "${BATS_TEST_TMPDIR}/failbin/mv"
    chmod +x "${BATS_TEST_TMPDIR}/failbin/mv"
    MOCK_INITRD=/initrd.img-7.0
    PATH="${BATS_TEST_TMPDIR}/failbin:${PATH}" run do_add 7.0 "$KERNEL"
    [ "$status" -eq 0 ]
    [[ "$output" == *"cannot write"* ]]
    ! compgen -G "${BATS_TEST_TMPDIR}/esp/loader/entries/*"
}

