#!/usr/bin/env bats
#
# --no-make-default lasts past the run that asked for it.
#
# flexibility: an install with --no-make-default keeps LamBoot out of first
#   place on every later --update (the pacman and kernel hooks run plain
#   --update), until --make-default asks for it again.
# security: a recorded choice never outranks one given on the command line,
#   and --dry-run records nothing.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    OPT_ROOT="${BATS_TEST_TMPDIR}/root"
    mkdir -p "${OPT_ROOT}/etc"
    MARKER="${OPT_ROOT}${NO_DEFAULT_MARKER}"
}

# parse_options as a fresh invocation would see it.
fresh_parse() {
    OPT_SET_DEFAULT=1
    OPT_SET_DEFAULT_EXPLICIT=0
    OPT_UPDATE=0
    parse_options "$@"
}

@test "flex: --no-make-default is recorded" {
    fresh_parse --no-make-default
    record_default_choice >/dev/null
    [ -e "$MARKER" ]
}

@test "flex: a later plain --update keeps LamBoot from becoming the default" {
    fresh_parse --no-make-default
    record_default_choice >/dev/null
    fresh_parse --update
    [ "$OPT_SET_DEFAULT" -eq 0 ]
}

@test "flex: --make-default makes it the default again and forgets the choice" {
    fresh_parse --no-make-default
    record_default_choice >/dev/null
    fresh_parse --update --make-default
    [ "$OPT_SET_DEFAULT" -eq 1 ]
    record_default_choice >/dev/null
    [ ! -e "$MARKER" ]
    fresh_parse --update
    [ "$OPT_SET_DEFAULT" -eq 1 ]
}

@test "flex: with no recorded choice an update makes LamBoot the default as before" {
    fresh_parse --update
    [ "$OPT_SET_DEFAULT" -eq 1 ]
}

@test "sec: --dry-run records nothing" {
    OPT_DRY_RUN=1
    fresh_parse --no-make-default
    record_default_choice >/dev/null
    [ ! -e "$MARKER" ]
}
