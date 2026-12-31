#!/usr/bin/env bats
# Debian and Ubuntu ship mawk and Alpine ships busybox awk. A shell script
# under tools/ uses no function or variable that only gawk has.

@test "no shell script uses a gawk-only awk construct" {
    cd "$BATS_TEST_DIRNAME/../../.."
    local f bad=""
    while IFS= read -r f; do
        head -n 1 "$f" | grep -q '^#!.*sh' || continue
        bad+=$(grep -nHE '(^|[^.A-Za-z0-9_])(strtonum|gensub|asorti?|systime|strftime|mktime)[[:space:]]*\(|PROCINFO|IGNORECASE|BEGINFILE|ENDFILE|(^|[^.A-Za-z0-9_])match\([^()]*,[^()]*,[[:space:]]*[A-Za-z_]+\)' "$f" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
    done < <(find tools lib -path tools/tests -prune -o -type f ! -name '*.py' ! -name '*.json' -print 2>/dev/null)
    [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# mawk before 1.3.4 has no {4} interval, and the entry would silently not match.
@test "lamboot-reboot-once reads efibootmgr entries without interval expressions" {
    ! grep -n 'awk .*\]{[0-9]' "$BATS_TEST_DIRNAME/../../lamboot-reboot-once"
}
