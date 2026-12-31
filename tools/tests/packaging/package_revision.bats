#!/usr/bin/env bats
# tools/package-revision.py and sync-versions.sh: one channel's package number
# goes up without a release, and a bump puts them all back to 1.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
    [ -f "$ROOT/packaging/release.toml" ] || skip "the published tree carries no packaging/"
    R="$BATS_TEST_TMPDIR/repo"
    mkdir "$R"
    (cd "$ROOT" && tar -cf - Cargo.toml tools packaging) | tar -xf - -C "$R"
    P="$R/tools/package-revision.py"
    V=$(awk -F'"' '/^version/ {print $2; exit}' "$R/Cargo.toml")
}

spec_release() { awk '/^Release:/ {print $2}' "$R/packaging/rpm/lamboot.spec"; }
pkgrel() { awk -F= '/^pkgrel=/ {print $2}' "$R/packaging/aur/$1/PKGBUILD"; }

@test "the tree's version sites agree" {
    run "$P" --check "$V"
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "apt gets a new changelog entry with number 2 and nothing else changes" {
    cp -a "$R/packaging" "$BATS_TEST_TMPDIR/before"
    run "$P" apt "Suggest tpm2-tools." --date 2030-01-02
    [ "$status" -eq 0 ]
    [ "$(head -n 1 "$R/packaging/deb/debian/changelog")" = "lamboot ($V-2) stable; urgency=medium" ]
    grep -q '^  \* Suggest tpm2-tools\.$' "$R/packaging/deb/debian/changelog"
    grep -q 'Wed, 02 Jan 2030' "$R/packaging/deb/debian/changelog"
    run diff -rq "$BATS_TEST_TMPDIR/before" "$R/packaging"
    [ "$(printf '%s\n' "$output" | grep -c differ)" -eq 1 ]
}

@test "rpm, obs and copr share the spec's Release" {
    "$P" rpm "First."
    "$P" obs "Second."
    [ "$(spec_release)" = '3%{?dist}' ]
    grep -A1 "^\* .* - $V-3$" "$R/packaging/rpm/lamboot.spec" | grep -q '^- Second\.$'
}

@test "the AUR channels get a pkgrel each, with .SRCINFO where there is one" {
    "$P" aur-source "Fix."
    "$P" aur-bin "Fix."
    "$P" archinstall "Fix."
    [ "$(pkgrel lamboot)" = 2 ]
    [ "$(pkgrel lamboot-bin)" = 2 ]
    [ "$(pkgrel lamboot-archinstall)" = 2 ]
    grep -q '^	pkgrel = 2$' "$R/packaging/aur/lamboot/.SRCINFO"
    grep -q '^# pkgrel 2: Fix\.$' "$R/packaging/aur/lamboot/PKGBUILD"
}

@test "debian joins a pending upload, and numbers the next one after an upload" {
    local log="$R/packaging/debian-main/debian/changelog"
    printf 'lamboot (1.0.0-1) UNRELEASED; urgency=medium\n\n  * One.\n\n -- A <a@b>  Sun, 27 Dec 2026 12:00:00 -0600\n' > "$log"
    "$P" debian "Two."
    [ "$(grep -c '^lamboot (' "$log")" -eq 1 ]
    grep -A1 '^  \* One\.$' "$log" | grep -q '^  \* Two\.$'
    sed -i 's/UNRELEASED/unstable/' "$log"
    "$P" debian "Three."
    [ "$(head -n 1 "$log")" = "lamboot (1.0.0-2) UNRELEASED; urgency=medium" ]
}

@test "an unknown channel or an empty text writes nothing" {
    run "$P" flatpak "x"
    [ "$status" -ne 0 ]
    run "$P" apt " "
    [ "$status" -ne 0 ]
    diff -r "$ROOT/packaging" "$R/packaging"
}

@test "sync-versions --revision is the same command" {
    "$R/tools/sync-versions.sh" --revision rpm "Through sync-versions."
    [ "$(spec_release)" = '2%{?dist}' ]
}

@test "a bump moves every site and resets every package number" {
    for c in apt rpm aur-bin aur-source archinstall; do "$P" "$c" "Before the bump."; done
    run "$R/tools/sync-versions.sh" --bump 9.8.7
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
    [ "$(head -n 1 "$R/packaging/deb/debian/changelog")" = "lamboot (9.8.7-1) stable; urgency=medium" ]
    [ "$(spec_release)" = '1%{?dist}' ]
    [ "$(pkgrel lamboot-bin)" = 1 ]
    [ "$(pkgrel lamboot)" = 1 ]
    [ "$(pkgrel lamboot-archinstall)" = 1 ]
    ! grep -q '^# pkgrel' "$R/packaging/aur/lamboot/PKGBUILD"
    grep -q '^	pkgrel = 1$' "$R/packaging/aur/lamboot/.SRCINFO"
    "$R/tools/sync-versions.sh" --check
}

@test "--sync keeps the package numbers" {
    "$P" rpm "Kept."
    "$P" aur-bin "Kept."
    "$R/tools/sync-versions.sh" --sync
    [ "$(spec_release)" = '2%{?dist}' ]
    [ "$(pkgrel lamboot-bin)" = 2 ]
}

@test "--check names a recipe that lags" {
    sed -i 's/^Version:.*/Version:        0.0.1/' "$R/packaging/rpm/lamboot.spec"
    run "$R/tools/sync-versions.sh" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"lamboot.spec: Version is 0.0.1"* ]]
}

@test "the archinstall recipe's three files build the plugin without the tarball" {
    command -v python3 > /dev/null || skip "no python3"
    local src="$BATS_TEST_TMPDIR/src" pkg="$BATS_TEST_TMPDIR/pkg"
    mkdir "$src" "$pkg"
    . "$R/packaging/aur/lamboot-archinstall/PKGBUILD"
    for f in "${source[@]}"; do cp "$R/packaging/installers/archinstall/$f" "$src/"; done
    srcdir="$src" pkgdir="$pkg" package
    [ -n "$(find "$pkg" -name lamboot_plugin.py)" ]
    [ -f "$pkg/usr/share/doc/$pkgname/README.md" ]
}
