#!/usr/bin/env bats
# The monitor's help registry: --help, help, help MODE, --version and
# --dump-registry, in the contract every lamboot-tools program follows. The
# monitor has no subcommand words, so each mode (check, watch, vars-file) is a
# registry entry.

load monitor_helper

setup() {
    monitor_setup
}

registry() { python3 -I "$MONITOR" --dump-registry; }
pyjson() { printf '%s' "$1" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$2"; }

@test "--version prints the tool's version and exits 0 without a node, a config or root" {
    run --separate-stderr python3 -I "$MONITOR" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^lamboot-pve-monitor\ [0-9]+\.[0-9]+\.[0-9]+ ]]
    [ -z "$stderr" ]
}

@test "--help and help list the three modes and exit 0" {
    for form in "--help" "-h" "help"; do
        run --separate-stderr python3 -I "$MONITOR" $form
        [ "$status" -eq 0 ] || { echo "$form exited $status" >&2; false; }
        [[ "$output" == *"check"*"watch"*"vars-file"* ]]
        [[ "$output" == *"Exit codes:"* ]]
    done
}

@test "help MODE shows syntax, arguments, examples, notes and markers for each mode" {
    for mode in check watch vars-file; do
        run --separate-stderr python3 -I "$MONITOR" help "$mode"
        [ "$status" -eq 0 ] || { echo "help $mode exited $status" >&2; false; }
        for section in SYNTAX: ARGUMENTS: EXAMPLES: NOTES: OFFLINE: PRIVILEGE: "SEE ALSO:"; do
            [[ "$output" == *"$section"* ]] || { echo "help $mode lacks $section" >&2; false; }
        done
    done
}

@test "help with an unknown mode exits 1 and says how to list them" {
    run --separate-stderr python3 -I "$MONITOR" help nosuch
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"unknown subcommand: nosuch"*"help"* ]]
}

@test "--dump-registry is the JSON registry, with every field of every entry and a valid maturity" {
    run --separate-stderr python3 -I "$MONITOR" --dump-registry
    [ "$status" -eq 0 ]
    [ "$(pyjson "$output" "d['tool'], d['schema_version'], [s['name'] for s in d['subcommands']]")" = "('lamboot-pve-monitor', 'v1', ['check', 'watch', 'vars-file'])" ]
    pyjson "$output" "all(set(s) >= {'name','aliases','category','summary','syntax','args','examples','notes','offline_capable','requires_root','see_also','doc_url','maturity'} and s['maturity'] in ('stable','beta','experimental') and s['summary'] and s['syntax'] and s['examples'] and s['args'] for s in d['subcommands'])" | grep -qx True
}

@test "--dump-registry=records is the line format registry-to-man reads: 13 fields a record" {
    run --separate-stderr python3 -I "$MONITOR" --dump-registry=records
    [ "$status" -eq 0 ]
    [[ "$output" == "TOOL_NAME=lamboot-pve-monitor"* ]]
    [[ "$output" == *"---REGISTRY-BEGIN---"* && "$output" == *"---REGISTRY-END---"* ]]
    printf '%s\n' "$output" | awk '/^---REGISTRY-BEGIN---$/{on=1;next} /^---REGISTRY-END---$/{on=0} on' \
        | awk -F'\037' '{ if (NF != 13) bad=1 } END { exit bad }'
}

@test "the help, the registry and the parser agree on every flag and every example" {
    run --separate-stderr python3 -I - "$MONITOR" <<'PY'
import importlib.machinery, importlib.util, json, re, shlex, sys
loader = importlib.machinery.SourceFileLoader("monitor", sys.argv[1])
spec = importlib.util.spec_from_loader("monitor", loader)
m = importlib.util.module_from_spec(spec); loader.exec_module(m)
parser = m.build_parser({})
accepted = {o for a in parser._actions for o in a.option_strings} | {"--help", "-h", "--version", "--dump-registry"}
reg = json.loads(m.dump_registry("json"))
shown = set()
for s in reg["subcommands"]:
    text = " ".join([s["syntax"]] + [a["name"] for a in s["args"]])
    shown |= set(re.findall(r"(?<![\w-])(--?[A-Za-z][A-Za-z0-9-]*)", text))
    for ex in s["examples"]:
        for tok in shlex.split(ex):
            if tok.startswith("-"):
                assert tok.split("=")[0] in accepted, f"example flag {tok} is not accepted: {ex}"
assert not (shown - accepted), f"registry shows flags the parser lacks: {shown - accepted}"
missing = {o for o in accepted if o.startswith("--")} - shown - {"--help", "--version", "--dump-registry"}
assert not missing, f"parser flags the registry lacks: {missing}"
PY
    [ "$status" -eq 0 ] || { echo "$output $stderr" >&2; false; }
}

@test "help does not read fleet.toml, so a broken one doesn't hide the help" {
    printf 'this is [not toml\n' > "$ROOT/etc/lamboot/fleet.toml"
    run --separate-stderr python3 -I "$MONITOR" help check
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
}

@test "the monitor still runs as it did with the registry in it" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --json
    [ "$status" -eq 0 ]
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
}
