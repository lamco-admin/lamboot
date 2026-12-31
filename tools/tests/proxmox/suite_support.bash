# Suite-wide setup and teardown for the Proxmox tests (setup_suite.bash).
#
# bats runs setup_suite once, in the process that later starts every test file,
# so what it exports and what it does to that process's descriptors reaches every
# test, whether the files run one after another or under --jobs.
#
#   stdin       /dev/null for the whole suite, so no test can wait on the
#               terminal or on a pipe the caller never closes.
#   timeout     none here. bats's own BATS_TEST_TIMEOUT is not set: its watchdog can
#               lose a race with a very short test and leave an orphan that holds
#               bats's output pipe open for the whole timeout, so a run that should
#               take a second sits for minutes. Bound a run with an outer `timeout`.
#   sweep       every process the suite starts inherits LBT_SUITE_DIR, so at the
#               end whatever is still alive (a helper server a test started and
#               didn't stop) is found by that variable, killed and reported as a
#               failure of teardown_suite. The helper servers also exit by
#               themselves when their parent is gone.
#
# The same code as tests/support/suite.bash in lamboot-tools, less its sudo
# stand-in and lock file, which only the toolkit's tests need.


# shellcheck source=tools/tests/power_fence.bash
source "${BASH_SOURCE[0]%/*}/../power_fence.bash"
# shellcheck source=tools/tests/neutral_env.bash
source "${BASH_SOURCE[0]%/*}/../neutral_env.bash"

lbt_suite_up() {
    local why
    # A suite started from inside another one (the suite's own tests do that)
    # inherits its parent's LBT_SUITE_DIR. Forget it first, so a suite that
    # refuses to start never sweeps or removes its parent's directory.
    unset LBT_SUITE_DIR
    if why=$(lbt_no_tests_reason); then
        printf 'This machine is marked as not for tests, so the suite does not start (%s). Run it in a test VM.\n' "$why" >&2
        return 1
    fi
    exec </dev/null
    # No core files: bats stops each test's timeout watchdog with SIGABRT, and a
    # test that ends before the watchdog has set its trap leaves one.
    ulimit -c 0


    LBT_SUITE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/lbt-suite.XXXXXX") || return 1
    export LBT_SUITE_DIR
    lbt_neutral_env "$LBT_SUITE_DIR" || return 1

    # No test can restart or power off the machine, or change a real unit.
    mkdir -p "$LBT_SUITE_DIR/bin"
    export PATH="$LBT_SUITE_DIR/bin:$PATH"
    lbt_power_fence_install "$LBT_SUITE_DIR/bin" || return 1
    lbt_power_fence_check || return 1
}

# lbt_suite_stragglers: PIDs of live processes that inherited this suite's
# LBT_SUITE_DIR, minus this shell and its ancestors and the bats machinery.
lbt_suite_stragglers() {
    [[ -n "${LBT_SUITE_DIR:-}" ]] || return 0
    local file pid skip cmdline
    local -A ancestor=()
    pid=$$
    while [[ -n "$pid" && "$pid" != 0 ]]; do
        ancestor[$pid]=1
        pid=$(awk '/^PPid:/ { print $2 }' "/proc/$pid/status" 2>/dev/null)
    done
    # One grep across every environment; reading /proc/PID/environ is allowed
    # only for the caller's own processes, which is the set that matters.
    while IFS= read -r file; do
        pid=${file#/proc/}
        pid=${pid%/environ}
        skip=${ancestor[$pid]:-}
        [[ -z "$skip" ]] || continue
        cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null) || continue
        [[ -n "$cmdline" ]] || continue
        case "$cmdline" in
            *bats-core/*|*/parallel\ *|*bats-format*|'grep -alF '*) continue ;;
            # bats's own per-test watchdog; it is signalled away just after its test ends
            "sleep ${BATS_TEST_TIMEOUT:-0} ") continue ;;
        esac
        printf '%s\n' "$pid"
    done < <(grep -alF -- "LBT_SUITE_DIR=$LBT_SUITE_DIR" /proc/[0-9]*/environ 2>/dev/null)
}

lbt_suite_down() {
    [[ -n "${LBT_SUITE_DIR:-}" ]] || return 0
    local -a left=()
    local pid i desc=""
    mapfile -t left < <(lbt_suite_stragglers)
    if ((${#left[@]})); then
        for pid in "${left[@]}"; do
            desc+="${pid}:$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | cut -c1-100) "
        done
        kill -TERM "${left[@]}" 2>/dev/null || true
        for i in 1 2 3 4 5 6 7 8 9 10; do
            mapfile -t left < <(lbt_suite_stragglers)
            ((${#left[@]})) || break
            sleep 0.2
        done
        ((${#left[@]})) && kill -KILL "${left[@]}" 2>/dev/null
    fi
    rm -rf "$LBT_SUITE_DIR"
    if [[ -n "$desc" ]]; then
        printf 'processes started by the suite were still alive at its end (killed now): %s\n' "$desc" >&2
        return 1
    fi
    return 0
}
