#!/usr/bin/env bats
#
# Two installer runs (a package hook and a person, or two hooks) must not write
# the ESP at once: both would read the same manifest and one would overwrite the
# other's files. The installer takes an exclusive flock on a lock file under the
# root's /run/lock and, if it's held, refuses with exit code 8 and says so.
#
# flexibility: a free lock is taken without a word, --root puts the lock file
#   under the target, a missing flock degrades to no lock, and a dry run takes
#   none because it writes nothing.
# security: a held lock stops every mode that writes (install, update, remove,
#   refresh) before a single file is written, with a code of its own.

bats_require_minimum_version 1.5.0

load cli_helper

setup() {
    cli_setup
    mkdir -p "${ROOT}/run/lock"
    LOCK="${ROOT}/run/lock/lamboot-install.lock"
    HOLDER=""
}

teardown() {
    [ -z "$HOLDER" ] || { kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null; } || true
}

# hold_lock — another process holds the lock until teardown.
hold_lock() {
    flock "$LOCK" sleep 60 &
    HOLDER=$!
    local i
    for i in $(seq 1 50); do
        flock -n "$LOCK" true 2>/dev/null || return 0
        sleep 0.1
    done
    return 1
}

@test "sec: an install is refused with exit 8 while another run holds the lock" {
    hold_lock
    before=$(tree_listing)
    cli
    [ "$status" -eq 8 ]
    [[ "$output" == *"lamboot-install is already writing to the ESP"* ]]
    [[ "$output" == *"${LOCK}"* ]]
    [ "$before" = "$(tree_listing)" ]
}

@test "sec: --update, --remove and --refresh are refused the same way" {
    cli
    hold_lock
    for mode in --update --remove --refresh; do
        cli "$mode"
        [ "$status" -eq 8 ]
    done
    [ -f "$(installed_loader)" ]
}

@test "flex: --json reports the refusal as an error event and a done event with code 8" {
    hold_lock
    cli --json
    [ "$status" -eq 8 ]
    printf '%s\n' "$output" | jq -s -e '.[-1].event == "done" and .[-1].exit_code == 8 and .[-1].exit_name == "busy"' >/dev/null
    printf '%s\n' "$output" | jq -s -e 'map(select(.event == "error")) | length == 1' >/dev/null
}

@test "flex: a free lock is taken silently and the run goes ahead" {
    cli
    [ "$status" -eq 2 ]
    [ -f "$(installed_loader)" ]
    [[ "$output" != *"already writing"* ]]
    [ -f "$LOCK" ]
}

@test "flex: the lock is released when the run ends" {
    cli
    flock -n "$LOCK" true
}

@test "flex: --root puts the lock file under the target, with /var/lock as the second choice" {
    rm -rf "${ROOT}/run"
    mkdir -p "${ROOT}/var/lock"
    cli
    [ -f "${ROOT}/var/lock/lamboot-install.lock" ]
    rm -rf "${ROOT}/var/lock"
    cli --remove
    [ -f "${ROOT}/run/lock/lamboot-install.lock" ]
}

@test "sec: --dry-run takes no lock and isn't stopped by a held one" {
    hold_lock
    before=$(tree_listing)
    cli --dry-run
    [ "$status" -eq 0 ]
    [ "$before" = "$(tree_listing)" ]
}

@test "flex: where flock isn't installed the run goes ahead without a lock" {
    restrict_tools_excluding flock
    rm -f "${MOCK_BIN}/flock"
    acquire_install_lock_check() { bash -c 'source "$1"; OPT_ROOT="$2"; OPT_DRY_RUN=0; OPT_JSON=0; OPT_VERBOSE=1; acquire_esp_lock && echo free' _ "$LAMBOOT_INSTALL" "$ROOT"; }
    run acquire_install_lock_check
    [ "$status" -eq 0 ]
    [[ "$output" == *"free" ]]
}

@test "sec: a dry run creates no lock file at all" {
    cli --dry-run
    [ ! -e "$LOCK" ]
}
