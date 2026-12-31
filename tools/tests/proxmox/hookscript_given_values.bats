#!/usr/bin/env bats
# What `lamboot-pve-setup setup --role/--fleet-id` was given, and what the
# per-VM JSON already holds, at the next VM start.

load hook_helper

setup() {
    hook_setup
    stub_real_python
    printf 'name: vm100\ntags: web\n' > "$ROOT/etc/pve/qemu-server/100.conf"
    printf '{"schema_version":"v1","fleet_id":"default-fleet","role":"web"}\n' > "$STATE/100.json"
    chmod 644 "$STATE/100.json"
}

start() { run perl "$HOOK" 100 pre-start; [ "$status" -eq 0 ]; }
field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], "(absent)"))' "$STATE/100.json" "$1"; }
given() { printf '%s\n' "$1" > "$STATE/100.given"; chmod "${2:-600}" "$STATE/100.given"; }
fleet() { printf '%s\n' "$@" > "$ROOT/etc/lamboot/fleet.toml"; }

@test "values given to setup outrank fleet.toml and tags, start after start" {
    given '{"role":"db","fleet_id":"prod-01"}'
    fleet 'schema_version = 1' '[fleet]' 'id = "other"' '[tags]' 'front = ["web"]'
    start
    start
    [ "$(field role)" = db ]
    [ "$(field fleet_id)" = prod-01 ]
}

@test "without them fleet.toml and tags count" {
    fleet 'schema_version = 1' '[fleet]' 'id = "other"' '[tags]' 'front = ["web"]'
    start
    [ "$(field role)" = front ]
    [ "$(field fleet_id)" = other ]
}

@test "when nothing says, the values already there stay" {
    start
    start
    [ "$(field role)" = web ]
    [ "$(field fleet_id)" = default-fleet ]
}

@test "inject_role off still writes no role" {
    given '{"role":"db"}'
    fleet 'schema_version = 1' '[hookscript]' 'inject_role = false'
    start
    [ "$(field role)" = "(absent)" ]
}

@test "a record that is broken, or writable by others, is noted and doesn't stop the start" {
    given 'not json'
    start
    [ "$(field role)" = web ]
    grep -q '100.given' "$LOG"
    given '{"role":"db"}' 666
    start
    [ "$(field role)" = web ]
}
