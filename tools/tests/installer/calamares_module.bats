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
# security: a drivers value the installer doesn't know fails the job before
#   lamboot-install runs and changes nothing on the target.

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
import types

job = types.SimpleNamespace(
    configuration=json.loads(os.environ["CALAMARES_CONF"]),
    setprogress=lambda fraction: None,
)


class _GlobalStorage:
    def value(self, key):
        return os.environ["CALAMARES_ROOT"] if key == "rootMountPoint" else None


globalstorage = _GlobalStorage()
utils = types.SimpleNamespace(debug=lambda msg: None, warning=lambda msg: None)
EOF

    cat > "${STUB}/run_module.py" <<'EOF'
import importlib.util
import json
import sys

spec = importlib.util.spec_from_file_location("lamboot_calamares", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
print(json.dumps(module.run()))
EOF
}

# run_module [JSON-MEMBERS] — run the module's run() with these lamboot.conf
# settings and print its result as JSON ("null" is success).
run_module() {
    local conf="{\"lamboot_install\": \"${STUB}/lamboot-install\"${1:+, $1}}"
    rm -f "$ARGV_FILE"
    PYTHONDONTWRITEBYTECODE=1 CALAMARES_CONF="$conf" CALAMARES_ROOT="$TARGET" ARGV_FILE="$ARGV_FILE" \
        python3 "${STUB}/run_module.py" "$MODULE"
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
