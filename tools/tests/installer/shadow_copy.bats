#!/usr/bin/env bats
#
# An old lamboot-install in /usr/local comes first on root's PATH, ahead of the
# packaged one in /usr/bin. The installer warns about it and --remove takes it
# away (other_copies.bats covers the functions); these tests cover the whole run
# and the warning each package's post-install step gives.
#
# flexibility: every package format warns, and a run through main() names the
#   other copy.
# security: only a file that is lamboot-install by its content is named or
#   deleted, and only under /usr/local.

load cli_helper

setup() {
    cli_setup
    mkdir -p "${ROOT}/usr/local/sbin" "${ROOT}/usr/local/bin" "${ROOT}/usr/bin"
    REPO="${BATS_TEST_DIRNAME}/../../.."
}

old_copy() {  # PATH VERSION
    printf '%s\n' '#!/bin/bash' '# lamboot-install — Install, update, or remove the LamBoot UEFI bootloader.' \
        "readonly LAMBOOT_VERSION=\"$2\"" > "$1"
}

@test "flex: an install names an older copy that PATH would find first" {
    old_copy "${ROOT}/usr/local/sbin/lamboot-install" 0.8.4
    cli
    [[ "$output" == *"Another lamboot-install is installed at /usr/local/sbin/lamboot-install (version 0.8.4"* ]]
}

@test "flex: --remove deletes the hand-installed copies and leaves the packaged one" {
    old_copy "${ROOT}/usr/local/sbin/lamboot-install" 0.8.4
    old_copy "${ROOT}/usr/local/bin/lamboot-install" 0.9.3
    old_copy "${ROOT}/usr/bin/lamboot-install" 0.16.5
    cli
    cli --remove
    [ ! -e "${ROOT}/usr/local/sbin/lamboot-install" ]
    [ ! -e "${ROOT}/usr/local/bin/lamboot-install" ]
    [ -f "${ROOT}/usr/bin/lamboot-install" ]
}

@test "sec: --remove --dry-run and a file that isn't lamboot-install both survive" {
    old_copy "${ROOT}/usr/local/sbin/lamboot-install" 0.8.4
    printf '%s\n' '#!/bin/sh' 'echo mine' > "${ROOT}/usr/local/bin/lamboot-install"
    cli
    cli --remove --dry-run
    [ -f "${ROOT}/usr/local/sbin/lamboot-install" ]
    cli --remove
    [ ! -e "${ROOT}/usr/local/sbin/lamboot-install" ]
    [ -f "${ROOT}/usr/local/bin/lamboot-install" ]
}

# The post-install snippet of each package, run against a copy of the paths
# under the test's own directory.
package_warning() {  # SCRIPT
    local script="${REPO}/$1" snippet="${BATS_TEST_TMPDIR}/snippet.sh"
    awk '/for old in/ { on = 1 } on { print } on && /^[[:space:]]*done/ { exit }' "$script" \
        | sed "s|/usr/local/|${ROOT}/usr/local/|g" > "$snippet"
    [ -s "$snippet" ]
    output=$(sh "$snippet" 2>&1) && status=0 || status=$?
}

@test "flex: each package's post-install step warns about an old copy in /usr/local" {
    [ -d "${REPO}/packaging" ] || skip "the package recipes aren't in the published tree"
    old_copy "${ROOT}/usr/local/sbin/lamboot-install" 0.8.4
    for f in packaging/deb/debian/postinst packaging/debian-main/debian/postinst \
             packaging/aur/lamboot-bin/lamboot-bin.install packaging/aur/lamboot/lamboot.install; do
        package_warning "$f"
        [ "$status" -eq 0 ]
        [[ "$output" == *"WARNING: an older lamboot-install is at ${ROOT}/usr/local/sbin/lamboot-install"* ]]
    done
    awk '/for old in/ { on = 1 } on { print } on && /^done/ { exit }' "${REPO}/packaging/rpm/lamboot.spec" \
        | sed "s|/usr/local/|${ROOT}/usr/local/|g" > "${BATS_TEST_TMPDIR}/rpm.sh"
    [ -s "${BATS_TEST_TMPDIR}/rpm.sh" ]
    output=$(sh "${BATS_TEST_TMPDIR}/rpm.sh" 2>&1)
    [[ "$output" == *"WARNING: an older lamboot-install is at"* ]]
}

@test "sec: the package warning names a file by its content, and says nothing when there's none" {
    [ -d "${REPO}/packaging" ] || skip "the package recipes aren't in the published tree"
    for f in packaging/deb/debian/postinst packaging/debian-main/debian/postinst \
             packaging/aur/lamboot-bin/lamboot-bin.install packaging/aur/lamboot/lamboot.install; do
        package_warning "$f"
        [ -z "$output" ]
        printf '%s\n' '#!/bin/sh' 'echo mine' > "${ROOT}/usr/local/sbin/lamboot-install"
        package_warning "$f"
        [ -z "$output" ]
        rm -f "${ROOT}/usr/local/sbin/lamboot-install"
    done
}

@test "flex: one old copy under two names is named once, with the command that removes it" {
    [ -d "${REPO}/packaging" ] || skip "the package recipes aren't in the published tree"
    rm -rf "${ROOT}/usr/local/sbin"
    old_copy "${ROOT}/usr/local/bin/lamboot-install" 0.8.4
    ln -s bin "${ROOT}/usr/local/sbin"
    for f in packaging/deb/debian/postinst packaging/debian-main/debian/postinst \
             packaging/aur/lamboot-bin/lamboot-bin.install packaging/aur/lamboot/lamboot.install packaging/rpm/lamboot.spec; do
        package_warning "$f"
        [ "$status" -eq 0 ]
        [ "$(grep -c WARNING <<< "$output")" -eq 1 ]
        [[ "$output" == *"Remove it as root: rm ${ROOT}/usr/local/sbin/lamboot-install" ]]
    done
}
