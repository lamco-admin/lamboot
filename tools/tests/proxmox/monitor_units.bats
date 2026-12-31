#!/usr/bin/env bats
# The monitor's systemd units (T3-07): they start on a node where
# /var/log/lamboot and the state directory don't exist, run the binary the
# toolkit installs, and keep only the privilege the monitor needs.

load monitor_helper

UNITS="${BATS_TEST_DIRNAME}/../../../dist/systemd"

setup() {
    # The units ship with lamboot-tools; LamBoot's published source has none.
    [ -f "$UNITS/lamboot-monitor.service" ] || skip "the units aren't in the published tree"
    command -v systemd-analyze >/dev/null || skip "systemd-analyze not installed"
    SCRATCH="${BATS_TEST_TMPDIR}/units"
    mkdir -p "$SCRATCH"
    cp "$UNITS"/lamboot-monitor.service "$UNITS"/lamboot-monitor.timer "$SCRATCH/"
    printf '#!/bin/sh\nexit 0\n' > "$SCRATCH/lamboot-pve-monitor"
    chmod 755 "$SCRATCH/lamboot-pve-monitor"
    # The installers fill in @BINDIR@; here it's the scratch directory, which
    # holds a real executable so `verify` has nothing to complain about.
    sed -i "s|@BINDIR@|$SCRATCH|g" "$SCRATCH/lamboot-monitor.service"
}

@test "systemd-analyze verify finds nothing to say about either unit" {
    run systemd-analyze verify "$SCRATCH/lamboot-monitor.service" "$SCRATCH/lamboot-monitor.timer"
    # Lines about other units on the machine (an older LamBoot install) aren't ours.
    ours="$(printf '%s\n' "$output" | grep -E 'lamboot-monitor' || true)"
    [ -z "$ours" ]
}

@test "the service runs the binary the toolkit installs, through the installer's bindir" {
    grep -q '^ExecStart=@BINDIR@/lamboot-pve-monitor --json --log-path /var/log/lamboot/fleet.jsonl$' "$UNITS/lamboot-monitor.service"
    ! grep -q '/usr/local/bin/lamboot-monitor.py' "$UNITS/lamboot-monitor.service"
    # The placeholder is the only place a path to the tool is written.
    ! grep -q '^ExecStart=/' "$UNITS/lamboot-monitor.service"
}

@test "a unit nobody filled in is refused by systemd, not started with a wrong path" {
    cp "$UNITS/lamboot-monitor.service" "$SCRATCH/raw.service"
    run systemd-analyze verify "$SCRATCH/raw.service"
    [[ "$output" == *"@BINDIR@"* || "$output" == *"absolute"* ]]
}

@test "the fleet log is written by the monitor, so a node with no /var/log/lamboot starts (209/STDOUT)" {
    # systemd opens StandardOutput=append: before it makes LogsDirectory, so
    # the unit would stop with status 209 where the directory doesn't exist.
    for f in lamboot-monitor.service lamboot-pve-monitor.service; do
        ! grep -q '^StandardOutput=\(append\|file\|truncate\):' "$UNITS/$f"
        grep -q -- '--log-path /var/log/lamboot/fleet.jsonl' "$UNITS/$f"
        grep -qx 'LogsDirectory=lamboot' "$UNITS/$f"
        grep -qx 'LogsDirectoryMode=0755' "$UNITS/$f"
    done
}

@test "every directory the unit writes to is made by systemd (LogsDirectory, StateDirectory)" {
    grep -q '^LogsDirectory=lamboot$' "$UNITS/lamboot-monitor.service"
    grep -q '^StateDirectory=lamboot-monitor$' "$UNITS/lamboot-monitor.service"
    grep -q '^StateDirectoryMode=0700$' "$UNITS/lamboot-monitor.service"
    # The monitor's default state directory is the one systemd makes.
    grep -q 'STATE_DIR = ROOT + "/var/lib/lamboot-monitor"' "${BATS_TEST_DIRNAME}/../../lamboot-monitor.py"
    # With the file system read-only, nothing else is writable.
    grep -q '^ProtectSystem=strict$' "$UNITS/lamboot-monitor.service"
    ! grep -q '^ReadWritePaths=' "$UNITS/lamboot-monitor.service"
}

@test "the unit keeps one capability, the read override, and no way to gain more" {
    grep -q '^CapabilityBoundingSet=CAP_DAC_READ_SEARCH$' "$UNITS/lamboot-monitor.service"
    grep -q '^NoNewPrivileges=yes$' "$UNITS/lamboot-monitor.service"
    grep -q '^PrivateTmp=yes$' "$UNITS/lamboot-monitor.service"
    grep -q '^ProtectHome=yes$' "$UNITS/lamboot-monitor.service"
}

@test "the exposure score is 4.5 or better (it was 9.4)" {
    run systemd-analyze security --offline=true "$SCRATCH/lamboot-monitor.service"
    score="$(printf '%s\n' "$output" | sed -n 's/.*Overall exposure level for lamboot-monitor.service: \([0-9.]*\).*/\1/p')"
    [ -n "$score" ]
    awk -v s="$score" 'BEGIN { exit !(s <= 4.5) }'
}

@test "the timer is installable and starts the service" {
    grep -q '^WantedBy=timers.target$' "$UNITS/lamboot-monitor.timer"
    grep -q '^Unit=lamboot-monitor.service$' "$UNITS/lamboot-monitor.timer"
    grep -q '^OnBootSec=60$' "$UNITS/lamboot-monitor.timer"
    grep -q '^OnUnitActiveSec=300$' "$UNITS/lamboot-monitor.timer"
}

@test "the continuous service (P1) verifies, runs --watch, restarts on failure and has the oneshot's confinement" {
    cp "$UNITS/lamboot-pve-monitor.service" "$SCRATCH/"
    sed -i "s|@BINDIR@|$SCRATCH|g" "$SCRATCH/lamboot-pve-monitor.service"
    run systemd-analyze verify "$SCRATCH/lamboot-pve-monitor.service"
    [ -z "$(printf '%s\n' "$output" | grep -E 'lamboot-pve-monitor.service' || true)" ]
    f="$UNITS/lamboot-pve-monitor.service"
    grep -q '^Type=simple$' "$f"
    grep -q '^ExecStart=@BINDIR@/lamboot-pve-monitor --watch 60 --json --log-path /var/log/lamboot/fleet.jsonl$' "$f"
    grep -q '^Restart=on-failure$' "$f"
    grep -q '^WantedBy=multi-user.target$' "$f"
    for line in LogsDirectory=lamboot StateDirectory=lamboot-monitor StateDirectoryMode=0700 CapabilityBoundingSet=CAP_DAC_READ_SEARCH \
        NoNewPrivileges=yes ProtectSystem=strict ProtectHome=yes PrivateTmp=yes 'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6'; do
        grep -qxF "$line" "$f"
    done
}

@test "the continuous service scores as well as the oneshot" {
    cp "$UNITS/lamboot-pve-monitor.service" "$SCRATCH/"
    sed -i "s|@BINDIR@|$SCRATCH|g" "$SCRATCH/lamboot-pve-monitor.service"
    run systemd-analyze security --offline=true "$SCRATCH/lamboot-pve-monitor.service"
    score="$(printf '%s\n' "$output" | sed -n 's/.*Overall exposure level for lamboot-pve-monitor.service: \([0-9.]*\).*/\1/p')"
    [ -n "$score" ]
    awk -v s="$score" 'BEGIN { exit !(s <= 4.5) }'
}

@test "the arguments the service passes are ones the monitor accepts" {
    monitor_setup
    printf '#!/bin/bash\nexit 1\n' > "$BATS_TEST_TMPDIR/between"
    chmod 755 "$BATS_TEST_TMPDIR/between"
    args="$(sed -n 's/^ExecStart=[^ ]* //p' "$UNITS/lamboot-pve-monitor.service")"
    # The unit's log lives under the LogsDirectory; the test's is a scratch file.
    mkdir "$ROOT/logs"
    chmod 0755 "$ROOT/logs"
    args="${args//\/var\/log\/lamboot\/fleet.jsonl/$ROOT/logs/fleet.jsonl}"
    # shellcheck disable=SC2086
    LAMBOOT_MONITOR_TEST_BETWEEN="$BATS_TEST_TMPDIR/between" run_monitor $args
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
    [ "$(cat "$ROOT/logs/fleet.jsonl")" = "[]" ]
}
