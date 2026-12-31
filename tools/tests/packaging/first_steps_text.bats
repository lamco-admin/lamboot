#!/usr/bin/env bats
#
# What our deb and rpm say after their first installation: How to install
# LamBoot, or, where it's installed already, how to update it. An upgrade says
# neither.

setup() {
    REPO="${BATS_TEST_DIRNAME}/../../.."
    T="$BATS_TEST_TMPDIR"
    mkdir -p "${T}/share" "${T}/etc"
}

# The package's script with its paths moved into the test's directory. A test
# can't give a directory to root.
script() {
    case "$1" in
        deb) cat "${REPO}/packaging/deb/debian/postinst" ;;
        rpm) awk '/^%post$/ { p = 1; next } /^%posttrans/ { p = 0 } p' "${REPO}/packaging/rpm/lamboot.spec" ;;
    esac | sed -e "s|%{_datadir}/lamboot|${T}/share|g" -e "s|/usr/share/lamboot|${T}/share|g" -e "s|/usr/lib/lamboot|${T}/lib|g" \
        -e "s|/etc/lamboot|${T}/etc|g" -e "s|/usr/bin/lamboot-install|true|g" -e "s|/usr/local|${T}/local|g" -e '/^#DEBHELPER#/d' \
        -e 's/chown root:root/true/' \
        > "${T}/script"
    printf '#!/bin/sh\n' > "${T}/share/lamboot-inspect-alternative"
    chmod +x "${T}/share/lamboot-inspect-alternative"
}

first() { script "$1"; case "$1" in deb) run sh "${T}/script" configure "" ;; rpm) run sh "${T}/script" 1 ;; esac; }
later() { script "$1"; case "$1" in deb) run sh "${T}/script" configure 0.17.0-1 ;; rpm) run sh "${T}/script" 2 ;; esac; }

@test "a first installation says how to install LamBoot" {
    for p in deb rpm; do
        first "$p"
        [ "$status" -eq 0 ]
        [[ "$output" == *"NOT yet installed to the ESP"* ]]
        [[ "$output" != *"already installed"* ]]
    done
}

@test "where LamBoot is installed already, the first package says how to update it" {
    : > "${T}/etc/install-options"
    for p in deb rpm; do
        first "$p"
        [ "$status" -eq 0 ]
        [[ "$output" == *"already installed on this system"* ]]
        [[ "$output" == *"sudo lamboot-install --update"* ]]
        [[ "$output" != *"NOT yet"* ]]
    done
}

@test "an upgrade says neither" {
    for p in deb rpm; do
        later "$p"
        [ "$status" -eq 0 ]
        [[ "$output" != *"NOT yet"* && "$output" != *"already installed"* ]]
    done
}
