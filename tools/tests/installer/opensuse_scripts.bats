#!/usr/bin/env bats
#
# The perl-Bootloader scripts translate lamboot-install's exit codes for YaST.
# They run under `set -e`, and a bare call followed by `rc=$?` ended the script
# at the first non-zero exit, so the translation never ran.
#
# flexibility: a partial install is reported as 2 and a no-op as success.
# security: a real failure, and a refused run (7), are never reported as success.

setup() {
    D="${BATS_TEST_DIRNAME}/../../../packaging/installers/opensuse/usr/lib/bootloader/lamboot"
    FAKE="${BATS_TEST_TMPDIR}/lamboot-install"
}

fake() { printf '#!/bin/sh\nexit %s\n' "$1" > "$FAKE"; chmod +x "$FAKE"; }

@test "flex: install maps partial to 2 and no-op to 0" {
    fake 2; LAMBOOT_INSTALL="$FAKE" run bash "$D/install"; [ "$status" -eq 2 ]
    fake 3; LAMBOOT_INSTALL="$FAKE" run bash "$D/install"; [ "$status" -eq 0 ]
    fake 0; LAMBOOT_INSTALL="$FAKE" run bash "$D/install"; [ "$status" -eq 0 ]
}

@test "sec: install reports a failure and a refused run as failure" {
    fake 1; LAMBOOT_INSTALL="$FAKE" run bash "$D/install"; [ "$status" -eq 1 ]
    fake 7; LAMBOOT_INSTALL="$FAKE" run bash "$D/install"; [ "$status" -eq 1 ]
    [[ "$output" == *"prerequisite"* ]]
}

@test "flex: config treats partial and no-op as success" {
    fake 2; LAMBOOT_INSTALL="$FAKE" run bash "$D/config"; [ "$status" -eq 0 ]
    fake 3; LAMBOOT_INSTALL="$FAKE" run bash "$D/config"; [ "$status" -eq 0 ]
}

@test "sec: config passes a failure on" {
    fake 1; LAMBOOT_INSTALL="$FAKE" run bash "$D/config"; [ "$status" -eq 1 ]
    fake 7; LAMBOOT_INSTALL="$FAKE" run bash "$D/config"; [ "$status" -eq 7 ]
}
