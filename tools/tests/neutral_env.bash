# shellcheck shell=bash
# lbt_neutral_env DIR: nothing of the developer's account or machine reaches a
# test through the environment. HOME and the XDG directories go under DIR, the
# locale, time zone and umask are fixed, the library is the checkout's, and no
# lamboot program of an installed copy is on PATH. A test that needs another
# value sets its own.

LBT_CHECKOUT=$(cd "${BASH_SOURCE[0]%/*}/../.." && pwd -P)

lbt_neutral_env() {
    local base="$1"
    export HOME="$base/home"
    export XDG_CONFIG_HOME="$HOME/.config" XDG_STATE_HOME="$HOME/.local/state"
    export XDG_CACHE_HOME="$HOME/.cache" XDG_DATA_HOME="$HOME/.local/share"
    export XDG_RUNTIME_DIR="$base/run"
    mkdir -p "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" || return 1
    mkdir -m 0700 "$XDG_RUNTIME_DIR" || return 1
    export LC_ALL=C.UTF-8 LANG=C.UTF-8 TZ=UTC
    unset LANGUAGE
    umask 022
    export LAMBOOT_LIB_DIR="$LBT_CHECKOUT/lib"
    lbt_hide_installed "$base"
}

# lbt_hide_installed DIR: a PATH directory outside the checkout that holds a
# lamboot-* program is replaced by a directory under DIR of links to everything
# else in it, so an installed copy can't answer for the checkout.
lbt_hide_installed() {
    local base="$1" d real shadow out="" n=0
    local -a dirs
    IFS=: read -r -a dirs <<< "$PATH"
    for d in "${dirs[@]}"; do
        [[ -n "$d" ]] || continue
        if real=$(cd "$d" 2>/dev/null && pwd -P) && [[ "$real/" != "$LBT_CHECKOUT/"* ]] \
                && compgen -G "$real/lamboot-*" >/dev/null; then
            shadow="$base/shadow/$((n++))"
            mkdir -p "$shadow" || return 1
            find "$real" -mindepth 1 -maxdepth 1 ! -name 'lamboot-*' -exec ln -s -t "$shadow" -- {} + || return 1
            d="$shadow"
        fi
        out+="${out:+:}$d"
    done
    export PATH="$out"
    hash -r
}
