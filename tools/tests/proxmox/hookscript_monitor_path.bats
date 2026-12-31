#!/usr/bin/env bats
#
# The toolkit installs the monitor as lamboot-pve-monitor (the units run
# /usr/bin/lamboot-pve-monitor), and the hookscript used to look only for the
# old name lamboot-monitor.py, so on a toolkit-only node every post-stop said
# "not found" (T3-06; document 25 confirmed it on a real node). It looks for
# the new name first and keeps the old one as the last choice.

bats_require_minimum_version 1.5.0

load hook_helper

setup() {
    hook_setup
    write_fleet_toml
    write_vm_conf 100 'name: web1'
    mkdir -p "$ROOT/usr/bin"
    chmod 755 "$ROOT/usr/bin"
}

# monitor_at PATH: an executable monitor that records which file ran.
monitor_at() {
    mkdir -p "$(dirname "$ROOT$1")"
    chmod 755 "$(dirname "$ROOT$1")"
    cat > "$ROOT$1" <<BODY
#!/bin/bash
echo "monitor-ran [$1]" >> "$CALLS"
echo '{"vmid": 100, "status": "healthy"}'
BODY
    chmod 755 "$ROOT$1"
}

@test "the hook runs /usr/bin/lamboot-pve-monitor when it's there" {
    monitor_at /usr/bin/lamboot-pve-monitor
    run_hook 100 post-stop
    [ "$status" -eq 0 ]
    grep -qxF 'monitor-ran [/usr/bin/lamboot-pve-monitor]' "$CALLS"
    grep -q 'Boot health captured' "$LOG"
}

@test "the hook runs /usr/local/bin/lamboot-pve-monitor, where make install-pve puts it" {
    monitor_at /usr/local/bin/lamboot-pve-monitor
    run_hook 100 post-stop
    [ "$status" -eq 0 ]
    grep -qxF 'monitor-ran [/usr/local/bin/lamboot-pve-monitor]' "$CALLS"
    ! grep -q 'not found' "$LOG"
}

@test "the new name wins when both names are installed" {
    monitor_at /usr/local/bin/lamboot-monitor.py
    monitor_at /usr/bin/lamboot-pve-monitor
    run_hook 100 post-stop
    [ "$status" -eq 0 ]
    grep -qxF 'monitor-ran [/usr/bin/lamboot-pve-monitor]' "$CALLS"
    ! grep -qF 'monitor-ran [/usr/local/bin/lamboot-monitor.py]' "$CALLS"
}

@test "the old name still works alone" {
    monitor_at /usr/local/bin/lamboot-monitor.py
    run_hook 100 post-stop
    [ "$status" -eq 0 ]
    grep -qxF 'monitor-ran [/usr/local/bin/lamboot-monitor.py]' "$CALLS"
}

@test "with no monitor at all the note names the new file and the hook still exits 0" {
    run_hook 100 post-stop
    [ "$status" -eq 0 ]
    grep -q 'lamboot-pve-monitor not found' "$LOG"
}

@test "a world-writable lamboot-pve-monitor is not run, and the old name isn't tried in its place" {
    monitor_at /usr/bin/lamboot-pve-monitor
    chmod 777 "$ROOT/usr/bin/lamboot-pve-monitor"
    monitor_at /usr/local/bin/lamboot-monitor.py
    run_hook 100 post-stop
    [ "$status" -eq 0 ]
    ! grep -q 'monitor-ran' "$CALLS"
}
