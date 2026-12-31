#!/usr/bin/env bats
#
# Dual contract for the rescue image dracut makes on Fedora and its relatives.
#
# flexibility: the image gets an entry from LamBoot when it has none.
# security: dracut's entry is never doubled, and never stands in for the normal
#   entry of the kernel whose version it carries.

bats_require_minimum_version 1.5.0

load cli_helper

MID=37a4ae125ec04679814eeb5ae8b367ed
VER=6.1.0-test

setup() {
    cli_setup
    CONF_DIR="${ESP_PATH}/loader/entries"
    mkdir -p "$CONF_DIR"
    printf 'ID=fedora\nPRETTY_NAME="Fedora Linux 43"\n' > "${ROOT}/etc/os-release"
    printf '%s\n' "$MID" > "${ROOT}/etc/machine-id"
    : > "${ROOT}/boot/vmlinuz-0-rescue-${MID}"; : > "${ROOT}/boot/initramfs-0-rescue-${MID}.img"
}

# As dracut's 51-dracut-rescue.install writes it, with the version of a kernel
# that's installed too.
dracut_entry() {
    mkdir -p "${ESP_PATH}/${MID}/0-rescue"
    : > "${ESP_PATH}/${MID}/0-rescue/linux"; : > "${ESP_PATH}/${MID}/0-rescue/initrd"
    printf 'title      Fedora Linux 43 - Rescue Image\nversion    %s\nmachine-id %s\noptions    root=UUID=abc ro\nlinux      /%s/0-rescue/linux\ninitrd     /%s/0-rescue/initrd\n' \
        "$VER" "$MID" "$MID" "$MID" > "${CONF_DIR}/${MID}-0-rescue.conf"
}

rescue_entries() { grep -l 0-rescue "$CONF_DIR"/*.conf | wc -l; }

@test "sec: dracut's rescue entry isn't doubled, and the normal kernel gets its own" {
    dracut_entry
    cli
    [ "$(rescue_entries)" -eq 1 ]
    grep -qE "^linux .*vmlinuz-${VER}$" "$CONF_DIR"/*.conf
    [[ "$output" != *"NO boot entry"* ]]
}

@test "flex: a rescue image without an entry gets one" {
    cli
    [ "$(rescue_entries)" -eq 1 ]
    grep -q '^# Written by lamboot-install' "$(grep -l 0-rescue "$CONF_DIR"/*.conf)"
}

@test "flex: --update takes back the second rescue entry and keeps a copy" {
    cli
    [ "$(rescue_entries)" -eq 1 ]
    dracut_entry
    [ "$(rescue_entries)" -eq 2 ]
    cli --update
    [ "$(rescue_entries)" -eq 1 ]
    [ -f "${CONF_DIR}/${MID}-0-rescue.conf" ]
    ls "${ESP_PATH}/EFI/LamBoot/entry-backup" | grep -q rescue
}

@test "flex: LamBoot's own rescue entry survives an update when it's the only one" {
    cli
    cli --update
    [ "$(rescue_entries)" -eq 1 ]
}
