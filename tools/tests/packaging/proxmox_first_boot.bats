#!/usr/bin/env bats
# packaging/installers/proxmox/lamboot-first-boot.sh, run against a fake host
# tree. Downloads, the firmware and lamboot-install are stand-ins; signatures
# are real, made with a key of the test's own that replaces the pinned one.

setup_file() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
    export ROOT
    export SCRIPT="$ROOT/packaging/installers/proxmox/lamboot-first-boot.sh"
    [ -f "$SCRIPT" ] || return 0
    command -v sqv > /dev/null || { echo "these tests need sqv (apt-get install sqv)" >&2; return 1; }

    export F="$BATS_FILE_TMPDIR"
    export GNUPGHOME="$F/gnupg"
    mkdir -m 700 "$GNUPGHOME"
    local who
    for who in release other; do
        gpg --batch -q --passphrase '' --quick-gen-key "$who@example.invalid" rsa2048 sign never
    done
    local fpr
    fpr=$(gpg --with-colons --list-keys release@example.invalid | awk -F: '$1 == "fpr" { print $10; exit }')
    gpg --armor --export release@example.invalid > "$F/release-key.asc"

    # The script with the test's key in place of the release key.
    awk -v key="$F/release-key.asc" -v fpr="$fpr" '
        /^readonly KEY_FINGERPRINT=/ { print "readonly KEY_FINGERPRINT=\"" fpr "\""; next }
        /^    cat <<.KEY.$/ { print; while ((getline l < key) > 0) print l; skip = 1; next }
        /^KEY$/ { skip = 0 }
        !skip
    ' "$SCRIPT" > "$F/first-boot.sh"
    VERSION=$(awk -F'"' '/^VERSION=/ { print $2; exit }' "$SCRIPT")
    export VERSION
    export TARBALL="lamboot-$VERSION-x86_64.tar.gz"
    build_release "$F/dist" "$VERSION" release
}

# build_release DIR VERSION SIGNER: the three files of a release whose
# lamboot-install records its arguments and input, adds a boot entry in front
# the way efibootmgr --create does, and exits with $FAKE_RC.
build_release() {
    local dir="$1" version="$2" signer="$3" src
    src="$F/src-$BASHPID-$RANDOM/lamboot-$VERSION"
    local tarball="lamboot-$VERSION-x86_64.tar.gz"
    mkdir -p "$src" "$dir"
    cat > "$src/lamboot-install" <<EOF
#!/bin/bash
readonly LAMBOOT_VERSION="$version"
${INSTALLER_EXTRA:-}
echo "\$*" >> "\$CALLS"
case " \$* " in *" --mok-password-stdin "*) cat > "\$CALLS.stdin" ;; esac
case " \$* " in
    *" --update "*) echo "0007,0000" > "\$ORDER" ;;
    *) grep -q 0007 "\$ORDER" || echo "0007,\$(cat "\$ORDER")" > "\$ORDER" ;;
esac
case " \$* " in *" --update "*) exit "\${FAKE_UPDATE_RC:-0}" ;; esac
exit "\${FAKE_RC:-0}"
EOF
    chmod +x "$src/lamboot-install"
    echo cert > "$src/lamboot-signing.der"
    tar -czf "$dir/$tarball" -C "${src%/*}" "lamboot-$VERSION"
    (cd "$dir" && sha256sum "$tarball" > "$tarball.sha256")
    gpg --batch -q --yes --local-user "$signer@example.invalid" --armor --detach-sign \
        --output "$dir/$tarball.asc" "$dir/$tarball"
}

setup() {
    [ -f "$SCRIPT" ] || skip "the published tree carries no packaging/"
    T="$BATS_TEST_TMPDIR"
    H="$T/host"
    BIN="$T/bin"
    export CALLS="$T/calls" ORDER="$T/bootorder"
    export LAMBOOT_FIRST_BOOT_ROOT="$H"
    export SERVE="$T/serve"
    : > "$CALLS"
    echo "0000,0001" > "$ORDER"
    mkdir -p "$H/sys/firmware/efi/efivars" "$H/etc/pve" "$H/etc/kernel" "$H/boot/grub" "$BIN" "$SERVE"
    : > "$H/boot/grub/grub.cfg"
    cp "$F"/dist/* "$SERVE/"
    export FAKE_ROOTFS=ext4 FAKE_ESPFS=vfat

    stub id 'echo 0'
    stub uname 'echo x86_64'
    stub findmnt 'case "$*" in
        "-n -o FSTYPE /") echo "$FAKE_ROOTFS" ;;
        "-n -o FSTYPE /boot/efi") echo "$FAKE_ESPFS" ;;
        *) exit 1 ;;
    esac'
    stub efibootmgr 'if [ "$1" = --bootorder ]; then echo "$2" > "$ORDER"; else echo "BootOrder: $(cat "$ORDER")"; fi'
    stub wget '[ -z "${FAKE_NO_NETWORK:-}" ] || exit 4
        out=""; while [ $# -gt 1 ]; do [ "$1" = -O ] && out="$2"; shift; done
        echo "$1" >> "$CALLS.urls"
        cp "$SERVE/${1##*/}" "$out"'
    stub mokutil 'echo "$2 ${FAKE_MOK:-is not enrolled}"'
    stub mount 'for last; do :; done; cp -a "$FAKE_ESP/." "$last/"'
    stub umount ':'
    PATH="$BIN:$PATH"
}

stub() {
    printf '#!/bin/bash\n%s\n' "$2" > "$BIN/$1"
    chmod +x "$BIN/$1"
}

boot() { run bash "$F/first-boot.sh" fully-up; }
config() { mkdir -p "$H/etc/lamboot"; printf '%s\n' "$@" > "$H/etc/lamboot/first-boot.conf"; }
secure_boot() {
    printf '\x06\x00\x00\x00\x01' > "$H/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
}
nothing_installed() {
    [ ! -s "$CALLS" ] && [ ! -e "$H/usr/share/lamboot" ] && [ ! -e "$H/var/lib/lamboot-first-boot/done" ] &&
        [ "$(cat "$ORDER")" = "0000,0001" ]
}
# pbt_host MODE: a ZFS host whose ESP proxmox-boot-tool set up with systemd-boot
# entries (sd) or with GRUB (grub).
pbt_host() {
    export FAKE_ROOTFS=zfs FAKE_ESP="$T/esp"
    echo AAAA-BBBB > "$H/etc/kernel/proxmox-boot-uuids"
    mkdir -p "$H/dev/disk/by-uuid" "$H/etc/kernel/postinst.d" "$FAKE_ESP"
    : > "$H/dev/disk/by-uuid/AAAA-BBBB"
    : > "$H/etc/kernel/postinst.d/zz-lamboot"
    if [ "$1" = sd ]; then
        mkdir -p "$FAKE_ESP/loader/entries"
        : > "$FAKE_ESP/loader/entries/proxmox-6.17.1-1-pve.conf"
    else
        mkdir -p "$FAKE_ESP/grub"
    fi
}

@test "LVM with GRUB: installs beside, not as default, from GitHub" {
    boot
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLS")" = "--no-prompt --no-install-toolkit --replace-grub --no-make-default" ]
    grep -qx "https://github.com/lamco-admin/lamboot/releases/download/v$VERSION/$TARBALL.asc" "$CALLS.urls"
    [ "$(cat "$ORDER")" = "0000,0001,0007" ]
    [ "$(readlink "$H/usr/bin/lamboot-install")" = ../share/lamboot/lamboot-install ]
    grep -q '^default=no$' "$H/var/lib/lamboot-first-boot/done"
    grep -q "Done: LamBoot $VERSION" "$H/var/log/lamboot-first-boot.log"
    [ -z "$(ls "$H/var/tmp")" ]
}

@test "second run does nothing and needs no network" {
    boot
    : > "$CALLS"
    export FAKE_NO_NETWORK=1
    boot
    [ "$status" -eq 0 ]
    [ ! -s "$CALLS" ]
    [[ "$output" == *"already installed"* ]]
}

@test "MAKE_DEFAULT=yes updates with --make-default" {
    config 'MAKE_DEFAULT=yes'
    boot
    [ "$status" -eq 0 ]
    grep -q -- '--update --make-default' "$CALLS"
    [ "$(cat "$ORDER")" = "0007,0000" ]
    grep -q '^default=yes$' "$H/var/lib/lamboot-first-boot/done"
}

@test "a failed --make-default restores the boot order and isn't done" {
    config 'MAKE_DEFAULT=yes'
    export FAKE_UPDATE_RC=1
    boot
    [ "$status" -eq 2 ]
    [[ "$(cat "$ORDER")" == 0000,* ]]
    [ ! -e "$H/var/lib/lamboot-first-boot/done" ]
}

@test "MODE=chainload passes --proxmox-host" {
    config 'MODE = "chainload"'
    boot
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLS")" = "--no-prompt --no-install-toolkit --proxmox-host" ]
}

@test "lamboot-install fails: exit 1, old boot order first, runs again next boot" {
    export FAKE_RC=1
    boot
    [ "$status" -eq 1 ]
    [ "$(cat "$ORDER")" = "0000,0001,0007" ]
    [ ! -e "$H/var/lib/lamboot-first-boot/done" ]
    export FAKE_RC=0
    boot
    [ "$status" -eq 0 ]
}

@test "exit 2 without Secure Boot is a failure" {
    export FAKE_RC=2
    boot
    [ "$status" -eq 2 ]
}

@test "Secure Boot, nothing trusts LamBoot: installed, never the default" {
    secure_boot
    config 'MAKE_DEFAULT=yes'
    export FAKE_RC=2
    boot
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$CALLS")" -eq 1 ]
    grep -q -- '--signed' "$CALLS"
    [[ "$output" == *"NOT made the default"* ]]
    [[ "$output" == *"mokutil --import"* ]]
    [ "$(cat "$ORDER")" = "0000,0001,0007" ]
}

@test "Secure Boot, a staged request isn't trust" {
    secure_boot
    config 'MAKE_DEFAULT=yes'
    export FAKE_MOK="is already in the enrollment request"
    boot
    ! grep -q -- '--make-default ' "$CALLS"
    ! grep -q -- '--update' "$CALLS"
}

@test "Secure Boot, certificate already enrolled: may be the default" {
    secure_boot
    config 'MAKE_DEFAULT=yes'
    export FAKE_MOK="is already enrolled"
    boot
    [ "$status" -eq 0 ]
    grep -q -- '--update --make-default' "$CALLS"
}

@test "Secure Boot with a password: stages it on standard input, stays second" {
    secure_boot
    config 'MOK_PASSWORD=one-time-pw' 'MAKE_DEFAULT=yes'
    export FAKE_RC=2
    boot
    [ "$status" -eq 0 ]
    grep -q -- '--mok-password-stdin' "$CALLS"
    [ "$(cat "$CALLS.stdin")" = one-time-pw ]
    ! grep -q one-time-pw "$CALLS" "$H/var/log/lamboot-first-boot.log"
    ! grep -q -- '--update' "$CALLS"
}

@test "ZFS with systemd-boot: installs on the ESP without entries or kernel hooks" {
    pbt_host sd
    boot
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLS")" = "--no-prompt --no-install-toolkit --esp $H/run/lamboot-first-boot/esp --no-bls --no-make-default" ]
    [ ! -e "$H/etc/kernel/postinst.d/zz-lamboot" ]
}

@test "ZFS with GRUB on the ESP is refused with a release before 0.18.0" {
    pbt_host grub
    boot
    [ "$status" -eq 1 ]
    [[ "$output" == *"unsupported layout"*"0.18.0 or later"* ]]
    nothing_installed
}

@test "ZFS with either loader: an installer that knows these hosts gets no ESP options" {
    local mode
    for mode in grub sd; do
        pbt_host "$mode"
        config "LOCAL_SOURCE=$T/knows"
        INSTALLER_EXTRA='pbt_lists_esps() { :; }' build_release "$T/knows" "$VERSION" release
        : > "$CALLS"
        boot
        [ "$status" -eq 0 ]
        [ "$(cat "$CALLS")" = "--no-prompt --no-install-toolkit --no-make-default" ]
        rm "$H/var/lib/lamboot-first-boot/done"
    done
}

@test "BIOS: nothing to do, exit 0, no download" {
    rm -r "$H/sys/firmware/efi"
    boot
    [ "$status" -eq 0 ]
    [[ "$output" == *"BIOS"* ]]
    nothing_installed
    [ ! -e "$CALLS.urls" ]
}

@test "unknown root filesystem is refused" {
    FAKE_ROOTFS=f2fs boot
    [ "$status" -eq 1 ]
    nothing_installed
}

@test "no ESP at /boot/efi is refused" {
    FAKE_ESPFS="" boot
    [ "$status" -eq 1 ]
    nothing_installed
}

@test "not a Proxmox host is refused" {
    rmdir "$H/etc/pve"
    boot
    [ "$status" -eq 1 ]
    nothing_installed
}

@test "no network is refused" {
    export FAKE_NO_NETWORK=1
    boot
    [ "$status" -eq 1 ]
    [[ "$output" == *"can't download"* ]]
    nothing_installed
}

@test "a signature by another key is refused" {
    build_release "$SERVE" "$VERSION" other
    boot
    [ "$status" -eq 1 ]
    [[ "$output" == *"signature"* ]]
    nothing_installed
}

@test "a changed tarball is refused by its signature" {
    echo x >> "$SERVE/$TARBALL"
    (cd "$SERVE" && sha256sum "$TARBALL" > "$TARBALL.sha256")
    boot
    [ "$status" -eq 1 ]
    [[ "$output" == *"signature"* ]]
    nothing_installed
}

@test "a wrong checksum is refused" {
    echo "$(printf '0%.0s' {1..64})  $TARBALL" > "$SERVE/$TARBALL.sha256"
    boot
    [ "$status" -eq 1 ]
    [[ "$output" == *"wrong checksum"* ]]
    nothing_installed
}

@test "a signed release of another version under this name is refused" {
    build_release "$SERVE" 0.0.1 release
    boot
    [ "$status" -eq 1 ]
    [[ "$output" == *"doesn't hold"* ]]
    nothing_installed
}

@test "MIRROR_URL replaces GitHub" {
    config 'MIRROR_URL=http://mirror.example.invalid/lamboot/'
    boot
    [ "$status" -eq 0 ]
    grep -qx "http://mirror.example.invalid/lamboot/$TARBALL" "$CALLS.urls"
}

@test "LOCAL_SOURCE installs without the network" {
    config "LOCAL_SOURCE=$SERVE"
    export FAKE_NO_NETWORK=1
    boot
    [ "$status" -eq 0 ]
    [ ! -e "$CALLS.urls" ]
}

@test "a setting nobody knows is refused" {
    config 'MAKEDEFAULT=yes'
    boot
    [ "$status" -eq 1 ]
    nothing_installed
}

@test "the configuration is read as data" {
    config "MIRROR_URL=\$(touch $T/ran)"
    boot
    [ ! -e "$T/ran" ]
}

@test "an installed lamboot package is left to apt" {
    mkdir -p "$H/var/lib/dpkg/info"
    : > "$H/var/lib/dpkg/info/lamboot.list"
    boot
    [ "$status" -eq 0 ]
    nothing_installed
}

@test "the pinned key is the one the AUR recipe trusts" {
    pinned=$(awk -F'"' '/^readonly KEY_FINGERPRINT=/ { print $2 }' "$SCRIPT")
    grep -q "validpgpkeys=('$pinned')" "$ROOT/packaging/aur/lamboot-bin/PKGBUILD"
    awk '/^    cat <<.KEY.$/ { f = 1; next } /^KEY$/ { f = 0 } f' "$SCRIPT" > "$BATS_TEST_TMPDIR/k.asc"
    run gpg --with-colons --show-keys "$BATS_TEST_TMPDIR/k.asc"
    [ "$(awk -F: '$1 == "fpr" { print $10; exit }' <<< "$output")" = "$pinned" ]
}

@test "the script fits the 1 MiB limit and passes only flags lamboot-install has" {
    [ "$(stat -c %s "$SCRIPT")" -le 1048576 ]
    for flag in --no-prompt --no-install-toolkit --signed --esp --no-bls --no-make-default \
        --proxmox-host --replace-grub --update --make-default --mok-password-stdin; do
        grep -q -- "$flag" "$SCRIPT"
        grep -Eq -- "^ *$flag\)" "$ROOT/tools/lamboot-install"
    done
}
