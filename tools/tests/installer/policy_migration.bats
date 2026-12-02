#!/usr/bin/env bats
#
# Dual contract for the one edit the installer makes to an existing
# policy.toml: the watchdog period.
#
# flexibility: the grace_seconds = 15 every install up to 0.16 shipped, which
#   the bootloader never read, becomes the 0.17 default of 300 on --update, so
#   a machine that kept the shipped file keeps the watchdog it has always had.
# security: a value the operator chose is never rewritten; the rest of the
#   file is byte for byte what it was; a backup is left; a dry run changes
#   nothing.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    P="${BATS_TEST_TMPDIR}/policy.toml"
}

shipped() {
    printf '%s\n' 'version = 1' 'default_timeout_ms = 5000' '' '[watchdog]' \
        '# Enable UEFI watchdog timer (prevents hangs)' 'enabled = true' '' \
        '# Watchdog grace period in seconds' 'grace_seconds = 15' '' '[loader]' 'native_pe = "auto"'
}

@test "flex: the shipped grace_seconds = 15 becomes 300" {
    shipped > "$P"
    lbq migrate_policy_watchdog_period "$P"
    grep -qx 'grace_seconds = 300' "$P"
    ! grep -qx 'grace_seconds = 15' "$P"
}

@test "sec: every other line of the file is untouched" {
    shipped > "$P"
    lbq migrate_policy_watchdog_period "$P"
    shipped | grep -v "^grace_seconds" > "${P}.want"
    grep -v -e "^grace_seconds" -e "^# .0\\.17" "$P" > "${P}.got"
    diff "${P}.want" "${P}.got"
}

@test "sec: the file as it was is kept beside it" {
    shipped > "$P"
    lbq migrate_policy_watchdog_period "$P"
    shipped > "${P}.orig"
    diff "${P}.orig" "${P}.bak-watchdog-period"
}

@test "flex: a second run changes nothing more" {
    shipped > "$P"
    lbq migrate_policy_watchdog_period "$P"
    cp "$P" "${P}.once"
    lbq migrate_policy_watchdog_period "$P"
    diff "$P" "${P}.once"
}

@test "sec: a 15 the operator wrote themselves stays" {
    printf '%s\n' '[watchdog]' 'enabled = true' 'grace_seconds = 15' > "$P"
    lbq migrate_policy_watchdog_period "$P"
    grep -qx 'grace_seconds = 15' "$P"
    [ ! -e "${P}.bak-watchdog-period" ]
}

@test "sec: another value under the shipped comment stays" {
    printf '%s\n' '[watchdog]' '# Watchdog grace period in seconds' 'grace_seconds = 10' > "$P"
    lbq migrate_policy_watchdog_period "$P"
    grep -qx 'grace_seconds = 10' "$P"
}

@test "flex: a value below the floor is reported, not changed" {
    printf '%s\n' '[watchdog]' 'grace_seconds = 10' > "$P"
    OPT_VERBOSE=1
    lb migrate_policy_watchdog_period "$P"
    grep -qx 'grace_seconds = 10' "$P"
}

@test "sec: a dry run leaves the file" {
    shipped > "$P"
    OPT_DRY_RUN=1
    lbq migrate_policy_watchdog_period "$P"
    grep -qx 'grace_seconds = 15' "$P"
    [ ! -e "${P}.bak-watchdog-period" ]
}

@test "flex: a file without the key is left alone" {
    printf '%s\n' 'version = 1' > "$P"
    lbq migrate_policy_watchdog_period "$P"
    [ "$(cat "$P")" = "version = 1" ]
}
