# bats runs this once per `bats tools/tests/installer/*.bats` invocation.
#
# The installer and its hooks can restart a machine and change its units, so the
# suite runs behind the power fence (tools/tests/power_fence.bash) and does not
# start on a machine marked as not for tests.
source "$BATS_TEST_DIRNAME/../power_fence.bash"
source "$BATS_TEST_DIRNAME/../neutral_env.bash"

setup_suite() {
    local why
    if why=$(lbt_no_tests_reason); then
        printf 'This machine is marked as not for tests, so the suite does not start (%s). Run it in a test VM.\n' "$why" >&2
        return 1
    fi
    # bats stops each test's timeout watchdog with SIGABRT, and a test that ends
    # before the watchdog has set its trap leaves a core file.
    ulimit -c 0
    LBT_INSTALLER_FENCE=$(mktemp -d "${TMPDIR:-/tmp}/lbt-fence.XXXXXX") || return 1
    export LBT_INSTALLER_FENCE
    lbt_neutral_env "$LBT_INSTALLER_FENCE" || return 1
    export PATH="$LBT_INSTALLER_FENCE:$PATH"
    lbt_power_fence_install "$LBT_INSTALLER_FENCE" || return 1
    lbt_power_fence_check || return 1
}

teardown_suite() {
    [[ -n "${LBT_INSTALLER_FENCE:-}" ]] && rm -rf -- "$LBT_INSTALLER_FENCE"
    return 0
}
