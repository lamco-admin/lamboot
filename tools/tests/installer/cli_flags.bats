#!/usr/bin/env bats
#
# The command-line flags of lamboot-install, driven through main() against a
# fake target root (see cli_helper.bash). Until now most flags were only
# exercised by setting the OPT_ variable a flag would set, so a flag that the
# parser dropped or mis-mapped went unnoticed.
#
# flexibility: each flag does what --help says it does, and does only that: the
#   files, entries and output it controls change, nothing else does.
# security: a flag that destroys, replaces or overrides something is refused
#   without its own opt-in, and a refusal leaves the target untouched.
#
# Run under --root, an install ends with exit 2: the firmware entry and the MOK
# import are deferred to first boot, which the protocol reports as "partial".

bats_require_minimum_version 1.5.0

load cli_helper

setup() {
    cli_setup
}

# ===========================================================================
# Where it installs: --root, --esp
# ===========================================================================

@test "flex: --root puts the install under the target and --root=PATH is the same" {
    cli_bare --root="$ROOT" --esp "$ESP_PATH" --no-prompt
    [ "$status" -eq 2 ]
    [ -f "$(installed_loader)" ]
    [ -f "${ESP_PATH}/EFI/LamBoot/.install-manifest" ]
    [ -f "${ROOT}/usr/lib/systemd/system/lamboot-mark-success.service" ]
}

@test "flex: --esp decides where the loader goes" {
    mkdir -p "${ROOT}/efi-elsewhere/EFI"
    cli_bare --root "$ROOT" --esp "${ROOT}/efi-elsewhere" --no-prompt
    [ -f "${ROOT}/efi-elsewhere/EFI/LamBoot/lambootx64.efi" ]
    [ ! -e "$(installed_loader)" ]
}

@test "sec: --root and --esp each insist on an argument" {
    cli_bare --root
    [ "$status" -eq 1 ]
    [[ "$output" == *"--root requires a PATH"* ]]
    [[ "$output" != *"parameter null or not set"* ]]
    cli_bare --root "$ROOT" --esp
    [ "$status" -eq 1 ]
    [[ "$output" == *"--esp requires a path argument"* ]]
}

@test "sec: --root= with nothing after it is refused, not taken for the live system" {
    cli_bare --root= --esp "$ESP_PATH" --no-prompt
    [ "$status" -eq 1 ]
    [[ "$output" == *"--root requires a PATH"* ]]
}

@test "sec: an unknown option is refused before anything is written" {
    before=$(tree_listing)
    cli --no-such-flag
    [ "$status" -eq 1 ]
    [[ "$output" == *"Unknown option: --no-such-flag"* ]]
    [ "$before" = "$(tree_listing)" ]
}

# ===========================================================================
# The firmware entry and the fallback path: --no-efi-entry, --fallback,
# --no-fallback, --replace-fallback
# ===========================================================================

@test "flex: --root alone also installs the fallback loader, and says it chose to" {
    cli
    [ -f "$(fallback_loader)" ]
    cmp "$(installed_loader)" "$(fallback_loader)"
    [[ "$output" == *"auto-enabled --fallback under --root"* ]]
}

@test "flex: --fallback installs BOOTX64.EFI as asked, with no auto-enable notice" {
    cli --fallback
    cmp "$(installed_loader)" "$(fallback_loader)"
    [[ "$output" != *"auto-enabled"* ]]
}

@test "flex: --no-fallback leaves the fallback path alone under --root" {
    cli --no-fallback
    [ -f "$(installed_loader)" ]
    [ ! -e "$(fallback_loader)" ]
    [[ "$output" != *"auto-enabled"* ]]
}

@test "flex: --no-efi-entry installs files only: no fallback, no first-boot entry script" {
    cli --no-efi-entry
    [ -f "$(installed_loader)" ]
    [ ! -e "$(fallback_loader)" ]
    [ ! -e "${ROOT}/etc/lamboot/first-boot-nvram.sh" ]
    [ ! -s "$EBM_LOG" ]
}

@test "flex: without --no-efi-entry the entry is left to first boot, which has a script" {
    cli
    [ -x "${ROOT}/etc/lamboot/first-boot-nvram.sh" ] || [ -f "${ROOT}/etc/lamboot/first-boot-nvram.sh" ]
}

@test "sec: a GRUB at the fallback path stays unless --replace-fallback names it" {
    mkdir -p "${ESP_PATH}/EFI/BOOT"
    printf 'MZ GRUB version 2.12 grub_main' > "$(fallback_loader)"
    cp "$(fallback_loader)" "${BATS_TEST_TMPDIR}/grub.orig"
    cli --fallback
    [ "$status" -eq 1 ]
    [[ "$output" == *"would overwrite an existing grub"* ]]
    cmp "$(fallback_loader)" "${BATS_TEST_TMPDIR}/grub.orig"
    # Under --root the fallback is only a default, so the install goes on.
    cli
    [ "$status" -eq 2 ]
    [[ "$output" == *"is grub and stays"* ]]
    [ -f "$(installed_loader)" ]
    cmp "$(fallback_loader)" "${BATS_TEST_TMPDIR}/grub.orig"
}

@test "sec: --force does not stand in for --replace-fallback" {
    mkdir -p "${ESP_PATH}/EFI/BOOT"
    printf 'MZ GRUB version 2.12 grub_main' > "$(fallback_loader)"
    cp "$(fallback_loader)" "${BATS_TEST_TMPDIR}/grub.orig"
    cli --fallback --force
    [ "$status" -eq 1 ]
    cmp "$(fallback_loader)" "${BATS_TEST_TMPDIR}/grub.orig"
}

@test "flex: --replace-fallback takes the path and keeps the old loader as a backup" {
    mkdir -p "${ESP_PATH}/EFI/BOOT"
    printf 'MZ GRUB version 2.12 grub_main' > "$(fallback_loader)"
    cp "$(fallback_loader)" "${BATS_TEST_TMPDIR}/grub.orig"
    cli --replace-fallback
    [ "$status" -eq 2 ]
    cmp "$(installed_loader)" "$(fallback_loader)"
    cmp "${BATS_TEST_TMPDIR}/grub.orig" "$(fallback_loader).lamboot-backup"
}

# ===========================================================================
# Which files: --signed, --with-modules, --with-drivers, --with-drivers-legacy
# ===========================================================================

@test "flex: without --signed the unsigned loader is installed" {
    cli
    [ "$(loader_kind "$(installed_loader)")" = U ]
}

@test "flex: --signed installs the signed loader under the loader's own name" {
    cli --signed
    [ "$(loader_kind "$(installed_loader)")" = S ]
    [ "$(loader_kind "$(fallback_loader)")" = S ]
    [ ! -e "${ESP_PATH}/EFI/LamBoot/lambootx64-signed.efi" ]
}

@test "sec: --signed without a signed loader in the distribution is refused, not downgraded" {
    rm "${DIST}/EFI/LamBoot/lambootx64-signed.efi"
    cli --signed
    [ "$status" -eq 1 ]
    [[ "$output" == *"--signed requested but signed binary not found"* ]]
    [ ! -e "$(installed_loader)" ]
}

@test "flex: modules are installed only with --with-modules" {
    mkdir -p "${DIST}/EFI/LamBoot/modules"
    pe_stub "${DIST}/EFI/LamBoot/modules/nvme-diag.efi" M
    cli
    [ ! -e "${ESP_PATH}/EFI/LamBoot/modules/nvme-diag.efi" ]
    cli --with-modules
    [ -f "${ESP_PATH}/EFI/LamBoot/modules/nvme-diag.efi" ]
}

@test "flex: --with-drivers asks for a driver for a /boot filesystem LamBoot can't read" {
    printf '/dev/vda1 /boot reiserfs defaults 0 2\n' >> "${ROOT}/etc/fstab"
    cli --with-drivers
    [[ "$output" == *"No filesystem driver available for reiserfs"* ]]
}

@test "flex: --with-drivers-legacy=none asks for no driver, even for that filesystem" {
    printf '/dev/vda1 /boot reiserfs defaults 0 2\n' >> "${ROOT}/etc/fstab"
    cli --with-drivers-legacy=none
    [[ "$output" != *"No filesystem driver available"* ]]
    [[ "$output" == *"--with-drivers-legacy=none set but /boot filesystem reiserfs is NOT natively covered"* ]]
}

@test "flex: --with-drivers-legacy all behaves as --with-drivers, in either spelling" {
    printf '/dev/vda1 /boot reiserfs defaults 0 2\n' >> "${ROOT}/etc/fstab"
    cli --with-drivers-legacy all
    [[ "$output" == *"No filesystem driver available for reiserfs"* ]]
}

@test "sec: --with-drivers-legacy takes auto, all or none and nothing else" {
    cli --with-drivers-legacy=most
    [ "$status" -eq 1 ]
    [[ "$output" == *"valid values are auto, all, none"* ]]
    cli --with-drivers-legacy
    [ "$status" -eq 1 ]
}

# ===========================================================================
# The default boot entry: --set-default, --make-default, --no-make-default
# ===========================================================================

@test "flex: --no-make-default leaves a mark that a later plain --update keeps to" {
    cli --no-make-default
    [ -e "${ROOT}/etc/lamboot/no-make-default" ]
    cli --update
    [ -e "${ROOT}/etc/lamboot/no-make-default" ]
}

@test "flex: --set-default forgets that choice, and so does --make-default" {
    cli --no-make-default
    cli --update --set-default
    [ ! -e "${ROOT}/etc/lamboot/no-make-default" ]
    cli --no-make-default
    cli --update --make-default
    [ ! -e "${ROOT}/etc/lamboot/no-make-default" ]
}

# ===========================================================================
# --update and --remove, with --keep-entries and --keep-logs
# ===========================================================================

@test "flex: --update replaces a loader that changed and leaves one that didn't" {
    cli
    cp "$(installed_loader)" "${BATS_TEST_TMPDIR}/loader.before"
    cli --update
    cmp "$(installed_loader)" "${BATS_TEST_TMPDIR}/loader.before"
    pe_stub "${DIST}/EFI/LamBoot/lambootx64.efi" V
    cli --update
    [ "$(loader_kind "$(installed_loader)")" = V ]
}

@test "sec: --update and --remove together are refused" {
    cli --update --remove
    [ "$status" -eq 1 ]
    [[ "$output" == *"--remove and --update are mutually exclusive"* ]]
}

@test "flex: --remove takes back the loader, the fallback, the manifest and the entries" {
    cli
    [ -f "$(installed_loader)" ]
    cli --remove
    [ "$status" -eq 0 ]
    [ ! -e "$(installed_loader)" ]
    [ ! -e "$(fallback_loader)" ]
    [ ! -e "${ESP_PATH}/EFI/LamBoot/.install-manifest" ]
    [ -z "$(ls "${ESP_PATH}/loader/entries" 2>/dev/null)" ]
}

@test "sec: --remove leaves another vendor's files on the ESP alone" {
    mkdir -p "${ESP_PATH}/EFI/ubuntu"
    printf 'shim' > "${ESP_PATH}/EFI/ubuntu/shimx64.efi"
    cli
    cli --remove
    [ -f "${ESP_PATH}/EFI/ubuntu/shimx64.efi" ]
}

@test "flex: --keep-entries keeps the boot entries --remove would take" {
    cli
    cli --remove --keep-entries
    [ ! -e "$(installed_loader)" ]
    [ -n "$(ls "${ESP_PATH}/loader/entries")" ]
}

@test "flex: --keep-logs keeps the boot log, and without it the log goes" {
    cli
    printf 'boot\n' > "${ESP_PATH}/EFI/LamBoot/reports/boot.log"
    cli --remove --keep-logs
    [ -f "${ESP_PATH}/EFI/LamBoot/reports/boot.log" ]
    cli
    printf 'boot\n' > "${ESP_PATH}/EFI/LamBoot/reports/boot.log"
    cli --remove
    [ ! -e "${ESP_PATH}/EFI/LamBoot/reports/boot.log" ]
}

@test "sec: --remove --dry-run changes nothing" {
    cli
    before=$(tree_listing)
    cli --remove --dry-run
    [ "$before" = "$(tree_listing)" ]
    [ -f "$(installed_loader)" ]
}

# ===========================================================================
# --dry-run, --force, --no-bls
# ===========================================================================

@test "sec: --dry-run installs no loader, calls no efibootmgr and says what it would do" {
    cli --dry-run
    [ ! -e "$(installed_loader)" ]
    [ ! -s "$EBM_LOG" ]
    [[ "$output" == *"[dry-run]"* ]]
}

@test "sec: a loader that is too small is refused, and --force is what lets it through" {
    printf 'MZ' > "${DIST}/EFI/LamBoot/lambootx64.efi"
    cli
    [ "$status" -eq 1 ]
    [[ "$output" == *"EFI binary is too small"* ]]
    [ ! -e "$(installed_loader)" ]
    cli --force
    [ "$(stat -c %s "$(installed_loader)")" -eq 2 ]
}

@test "flex: BLS entries are written unless --no-bls" {
    cli
    [ -n "$(ls "${ESP_PATH}/loader/entries")" ]
    cli --remove
    cli --no-bls
    [ -z "$(ls "${ESP_PATH}/loader/entries" 2>/dev/null)" ]
    [ -f "$(installed_loader)" ]
}

# ===========================================================================
# Output: --quiet, --verbose, --json, --no-prompt
# ===========================================================================

@test "flex: the default run names its phases" {
    cli
    [[ "$output" == *"Phase 1: Detecting environment"* ]]
    [[ "$output" == *"✓ Installed lambootx64.efi"* ]]
}

@test "flex: --quiet drops the progress lines but keeps the warnings" {
    cli --quiet
    [[ "$output" != *"Phase 1:"* ]]
    [[ "$output" != *"✓ Installed"* ]]
    [[ "$output" == *"WARNING:"* ]]
    [ -f "$(installed_loader)" ]
}

@test "flex: --quiet prints no BLS verification table line, but still checks the entries" {
    cli --quiet
    [[ "$output" != *"✓ kernel"* ]]
    [[ "$output" != *"✓ initrd"* ]]
    [[ "$output" != *"Debian GNU/Linux (6.1.0-test)"* ]]
    printf 'title Ghost\nversion 9.9.9\nlinux /boot/vmlinuz-9.9.9\ninitrd /boot/initrd.img-9.9.9\n' \
        > "${ESP_PATH}/loader/entries/ghost.conf"
    cli --quiet
    [[ "$output" == *"NO boot entry"* || "$output" == *"MISSING"* ]]
}

@test "flex: --verbose adds the detail lines the default run leaves out" {
    cli
    [[ "$output" != *"Entry token:"* ]]
    cli --verbose
    [[ "$output" == *"Entry token:"* ]]
}

@test "sec: --quiet and --verbose together are refused" {
    cli --quiet --verbose
    [ "$status" -eq 1 ]
    [[ "$output" == *"--quiet and --verbose are mutually exclusive"* ]]
}

@test "flex: --json turns every line into an event, from protocol to done" {
    cli --json
    printf '%s\n' "$output" | jq -s . > "${BATS_TEST_TMPDIR}/events.json"
    [ "$(jq -r '.[0].event' "${BATS_TEST_TMPDIR}/events.json")" = protocol ]
    [ "$(jq -r '.[-1].event' "${BATS_TEST_TMPDIR}/events.json")" = done ]
    [ "$(jq -r '.[-1].exit_code' "${BATS_TEST_TMPDIR}/events.json")" -eq "$status" ]
    [ "$(jq -r '.[0].invoked_args | index("--json") != null' "${BATS_TEST_TMPDIR}/events.json")" = true ]
}

@test "sec: --json reports a refusal as an error event and a done event with the exit code" {
    cli --json --update --remove
    [ "$status" -eq 1 ]
    printf '%s\n' "$output" | jq -s -e 'map(select(.event == "error")) | length == 1' >/dev/null
    printf '%s\n' "$output" | jq -s -e '.[-1].exit_code == 1' >/dev/null
}

@test "flex: --no-prompt is accepted on a run with no terminal and never reads one" {
    cli_bare --root "$ROOT" --esp "$ESP_PATH" --no-prompt < /dev/null
    [ "$status" -eq 2 ]
    [[ "$output" != *"[y/N]"* ]]
}

# ===========================================================================
# Secure Boot flags: --no-shim, --no-mok, --kernel-firmware-db-signed
# ===========================================================================

@test "sec: --no-shim under Secure Boot is refused from the command line, before anything is written" {
    # Secure Boot is detected after the options are read, so a refusal made
    # while reading them never saw it and the guardrail never fired.
    before=$(tree_listing)
    LB_TEST_SB=1 cli --signed --no-shim --no-mok
    [ "$status" -eq 1 ]
    [[ "$output" == *"--no-shim under Secure Boot requires a firmware-DB-signed kernel"* ]]
    [ ! -e "$(installed_loader)" ]
    [ "$before" = "$(tree_listing)" ]
}

@test "flex: --no-shim without Secure Boot is not refused" {
    cli --signed --no-shim --no-mok
    [ -f "$(installed_loader)" ]
}

@test "flex: under Secure Boot --no-shim says the shim chain was skipped" {
    LB_TEST_SB=1 cli --signed --no-shim --kernel-firmware-db-signed --no-mok --verbose
    [[ "$output" == *"Secure Boot shim chain skipped (--no-shim)"* ]]
    [ "$(loader_kind "$(installed_loader)")" = S ]
}

@test "flex: --no-shim with --kernel-firmware-db-signed installs under Secure Boot" {
    LB_TEST_SB=1 cli --signed --no-shim --kernel-firmware-db-signed --no-mok
    [ -f "$(installed_loader)" ]
}

@test "flex: --no-mok leaves the MOK import out of an install that has a shim chain" {
    LB_TEST_SB=1 cli --signed --no-mok
    [ ! -e "${ROOT}/var/lib/lamboot/pending-mok.der" ]
    [[ "$output" != *"MOK enrollment deferred"* ]]
}

# ===========================================================================
# --capcheck-json
# ===========================================================================

capcheck_file() {
    CC="${BATS_TEST_TMPDIR}/capcheck.json"
    printf '%s' "$1" > "$CC"
}

@test "sec: a critical quirk in the capcheck report stops the install before it writes" {
    capcheck_file '{"schema_version":1,"quirks_matched":[{"severity":"critical","id":"q-bad","one_line":"x"}],"summary":{"checks_fail":0,"exit_code":0}}'
    before=$(tree_listing)
    cli --capcheck-json "$CC"
    [ "$status" -eq 1 ]
    [[ "$output" == *"capcheck matched CRITICAL quirk(s): q-bad"* ]]
    [ "$before" = "$(tree_listing)" ]
}

@test "sec: --force carries on past a critical quirk and says so" {
    capcheck_file '{"schema_version":1,"quirks_matched":[{"severity":"critical","id":"q-bad","one_line":"x"}],"summary":{"checks_fail":0,"exit_code":0}}'
    cli --capcheck-json "$CC" --force
    [ "$status" -eq 2 ]
    [[ "$output" == *"proceeding because --force is set"* ]]
    [ -f "$(installed_loader)" ]
}

@test "flex: --capcheck-json=PATH is the same as the two-word form" {
    capcheck_file '{"schema_version":1,"quirks_matched":[{"severity":"critical","id":"q-bad","one_line":"x"}]}'
    cli --capcheck-json="$CC"
    [ "$status" -eq 1 ]
    [[ "$output" == *"q-bad"* ]]
}

@test "flex: a quirk that isn't critical is listed and the install goes on" {
    capcheck_file '{"schema_version":1,"quirks_matched":[{"severity":"warn","id":"q-mild","one_line":"minor"}]}'
    cli --capcheck-json "$CC"
    [ "$status" -eq 2 ]
    [[ "$output" == *"[warn] q-mild"* ]]
    [ -f "$(installed_loader)" ]
}

@test "flex: a report that says Secure Boot is deployed makes the install a signed one" {
    capcheck_file '{"schema_version":1,"domains":[{"name":"secure-boot","checks":[{"name":"secure-boot.state","claim":{"deployed_mode":true}}]}]}'
    cli --capcheck-json "$CC"
    [[ "$output" == *"implying --signed"* ]]
    [ "$(loader_kind "$(installed_loader)")" = S ]
}

@test "flex: a missing or unreadable report is a warning, never a refusal" {
    cli --capcheck-json "${BATS_TEST_TMPDIR}/none.json"
    [ "$status" -eq 2 ]
    [[ "$output" == *"file not found"* ]]
    capcheck_file 'not json at all'
    cli --capcheck-json "$CC"
    [ "$status" -eq 2 ]
    [[ "$output" == *"is not valid JSON"* ]]
}

@test "sec: --capcheck-json insists on a path" {
    cli_bare --root "$ROOT" --capcheck-json
    [ "$status" -eq 1 ]
    [[ "$output" == *"--capcheck-json requires a path argument"* ]]
}

# ===========================================================================
# Proxmox host modes: --proxmox-host, --replace-grub, --refresh, --repair-bls
# ===========================================================================

@test "flex: --proxmox-host chainloads from GRUB and does not touch the entries or the default" {
    pve_root
    cli --proxmox-host
    grep -qF 'search --no-floppy --fs-uuid --set=root ABCD-1234' "${ROOT}/etc/grub.d/40_custom"
    grep -qF 'chainloader /EFI/LamBoot/lambootx64.efi' "${ROOT}/etc/grub.d/40_custom"
    [ -f "$(installed_loader)" ]
    [ -z "$(ls "${ESP_PATH}/loader/entries" 2>/dev/null)" ]
    ! grep -qE -- '(^| )(-c|--create|-o|--bootorder|-n|--bootnext)( |$)' "$EBM_LOG"
    [ ! -e "${ROOT}/etc/kernel/install.d/00-lamboot-cmdline-sync" ]
}

@test "flex: --proxmox-host run twice keeps one menu entry" {
    pve_root
    cli --proxmox-host
    cli --proxmox-host
    [ "$(grep -c '^menuentry "LamBoot (chainload)"' "${ROOT}/etc/grub.d/40_custom")" -eq 1 ]
}

@test "flex: --replace-grub writes the BLS entries, the kernel cmdline and the sync hook too" {
    pve_root
    cli --replace-grub
    grep -qF 'chainloader /EFI/LamBoot/lambootx64.efi' "${ROOT}/etc/grub.d/40_custom"
    [ -n "$(ls "${ESP_PATH}/loader/entries")" ]
    grep -qx 'quiet' "${ROOT}/etc/kernel/cmdline"
    [ -x "${ROOT}/etc/kernel/install.d/00-lamboot-cmdline-sync" ]
}

@test "sec: --proxmox-host with --make-default is refused before anything is written" {
    pve_root
    CLI_RUN='!' cli --proxmox-host --make-default
    [[ "$output" == *"it can't be the default"* ]]
    [ ! -e "$(installed_loader)" ]
    ! grep -qF 'LamBoot (chainload)' "${ROOT}/etc/grub.d/40_custom"
}

@test "flex: --root takes the Proxmox cmdline from the target, not from the running kernel" {
    pve_root
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="lbt_default=1 quiet"\nGRUB_CMDLINE_LINUX="lbt_base=1"\n' > "${ROOT}/etc/default/grub"
    cli --replace-grub
    [ "$(cat "${ROOT}/etc/kernel/cmdline")" = "lbt_base=1 lbt_default=1 quiet" ]
}

@test "flex: --root points lamboot-grub-inspect at the target's GRUB files" {
    pve_root
    export LAMBOOT_GRUB_INSPECT_BIN="${MOCK_BIN}/lamboot-grub-inspect"
    printf '#!/bin/sh\necho "$*" >> "%s"\ncase "$*" in *parse-default-grub) echo full_cmdline=lbt_from_inspect ;; esac\n' \
        "${BATS_TEST_TMPDIR}/inspect.log" > "$LAMBOOT_GRUB_INSPECT_BIN"
    chmod +x "$LAMBOOT_GRUB_INSPECT_BIN"
    cli --replace-grub
    [ "$(cat "${ROOT}/etc/kernel/cmdline")" = "lbt_from_inspect" ]
    grep -qF -- "--grub-cfg ${ROOT}/boot/grub/grub.cfg --default-grub ${ROOT}/etc/default/grub --grubenv ${ROOT}/boot/grub/grubenv compare-cmdline" "${BATS_TEST_TMPDIR}/inspect.log"
    ! grep -qE -- '(--grub-cfg|--default-grub|--grubenv) /(boot|etc)/' "${BATS_TEST_TMPDIR}/inspect.log"
}

@test "flex: --remove takes the GRUB menu entry and the sync hook back off a Proxmox host" {
    pve_root
    cli --replace-grub
    cli --remove
    [ "$status" -eq 0 ]
    ! grep -qF 'LamBoot (chainload)' "${ROOT}/etc/grub.d/40_custom"
    [ ! -e "${ROOT}/etc/kernel/install.d/00-lamboot-cmdline-sync" ]
}

@test "sec: --replace-grub and --remove give an existing kernel command line file back" {
    pve_root
    printf 'root=/dev/x mine=1\n' > "${ROOT}/etc/kernel/cmdline"
    cli --replace-grub
    grep -qx 'quiet' "${ROOT}/etc/kernel/cmdline"
    cli --replace-grub
    cli --remove
    [ "$(cat "${ROOT}/etc/kernel/cmdline")" = "root=/dev/x mine=1" ]
    [ ! -e "${ROOT}/var/lib/lamboot" ]
    [ ! -e "${ROOT}/etc/lamboot" ]
}

@test "flex: --remove deletes the kernel command line file LamBoot made, and keeps a changed one" {
    pve_root
    cli --replace-grub
    cli --remove
    [ ! -e "${ROOT}/etc/kernel/cmdline" ]
    cli --replace-grub
    echo 'root=/dev/y' > "${ROOT}/etc/kernel/cmdline"
    cli --remove
    [ "$(cat "${ROOT}/etc/kernel/cmdline")" = "root=/dev/y" ]
    [[ "$output" == *"was changed after LamBoot wrote it"* ]]
}

@test "flex: on a Proxmox host the entries carry Proxmox's name, and the closing lines name real commands" {
    pve_root
    mkdir -p "${ROOT}/etc/pve"
    cli --replace-grub
    grep -rq '^title  *Proxmox Virtual Environment' "${ESP_PATH}/loader/entries"
    [[ "$output" != *"lamboot-reboot-once"* ]]
    [[ "$output" != *"/boot/loader/entries/lamboot-"* ]]
    [[ "$output" != *"covered (proxmox-boot-tool)"* ]]
}

@test "flex: --refresh asks the kernel hook for each kernel without forcing, and nothing else" {
    mock_kernel_hook
    add_kernel 6.2.0-test
    cli --refresh
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$HOOK_LOG")" -eq 2 ]
    grep -qx 'force=0 add 6.1.0-test' "$HOOK_LOG"
    grep -qx 'force=0 add 6.2.0-test' "$HOOK_LOG"
    [ ! -e "$(installed_loader)" ]
}

@test "flex: --repair-bls forces the hook and prunes entries of kernels that are gone" {
    mock_kernel_hook
    mkdir -p "${ESP_PATH}/loader/entries"
    printf 'title Old\nversion 5.0.0-gone\n' > "${ESP_PATH}/loader/entries/lamboot-5.0.0-gone.conf"
    printf 'title Now\nversion 6.1.0-test\n' > "${ESP_PATH}/loader/entries/lamboot-6.1.0-test.conf"
    cli --repair-bls
    [ "$status" -eq 0 ]
    grep -qx 'force=1 add 6.1.0-test' "$HOOK_LOG"
    [ ! -e "${ESP_PATH}/loader/entries/lamboot-5.0.0-gone.conf" ]
    [ -e "${ESP_PATH}/loader/entries/lamboot-6.1.0-test.conf" ]
}

@test "flex: a plain --refresh keeps the entry of a kernel that's gone" {
    mock_kernel_hook
    mkdir -p "${ESP_PATH}/loader/entries"
    printf 'title Old\nversion 5.0.0-gone\n' > "${ESP_PATH}/loader/entries/lamboot-5.0.0-gone.conf"
    cli --refresh
    [ -e "${ESP_PATH}/loader/entries/lamboot-5.0.0-gone.conf" ]
}

@test "sec: --refresh names a kernel the hook failed on instead of passing over it" {
    printf '#!/bin/sh\nexit 1\n' > "${MOCK_BIN}/lamboot-kernel-hook"
    chmod +x "${MOCK_BIN}/lamboot-kernel-hook"
    cli --refresh
    [[ "$output" == *"lamboot-kernel-hook add 6.1.0-test failed"* ]]
}

@test "flex: --refresh-shim with no shim copy on the ESP has nothing to do and changes nothing" {
    cli
    before=$(tree_listing)
    cli --refresh-shim --verbose
    [ "$status" -eq 0 ]
    [[ "$output" == *"has no copy of shim"* ]]
    [ "$before" = "$(tree_listing)" ]
}

@test "sec: --refresh-shim can't be combined with the modes it would collide with" {
    cli --refresh-shim --remove
    [ "$status" -eq 1 ]
    [[ "$output" == *"--refresh-shim and --remove are mutually exclusive"* ]]
    cli --refresh-shim --update
    [ "$status" -eq 1 ]
    cli --refresh-shim --replace
    [ "$status" -eq 1 ]
    cli --refresh-shim --refresh
    [ "$status" -eq 1 ]
}

@test "sec: --refresh can't be combined with --remove, --update or --replace" {
    cli --refresh --remove
    [ "$status" -eq 1 ]
    [[ "$output" == *"--refresh and --remove are mutually exclusive"* ]]
    cli --refresh --update
    [ "$status" -eq 1 ]
    cli --refresh --replace
    [ "$status" -eq 1 ]
}
