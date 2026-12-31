#!/usr/bin/env bats
#
# build-ovmf-vars.sh runs virt-fw-vars, and the Python interpreter named on its
# first line, as whoever runs the build. On a Proxmox host that is root. It used
# to look for virt-fw-vars in /var/tmp/virt-fw-venv/bin and /tmp/virt-fw-venv/bin
# before PATH, so any local user who created that file got it run as root.
#
# security: nothing under /tmp or /var/tmp is ever picked automatically; a
#   file in ~/.local/bin is used only if neither it nor its directory can be
#   changed by anyone but its owner and root, and the owner is root or the user
#   running the build.
# flexibility: --virt-fw-vars and $VIRT_FW_VARS still name any file; a safe
#   ~/.local/bin install still wins over the older packaged copy on PATH.

bats_require_minimum_version 1.5.0

BUILDER="${BUILDER_UNDER_TEST:-${BATS_TEST_DIRNAME}/../../build-ovmf-vars.sh}"

setup() {
    WORKDIR="${BATS_TEST_TMPDIR}/w"
    HOME_DIR="${WORKDIR}/home"
    PATH_DIR="${WORKDIR}/path"
    mkdir -p "${HOME_DIR}/.local/bin" "$PATH_DIR"
    chmod 755 "${HOME_DIR}" "${HOME_DIR}/.local" "${HOME_DIR}/.local/bin"
    # A PATH holding only the tools the script needs: the real virt-fw-vars on
    # this machine must not be found.
    local tool
    for tool in openssl sha256sum mktemp cat rm dirname readlink stat id; do
        ln -s "$(command -v "$tool")" "${PATH_DIR}/${tool}"
    done
    MARKER="${WORKDIR}/marker"
    # The shebang interpreter is what runs first, and it records the run.
    INTERP="${WORKDIR}/interp"
    printf '#!/bin/sh\necho "ran $1" >> %s\nexit 1\n' "$MARKER" > "$INTERP"
    chmod 755 "$INTERP"
}

# plant FILE: a virt-fw-vars that records being run (through its interpreter).
plant() {
    mkdir -p "$(dirname "$1")"
    printf '#!%s\n' "$INTERP" > "$1"
    chmod 755 "$1"
}

# run_builder [ARGS]: the builder with HOME and PATH confined to the test.
run_builder() {
    run --separate-stderr env -i HOME="$HOME_DIR" PATH="$PATH_DIR" "$BASH" "$BUILDER" "$@"
}

@test "security: a virt-fw-vars planted in /var/tmp or /tmp is never run" {
    command -v bwrap > /dev/null || skip "bwrap not installed"
    local fake_var_tmp="${WORKDIR}/fake-var-tmp" fake_tmp="${WORKDIR}/fake-tmp"
    plant "${fake_var_tmp}/virt-fw-venv/bin/virt-fw-vars"
    plant "${fake_tmp}/virt-fw-venv/bin/virt-fw-vars"
    # The test's scratch directory and the checkout can each be under /var/tmp
    # or /tmp on the host (TMPDIR often is; so is a checkout kept there), and
    # the stand-ins hide both. They are mounted again on top, the checkout
    # read-only, so the builder, the interpreter and the marker stay reachable
    # wherever they live. A builder that can't be read would also exit non-zero,
    # which is why the message is checked below.
    local builder_dir
    builder_dir=$(dirname "$(realpath "$BUILDER")")
    run --separate-stderr bwrap --ro-bind / / --dev /dev \
        --bind "$fake_var_tmp" /var/tmp --bind "$fake_tmp" /tmp \
        --ro-bind "$builder_dir" "$builder_dir" --bind "$WORKDIR" "$WORKDIR" \
        env -i HOME="$HOME_DIR" PATH="$PATH_DIR" "$BASH" "$BUILDER"
    [ "$status" -ne 0 ]
    [[ "$stderr" == *"virt-fw-vars not found"* ]]
    [ ! -e "$MARKER" ]
}

@test "security: a ~/.local/bin copy that others can write is skipped, and said so" {
    plant "${HOME_DIR}/.local/bin/virt-fw-vars"
    chmod 775 "${HOME_DIR}/.local/bin/virt-fw-vars"
    run_builder
    [ "$status" -ne 0 ]
    [[ "$stderr" == *"ignoring ${HOME_DIR}/.local/bin/virt-fw-vars"* ]]
    [[ "$stderr" == *"virt-fw-vars not found"* ]]
    [ ! -e "$MARKER" ]
}

@test "security: a ~/.local/bin in a directory that others can write is skipped" {
    plant "${HOME_DIR}/.local/bin/virt-fw-vars"
    chmod 777 "${HOME_DIR}/.local/bin"
    run_builder
    [ "$status" -ne 0 ]
    [[ "$stderr" == *"ignoring"* ]]
    [ ! -e "$MARKER" ]
}

@test "security: a ~/.local/bin copy owned by someone else is skipped" {
    # A stand-in id says the build runs as uid 4242, so the test user's files
    # belong to someone else: root's case with a user's HOME.
    plant "${HOME_DIR}/.local/bin/virt-fw-vars"
    rm "${PATH_DIR}/id"
    printf '#!/bin/sh\necho 4242\n' > "${PATH_DIR}/id"
    chmod 755 "${PATH_DIR}/id"
    run_builder
    [ "$status" -ne 0 ]
    [[ "$stderr" == *"ignoring ${HOME_DIR}/.local/bin/virt-fw-vars"* ]]
    [[ "$stderr" == *"is owned by uid $(id -u)"* ]]
    [[ "$stderr" == *"virt-fw-vars not found"* ]]
    [ ! -e "$MARKER" ]
}

@test "security: a missing HOME doesn't abort the search" {
    run --separate-stderr env -i PATH="$PATH_DIR" "$BASH" "$BUILDER"
    [ "$status" -ne 0 ]
    [[ "$stderr" == *"virt-fw-vars not found"* ]]
    [[ "$stderr" != *"unbound variable"* ]]
}

@test "flex: a safe ~/.local/bin copy is chosen" {
    plant "${HOME_DIR}/.local/bin/virt-fw-vars"
    run_builder
    [ "$status" -ne 0 ]
    [[ "$stderr" == *"the interpreter of ${HOME_DIR}/.local/bin/virt-fw-vars"* ]]
}

@test "flex: a safe ~/.local/bin copy wins over PATH" {
    plant "${HOME_DIR}/.local/bin/virt-fw-vars"
    plant "${PATH_DIR}/virt-fw-vars"
    run_builder
    [[ "$stderr" == *"the interpreter of ${HOME_DIR}/.local/bin/virt-fw-vars"* ]]
}

@test "flex: virt-fw-vars on PATH is used when there is no other" {
    plant "${PATH_DIR}/virt-fw-vars"
    run_builder
    [[ "$stderr" == *"the interpreter of ${PATH_DIR}/virt-fw-vars"* ]]
}

@test "flex: --virt-fw-vars names any file, wherever it is" {
    plant "${WORKDIR}/elsewhere/virt-fw-vars"
    run_builder --virt-fw-vars "${WORKDIR}/elsewhere/virt-fw-vars"
    [[ "$stderr" == *"the interpreter of ${WORKDIR}/elsewhere/virt-fw-vars"* ]]
}

@test "flex: VIRT_FW_VARS in the environment names a file the same way" {
    plant "${WORKDIR}/elsewhere/virt-fw-vars"
    run --separate-stderr env -i HOME="$HOME_DIR" PATH="$PATH_DIR" VIRT_FW_VARS="${WORKDIR}/elsewhere/virt-fw-vars" "$BASH" "$BUILDER"
    [[ "$stderr" == *"the interpreter of ${WORKDIR}/elsewhere/virt-fw-vars"* ]]
}

@test "flex: the help text no longer lists /tmp directories" {
    run "$BASH" "$BUILDER" help build
    [ "$status" -eq 0 ]
    [[ "$output" != *"tmp/virt-fw-venv/bin and"* ]]
    [[ "$output" == *"~/.local/bin"* ]]
}
