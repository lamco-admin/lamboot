#!/usr/bin/env bats
#
# The remaining places that asked about the ESP or /boot with a plain
# `findmnt PATH` or compared a stale answer. Bug 22 moved the ESP checks to the
# topmost mount (findmnt --target, last line), because a systemd automount
# leaves an autofs mount under the real one once it has fired and a plain
# `findmnt PATH` then prints both lines. These still did the old thing: the
# driver assessment and the placement choice in lamboot-install, the Proxmox
# chainload's ESP UUID, the host sampler, and resolve_bls_dir in
# lamboot-kernel-hook. Under --root, several paths also probed a target
# automount (stat, a directory test, a write) from the host, which fires it.
#
# flexibility: /boot and the ESP behind a systemd automount are judged by the
#   filesystem that's mounted there, fired or not, on the host.
# security: under --root nothing is read, listed, stat'ed or written on an
#   automount that hasn't mounted anything; the host's systemd must not mount
#   the target's filesystems as a side effect of an install.

load helper

HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"
SAMPLER="${BATS_TEST_DIRNAME}/../../lamboot-host-sampler"
INSTALLER="${BATS_TEST_DIRNAME}/../../lamboot-install"

ROOT_LINE="37 1 0:33 / / rw,relatime shared:1 - ext4 /dev/vda3 rw"
ESP_AUTOFS="32 37 0:38 / /efi rw,relatime shared:21 - autofs systemd-1 rw,fd=97,pgrp=1,direct"
ESP_VFAT="58 32 254:2 / /efi rw,relatime shared:128 - vfat /dev/vda2 rw"
BOOT_AUTOFS="33 37 0:39 / /boot rw,relatime shared:22 - autofs systemd-1 rw,fd=98,pgrp=1,direct"
BOOT_EXT4="59 33 254:4 / /boot rw,relatime shared:129 - ext4 /dev/vda4 rw"

mountinfo() { printf '%s\n' "$@" > "$MOCK_MOUNTINFO_FILE"; }

# Everything the mocks were asked to touch, one "tool path" per line.
probes() { cat "$PROBE_LOG"; }

mock_probe_tools() {
    export PROBE_LOG="${BATS_TEST_TMPDIR}/probes.log"
    : > "$PROBE_LOG"
    # Reading a directory fires an automount; for /boot this ls mounts ext4.
    cat > "${MOCK_BIN}/ls" <<'EOF2'
#!/usr/bin/env bash
echo "ls ${!#}" >> "$PROBE_LOG"
if [ "${!#}" = "/boot" ] && ! grep -q ' ext4 /dev/vda4' "$MOCK_MOUNTINFO_FILE"; then
    echo "$BOOT_EXT4" >> "$MOCK_MOUNTINFO_FILE"
fi
exit 0
EOF2
    cat > "${MOCK_BIN}/mountpoint" <<'EOF2'
#!/usr/bin/env bash
echo "mountpoint ${!#}" >> "$PROBE_LOG"
awk -v p="${!#}" '$5 == p { found = 1 } END { exit found ? 0 : 1 }' "$MOCK_MOUNTINFO_FILE"
EOF2
    cat > "${MOCK_BIN}/touch" <<'EOF2'
#!/usr/bin/env bash
echo "touch ${!#}" >> "$PROBE_LOG"
exit 0
EOF2
    cat > "${MOCK_BIN}/lsblk" <<'EOF2'
#!/usr/bin/env bash
for a in "$@"; do
    case "$a" in
        *PARTTYPE*) echo "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"; exit 0 ;;
    esac
done
exit 0
EOF2
    cat > "${MOCK_BIN}/blkid" <<'EOF2'
#!/usr/bin/env bash
echo "$*"
EOF2
    chmod +x "${MOCK_BIN}"/ls "${MOCK_BIN}"/mountpoint "${MOCK_BIN}"/touch "${MOCK_BIN}"/lsblk "${MOCK_BIN}"/blkid
    export BOOT_EXT4
}

setup() {
    setup_mock_path
    export MOCK_MOUNTINFO_FILE="${BATS_TEST_TMPDIR}/mountinfo"
    mock_findmnt_mountinfo
    mock_probe_tools
}

load_install() {
    load_installer
    set +u
    OPT_ROOT=""; OPT_DRY_RUN=0; OPT_JSON=0; OPT_QUIET=0; OPT_VERBOSE=0
    OPT_FORCE_FOREIGN_ESP=0; OPT_FORCE=0
    OPT_WITH_DRIVERS=-1; OPT_WITH_DRIVERS_LEGACY=auto
    LAMBOOT_NATIVE_FS_LOADED=1; LAMBOOT_NATIVE_FS_COMPILED=""
    NEED_FS_DRIVER=0; BOOT_FSTYPE=""
    ESP=/efi
}

load_hook() {
    # shellcheck disable=SC1090
    source "$HOOK"
    set +u +o pipefail
    ESP=/efi
}

# ===========================================================================
# The two copies of the shared helpers
# ===========================================================================

shared_block() { awk '/^# BEGIN shared mount helpers/,/^# END shared mount helpers/' "$1"; }

@test "the hook and the installer carry byte-identical mount helpers" {
    [ -n "$(shared_block "$HOOK")" ]
    [ -n "$(shared_block "$INSTALLER")" ]
    [ "$(shared_block "$HOOK" | sha256sum)" = "$(shared_block "$INSTALLER" | sha256sum)" ]
}

# ===========================================================================
# lamboot-install, on the host
# ===========================================================================

@test "phase 2 names /boot's filesystem when its automount has fired" {
    load_install
    mountinfo "$ROOT_LINE" "$ESP_AUTOFS" "$ESP_VFAT" "$BOOT_AUTOFS" "$BOOT_EXT4"
    lbq phase2_assess_drivers
    [ "$BOOT_FSTYPE" = "ext4" ]
}

@test "phase 2 fires an untriggered /boot automount on the host and names its filesystem" {
    load_install
    mountinfo "$ROOT_LINE" "$ESP_AUTOFS" "$ESP_VFAT" "$BOOT_AUTOFS"
    lbq phase2_assess_drivers
    [ "$BOOT_FSTYPE" = "ext4" ]
    probes | grep -qx 'ls /boot'
}

@test "placement sees a /boot that is the ESP's own partition behind an automounted /efi" {
    load_install
    mountinfo "$ROOT_LINE" "$ESP_AUTOFS" "$ESP_VFAT" \
        "60 37 254:2 / /boot rw,relatime shared:130 - vfat /dev/vda2 rw"
    OPT_ESP=""
    lbq detect_bls_target
    [ "$BLS_PLACEMENT" = "esp" ]
}

@test "placement reads an automounted separate /boot as the filesystem behind it" {
    load_install
    mountinfo "$ROOT_LINE" "$ESP_AUTOFS" "$ESP_VFAT" "$BOOT_AUTOFS" "$BOOT_EXT4"
    lbq detect_bls_target
    [ "$BLS_PLACEMENT" = "boot_in_place" ]
}

@test "the Proxmox chainload asks blkid about one device when the ESP's automount has fired" {
    load_install
    mountinfo "$ROOT_LINE" "$ESP_AUTOFS" "$ESP_VFAT"
    lb proxmox_esp_uuid /efi
    [ "$status" -eq 0 ]
    [ "$output" = "-s UUID -o value /dev/vda2" ]
}

@test "the Proxmox chainload takes a plain directory for no device" {
    load_install
    mountinfo "$ROOT_LINE"
    mkdir -p "${BATS_TEST_TMPDIR}/plain"
    lb proxmox_esp_uuid "${BATS_TEST_TMPDIR}/plain"
    [ "$status" -ne 0 ]
}

# ===========================================================================
# lamboot-install, under --root
# ===========================================================================

target_with_boot_automount() {
    TARGET="${BATS_TEST_TMPDIR}/target"
    mkdir -p "$TARGET/etc" "$TARGET/boot" "$TARGET/efi/EFI"
    : > "$TARGET/boot/vmlinuz-6.1.0"
    printf '/dev/vda4 /boot ext4 defaults 0 2\n' > "$TARGET/etc/fstab"
    OPT_ROOT="$TARGET"
    mountinfo "$ROOT_LINE" \
        "61 37 254:5 / ${TARGET} rw,relatime shared:131 - ext4 /dev/vda5 rw" \
        "62 61 0:40 / ${TARGET}/boot rw,relatime shared:132 - autofs systemd-1 rw,fd=99,pgrp=1,direct"
}

@test "--root: phase 2 doesn't stat a target /boot automount and reads the target's fstab instead" {
    load_install
    target_with_boot_automount
    ESP="${TARGET}/efi"
    lbq phase2_assess_drivers
    [ "$BOOT_FSTYPE" = "ext4" ]
    if probes | grep -q "${TARGET}/boot"; then return 1; fi
}

@test "--root: a target /boot automount counts as a separate /boot, unprobed" {
    load_install
    target_with_boot_automount
    lbq target_boot_is_separate
    [ "$status" -eq 0 ]
    if probes | grep -q "${TARGET}/boot"; then return 1; fi
}

@test "--root: --esp on a target automount is refused before anything is written to it" {
    load_install
    target_with_boot_automount
    mountinfo "$ROOT_LINE" \
        "62 61 0:40 / ${TARGET}/efi rw,relatime shared:132 - autofs systemd-1 rw,fd=99,pgrp=1,direct"
    lbq validate_esp "${TARGET}/efi"
    [ "$status" -ne 0 ]
    [ ! -s "$PROBE_LOG" ]
}

@test "--root: the Proxmox entries directory skips a target automount without a probe" {
    load_install
    TARGET="${BATS_TEST_TMPDIR}/target"
    mkdir -p "$TARGET"
    OPT_ROOT="$TARGET"
    mountinfo "$ROOT_LINE" \
        "62 61 0:40 / ${TARGET}/efi rw,relatime shared:132 - autofs systemd-1 rw,fd=99,pgrp=1,direct"
    lbq proxmox_esp_entries_dir
    [ "$status" -ne 0 ]
    if probes | grep -q "${TARGET}/efi"; then return 1; fi
}

@test "--root: kernels aren't listed from a target /boot automount" {
    load_install
    target_with_boot_automount
    KERNEL_VERSIONS=(); KERNEL_PATHS=(); INITRD_PATHS=()
    lbq discover_kernels
    [ "${#KERNEL_VERSIONS[@]}" -eq 0 ]
}

@test "--root: a triggered target /boot's kernels are still found" {
    load_install
    target_with_boot_automount
    mountinfo "$ROOT_LINE" \
        "62 61 0:40 / ${TARGET}/boot rw,relatime shared:132 - autofs systemd-1 rw,fd=99,pgrp=1,direct" \
        "63 62 254:4 / ${TARGET}/boot rw,relatime shared:133 - ext4 /dev/vda4 rw"
    KERNEL_VERSIONS=(); KERNEL_PATHS=(); INITRD_PATHS=()
    lbq discover_kernels
    [ "${KERNEL_VERSIONS[0]}" = "6.1.0" ]
}

# up to 0.17.0 detect_chroot ran stat on /proc/1/root without -L, which
# describes the procfs link, so a host without efivars looked like a chroot.
@test "detect_chroot leaves a host without efivars alone" {
    load_install
    efi_runtime_present() { return 1; }
    mock_stat_proc_root yes
    IS_CHROOT=0
    lbq detect_chroot
    [ "$IS_CHROOT" -eq 0 ]
}

@test "detect_chroot marks a real chroot without efivars" {
    load_install
    efi_runtime_present() { return 1; }
    mock_stat_proc_root no
    IS_CHROOT=0
    lbq detect_chroot
    [ "$IS_CHROOT" -eq 1 ]
}

@test "no tool stats /proc/1/root without -L" {
    local bad
    bad=$(grep -nE 'stat( -[a-zA-Z]+)* [^|;]*/proc/[0-9a-z]+/root' "$INSTALLER" "$HOOK" "${BATS_TEST_DIRNAME}"/../../lamboot-* \
        | grep -vE 'stat( -[a-zA-Z]*L[a-zA-Z]*)' || true)
    [ -z "$bad" ]
}

# ===========================================================================
# lamboot-kernel-hook
# ===========================================================================

@test "hook: an automounted separate /boot is named by its filesystem once it has fired" {
    load_hook
    in_foreign_root() { return 1; }
    mountinfo "$ROOT_LINE" "$ESP_AUTOFS" "$ESP_VFAT" "$BOOT_AUTOFS" "$BOOT_EXT4"
    BLS_DIR="/efi/loader/entries"
    lbq resolve_bls_dir
    [ "$BLS_DIR" = "/boot/loader/entries" ]
}

@test "hook: an untriggered /boot automount is read, then named" {
    load_hook
    in_foreign_root() { return 1; }
    mountinfo "$ROOT_LINE" "$ESP_AUTOFS" "$ESP_VFAT" "$BOOT_AUTOFS"
    BLS_DIR="/efi/loader/entries"
    lbq resolve_bls_dir
    [ "$BLS_DIR" = "/boot/loader/entries" ]
    probes | grep -qx 'ls /boot'
}

@test "hook: a /boot on the ESP's own partition stays on the ESP behind an automounted /efi" {
    load_hook
    in_foreign_root() { return 1; }
    mountinfo "$ROOT_LINE" "$ESP_AUTOFS" "$ESP_VFAT" \
        "60 37 254:2 / /boot rw,relatime shared:130 - vfat /dev/vda2 rw"
    BLS_DIR="/efi/loader/entries"
    lbq resolve_bls_dir
    [ "$BLS_DIR" = "/efi/loader/entries" ]
}

@test "hook: in a chroot an automount isn't triggered" {
    load_hook
    in_foreign_root() { return 0; }
    mountinfo "$ROOT_LINE" "$ESP_AUTOFS" "$ESP_VFAT" "$BOOT_AUTOFS"
    BLS_DIR="/efi/loader/entries"
    lbq resolve_bls_dir
    if probes | grep -q '^ls '; then return 1; fi
}

# ===========================================================================
# lamboot-host-sampler
# ===========================================================================

@test "sampler: an automounted /efi that has fired is found as the ESP" {
    mountinfo "$ROOT_LINE" "$ESP_AUTOFS" "$ESP_VFAT"
    run bash -c "
        $(awk '/^find_esp_mount\(\)/,/^}/' "$SAMPLER")
        find_esp_mount"
    [ "$status" -eq 0 ]
    [ "$output" = "/efi" ]
}
