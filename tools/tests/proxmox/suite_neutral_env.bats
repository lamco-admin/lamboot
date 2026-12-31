#!/usr/bin/env bats
# The suite's neutral environment (tools/tests/neutral_env.bash): a test can't
# lean on the developer's account, locale, umask or installed copy of the tools.

@test "HOME, the XDG directories, the locale, the time zone and the umask are the suite's" {
    local v
    for v in HOME XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME XDG_RUNTIME_DIR; do
        [[ "${!v}" == */lbt-*/* ]] || { echo "$v=${!v}"; return 1; }
        [ -d "${!v}" ]
    done
    [ "$LC_ALL" = C.UTF-8 ]
    [ "$TZ" = UTC ]
    [ "$(umask)" = 0022 ]
    [ "$LAMBOOT_LIB_DIR" -ef "$BATS_TEST_DIRNAME/../../../lib" ] || [ ! -d "$BATS_TEST_DIRNAME/../../../lib" ]
}

@test "nothing the suite starts writes a core file" {
    [ "$(ulimit -c)" = 0 ]
    [ "$(bash -c 'ulimit -c')" = 0 ]
}

@test "no lamboot program of an installed copy is reachable" {
    local d found repo
    repo=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd -P)
    local -a dirs
    IFS=: read -r -a dirs <<< "$PATH"
    for d in "${dirs[@]}"; do
        for found in "$d"/lamboot-*; do
            [ ! -x "$found" ] || [[ "$found" == "$repo"/* ]] || { echo "reachable: $found"; return 1; }
        done
    done
}

@test "hiding an installed copy keeps the programs beside it" {
    source "$BATS_TEST_DIRNAME/../neutral_env.bash"
    local inst="$BATS_TEST_TMPDIR/installed"
    mkdir -p "$inst"
    printf '#!/bin/sh\nexit 0\n' > "$inst/lamboot-install"
    printf '#!/bin/sh\nexit 0\n' > "$inst/neighbor-program"
    chmod +x "$inst/lamboot-install" "$inst/neighbor-program"
    PATH="$inst:$PATH"
    lbt_hide_installed "$BATS_TEST_TMPDIR/hide"
    ! command -v lamboot-install
    command -v neighbor-program
}
