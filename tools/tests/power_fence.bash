# The power fence: no test can restart, power off or halt the machine it runs
# on, and no test can start, stop or reconfigure a real unit.
#
# Why it exists: on 2026-12-25 a new test ran `lamboot-migrate to-uki --reboot
# --yes` through a harness that had no stand-in for systemctl. The tool did what
# it was asked, an active local user may reboot without a password, and the
# machine the suite ran on restarted with everything on it. A stand-in per test
# file can be forgotten; this one is suite-wide.
#
# Three layers, each enough on its own:
#
#   PATH        Stand-ins for the power commands sit first on PATH for the whole
#               suite. A test that wants to see the call puts its own recording
#               stub ahead of them, as before.
#   functions   The same names are exported shell functions, so a bash tool that
#               resets PATH still reaches the fence. The function runs whatever
#               PATH resolves to unless that is a program in a system directory,
#               which it refuses.
#   no-tests    The suite refuses to start on a machine marked as not for tests
#               (lbt_no_tests_reason), whatever else is true.
#
# A refused call exits 97, says so on stderr and is appended to
# $LBT_POWER_FENCE_LOG, so a test that forgot a stand-in fails with the reason.
# Read-only systemctl verbs go through to the real program.

LBT_POWER_FENCE_NAMES="systemctl reboot shutdown poweroff halt kexec init telinit"
LBT_POWER_FENCE_FUNCTIONS="systemctl reboot shutdown poweroff halt kexec"

# lbt_no_tests_reason: print why this machine must not run the suite and return
# 0, or return 1 when it may. A machine is marked by a file: /etc/lamboot-tools/
# no-tests, or ~/.config/lamboot-tools/no-tests for one account. The first line
# of the file is the reason. LBT_NO_TESTS_EXTRA names one more file to look at;
# it can add a mark (the fence's own tests use it) and can't take one away.
lbt_no_tests_reason() {
    local f
    for f in /etc/lamboot-tools/no-tests "${HOME:-/nonexistent}/.config/lamboot-tools/no-tests" "${LBT_NO_TESTS_EXTRA:-}"; do
        [[ -n "$f" && -e "$f" ]] || continue
        printf '%s: %s' "$f" "$(head -n 1 -- "$f" 2>/dev/null)"
        return 0
    done
    return 1
}

# lbt_power_fence_install DIR: write the stand-ins into DIR (which the caller
# puts first on PATH), define and export the functions, and export
# LBT_POWER_FENCE_DIR and LBT_POWER_FENCE_LOG.
lbt_power_fence_install() {
    local dir="$1" name
    mkdir -p "$dir" || return 1
    cat > "$dir/.power-fence" <<'STANDIN'
#!/bin/bash
# Stand-in for a power command; see tools/tests/power_fence.bash.
name="${0##*/}"
refuse() {
    printf '%s %s\n' "$name" "$*" >> "${LBT_POWER_FENCE_LOG:-/dev/null}" 2>/dev/null
    printf 'test fence: refused "%s %s": no test stand-in took this call, and a real one could restart or change this machine\n' "$name" "$*" >&2
    exit 97
}
[[ "$name" == systemctl ]] || refuse "$@"
# systemctl: read-only verbs reach the real program; everything else is refused.
verb=""
for arg in "$@"; do
    case "$arg" in
        --version|--help|-h) verb="$arg"; break ;;
        -*) continue ;;
        *) verb="$arg"; break ;;
    esac
done
case "$verb" in
    --version|--help|-h|is-active|is-enabled|is-failed|is-system-running|show|cat|status|list-units|list-unit-files|list-timers|list-sockets|list-dependencies|get-default|show-environment) ;;
    *) refuse "$@" ;;
esac
self_dir=$(cd "$(dirname "$0")" && pwd)
IFS=: read -r -a dirs <<< "$PATH"
for d in "${dirs[@]}"; do
    [[ -n "$d" && -x "$d/systemctl" ]] || continue
    [[ "$(cd "$d" 2>/dev/null && pwd)" == "$self_dir" ]] && continue
    exec "$d/systemctl" "$@"
done
printf 'systemctl: not installed\n' >&2
exit 127
STANDIN
    chmod 0755 "$dir/.power-fence" || return 1
    for name in $LBT_POWER_FENCE_NAMES; do
        cp -f "$dir/.power-fence" "$dir/$name" || return 1
    done
    LBT_POWER_FENCE_DIR="$dir"
    LBT_POWER_FENCE_LOG="$dir/power-fence.log"
    : > "$LBT_POWER_FENCE_LOG"
    export LBT_POWER_FENCE_DIR LBT_POWER_FENCE_LOG
    lbt_power_fence_functions
}

# _lbt_fenced NAME ARGS...: what each exported function runs. A program that
# PATH finds outside the system directories is a stand-in, and gets the call. A
# program in a system directory is the real one: the call goes to the fence's
# own stand-in, which refuses it (or, for a read-only systemctl verb, passes it
# on). With nothing on PATH the call is refused too.
_lbt_fenced() {
    local name="$1" found real d
    shift
    found=$(type -P "$name" 2>/dev/null) || found=""
    if [[ -n "$found" ]]; then
        real=$(readlink -f -- "$found" 2>/dev/null) || real="$found"
        for d in ${LBT_POWER_FENCE_SYSTEM_DIRS:-/usr/bin /bin /usr/sbin /sbin /usr/local/bin /usr/local/sbin /usr/lib/systemd /lib/systemd}; do
            case "$found" in "$d"/*) found="" ;; esac
            case "$real" in "$d"/*) found="" ;; esac
            [[ -n "$found" ]] || break
        done
    fi
    if [[ -n "$found" ]]; then
        "$found" "$@"
        return $?
    fi
    if [[ -n "${LBT_POWER_FENCE_DIR:-}" && -x "$LBT_POWER_FENCE_DIR/$name" ]]; then
        "$LBT_POWER_FENCE_DIR/$name" "$@"
        return $?
    fi
    printf 'test fence: refused "%s %s": the fence is not installed\n' "$name" "$*" >&2
    return 97
}

lbt_power_fence_functions() {
    systemctl() { _lbt_fenced systemctl "$@"; }
    reboot()    { _lbt_fenced reboot "$@"; }
    shutdown()  { _lbt_fenced shutdown "$@"; }
    poweroff()  { _lbt_fenced poweroff "$@"; }
    halt()      { _lbt_fenced halt "$@"; }
    kexec()     { _lbt_fenced kexec "$@"; }
    # shellcheck disable=SC2163  # the names are the functions defined above
    export -f _lbt_fenced systemctl reboot shutdown poweroff halt kexec
}

# lbt_power_fence_check: 0 when, in this shell, every power command resolves to
# a stand-in and the functions are in place. Otherwise it prints which one
# doesn't and returns 1. A run-as-root harness calls it before it runs a tool.
lbt_power_fence_check() {
    local name found real d bad=0
    for name in $LBT_POWER_FENCE_NAMES; do
        found=$(type -P "$name" 2>/dev/null) || found=""
        [[ -n "$found" ]] || continue
        real=$(readlink -f -- "$found" 2>/dev/null) || real="$found"
        for d in ${LBT_POWER_FENCE_SYSTEM_DIRS:-/usr/bin /bin /usr/sbin /sbin /usr/local/bin /usr/local/sbin /usr/lib/systemd /lib/systemd}; do
            case "$found" in "$d"/*) bad=1 ;; esac
            case "$real" in "$d"/*) bad=1 ;; esac
        done
        if [[ $bad -eq 1 ]]; then
            printf 'test fence: "%s" resolves to the real program %s; the suite must not run like this\n' "$name" "$found" >&2
            return 1
        fi
    done
    for name in $LBT_POWER_FENCE_FUNCTIONS; do
        if [[ "$(type -t "$name")" != function ]]; then
            printf 'test fence: the function for "%s" is missing in this shell\n' "$name" >&2
            return 1
        fi
    done
    return 0
}
