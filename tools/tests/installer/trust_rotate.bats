#!/usr/bin/env bats
#
# Dual contract for lamboot-trust-rotate, which keeps the trust log on the ESP
# bounded from the running system.
#
# flexibility: a log past its limits keeps its most recent boots on the ESP
#   and the older ones move, whole, to an archive; a log within limits is left
#   alone; old archives beyond the limit go.
# security: no line of the log is lost or reordered (archive plus kept log is
#   the original), a boot is never split between the two, nothing on the ESP
#   changes unless the archive was written, and a dry run changes nothing.

TOOL="${BATS_TEST_DIRNAME}/../../lamboot-trust-rotate"

setup() {
    LOG="${BATS_TEST_TMPDIR}/esp/loader/boot-trust.log"
    ARCH="${BATS_TEST_TMPDIR}/var/log/lamboot"
    mkdir -p "$(dirname "$LOG")"
    export LAMBOOT_TRUST_LOG="$LOG" LAMBOOT_TRUST_ARCHIVE_DIR="$ARCH"
}

# make_log BOOTS: BOOTS boots of three events each.
make_log() {
    local n
    : > "$LOG"
    for n in $(seq 1 "$1"); do
        printf '%s\n' \
            "{\"seq\":0,\"event\":\"boot_start\",\"note\":\"boot=${n}\"}" \
            "{\"seq\":1,\"event\":\"image_verified\",\"path\":\"/boot/vmlinuz-${n}\"}" \
            "{\"seq\":2,\"event\":\"boot_attempt\",\"path\":\"Kernel ${n}\"}" >> "$LOG"
    done
    cp "$LOG" "${BATS_TEST_TMPDIR}/original"
}

boots_in() { grep -c '"event":"boot_start"' "$1"; }

@test "flex: a log within its limits is left alone" {
    make_log 10
    run "$TOOL"
    [ "$status" -eq 0 ]
    diff "$LOG" "${BATS_TEST_TMPDIR}/original"
    [ ! -d "$ARCH" ]
}

@test "flex: past the boot limit, the last 20 boots stay and the rest move" {
    make_log 70
    run "$TOOL"
    [ "$status" -eq 0 ]
    [ "$(boots_in "$LOG")" -eq 20 ]
    [ "$(boots_in "$ARCH"/boot-trust.*.log)" -eq 50 ]
    head -1 "$LOG" | grep -q 'boot=51'
    tail -1 "$LOG" | grep -q 'Kernel 70'
}

@test "sec: archive plus kept log is the original, line for line" {
    make_log 70
    run "$TOOL"
    cat "$ARCH"/boot-trust.*.log "$LOG" > "${BATS_TEST_TMPDIR}/joined"
    diff "${BATS_TEST_TMPDIR}/joined" "${BATS_TEST_TMPDIR}/original"
}

@test "sec: no boot is split between the archive and the log" {
    make_log 70
    run "$TOOL"
    head -1 "$LOG" | grep -q '"event":"boot_start"'
    tail -1 "$ARCH"/boot-trust.*.log | grep -q '"event":"boot_attempt"'
}

@test "flex: a log over the size limit rotates even with few boots" {
    make_log 30
    LAMBOOT_TRUST_MAX_BYTES=1000 run "$TOOL"
    [ "$status" -eq 0 ]
    [ "$(boots_in "$LOG")" -eq 20 ]
}

@test "flex: lines before the first boot_start go with the oldest boot" {
    make_log 70
    { printf '%s\n' '{"seq":9,"event":"boot_attempt","path":"cut off"}'; cat "$LOG"; } > "${LOG}.x"
    mv "${LOG}.x" "$LOG"
    run "$TOOL"
    head -1 "$ARCH"/boot-trust.*.log | grep -q 'cut off'
    [ "$(boots_in "$LOG")" -eq 20 ]
}

@test "flex: --force rotates a log that is within its limits" {
    make_log 25
    run "$TOOL" --force
    [ "$(boots_in "$LOG")" -eq 20 ]
    [ "$(boots_in "$ARCH"/boot-trust.*.log)" -eq 5 ]
}

@test "flex: nothing older than the kept boots means nothing to do" {
    make_log 15
    run "$TOOL" --force
    [ "$status" -eq 0 ]
    diff "$LOG" "${BATS_TEST_TMPDIR}/original"
}

@test "sec: a dry run changes nothing" {
    make_log 70
    run "$TOOL" --dry-run
    [ "$status" -eq 0 ]
    diff "$LOG" "${BATS_TEST_TMPDIR}/original"
    [ ! -d "$ARCH" ]
}

@test "sec: when the archive can't be written, the log is left whole" {
    make_log 70
    mkdir -p "${BATS_TEST_TMPDIR}/var/log"
    : > "$ARCH"            # a file where the directory should be
    run "$TOOL"
    [ "$status" -ne 0 ]
    diff "$LOG" "${BATS_TEST_TMPDIR}/original"
}

@test "flex: the oldest archives beyond the limit are removed" {
    mkdir -p "$ARCH"
    for d in 01 02 03 04; do : > "${ARCH}/boot-trust.202601${d}T000000Z.log"; done
    make_log 70
    LAMBOOT_TRUST_MAX_ARCHIVES=3 run "$TOOL"
    [ "$status" -eq 0 ]
    [ "$(ls "$ARCH" | wc -l)" -eq 3 ]
    [ ! -e "${ARCH}/boot-trust.20260101T000000Z.log" ]
    [ ! -e "${ARCH}/boot-trust.20260102T000000Z.log" ]
}

@test "flex: no log at all is not an error" {
    run "$TOOL"
    [ "$status" -eq 0 ]
}

@test "sec: an unknown option is refused" {
    run "$TOOL" --delete-everything
    [ "$status" -eq 64 ]
}

# ===========================================================================
# Wiring: the unit, the installer and removal
# ===========================================================================

@test "flex: the mark-success unit runs the rotation, and tolerates its absence" {
    [ -e "${BATS_TEST_DIRNAME}/../../../systemd" ] || skip "systemd isn't in this tree"
    grep -qx 'ExecStartPost=-/usr/local/bin/lamboot-trust-rotate --quiet' \
        "${BATS_TEST_DIRNAME}/../../../systemd/lamboot-mark-success.service"
}

@test "flex: --remove takes the tool and the archives; --keep-logs keeps the archives" {
    load helper
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    OPT_ROOT="${BATS_TEST_TMPDIR}/root"
    mkdir -p "${OPT_ROOT}/usr/local/bin" "${OPT_ROOT}/var/log/lamboot"
    : > "${OPT_ROOT}/usr/local/bin/lamboot-trust-rotate"
    : > "${OPT_ROOT}/var/log/lamboot/boot-trust.20260101T000000Z.log"
    OPT_KEEP_LOGS=1
    lbq remove_trust_rotate
    [ ! -e "${OPT_ROOT}/usr/local/bin/lamboot-trust-rotate" ]
    [ -f "${OPT_ROOT}/var/log/lamboot/boot-trust.20260101T000000Z.log" ]
    OPT_KEEP_LOGS=0
    lbq remove_trust_rotate
    [ ! -d "${OPT_ROOT}/var/log/lamboot" ]
}

@test "sec: --remove leaves other files in /var/log/lamboot" {
    load helper
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    OPT_KEEP_LOGS=0
    OPT_ROOT="${BATS_TEST_TMPDIR}/root"
    mkdir -p "${OPT_ROOT}/var/log/lamboot"
    : > "${OPT_ROOT}/var/log/lamboot/sampler.jsonl"
    : > "${OPT_ROOT}/var/log/lamboot/boot-trust.20260101T000000Z.log"
    lbq remove_trust_rotate
    [ -f "${OPT_ROOT}/var/log/lamboot/sampler.jsonl" ]
    [ ! -e "${OPT_ROOT}/var/log/lamboot/boot-trust.20260101T000000Z.log" ]
}

@test "sec: both copies are on disk before either takes its name" {
    make_log 70
    mkdir -p "${BATS_TEST_TMPDIR}/bin"
    for c in sync mv; do
        printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" %s "$*" >> "%s"\n' \
            "$c" "${BATS_TEST_TMPDIR}/calls" > "${BATS_TEST_TMPDIR}/bin/$c"
        [ "$c" = sync ] || printf 'exec /usr/bin/mv "$@"\n' >> "${BATS_TEST_TMPDIR}/bin/$c"
        chmod +x "${BATS_TEST_TMPDIR}/bin/$c"
    done
    PATH="${BATS_TEST_TMPDIR}/bin:${PATH}" run "$TOOL"
    [ "$status" -eq 0 ]
    [[ "$(head -n 1 "${BATS_TEST_TMPDIR}/calls")" == "sync ${ARCH}/"*".tmp ${LOG}.rotate-tmp" ]]
}

