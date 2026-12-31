#!/usr/bin/env bats
#
# --root on a plain directory tree, as in an image build: Nothing is mounted at
# it, so findmnt --target would answer with the build machine's file system.
#
# flexibility: the target's /etc/kernel/cmdline, its fstab or --kernel-cmdline
#   name the root, and a mounted target is read from the mount table as before.
# security: the build machine's root never gets into an entry, and a target that
#   names no root is refused before anything is written.

bats_require_minimum_version 1.5.0

load cli_helper

BUILD_UUID=aaaaaaaa-0000-4000-8000-00000000b01d
OWN_UUID=5f1d7c1a-0000-4000-8000-0000000000aa

setup() {
    cli_setup
    export BUILD_UUID ROOT MOCK_TARGET_MOUNTED=0
    # As findmnt does: --mountpoint answers only for a mount point, --target
    # for whatever file system holds the path.
    cat > "${MOCK_BIN}/findmnt" <<'EOF'
#!/usr/bin/env bash
case " $* " in
    *" --mountpoint "*) [ "$MOCK_TARGET_MOUNTED" = 1 ] || exit 1; echo "$ROOT"; exit 0 ;;
    *" SOURCE,UUID,FSTYPE,OPTIONS "*) echo "/dev/build1 $BUILD_UUID ext4 rw" ;;
    *" UUID "*) echo "$BUILD_UUID" ;;
    *" SOURCE "*) echo /dev/build1 ;;
    *" FSTYPE "*) echo ext4 ;;
esac
EOF
    chmod +x "${MOCK_BIN}/findmnt"
}

entry() { cat "${ESP_PATH}/loader/entries/"*.conf; }

@test "a plain directory gets its fstab's root, never the build machine's" {
    cli
    entry | grep -q "^options    root=UUID=${OWN_UUID} rw"
    ! entry | grep -q "$BUILD_UUID"
}

@test "a command line without root= takes it from the fstab too" {
    echo "quiet console=ttyS0" > "${ROOT}/etc/kernel/cmdline"
    cli
    entry | grep -qx "options    root=UUID=${OWN_UUID} rw quiet console=ttyS0"
}

@test "a plain directory that names no root is refused with 4, and nothing is written" {
    : > "${ROOT}/etc/fstab"
    local before
    before=$(tree_listing)
    CLI_RUN=-4 cli
    [[ "$output" == *"Nothing is mounted at"*"--kernel-cmdline"* ]]
    [[ "$output" != *"$BUILD_UUID"* ]]
    [ "$(tree_listing)" = "$before" ]
}

@test "--kernel-cmdline names the root when the target doesn't" {
    : > "${ROOT}/etc/fstab"
    cli --kernel-cmdline "root=LABEL=image ro quiet"
    entry | grep -qx "options    root=LABEL=image ro quiet"
}

@test "a mounted target is read from the mount table, as before" {
    MOCK_TARGET_MOUNTED=1
    : > "${ROOT}/etc/fstab"
    cli
    entry | grep -q "^options    root=UUID=${BUILD_UUID} rw"
}
