#!/usr/bin/env bats
#
# Under --root, the BLS entries the installer writes describe the TARGET: their
# name, their machine-id and their kernel paths. Up to 0.16.5 all three came
# from the live system, so a Calamares or archinstall run named entries after
# the installer image, stamped them with its machine ID (later --update runs
# then took them for another machine's), and checked the live system's /boot
# to decide whether a kernel path keeps its /boot/ prefix.
#
# flexibility: the token comes from the target's entry-token or os-release,
#   then its machine ID; a target with no machine ID yet still gets entries; a
#   separate /boot is found whether mounted for the install or only in fstab.
# security: the target's os-release is parsed, never run; a token that isn't a
#   plain file name is never used as part of an entry's path; nothing about the
#   live system decides anything for the target.

load helper

TARGET_MID="0123456789abcdef0123456789abcdef"

setup() {
    setup_mock_path
    load_installer
    set +u
    TARGET="${BATS_TEST_TMPDIR}/target"
    mkdir -p "${TARGET}/etc/kernel" "${TARGET}/boot"
    OPT_ROOT="$TARGET"
    ESP="${TARGET}/boot/efi"
    mkdir -p "${ESP}/${BLS_DIR}"
    OPT_DRY_RUN=0
    OPT_JSON=0
    MANIFEST_ENTRIES=()
    # A live image: overlay root, no /boot of its own. Tests that need the
    # live system to have a /boot add one.
    MOCK_MOUNTS="/ overlay airootfs"
    export MOCK_MOUNTS
    mock_mount_table
}

# ===========================================================================
# get_entry_token
# ===========================================================================

@test "sec: under --root the entry token comes from the target's entry-token" {
    echo "target-token" > "${TARGET}/etc/kernel/entry-token"
    lbq get_entry_token
    [ "$ENTRY_TOKEN" = "target-token" ]
}

@test "flex: without an entry-token the target's os-release names the entries, IMAGE_ID first" {
    printf '%s\n' 'NAME="Target OS"' 'ID=targetos' > "${TARGET}/etc/os-release"
    lbq get_entry_token
    [ "$ENTRY_TOKEN" = "targetos" ]
    echo 'IMAGE_ID="target-image"' >> "${TARGET}/etc/os-release"
    lbq get_entry_token
    [ "$ENTRY_TOKEN" = "target-image" ]
}

@test "sec: the target's os-release is read as data, never run" {
    echo "$TARGET_MID" > "${TARGET}/etc/machine-id"
    printf '%s\n' "ID=\"\$(touch ${BATS_TEST_TMPDIR}/ran)x\"" > "${TARGET}/etc/os-release"
    lbq get_entry_token
    [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
    [ "$ENTRY_TOKEN" = "$TARGET_MID" ]
}

@test "sec: a token that isn't a plain file name is never used" {
    echo "$TARGET_MID" > "${TARGET}/etc/machine-id"
    local bad
    for bad in "../../evil" "a/b" ".hidden" "two words"; do
        printf '%s\n' "$bad" > "${TARGET}/etc/kernel/entry-token"
        lbq get_entry_token
        [ "$ENTRY_TOKEN" = "$TARGET_MID" ]
    done
}

@test "flex: with no token file the target's machine ID names the entries, then linux" {
    echo "$TARGET_MID" > "${TARGET}/etc/machine-id"
    lbq get_entry_token
    [ "$ENTRY_TOKEN" = "$TARGET_MID" ]
    rm "${TARGET}/etc/machine-id"
    lbq get_entry_token
    [ "$ENTRY_TOKEN" = "linux" ]
}

# ===========================================================================
# generate_bls_entry: machine-id
# ===========================================================================

# entry_machine_id — write the entry for one kernel and print its machine-id.
entry_machine_id() {
    KERNEL_VERSIONS=("6.12.0")
    KERNEL_PATHS=("/boot/vmlinuz-6.12.0")
    INITRD_PATHS=("/boot/initrd.img-6.12.0")
    ENTRY_TOKEN="targetos"
    DISTRO_NAME="Target OS"
    KERNEL_CMDLINE="root=UUID=1 rw"
    BLS_INSTALL_DIR="${ESP}/${BLS_DIR}"
    BLS_ON_BOOT=0
    rm -f "${BLS_INSTALL_DIR}/targetos-6.12.0.conf"
    generate_bls_entry 0 > /dev/null 2>&1 || true
    awk '$1 == "machine-id" { print $2 }' "${BLS_INSTALL_DIR}/targetos-6.12.0.conf"
}

@test "sec: entries written under --root carry the target's machine ID" {
    echo "$TARGET_MID" > "${TARGET}/etc/machine-id"
    [ "$(entry_machine_id)" = "$TARGET_MID" ]
}

@test "flex: a target without a machine ID yet gets machine-id unknown" {
    echo "uninitialized" > "${TARGET}/etc/machine-id"
    [ "$(entry_machine_id)" = "unknown" ]
    : > "${TARGET}/etc/machine-id"
    [ "$(entry_machine_id)" = "unknown" ]
    rm "${TARGET}/etc/machine-id"
    [ "$(entry_machine_id)" = "unknown" ]
}

# ===========================================================================
# kernel_esp_path
# ===========================================================================

@test "sec: a target with its own /boot partition gets paths on that partition" {
    mounts "${TARGET} ext4 /dev/vda2" "${TARGET}/boot ext4 /dev/vda3" "${ESP} vfat /dev/vda1"
    lb kernel_esp_path /boot/vmlinuz-6.12.0
    [ "$output" = "/vmlinuz-6.12.0" ]
}

@test "sec: the live system's own /boot doesn't strip the prefix for a target that has none" {
    mounts "/boot iso9660 /dev/sr0" "${TARGET} ext4 /dev/vda2" "${ESP} vfat /dev/vda1"
    lb kernel_esp_path /boot/vmlinuz-6.12.0
    [ "$output" = "/boot/vmlinuz-6.12.0" ]
}

@test "flex: an unmounted image tree is judged by its fstab" {
    printf '%s\n' "UUID=1 / ext4 defaults 0 1" "UUID=2 /boot ext4 defaults 0 2" > "${TARGET}/etc/fstab"
    lb kernel_esp_path /boot/vmlinuz-6.12.0
    [ "$output" = "/vmlinuz-6.12.0" ]
    printf '%s\n' "UUID=1 / ext4 defaults 0 1" "UUID=3 /boot/efi vfat umask=0077 0 2" > "${TARGET}/etc/fstab"
    lb kernel_esp_path /boot/vmlinuz-6.12.0
    [ "$output" = "/boot/vmlinuz-6.12.0" ]
}

@test "flex: installing on the running system still checks its own /boot" {
    OPT_ROOT=""
    ESP="/boot/efi"
    MOCK_MOUNTS="/ ext4 /dev/sda2
/boot ext4 /dev/sda3
/boot/efi vfat /dev/sda1"
    export MOCK_MOUNTS
    lb kernel_esp_path /boot/vmlinuz-6.12.0
    [ "$output" = "/vmlinuz-6.12.0" ]
    MOCK_MOUNTS="/ ext4 /dev/sda2
/boot/efi vfat /dev/sda1"
    export MOCK_MOUNTS
    lb kernel_esp_path /boot/vmlinuz-6.12.0
    [ "$output" = "/boot/vmlinuz-6.12.0" ]
}
