#!/usr/bin/env bats
#
# The hookscript runs as root at every VM start. It needs Python once, to read
# fleet.toml. It used to write the program to a file in the shared temp
# directory and run `python3 <file>`: Python puts a script's directory first on
# its module path, so a local user who planted json.py or tomllib.py next to
# it got that code run as root.
#
# security: no planted module in the temp directory, the current directory or
#   PYTHONPATH is ever imported, and nothing is written to the temp directory.
# flexibility: the fleet config still reaches the per-VM JSON.

bats_require_minimum_version 1.5.0

load hook_helper

setup() {
    hook_setup
    stub_real_python
    write_fleet_toml
    write_vm_conf 100 'name: web1' 'tags: frontend;prod'
}

@test "security: modules planted in TMPDIR are never imported" {
    plant_hostile "${BATS_TEST_TMPDIR}/evil-tmp"
    TMPDIR="${BATS_TEST_TMPDIR}/evil-tmp" run_hook 100 pre-start
    [ "$status" -eq 0 ]
    [ ! -e "$MARKER" ]
}

@test "security: modules planted in the current directory are never imported" {
    plant_hostile "${BATS_TEST_TMPDIR}/evil-cwd"
    cd "${BATS_TEST_TMPDIR}/evil-cwd"
    run_hook 100 pre-start
    [ "$status" -eq 0 ]
    [ ! -e "$MARKER" ]
}

@test "security: modules planted on PYTHONPATH are never imported" {
    plant_hostile "${BATS_TEST_TMPDIR}/evil-path"
    PYTHONPATH="${BATS_TEST_TMPDIR}/evil-path" run_hook 100 pre-start
    [ "$status" -eq 0 ]
    [ ! -e "$MARKER" ]
}

@test "security: planted modules in every place at once never run" {
    plant_hostile "${BATS_TEST_TMPDIR}/evil"
    cd "${BATS_TEST_TMPDIR}/evil"
    TMPDIR="${BATS_TEST_TMPDIR}/evil" PYTHONPATH="${BATS_TEST_TMPDIR}/evil" PYTHONSTARTUP="${BATS_TEST_TMPDIR}/evil/json.py" \
        run_hook 100 pre-start
    [ "$status" -eq 0 ]
    [ ! -e "$MARKER" ]
}

@test "security: -I alone keeps them out when the environment and directory are hostile" {
    # Stands in for a failure of the hook's own scrubbing: the interpreter is
    # started from the evil directory with PYTHONPATH set.
    plant_hostile "${BATS_TEST_TMPDIR}/evil"
    stub python3 <<BODY
cd "${BATS_TEST_TMPDIR}/evil"
export PYTHONPATH="${BATS_TEST_TMPDIR}/evil"
exec /usr/bin/python3 "\$@"
BODY
    run_hook 100 pre-start
    [ "$status" -eq 0 ]
    [ ! -e "$MARKER" ]
    grep -q '"role": "web"' "${STATE}/100.json"
}

@test "security: the program travels in argv, not in a file" {
    run_hook 100 pre-start
    [ "$status" -eq 0 ]
    grep -q '^python3 \[-I\] \[-c\] ' "$CALLS"
    run ! grep -q 'lamboot-hook-toml' "$CALLS"
}

@test "security: nothing is created in the temp directory" {
    mkdir "${BATS_TEST_TMPDIR}/tmpdir"
    TMPDIR="${BATS_TEST_TMPDIR}/tmpdir" run_hook 100 pre-start
    [ "$status" -eq 0 ]
    [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmpdir")" ]
}

@test "security: Python starts in / with no PYTHON, TMPDIR or LD_ variables and umask 077" {
    mkdir "${BATS_TEST_TMPDIR}/elsewhere"
    cd "${BATS_TEST_TMPDIR}/elsewhere"
    TMPDIR=/x PYTHONPATH=/x PYTHONHOME=/x LD_PRELOAD=/x PERL5LIB=/x run_hook 100 pre-start
    [ "$status" -eq 0 ]
    grep -qx 'cwd=/' "${ROOT}/python-env.log"
    grep -qx 'umask=0077' "${ROOT}/python-env.log"
    run ! grep -E '^(PYTHON|TMPDIR|LD_|PERL5LIB)' "${ROOT}/python-env.log"
}

@test "flex: fleet id and role from fleet.toml and the VM's tags reach the JSON" {
    run_hook 100 pre-start
    [ "$status" -eq 0 ]
    grep -q '"fleet_id": "prod-eu"' "${STATE}/100.json"
    grep -q '"role": "web"' "${STATE}/100.json"
    grep -q '"tags_at_setup": \["frontend","prod"\]' "${STATE}/100.json"
}

@test "flex: a non-v1 schema_version gives an empty fleet config" {
    sed -i 's/schema_version = 1/schema_version = 2/g' "${ROOT}/etc/lamboot/fleet.toml"
    run_hook 100 pre-start
    [ "$status" -eq 0 ]
    grep -q '"fleet_id": ""' "${STATE}/100.json"
    grep -q '"role": ""' "${STATE}/100.json"
}

@test "flex: an explicit [roles] entry wins over tags" {
    printf '\n[roles]\n"100" = "gateway"\n' >> "${ROOT}/etc/lamboot/fleet.toml"
    run_hook 100 pre-start
    grep -q '"role": "gateway"' "${STATE}/100.json"
}
