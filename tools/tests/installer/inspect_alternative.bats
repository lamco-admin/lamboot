#!/usr/bin/env bats
#
# Dual contract for lamboot-inspect-alternative, in its by-hand mode (the one
# used where update-alternatives doesn't exist).
#
# flexibility: registering a copy puts the command and man page on PATH, the
#   newer of two copies is the one linked, and removing one leaves the other.
# security: a real file at the link's path is never replaced, removing the
#   last copy removes only links, and a directory with no tool is refused.

setup() {
    TOOL="${BATS_TEST_DIRNAME}/../../lamboot-inspect-alternative"
    export ROOT="${BATS_TEST_TMPDIR}/root"
    mkdir -p "$ROOT/usr/bin" "$ROOT/usr/share/man/man1"
}

copy() {  # DIR VERSION
    mkdir -p "$ROOT$1/lamboot_inspect" "$ROOT$1/man"
    printf '#!/bin/sh\n' > "$ROOT$1/lamboot-inspect"; chmod +x "$ROOT$1/lamboot-inspect"
    printf '__version__ = "%s"\n' "$2" > "$ROOT$1/lamboot_inspect/__init__.py"
    : > "$ROOT$1/man/lamboot-inspect.1.gz"
}

@test "flex: registering one copy links the command and the man page" {
    copy /usr/share/lamboot 0.17.0
    run "$TOOL" register /usr/share/lamboot
    [ "$status" -eq 0 ]
    [ "$(readlink "$ROOT/usr/bin/lamboot-inspect")" = "/usr/share/lamboot/lamboot-inspect" ]
    [ "$(readlink "$ROOT/usr/share/man/man1/lamboot-inspect.1.gz")" = "/usr/share/lamboot/man/lamboot-inspect.1.gz" ]
}

@test "flex: of two copies the newer is linked, whichever registers last" {
    copy /usr/share/lamboot 0.17.0
    copy /usr/lib/lamboot-tools 0.16.5
    "$TOOL" register /usr/share/lamboot
    "$TOOL" register /usr/lib/lamboot-tools
    [ "$(readlink "$ROOT/usr/bin/lamboot-inspect")" = "/usr/share/lamboot/lamboot-inspect" ]
}

@test "flex: versions compare as numbers, 0.17.0 above 0.9.9" {
    copy /usr/share/lamboot 0.9.9
    copy /usr/lib/lamboot-tools 0.17.0
    "$TOOL" register /usr/share/lamboot
    "$TOOL" register /usr/lib/lamboot-tools
    [ "$(readlink "$ROOT/usr/bin/lamboot-inspect")" = "/usr/lib/lamboot-tools/lamboot-inspect" ]
}

@test "flex: removing the linked copy falls back to the other" {
    copy /usr/share/lamboot 0.17.0
    copy /usr/lib/lamboot-tools 0.16.5
    "$TOOL" register /usr/share/lamboot
    "$TOOL" register /usr/lib/lamboot-tools
    "$TOOL" unregister /usr/share/lamboot
    [ "$(readlink "$ROOT/usr/bin/lamboot-inspect")" = "/usr/lib/lamboot-tools/lamboot-inspect" ]
}

@test "sec: removing the last copy removes the links and nothing else" {
    copy /usr/share/lamboot 0.17.0
    "$TOOL" register /usr/share/lamboot
    : > "$ROOT/usr/bin/other-tool"
    "$TOOL" unregister /usr/share/lamboot
    [ ! -e "$ROOT/usr/bin/lamboot-inspect" ]
    [ ! -e "$ROOT/usr/share/man/man1/lamboot-inspect.1.gz" ]
    [ -f "$ROOT/usr/bin/other-tool" ]
}

@test "sec: a real file at /usr/bin/lamboot-inspect is not replaced" {
    copy /usr/share/lamboot 0.17.0
    printf 'someone else\n' > "$ROOT/usr/bin/lamboot-inspect"
    "$TOOL" register /usr/share/lamboot
    [ ! -L "$ROOT/usr/bin/lamboot-inspect" ]
    [ "$(cat "$ROOT/usr/bin/lamboot-inspect")" = "someone else" ]
}

@test "sec: a directory with no tool in it is refused" {
    mkdir -p "$ROOT/usr/share/lamboot"
    run "$TOOL" register /usr/share/lamboot
    [ "$status" -ne 0 ]
    [ ! -e "$ROOT/usr/bin/lamboot-inspect" ]
}

@test "sec: an unknown action is a usage error" {
    run "$TOOL" purge /usr/share/lamboot
    [ "$status" -eq 2 ]
}
