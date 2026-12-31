#!/usr/bin/env bats
# A test file uses the standard tools: sd, rg and fd aren't on a stock system
# or on the CI runner.

# A call in command position: at the start of a line, after a pipe, a list
# operator, $( or then/do, or as the command of run or xargs.
CALL='(^|[|;&(]|\$\(|[[:space:]](then|do|!)|(^|[[:space:]])(run|xargs)([[:space:]]+-[^[:space:]]+|[[:space:]]+!)*)[[:space:]]*(sd|rg|fd)[[:space:]]+[^=[:space:]]'

@test "no test file calls sd, rg or fd" {
    cd "$BATS_TEST_DIRNAME/../../.."
    local hits
    hits=$(find tools/tests -type f \( -name '*.bats' -o -name '*.bash' -o -name '*.sh' \) ! -name standard_tools.bats -exec grep -nHE "$CALL" {} + | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
    [ -z "$hits" ] || { echo "$hits"; return 1; }
}

@test "the check sees each form of a call" {
    local line
    for line in 'sd a b f' '  x | rg -v y' 'n=$(fd . dir)' 'run rg -c x f' 'run --separate-stderr sd a b' 'xargs -0 rg x' 'true && sd a b f'; do
        grep -qE "$CALL" <<< "$line" || { echo "missed: $line"; return 1; }
    done
    for line in 'for fd in 1 2' 'local fd=3' 'command -v sd' 'echo "$fd"' 'exec {fd}>&-'; do
        ! grep -qE "$CALL" <<< "$line" || { echo "false hit: $line"; return 1; }
    done
}

# bats builds a function name from each test's name, once when it lists the tests
# and again when it runs them. The suite fixes the locale in between, and a name
# with a character outside ASCII then encodes differently: The test is dropped
# without a word (two were, on the CI runner).
@test "every test name is plain ASCII" {
    cd "$BATS_TEST_DIRNAME/../../.."
    local hits
    hits=$(LC_ALL=C grep -rnH --include='*.bats' -E '^@test .*[^ -~]' tools/tests || true)
    [ -z "$hits" ] || { echo "$hits"; return 1; }
}

# The same for what ships or runs on another machine. A script that pipes through
# sd or rg works where it was written and gives an empty result with no error
# everywhere else: The toolkit's migrate preflight lost every finding that way,
# and the fuzz triage helper called every artifact "no failure on replay".
@test "no shell program that ships or runs elsewhere calls sd, rg or fd" {
    cd "$BATS_TEST_DIRNAME/../../.."
    local f hits=""
    while IFS= read -r f; do
        case "$f" in *.py|*.md|*.json|*.toml|*.rs|*.txt|*.1|*.pl|*.patch|*.lock) continue ;; esac
        case "$(head -c 64 "$f" | head -n 1)" in
            '#!'*python*|'#!'*perl*) continue ;;
            '#!'*sh*) ;;
            *) case "$f" in *.sh|*.bash|*.spec|*/rules|*/PKGBUILD|*.install|Makefile|*/Makefile) ;; *) continue ;; esac ;;
        esac
        hits+=$(grep -nHE "$CALL" "$f" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
    done < <(find tools lib dist packaging fuzz build.sh package-release.sh run-qemu.sh \
                 -type f ! -path 'tools/tests/*' ! -path '*/target/*' ! -path 'fuzz/artifacts/*' ! -path 'fuzz/corpus/*' 2>/dev/null)
    [ -z "$hits" ] || { echo "$hits"; return 1; }
}

