#!/usr/bin/env bats
#
# The scripts update-bootloader runs when LOADER_TYPE=lamboot, called the way
# pbl.sh (openSUSE/perl-bootloader) calls them: PBL_INCLUDE and PBL_RESULT in
# the environment, arguments as words, and any non-zero exit a failure.
# pbl's include/library is stood in for: It edits /etc/kernel/cmdline, and the
# stand-in edits a file of the test's. The real one is exercised on Tumbleweed.
#
# flexibility: a partial install and a no-op don't stop --reinit; every option
# pbl has finds a script.
# security: a real failure is never reported as success; only LamBoot's own
# entries of this installation are rewritten.

setup() {
    TREE="${BATS_TEST_DIRNAME}/../../../packaging/installers/opensuse"
    [ -e "$TREE" ] || skip "packaging/installers/opensuse isn't in this tree"
    D="$TREE/usr/lib/bootloader/lamboot"
    export LAMBOOT_INSTALL="${BATS_TEST_TMPDIR}/lamboot-install"
    export LAMBOOT_KERNEL_HOOK="${BATS_TEST_TMPDIR}/hook"
    export LAMBOOT_SHARE="${BATS_TEST_TMPDIR}/share"
    export LAMBOOT_ROOT="${BATS_TEST_TMPDIR}/root"
    export PBL_RESULT="${BATS_TEST_TMPDIR}/result"
    export CMDLINE_FILE="${BATS_TEST_TMPDIR}/cmdline"
    export PBL_INCLUDE="${BATS_TEST_TMPDIR}/include"
    mkdir -p "$PBL_INCLUDE" "$LAMBOOT_SHARE/EFI/LamBoot" "$LAMBOOT_ROOT/boot/efi/loader/entries" "$LAMBOOT_ROOT/etc"
    echo 0123456789abcdef0123456789abcdef > "$LAMBOOT_ROOT/etc/machine-id"
    echo 'root=UUID=aa ro quiet splash=silent' > "$CMDLINE_FILE"
    cat > "$PBL_INCLUDE/library" <<'LIB'
lib_get_cmdline_bls () { cmdline=$(cat "$CMDLINE_FILE"); }
lib_set_cmdline_bls () { echo "$cmdline" > "$CMDLINE_FILE"; }
lib_add_option () {
    local w out= done_= key=${1%%=*}
    for w in $cmdline; do
        if [ "${w%%=*}" = "$key" ]; then [ -n "$done_" ] || out="$out $1"; done_=1; else out="$out $w"; fi
    done
    [ -n "$done_" ] || out="$out $1"
    cmdline=${out# }
}
lib_del_option () {
    local w out=
    for w in $cmdline; do [ "$w" = "$1" ] || [ "${w%%=*}" = "$1" ] || out="$out $w"; done
    cmdline=${out# }
}
lib_get_option () {
    local w
    matched=
    for w in $cmdline; do [ "$w" = "$1" ] || [ "${w%%=*}" = "$1" ] && matched=$w; done
}
lib_get_default_kernel_initrd () { default_kernel=/boot/vmlinuz-1; default_initrd=/boot/initrd-1; }
lib_shellquote () { echo -n "$1"; }
LIB
}

fake() { printf '#!/bin/sh\necho "$@" >> "%s.args"\nexit %s\n' "$1" "$2" > "$1"; chmod +x "$1"; }
args() { cat "$1.args"; }

entry() {   # NAME MARK MACHINE-ID
    printf '%s\ntitle      t\nmachine-id %s\nlinux      /vmlinuz\noptions    root=UUID=aa ro quiet\n' \
        "$2" "$3" > "$LAMBOOT_ROOT/boot/efi/loader/entries/$1.conf"
}
options() { grep '^options' "$LAMBOOT_ROOT/boot/efi/loader/entries/$1.conf"; }

@test "flex: every script pbl.sh can run is there and executable" {
    local s
    for s in install config default add-option del-option get-option default-settings add-kernel remove-kernel; do
        [ -x "$D/$s" ]
    done
}

@test "flex: install reports partial and no-op as success" {
    fake "$LAMBOOT_INSTALL" 2; run "$D/install"; [ "$status" -eq 0 ]
    fake "$LAMBOOT_INSTALL" 3; run "$D/install"; [ "$status" -eq 0 ]
    [[ "$(args "$LAMBOOT_INSTALL" | tail -1)" == "--no-prompt" ]]
}

@test "sec: install and config pass a failure and a refused run on" {
    local s rc
    for s in install config; do
        for rc in 1 7; do
            fake "$LAMBOOT_INSTALL" "$rc"; run "$D/$s"; [ "$status" -eq "$rc" ]
        done
    done
}

@test "flex: install and config ask for the signed loader when the package has one" {
    fake "$LAMBOOT_INSTALL" 0
    touch "$LAMBOOT_SHARE/EFI/LamBoot/lambootx64-signed.efi"
    run "$D/install"; [ "$status" -eq 0 ]
    run "$D/config"; [ "$status" -eq 0 ]
    [ "$(args "$LAMBOOT_INSTALL")" = $'--no-prompt --signed\n--update --no-prompt --signed' ]
}

@test "flex: LAMBOOT_EXTRA_ARGS from the sysconfig file reaches install and config" {
    fake "$LAMBOOT_INSTALL" 0
    SYS__BOOTLOADER__LAMBOOT_EXTRA_ARGS="--no-make-default  --quiet" run "$D/install"
    [ "$status" -eq 0 ]
    SYS__BOOTLOADER__LAMBOOT_EXTRA_ARGS="--quiet" run "$D/config"
    [ "$status" -eq 0 ]
    [ "$(args "$LAMBOOT_INSTALL")" = "$(printf '%s\n' '--no-prompt --no-make-default --quiet' '--update --no-prompt --quiet')" ]
}

@test "flex: remove takes LamBoot off, and nothing installed is no failure" {
    fake "$LAMBOOT_INSTALL" 3
    run "$D/remove"
    [ "$status" -eq 0 ]
    [ "$(args "$LAMBOOT_INSTALL")" = "--remove --no-prompt" ]
    rm "$LAMBOOT_INSTALL"
    run "$D/remove"
    [ "$status" -eq 0 ]
}

@test "sec: remove passes a failure on" {
    fake "$LAMBOOT_INSTALL" 1
    run "$D/remove"
    [ "$status" -eq 1 ]
}

@test "flex: add-kernel takes pbl's empty arguments and the scriptlet's bare names" {
    fake "$LAMBOOT_KERNEL_HOOK" 0
    run "$D/add-kernel" 6.1-1-default "" ""; [ "$status" -eq 0 ]
    touch "$LAMBOOT_ROOT/boot/vmlinuz-6.1-1-default"
    run "$D/add-kernel" 6.1-1-default vmlinuz-6.1-1-default initrd-6.1-1-default; [ "$status" -eq 0 ]
    run "$D/remove-kernel" 6.1-1-default; [ "$status" -eq 0 ]
    [ "$(args "$LAMBOOT_KERNEL_HOOK")" = "add 6.1-1-default 
add 6.1-1-default $LAMBOOT_ROOT/boot/vmlinuz-6.1-1-default
remove 6.1-1-default" ]
}

@test "flex: get-option and default-settings answer through PBL_RESULT" {
    run "$D/get-option" splash; [ "$status" -eq 0 ]
    grep -q '^splash=silent$' "$PBL_RESULT"
    : > "$PBL_RESULT"
    run "$D/get-option" nosuchoption; [ "$status" -eq 0 ]; [ ! -s "$PBL_RESULT" ]
    run "$D/default-settings"; [ "$status" -eq 0 ]
    grep -q '^kernel=' "$PBL_RESULT"
    grep -q '^append="' "$PBL_RESULT"
}

@test "sec: add-option and del-option rewrite only LamBoot's entries of this installation" {
    local id=0123456789abcdef0123456789abcdef
    fake "$LAMBOOT_INSTALL" 0
    entry ours "# Written by lamboot-kernel-hook" "$id"
    entry installed "# Written by lamboot-install" "$id"
    entry other-system "# Written by lamboot-install" ffffffffffffffffffffffffffffffff
    entry not-ours "# Boot Loader Specification type#1 entry" "$id"

    run "$D/add-option" mitigations=off; [ "$status" -eq 0 ]
    grep -q 'mitigations=off' "$CMDLINE_FILE"
    [ "$(options ours)" = "options    root=UUID=aa ro quiet mitigations=off" ]
    [ "$(options installed)" = "options    root=UUID=aa ro quiet mitigations=off" ]
    [ "$(options other-system)" = "options    root=UUID=aa ro quiet" ]
    [ "$(options not-ours)" = "options    root=UUID=aa ro quiet" ]
    [[ "$(args "$LAMBOOT_INSTALL")" == "--update --no-prompt" ]]

    run "$D/del-option" quiet; [ "$status" -eq 0 ]
    [ "$(options ours)" = "options    root=UUID=aa ro mitigations=off" ]
    [ "$(options not-ours)" = "options    root=UUID=aa ro quiet" ]
}

@test "sec: default fails without bootctl" {
    PATH="$BATS_TEST_TMPDIR" run /bin/bash "$D/default" some.conf
    [ "$status" -ne 0 ]
    [[ "$output" == *"bootctl not found"* ]]
}
