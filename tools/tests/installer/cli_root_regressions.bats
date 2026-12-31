#!/usr/bin/env bats
#
# Faults the flag tests in cli_flags.bats turned up in runs against a --root
# target, kept apart so each stays tied to the change that fixed it.
#
# flexibility: an install into a target root verifies the target's own kernels,
#   and a removal takes back everything the install put there.
# security: a dry run writes nothing to the target.

load cli_helper

setup() {
    cli_setup
}

@test "sec: --dry-run leaves the target exactly as it was" {
    before=$(tree_listing)
    cli --dry-run
    [ "$before" = "$(tree_listing)" ]
}

@test "flex: --remove takes back the link that enabled lamboot-mark-success.service" {
    cli
    [ -L "${ROOT}/etc/systemd/system/multi-user.target.wants/lamboot-mark-success.service" ]
    cli --remove
    [ ! -L "${ROOT}/etc/systemd/system/multi-user.target.wants/lamboot-mark-success.service" ]
}

@test "flex: the verification finds the target's kernel and initrd, not the host's" {
    cli
    [[ "$output" == *"(0 with problems)"* ]]
    [[ "$output" != *"MISSING: /boot"* ]]
    [[ "$output" != *"kernel MISSING"* ]]
}

@test "sec: a kernel that really is missing from the target is still reported" {
    mkdir -p "${ESP_PATH}/loader/entries"
    printf 'title Ghost\nversion 9.9.9\nlinux /boot/vmlinuz-9.9.9\ninitrd /boot/initrd.img-9.9.9\n' \
        > "${ESP_PATH}/loader/entries/ghost.conf"
    cli
    [[ "$output" == *"kernel MISSING"* ]]
    [[ "$output" == *"(1 with problems)"* ]]
}

# --replace backs up the ESP, the firmware entries and GRUB's defaults before it
# changes anything. It used /root and the host's /etc/default/grub even when
# --root named another system.

@test "flex: --replace under --root keeps its backup in the target's /root" {
    mkdir -p "${ROOT}/etc/default"
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' > "${ROOT}/etc/default/grub"
    cli --replace
    backup=$(compgen -G "${ROOT}/root/lamboot-migration-*")
    [ -d "$backup" ]
    [ -f "${backup}/esp-backup.tar.gz" ]
    [ -f "${backup}/efibootmgr.txt" ]
    grep -q 'quiet splash' "${backup}/grub-default.txt"
}

@test "sec: --replace under --root reads the target's GRUB defaults, not the host's" {
    # No /etc/default/grub in the target: the host's own file, if it has one,
    # must not be copied into the backup or turned into the target's cmdline.
    cli --replace
    backup=$(compgen -G "${ROOT}/root/lamboot-migration-*")
    [ -d "$backup" ]
    [ ! -e "${backup}/grub-default.txt" ]
}

@test "flex: --replace under --root writes the cmdline it took from the target's GRUB defaults" {
    mkdir -p "${ROOT}/etc/default"
    printf 'GRUB_CMDLINE_LINUX="root=UUID=aaaa-bbbb"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' > "${ROOT}/etc/default/grub"
    rm -f "${ROOT}/etc/kernel-cmdline" "${ROOT}/etc/kernel/cmdline"
    cli --replace
    [ -f "${ROOT}/etc/kernel/cmdline" ]
    grep -q 'root=UUID=aaaa-bbbb' "${ROOT}/etc/kernel/cmdline"
}

# A dry run writes nothing, so the loader it reports on isn't on the ESP and a
# verification of the ESP can only fail. It used to say "installed with 4
# issue(s)" and exit 2, the code for a partial install.

@test "flex: --dry-run says it was a dry run and exits 0" {
    cli --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"Dry run: nothing was changed"* ]]
    [[ "$output" != *"issue(s)"* ]]
    [[ "$output" != *"MISSING"* ]]
    [[ "$output" != *"installed successfully"* ]]
}

@test "flex: --dry-run --json ends with a done event that has exit code 0" {
    cli --dry-run --json
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | jq -s -e '.[-1].event == "done" and .[-1].exit_code == 0' >/dev/null
}

@test "sec: --replace --dry-run backs nothing up and leaves the target as it was" {
    mkdir -p "${ROOT}/etc/default"
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' > "${ROOT}/etc/default/grub"
    before=$(tree_listing)
    cli --replace --dry-run
    [ "$status" -eq 0 ]
    [ "$before" = "$(tree_listing)" ]
    [[ "$output" == *"[dry-run]"* ]]
}
