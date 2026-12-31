#!/usr/bin/env bats
# The OVMF builder's help registry: --help, help, help NAME, --version and
# --dump-registry, in the contract every lamboot-tools program follows.

bats_require_minimum_version 1.5.0

BUILDER="${BATS_TEST_DIRNAME}/../../build-ovmf-vars.sh"
ENTRIES=(build list export import apply reset)

pyjson() { printf '%s' "$1" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$2"; }

@test "--version prints the tool's version and exits 0" {
    run --separate-stderr bash "$BUILDER" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^lamboot-pve-ovmf-vars\ [0-9]+\.[0-9]+\.[0-9]+ ]]
}

@test "--help, -h and help list every entry and exit 0" {
    for form in "--help" "-h" "help"; do
        run --separate-stderr bash "$BUILDER" $form
        [ "$status" -eq 0 ] || { echo "$form exited $status" >&2; false; }
        for e in "${ENTRIES[@]}"; do [[ "$output" == *"  $e "* ]] || { echo "$form lacks $e" >&2; false; }; done
        [[ "$output" == *"Exit codes:"* ]]
    done
}

@test "help NAME has every section for every entry, and -h after a verb shows the same page" {
    for e in "${ENTRIES[@]}"; do
        run --separate-stderr bash "$BUILDER" help "$e"
        [ "$status" -eq 0 ] || { echo "help $e exited $status" >&2; false; }
        for section in SYNTAX: ARGUMENTS: EXAMPLES: NOTES: OFFLINE: PRIVILEGE: "SEE ALSO:"; do
            [[ "$output" == *"$section"* ]] || { echo "help $e lacks $section" >&2; false; }
        done
    done
    run --separate-stderr bash "$BUILDER" help list
    page="$output"
    run --separate-stderr bash "$BUILDER" list 101 --help
    [ "$status" -eq 0 ]
    [ "$output" = "$page" ]
}

@test "help with an unknown name exits 1 and says how to list them" {
    run --separate-stderr bash "$BUILDER" help nosuch
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"unknown subcommand: nosuch"* ]]
}

@test "--dump-registry is the JSON registry with every field and a valid maturity" {
    run --separate-stderr bash "$BUILDER" --dump-registry
    [ "$status" -eq 0 ]
    [ "$(pyjson "$output" "[s['name'] for s in d['subcommands']]")" = "['build', 'list', 'export', 'import', 'apply', 'reset']" ]
    pyjson "$output" "all(set(s) >= {'name','aliases','category','summary','syntax','args','examples','notes','offline_capable','requires_root','see_also','doc_url','maturity'} and s['maturity'] in ('stable','beta','experimental') and s['summary'] and s['syntax'] and s['examples'] and s['args'] for s in d['subcommands'])" | grep -qx True
    # See-also names exist: an entry, or another tool.
    pyjson "$output" "all(x in {t['name'] for t in d['subcommands']} for s in d['subcommands'] for x in s['see_also'])" | grep -qx True
}

@test "--dump-registry=records has 13 fields a record" {
    run --separate-stderr bash "$BUILDER" --dump-registry=records
    [ "$status" -eq 0 ]
    [[ "$output" == "TOOL_NAME=lamboot-pve-ovmf-vars"* ]]
    printf '%s\n' "$output" | awk '/^---REGISTRY-BEGIN---$/{on=1;next} /^---REGISTRY-END---$/{on=0} on' \
        | awk -F'\037' '{ n++; if (NF != 13) bad=1 } END { exit (bad || n != 6) }'
}

@test "the registry shows every flag the parser accepts and no other, and its examples use only those" {
    run --separate-stderr bash "$BUILDER" --dump-registry
    reg="$output"
    parsed="$(grep -oE '^ +(-[-a-z]+\|?)+\)' "$BUILDER" | grep -oE -- '--?[a-z][a-z-]*' | sort -u | grep -vxE -- '--help|-h|--version|--dump-registry' )"
    shown="$(printf '%s' "$reg" | python3 -I -c '
import json, re, sys
d = json.load(sys.stdin)
out = set()
for s in d["subcommands"]:
    for t in [s["syntax"]] + [a["name"] for a in s["args"]]:
        out |= set(re.findall(r"(?<![\w-])(--?[A-Za-z][A-Za-z0-9-]*)", t))
print("\n".join(sorted(out - {"--help", "-h"})))')"
    [ "$parsed" = "$shown" ] || { diff <(echo "$parsed") <(echo "$shown") >&2; false; }
    printf '%s' "$reg" | python3 -I -c '
import json, shlex, sys
d = json.load(sys.stdin)
shown = set()
import re
for s in d["subcommands"]:
    shown |= set(re.findall(r"(?<![\w-])(--?[A-Za-z][A-Za-z0-9-]*)", s["syntax"]))
for s in d["subcommands"]:
    for ex in s["examples"]:
        for tok in shlex.split(ex):
            if tok.startswith("-"):
                assert tok in shown, (tok, ex)'
}

@test "the build form still fails with a message, not a traceback, when it can't build" {
    cd "$BATS_TEST_TMPDIR"
    run --separate-stderr bash "$BUILDER" --cert "$BATS_TEST_TMPDIR/none.crt" --output "$BATS_TEST_TMPDIR/out.fd"
    [ "$status" -ne 0 ]
    [ -n "$stderr" ]
    [[ "$stderr" != *Traceback* ]]
    [ ! -e "$BATS_TEST_TMPDIR/out.fd" ]
}
