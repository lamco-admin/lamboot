# bats runs this once per `bats tools/tests/proxmox/*.bats` invocation; see suite_support.bash.
source "$BATS_TEST_DIRNAME/suite_support.bash"

setup_suite() { lbt_suite_up; }
teardown_suite() { lbt_suite_down; }
