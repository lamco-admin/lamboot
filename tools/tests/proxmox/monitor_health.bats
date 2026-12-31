#!/usr/bin/env bats
# What the monitor reports for a VM, from real-format EDK II stores
# (make_varstore.py builds them; virt-fw-vars reads them the same way).
#
# T3-03, T3-04, T3-05, T3-18 and T5-03 of the lamboot-tools audit: a deleted
# variable isn't current, LamBootLastEntry has no terminator, a counter
# judges against the threshold (a counter of 2 is a warning), and a guest that
# never reported a good boot is unknown, not critical.

load monitor_helper

setup() {
    monitor_setup
}

one_vm() {
    add_efidisk 100 "$@"
    run_monitor --json
    [ "$status" -eq 0 ]
}

@test "a healthy guest: every field decodes" {
    one_vm "${GOOD_VARS[@]}"
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
    [ "$(json_field "$output" 'd[0]["state"]')" = BootedOK ]
    [ "$(json_field "$output" 'd[0]["crash_count"]')" = 0 ]
    [ "$(json_field "$output" 'd[0]["last_entry"]')" = fed ]
    [ "$(json_field "$output" 'd[0]["version"]')" = 0.17.1 ]
    [ "$(json_field "$output" 'd[0]["timestamp"]')" = 2026-12-24T14:30:05 ]
    [ "$(json_field "$output" 'd[0]["success_seen"]')" = True ]
}

@test "a counter of 2 is a warning, 3 is critical (the default threshold is 3)" {
    one_vm LamBootState=01 LamBootCrashCount=02 LamBootSuccessSeen=01
    [ "$(json_field "$output" 'd[0]["status"]')" = warning ]
    one_vm LamBootState=01 LamBootCrashCount=03 LamBootSuccessSeen=01
    [ "$(json_field "$output" 'd[0]["status"]')" = critical ]
}

@test "--threshold moves the line" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=02 LamBootSuccessSeen=01
    run_monitor --json --threshold 2
    [ "$(json_field "$output" 'd[0]["status"]')" = critical ]
    run_monitor --json --threshold 5
    [ "$(json_field "$output" 'd[0]["status"]')" = warning ]
}

@test "[monitor].crash_threshold in fleet.toml sets the line, and a flag wins over it" {
    printf '[monitor]\ncrash_threshold = 5\n' > "$ROOT/etc/lamboot/fleet.toml"
    add_efidisk 100 LamBootState=01 LamBootCrashCount=04 LamBootSuccessSeen=01
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = warning ]
    run_monitor --json --threshold 4
    [ "$(json_field "$output" 'd[0]["status"]')" = critical ]
}

@test "a threshold outside 1 to 255 is refused" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --json --threshold 0
    [ "$status" -eq 2 ]
    run_monitor --json --threshold 300
    [ "$status" -eq 2 ]
}

@test "state 3 alone isn't critical: the loader never writes it, the counter decides" {
    one_vm LamBootState=03 LamBootCrashCount=00 LamBootSuccessSeen=01
    [ "$(json_field "$output" 'd[0]["status"]')" = warning ]
    [ "$(json_field "$output" 'd[0]["state"]')" = CrashLoop ]
    one_vm LamBootState=03 LamBootCrashCount=05 LamBootSuccessSeen=01
    [ "$(json_field "$output" 'd[0]["status"]')" = critical ]
}

@test "a guest that never reported a good boot is unknown, not critical, with the reason" {
    one_vm LamBootState=01 LamBootCrashCount=0f
    [ "$(json_field "$output" 'd[0]["status"]')" = unknown ]
    [[ "$(json_field "$output" 'd[0]["reason"]')" == *"success reporting not seen"* ]]
    [ "$(json_field "$output" 'd[0]["success_seen"]')" = False ]
}

@test "the table shows the reason for an unknown VM" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=0f
    run_monitor
    [[ "$output" == *"UNKN"* ]]
    [[ "$output" == *"success reporting not seen"* ]]
}

@test "a deleted variable isn't reported (T3-04)" {
    one_vm LamBootState=03:fd LamBootCrashCount=05:fd
    # Only deleted LamBoot variables: nothing is current, so the VM is a
    # VM without LamBoot state and isn't listed.
    [ "$output" = "[]" ]
}

@test "a superseded copy loses to its replacement, in either order" {
    one_vm LamBootCrashCount=05:3e LamBootCrashCount=00 LamBootState=02
    [ "$(json_field "$output" 'd[0]["crash_count"]')" = 0 ]
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
    one_vm LamBootCrashCount=00 LamBootCrashCount=05:3e LamBootState=02
    [ "$(json_field "$output" 'd[0]["crash_count"]')" = 0 ]
}

@test "a variable whose header was written but not finished isn't current" {
    one_vm LamBootState=02 LamBootCrashCount=07:7f
    [ "$(json_field "$output" 'd[0]["crash_count"]')" = 0 ]
}

@test "LamBootLastEntry has no terminator: its length comes from the header (T3-05)" {
    one_vm LamBootState=02 LamBootLastEntry=6665646f72612d362e31 Other=aa::other LamBootCrashCount=00
    [ "$(json_field "$output" 'd[0]["last_entry"]')" = fedora-6.1 ]
}

@test "a variable under another vendor GUID with LamBoot's name is ignored" {
    one_vm LamBootState=03::other LamBootCrashCount=09::other LamBootSuccessSeen=01::other
    [ "$output" = "[]" ]
}

@test "a store behind a file-system volume, and one padded with zeros, both read" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    python3 -I "$MAKE_VARSTORE" --wrap-ffs --free-zero --size 4194304 "$ROOT/vols/100.fd" "${GOOD_VARS[@]}"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
}

@test "the built-in reader and virt-fw-vars give the same answer" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=02 LamBootSuccessSeen=01 LamBootLastEntry=61 LamBootVersion=01110000
    run_monitor --json --parser builtin
    builtin="$output"
    run_monitor --json --parser virt-fw-vars
    [ "$(json_field "$output" 'd[0]["parser"]')" = virt-fw-vars ]
    [ "$(json_field "$builtin" 'd[0]["parser"]')" = builtin ]
    for f in status state crash_count last_entry version timestamp success_seen; do
        [ "$(json_field "$output" "d[0]['$f']")" = "$(json_field "$builtin" "d[0]['$f']")" ]
    done
}

@test "with no virt-fw-vars installed the built-in reader answers" {
    rm "$ROOT/bin/virt-fw-vars"
    one_vm "${GOOD_VARS[@]}"
    [ "$(json_field "$output" 'd[0]["parser"]')" = builtin ]
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
}

@test "when virt-fw-vars fails, the built-in reader answers and the failure is said on stderr" {
    stub virt-fw-vars <<'BODY'
exit 2
BODY
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["parser"]')" = builtin ]
    [[ "$stderr" == *"built-in reader"* ]]
}

@test "garbage in the volume is unreadable with a reason, never a traceback" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    head -c 100000 /dev/urandom > "$ROOT/vols/100.fd"
    run_monitor --json
    [ "$status" -eq 0 ]
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    [[ "$stderr" != *Traceback* ]]
}

@test "hostile headers (huge sizes, truncation, flipped bytes) never crash the monitor" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    local i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
        python3 -I - "$ROOT/vols/100.fd" "$i" <<'PY'
import random, sys
path, seed = sys.argv[1], int(sys.argv[2])
random.seed(seed)
data = bytearray(open(path, "rb").read())
for _ in range(40):
    data[random.randrange(0, 600)] = random.randrange(256)
if seed % 3 == 0:
    data[0x64 + 32:0x64 + 40] = b"\xff" * 8
if seed % 4 == 0:
    del data[random.randrange(100, len(data)):]
open(path, "wb").write(bytes(data))
PY
        run_monitor --json --parser builtin
        [ "$status" -eq 0 ]
        [[ "$stderr" != *Traceback* ]]
        json_field "$output" 'len(d)' >/dev/null
        python3 -I "$MAKE_VARSTORE" "$ROOT/vols/100.fd" "${GOOD_VARS[@]}"
    done
}
