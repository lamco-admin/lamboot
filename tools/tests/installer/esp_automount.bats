#!/usr/bin/env bats
#
# An ESP behind a systemd automount. Arch's default fstab entry for /efi
# carries x-systemd.automount, so until something reads the directory the mount
# table holds only an autofs mount at /efi, and afterwards an autofs mount with
# the vfat one stacked on it, which `findmnt /efi` prints as two lines. Up to
# 0.17.0 the installer asked findmnt about the plain path, saw "autofs" or two
# lines where it wanted "vfat" or one device, and refused /efi as an ESP.
#
# flexibility: an automounted ESP is found whether or not it has been triggered
#   yet, with the mounted one chosen when both lines are there; dry-run does
#   the same and says it read the directory.
# security: only the path of a candidate the host's own mount table lists as
#   autofs is read, nothing is mounted by the installer, an automount that
#   mounts nothing is refused, and under --root an automount is never
#   triggered from the host.

load helper

AUTOFS_LINE="32 37 0:38 / /efi rw,relatime shared:21 - autofs systemd-1 rw,fd=97,pgrp=1,timeout=120,minproto=5,maxproto=5,direct,pipe_ino=4003"
VFAT_LINE="58 32 254:2 / /efi rw,nosuid,nodev,noexec,relatime,nosymfollow shared:128 - vfat /dev/vda2 rw,fmask=0177,dmask=0077,codepage=437,iocharset=ascii,shortname=mixed,utf8,errors=remount-ro"
ROOT_LINE="37 1 0:33 / / rw,relatime shared:1 - ext4 /dev/vda3 rw"

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_ROOT=""
    OPT_ESP=""
    OPT_DRY_RUN=0
    OPT_JSON=0
    OPT_QUIET=0
    OPT_FORCE_FOREIGN_ESP=0
    export MOCK_MOUNTINFO_FILE="${BATS_TEST_TMPDIR}/mountinfo"
    export LS_LOG="${BATS_TEST_TMPDIR}/ls.log" MOUNT_LOG="${BATS_TEST_TMPDIR}/mount.log"
    : > "$LS_LOG"; : > "$MOUNT_LOG"
    mock_findmnt_mountinfo
    cat > "${MOCK_BIN}/lsblk" <<'EOF2'
#!/usr/bin/env bash
for a in "$@"; do
    case "$a" in
        *PARTTYPE*) echo "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"; exit 0 ;;
        *PKNAME*)   echo "vda"; exit 0 ;;
        *PARTN*)    echo "2"; exit 0 ;;
    esac
done
exit 0
EOF2
    # Reading a directory under an automount is what mounts it; this ls does
    # that for /efi when MOCK_AUTOMOUNT_WORKS is 1, and logs what it was asked.
    cat > "${MOCK_BIN}/ls" <<'EOF2'
#!/usr/bin/env bash
echo "${!#}" >> "$LS_LOG"
if [ "${MOCK_AUTOMOUNT_WORKS:-1}" = 1 ] && [ "${!#}" = "/efi" ]; then
    grep -q ' vfat ' "$MOCK_MOUNTINFO_FILE" || echo "$VFAT_LINE" >> "$MOCK_MOUNTINFO_FILE"
fi
exit 0
EOF2
    cat > "${MOCK_BIN}/mount" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >> "$MOUNT_LOG"
exit 1
EOF2
    # The write test touches a file on the ESP, which isn't a directory here.
    printf '#!/usr/bin/env bash\nexit 0\n' > "${MOCK_BIN}/touch"
    chmod +x "${MOCK_BIN}/touch" "${MOCK_BIN}/lsblk" "${MOCK_BIN}/ls" "${MOCK_BIN}/mount"
    export VFAT_LINE
}

mountinfo() { printf '%s\n' "$@" > "$MOCK_MOUNTINFO_FILE"; }

esp_found() { find_esp; echo "$ESP"; }

@test "an untriggered automount at /efi is read once and the ESP behind it is used" {
    mountinfo "$ROOT_LINE" "$AUTOFS_LINE"
    lb esp_found
    [ "$status" -eq 0 ]
    [ "$output" = "/efi" ]
    [ "$(cat "$LS_LOG")" = "/efi" ]
    ! grep -qx '/efi' "$MOUNT_LOG"
}

@test "an automount that's already triggered is used without reading it" {
    mountinfo "$ROOT_LINE" "$AUTOFS_LINE" "$VFAT_LINE"
    lb esp_found
    [ "$status" -eq 0 ]
    [ "$output" = "/efi" ]
    [ ! -s "$LS_LOG" ]
}

@test "under --dry-run the automount is triggered too, and the run says so" {
    OPT_DRY_RUN=1
    mountinfo "$ROOT_LINE" "$AUTOFS_LINE"
    lb esp_found
    [ "$status" -eq 0 ]
    [[ "$output" == *"[dry-run] reading /efi to trigger its systemd automount"* ]]
    [[ "$output" == *"/efi" ]]
}

@test "an automount that mounts nothing is refused, and the installer mounts nothing itself" {
    export MOCK_AUTOMOUNT_WORKS=0
    mountinfo "$ROOT_LINE" "$AUTOFS_LINE"
    lb esp_found
    [ "$status" -ne 0 ]
    ! grep -qx '/efi' "$MOUNT_LOG"
}

@test "a plain vfat mount at /efi is used and nothing is read to trigger anything" {
    mountinfo "$ROOT_LINE" "${VFAT_LINE}"
    lb esp_found
    [ "$status" -eq 0 ]
    [ "$output" = "/efi" ]
    [ ! -s "$LS_LOG" ]
}

@test "is_vfat and is_esp_partition read the mounted filesystem under a triggered automount" {
    mountinfo "$ROOT_LINE" "$AUTOFS_LINE" "$VFAT_LINE"
    lbq is_vfat /efi
    [ "$status" -eq 0 ]
    lbq is_esp_partition /efi
    [ "$status" -eq 0 ]
}

@test "--esp /efi behind an untriggered automount is accepted" {
    mountinfo "$ROOT_LINE" "$AUTOFS_LINE"
    OPT_ESP=/efi
    lb esp_found
    [ "$status" -eq 0 ]
    [ "$output" = "/efi" ]
}

# ===========================================================================
# --root
# ===========================================================================

@test "under --root an untriggered automount isn't read, and the target's /boot ESP is used" {
    local t="${BATS_TEST_TMPDIR}/target"
    mkdir -p "$t/efi" "$t/boot/EFI"
    OPT_ROOT="$t"
    mountinfo "$ROOT_LINE" \
        "32 37 0:38 / ${t}/efi rw,relatime shared:21 - autofs systemd-1 rw,fd=97,pgrp=1,direct" \
        "40 37 254:2 / ${t}/boot rw,relatime shared:30 - vfat /dev/vda2 rw"
    lb esp_found
    [ "$status" -eq 0 ]
    [ "$output" = "${t}/boot" ]
    [ ! -s "$LS_LOG" ]
}

@test "under --root an untriggered automount alone is not an ESP and isn't read" {
    local t="${BATS_TEST_TMPDIR}/target"
    mkdir -p "$t/efi"
    OPT_ROOT="$t"
    mountinfo "$ROOT_LINE" \
        "32 37 0:38 / ${t}/efi rw,relatime shared:21 - autofs systemd-1 rw,fd=97,pgrp=1,direct"
    lb esp_found
    [ "$status" -ne 0 ]
    [ ! -s "$LS_LOG" ]
}

@test "under --root a triggered automount's vfat mount is accepted as it stands" {
    local t="${BATS_TEST_TMPDIR}/target"
    mkdir -p "$t/efi"
    OPT_ROOT="$t"
    mountinfo "$ROOT_LINE" \
        "32 37 0:38 / ${t}/efi rw,relatime shared:21 - autofs systemd-1 rw,fd=97,pgrp=1,direct" \
        "58 32 254:2 / ${t}/efi rw,nosuid,nodev,noexec,relatime shared:128 - vfat /dev/vda2 rw"
    lb esp_found
    [ "$status" -eq 0 ]
    [ "$output" = "${t}/efi" ]
    [ ! -s "$LS_LOG" ]
}
