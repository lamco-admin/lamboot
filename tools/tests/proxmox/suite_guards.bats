#!/usr/bin/env bats
# What keeps the Proxmox tests from leaving anything running and from hanging a run.
# The helper servers (webhook_server.py, qmp_server.py) must end by themselves when
# the test that started them is gone, however it ended: a killed run never reaches
# teardown, and two webhook servers once outlived their tests by 95 minutes because
# the only way they stopped was a `stop` file a teardown might never write.

bats_require_minimum_version 1.5.0

setup() {
    REPO_TESTS="$(cd "$BATS_TEST_DIRNAME" && pwd)"
    HELPERS=()
    command -v python3 >/dev/null 2>&1 || skip "python3 not installed"
}

teardown() {
    local pid
    for pid in "${HELPERS[@]}"; do kill -KILL "$pid" 2>/dev/null || true; done
    return 0
}

# alive PID: running, not a zombie waiting to be reaped.
alive() {
    local state
    state=$(awk '/^State:/ { print $2 }' "/proc/$1/status" 2>/dev/null) || return 1
    [ -n "$state" ] && [ "$state" != Z ]
}

# gone_within SECONDS PID
gone_within() {
    local i
    for ((i = 0; i < $1 * 10; i++)); do
        alive "$2" || return 0
        sleep 0.1
    done
    return 1
}

make_webhook_files() {
    command -v openssl >/dev/null 2>&1 || skip "openssl not installed"
    WH="$BATS_TEST_TMPDIR/wh"
    mkdir -p "$WH"
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WH/key.pem" -out "$WH/cert.pem" -days 2 \
        -subj "/CN=localhost" >/dev/null 2>&1
}

# wait_for_file PATH: PATH exists (the QMP stub's .ready marker is empty).
wait_for_file() {
    local i
    for i in $(seq 100); do [ -e "$1" ] && return 0; sleep 0.1; done
    return 1
}

@test "every directory of .bats files has a setup_suite.bash that loads the suite support" {
    [ -f "$REPO_TESTS/setup_suite.bash" ]
    grep -q 'suite_support.bash' "$REPO_TESTS/setup_suite.bash"
    grep -q 'lbt_suite_up' "$REPO_TESTS/setup_suite.bash"
    grep -q 'lbt_suite_down' "$REPO_TESTS/setup_suite.bash"
}

@test "the webhook server ends when the process that started it is killed without cleanup" {
    make_webhook_files
    bash -c 'python3 -I "$1" "$2" "$3" "$4" </dev/null >/dev/null 2>&1 3>&- & echo $! > "$4/pid.parent"; wait' \
        _ "$REPO_TESTS/webhook_server.py" "$WH/cert.pem" "$WH/key.pem" "$WH" 3>&- &
    local parent=$!
    HELPERS+=("$parent")
    wait_for_file "$WH/port"
    local server
    server=$(cat "$WH/pid")
    HELPERS+=("$server")
    alive "$server"
    kill -KILL "$parent"
    wait "$parent" 2>/dev/null || true
    gone_within 5 "$server"
}

@test "the webhook server ends when its directory is removed (the run's scratch directory is deleted)" {
    make_webhook_files
    python3 -I "$REPO_TESTS/webhook_server.py" "$WH/cert.pem" "$WH/key.pem" "$WH" </dev/null >/dev/null 2>&1 3>&- &
    local server=$!
    HELPERS+=("$server")
    wait_for_file "$WH/port"
    alive "$server"
    rm -rf "$WH"
    gone_within 5 "$server"
}

@test "the webhook server ends after LAMBOOT_TEST_HELPER_MAX_SECONDS even if nothing else happens" {
    make_webhook_files
    LAMBOOT_TEST_HELPER_MAX_SECONDS=2 python3 -I "$REPO_TESTS/webhook_server.py" "$WH/cert.pem" "$WH/key.pem" "$WH" </dev/null >/dev/null 2>&1 3>&- &
    local server=$!
    HELPERS+=("$server")
    wait_for_file "$WH/port"
    alive "$server"
    gone_within 6 "$server"
}

@test "the webhook server still ends on its stop file" {
    make_webhook_files
    python3 -I "$REPO_TESTS/webhook_server.py" "$WH/cert.pem" "$WH/key.pem" "$WH" </dev/null >/dev/null 2>&1 3>&- &
    local server=$!
    HELPERS+=("$server")
    wait_for_file "$WH/port"
    touch "$WH/stop"
    gone_within 5 "$server"
}

@test "the QMP stub ends when the process that started it is killed without cleanup" {
    local sock="$BATS_TEST_TMPDIR/q.sock"
    bash -c 'python3 -I "$1" "$2" running </dev/null >/dev/null 2>&1 3>&- & echo $! > "$2.pid"; wait' \
        _ "$REPO_TESTS/qmp_server.py" "$sock" 3>&- &
    local parent=$!
    HELPERS+=("$parent")
    wait_for_file "$sock.pid"
    wait_for_file "$sock.ready"
    local server
    server=$(cat "$sock.pid")
    HELPERS+=("$server")
    alive "$server"
    kill -KILL "$parent"
    wait "$parent" 2>/dev/null || true
    gone_within 5 "$server"
}

@test "the QMP stub ends after LAMBOOT_TEST_HELPER_MAX_SECONDS" {
    local sock="$BATS_TEST_TMPDIR/q2.sock"
    LAMBOOT_TEST_HELPER_MAX_SECONDS=2 python3 -I "$REPO_TESTS/qmp_server.py" "$sock" running </dev/null >/dev/null 2>&1 3>&- &
    local server=$!
    HELPERS+=("$server")
    wait_for_file "$sock.ready"
    alive "$server"
    gone_within 6 "$server"
}

@test "no test file or helper opens the terminal, and every file that backgrounds a job also kills it" {
    local f bad="" hits
    hits=$(grep -nE '/dev/tty|\bscript +-[a-z]*c|\bexpect +-|\bstty\b|<&0|</dev/stdin' "$REPO_TESTS"/*.bats "$REPO_TESTS"/*.bash 2>/dev/null | grep -v 'suite_guards.bats' || true)
    [ -z "$hits" ] || { printf 'terminal use:\n%s\n' "$hits"; return 1; }
    # a server started in a file needs a stop in the same file or in the helper it loads
    for f in "$REPO_TESTS"/*.bats; do
        [[ "$f" == */suite_guards.bats ]] && continue
        grep -qE '[^&|>]\s*&\s*(#.*)?$' "$f" || continue
        grep -qE 'webhook_stop|qmp_server|\bwait\b|\bkill\b|\.qmp"' "$f" || bad+="$f "
    done
    [ -z "$bad" ] || { echo "background job with nothing that stops it: $bad"; return 1; }
}

@test "no run command has its own stdin closed (<&-) outside the quotes; use < /dev/null" {
    # With descriptor 0 closed, bats's `run` opens its capture pipe on descriptor 0,
    # so the command's stdin is its own stdout pipe and any read of it never ends.
    local hits
    hits=$(grep -nE -e '^[[:space:]]*([A-Za-z_]+=[^ ]+[[:space:]]+)*run\b.*[[:space:]]0?<&-([[:space:]]+[0-9]*>(&[0-9-]+|[^ ]+))*[[:space:]]*$' \
        "$REPO_TESTS"/*.bats "$REPO_TESTS"/*.bash | grep -v 'suite_guards.bats' || true)
    [ -z "$hits" ] || { printf 'a `run` with stdin closed hangs on any read of stdin; write < /dev/null instead:\n%s\n' "$hits"; return 1; }
}

@test "every directory in the test trees holds a tracked file (git doesn't carry an empty one)" {
    local root dir bad=""
    root=$(cd "$REPO_TESTS/../../.." && pwd)
    git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || skip "not a git work tree"
    while IFS= read -r dir; do
        git -C "$root" check-ignore -q "$dir" && continue
        [ -n "$(git -C "$root" ls-files -- "$dir" | head -n 1)" ] || bad+="$dir"$'\n'
    done < <(cd "$root" && find tools/tests -type d ! -name __pycache__ ! -name .pytest_cache ! -path '*/__pycache__/*' ! -path '*/.pytest_cache/*' | sort)
    [ -z "$bad" ] || { printf 'directories git would not carry (add a .gitkeep):\n%s' "$bad"; return 1; }
}
