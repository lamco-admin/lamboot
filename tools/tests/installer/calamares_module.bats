#!/usr/bin/env bats
#
# Contract between the Calamares module (packaging/installers/calamares/
# lamboot/main.py) and lamboot-install: every command line the module builds
# must be one lamboot-install's own parser accepts, and each lamboot.conf
# setting must reach the installer as the option it stands for. Up to 0.16.5
# the module passed --with-drivers=VALUE, which the parser rejects, so any
# drivers setting but "auto" failed the bootloader step of the install.
#
# flexibility: every documented lamboot.conf value installs, and so does
#   "minimal", the name older confs carry.
#   The installed system's own lamboot-install is run where it has one, with the
#   account's password for the Secure Boot key; the live system's with --root
#   where it hasn't.
# security: a drivers value the installer doesn't know fails the job before
#   lamboot-install runs and changes nothing on the target. A kernel LamBoot
#   can't read doesn't stop the installation while another loader is there, and
#   does when none is. The password is never an argument or in a log.

load helper

MODULE="${BATS_TEST_DIRNAME}/../../../packaging/installers/calamares/lamboot/main.py"

setup() {
    load_installer
    STUB="${BATS_TEST_TMPDIR}/stub"
    TARGET="${BATS_TEST_TMPDIR}/target"
    ARGV_FILE="${BATS_TEST_TMPDIR}/argv"
    mkdir -p "$STUB" "$TARGET"

    # Stand-in for lamboot-install: records its arguments one per line and
    # reports success the way protocol v1 does.
    cat > "${STUB}/lamboot-install" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "$ARGV_FILE"
echo '{"event":"done","exit_code":0,"exit_name":"ok"}'
EOF
    chmod +x "${STUB}/lamboot-install"

    # The part of Calamares' libcalamares API the module calls.
    cat > "${STUB}/libcalamares.py" <<'EOF'
import json
import os
import subprocess
import types

job = types.SimpleNamespace(
    configuration=json.loads(os.environ["CALAMARES_CONF"]),
    setprogress=lambda fraction: None,
)


STORAGE = {
    "rootMountPoint": os.environ["CALAMARES_ROOT"],
    "efiSystemPartition": "/boot/efi",
    "firmwareType": os.environ.get("FIRMWARE", "efi"),
    "password": os.environ.get("ACCOUNT_PASSWORD", "")[::-1],
    "partitions": json.loads(os.environ.get("PARTITIONS", "[]")),
}


class _GlobalStorage:
    def value(self, key):
        return STORAGE.get(key)


def _log(msg):
    with open(os.environ["LOG_FILE"], "a") as f:
        f.write(msg + "\n")


# The target's command, run as Calamares does in its chroot.
def _target_env_process_output(command, callback=None, input="", timeout=0):
    command = [STORAGE["rootMountPoint"] + command[0], *command[1:]]
    p = subprocess.run(command, input=input, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    for line in p.stdout.splitlines(keepends=True):
        callback(line)
    if p.returncode:
        raise subprocess.CalledProcessError(p.returncode, command)
    return 0


def _check_target_env_output(command, input="", timeout=0):
    return subprocess.check_output([STORAGE["rootMountPoint"] + command[0], *command[1:]], text=True)


globalstorage = _GlobalStorage()
utils = types.SimpleNamespace(
    debug=_log,
    warning=_log,
    obscure=lambda text: text[::-1],
    target_env_process_output=_target_env_process_output,
    check_target_env_output=_check_target_env_output,
)
EOF

    cat > "${STUB}/run_module.py" <<'EOF'
import importlib.util
import json
import sys

spec = importlib.util.spec_from_file_location("lamboot_calamares", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
if len(sys.argv) > 2:
    print(module.pretty_name())
else:
    print(json.dumps(module.run()))
EOF
}

# run_module [JSON-MEMBERS] — run the module's run() with these lamboot.conf
# settings and print its result as JSON ("null" is success).
run_module() {
    local conf="{\"lamboot_install\": \"${STUB}/lamboot-install\"${1:+, $1}}"
    rm -f "$ARGV_FILE"
    LOG_FILE="${BATS_TEST_TMPDIR}/log" PYTHONDONTWRITEBYTECODE=1 CALAMARES_CONF="$conf" CALAMARES_ROOT="$TARGET" \
        ARGV_FILE="$ARGV_FILE" python3 "${STUB}/run_module.py" "$MODULE" ${STATUS_LINE:+status}
}

# in_target EXIT [JSON-LINE...] — the installed system has its own lamboot-install,
# which prints the lines and ends with EXIT.
in_target() {
    export TARGET_RC="$1" SAYS="${BATS_TEST_TMPDIR}/says" STDIN_FILE="${BATS_TEST_TMPDIR}/stdin"
    shift
    printf '%s\n' "$@" > "$SAYS"
    mkdir -p "${TARGET}${STUB}"
    cat > "${TARGET}${STUB}/lamboot-install" <<'EOF'
#!/bin/bash
[ "$1" != --capabilities ] || { echo '{"flags":["--json","--mok-password-stdin"]}'; exit 0; }
printf '%s\n' "$@" > "$ARGV_FILE"
cat > "$STDIN_FILE"
cat "$SAYS"
exit "$TARGET_RC"
EOF
    chmod +x "${TARGET}${STUB}/lamboot-install"
}

# parsed ARG... — run lamboot-install's own parser on ARG... and print the
# driver policy it settled on. stderr joins stdout so a rejection shows why;
# lb drops stderr.
parsed() {
    {
        parse_options "$@"
        echo "$OPT_WITH_DRIVERS_LEGACY"
    } 2>&1
}

@test "flex: the default drivers setting adds no driver option" {
    [ -e "${BATS_TEST_DIRNAME}/../../../packaging/installers/calamares" ] || skip "packaging/installers/calamares isn't in this tree"
    lb run_module
    [ "$status" -eq 0 ]
    [ "$output" = "null" ]
    [ "$(grep -c 'with-drivers' "$ARGV_FILE")" -eq 0 ]
}

@test "flex: drivers all and none reach lamboot-install as --with-drivers-legacy" {
    [ -e "${BATS_TEST_DIRNAME}/../../../packaging/installers/calamares" ] || skip "packaging/installers/calamares isn't in this tree"
    local mode args
    for mode in all none; do
        lb run_module "\"drivers\": \"${mode}\""
        [ "$output" = "null" ]
        grep -qFx -- "--with-drivers-legacy=${mode}" "$ARGV_FILE"
        mapfile -t args < "$ARGV_FILE"
        lb parsed "${args[@]}"
        [ "$status" -eq 0 ]
        [ "$output" = "$mode" ]
    done
}

@test "flex: \"minimal\" from an older lamboot.conf installs as auto" {
    [ -e "${BATS_TEST_DIRNAME}/../../../packaging/installers/calamares" ] || skip "packaging/installers/calamares isn't in this tree"
    lb run_module '"drivers": "minimal"'
    [ "$output" = "null" ]
    [ "$(grep -c 'with-drivers' "$ARGV_FILE")" -eq 0 ]
}

@test "sec: an unknown drivers value fails the job before lamboot-install runs" {
    [ -e "${BATS_TEST_DIRNAME}/../../../packaging/installers/calamares" ] || skip "packaging/installers/calamares isn't in this tree"
    lb run_module '"drivers": "every"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"lamboot: invalid drivers"* ]]
    [[ "$output" == *"auto, all, none"* ]]
    [ ! -e "$ARGV_FILE" ]
}

@test "sec: every command line the module builds is one lamboot-install parses" {
    [ -e "${BATS_TEST_DIRNAME}/../../../packaging/installers/calamares" ] || skip "packaging/installers/calamares isn't in this tree"
    local signing drivers replace no_entry args
    for signing in signed unsigned force; do
        for drivers in auto all none minimal; do
            for replace in true false; do
                for no_entry in true false; do
                    lb run_module "\"signing_mode\": \"${signing}\", \"drivers\": \"${drivers}\", \"replace_existing\": ${replace}, \"no_efi_entry\": ${no_entry}"
                    [ "$output" = "null" ]
                    mapfile -t args < "$ARGV_FILE"
                    lb parsed "${args[@]}"
                    if [ "$status" -ne 0 ]; then
                        echo "rejected: ${args[*]}: ${output}"
                        return 1
                    fi
                done
            done
        done
    done
}

@test "flex: the installed system's lamboot-install runs there, with the account's password" {
    [ -e "$MODULE" ] || skip "packaging/installers/calamares isn't in this tree"
    in_target 0 '{"event":"done","exit_code":0,"exit_name":"ok"}'
    export ACCOUNT_PASSWORD='Login Pass 1'
    lb run_module
    [ "$output" = null ]
    grep -qx -- '--esp' "$ARGV_FILE"
    grep -qx -- '/boot/efi' "$ARGV_FILE"
    grep -qx -- '--mok-password-stdin' "$ARGV_FILE"
    if grep -q -- '--root' "$ARGV_FILE"; then return 1; fi
    [ "$(cat "$STDIN_FILE")" = 'Login Pass 1' ]
    if grep -q 'Login Pass' "$ARGV_FILE" "${BATS_TEST_TMPDIR}/log"; then return 1; fi
    STATUS_LINE=1
    lb run_module
    [[ "$output" == *"use your new password"* ]]
    # No key is asked for where LamBoot won't be installed.
    export PARTITIONS='[{"mountPoint":"/boot/efi"},{"mountPoint":"/","luksMapperName":"luks-1"}]'
    lb run_module
    [ "$output" = "Installing LamBoot bootloader" ]
    export PARTITIONS='[{"mountPoint":"/boot"},{"mountPoint":"/","luksMapperName":"luks-1"}]'
    lb run_module
    [[ "$output" == *"use your new password"* ]]
}

@test "flex: without an account password nothing is promised" {
    [ -e "$MODULE" ] || skip "packaging/installers/calamares isn't in this tree"
    in_target 2 '{"event":"done","exit_code":2,"exit_name":"partial"}'
    lb run_module
    [ "$output" = null ]
    if grep -q -- '--mok-password-stdin' "$ARGV_FILE"; then return 1; fi
    STATUS_LINE=1
    lb run_module
    [ "$output" = "Installing LamBoot bootloader" ]
}

@test "flex: only the live system has it: --root, and a word about updates" {
    [ -e "$MODULE" ] || skip "packaging/installers/calamares isn't in this tree"
    lb run_module
    [ "$output" = null ]
    grep -qx -- '--root' "$ARGV_FILE"
    grep -q "won't be updated" "${BATS_TEST_TMPDIR}/log"
}

@test "sec: a failure shows lamboot-install's own words" {
    [ -e "$MODULE" ] || skip "packaging/installers/calamares isn't in this tree"
    in_target 1 '{"event":"error","msg":"The ESP is full.\nFree 3 MB.","exit_code":1}' '{"event":"done","exit_code":1,"exit_name":"error"}'
    lb run_module
    [[ "$output" == *"The ESP is full."* && "$output" == *"couldn't be installed"* ]]
}

@test "sec: a /boot LamBoot can't read stops the installation only when nothing else starts it" {
    [ -e "$MODULE" ] || skip "packaging/installers/calamares isn't in this tree"
    in_target 9 '{"event":"error","msg":"/boot is inside LUKS","exit_code":9}' '{"event":"done","exit_code":9,"exit_name":"kernels_unreadable"}'
    lb run_module
    [[ "$output" == *"/boot is inside LUKS"* ]]
    mkdir -p "${TARGET}/boot/efi/EFI/LamBoot" "${TARGET}/boot/efi/EFI/ubuntu"
    : > "${TARGET}/boot/efi/EFI/LamBoot/lambootx64.efi"
    lb run_module
    [ "$output" != null ]
    : > "${TARGET}/boot/efi/EFI/ubuntu/shimx64.efi"
    lb run_module
    [ "$output" = null ]
    grep -q "keeps its other boot loader" "${BATS_TEST_TMPDIR}/log"
}

@test "flex: on BIOS firmware the job does nothing and the installation goes on" {
    [ -e "$MODULE" ] || skip "packaging/installers/calamares isn't in this tree"
    export FIRMWARE=bios
    lb run_module
    [ "$output" = null ]
    [ ! -e "$ARGV_FILE" ]
}
