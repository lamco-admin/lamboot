#!/usr/bin/env bats
# tools/what-changed.sh: is a change a new release, a new package number or only
# a text? Each test changes files in a small history of its own.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
    [ -f "$ROOT/packaging/release.toml" ] || skip "the published tree carries no packaging/"
    W="$ROOT/tools/what-changed.sh"
    export WHAT_CHANGED_REPO="$BATS_TEST_TMPDIR/repo"
    R="$WHAT_CHANGED_REPO"
    git init -q "$R"
    git -C "$R" config user.name t
    git -C "$R" config user.email t@example.invalid
    git -C "$R" commit -qm base --allow-empty
    git -C "$R" tag v1
}

# changed PATH...: commit a change to each path on top of v1 and ask.
changed() {
    local p
    git -C "$R" reset -q --hard v1
    for p in "$@"; do
        mkdir -p "$R/$(dirname "$p")"
        echo x >> "$R/$p"
    done
    git -C "$R" add -A
    git -C "$R" commit -qm change
    run "$W" v1
}

expect() { # STATUS FIRST-LINE PATH...
    local status_wanted="$1" line="$2" p
    shift 2
    for p in "$@"; do
        changed "$p"
        [ "$status" -eq "$status_wanted" ] && [ "${lines[0]}" = "$line" ] ||
            { echo "$p: status $status, $output" >&2; return 1; }
    done
}

@test "no change says nothing" {
    run "$W" v1 v1
    [ "$status" -eq 0 ]
    [ "$output" = nothing ]
}

@test "loader, tools, units, hooks and build machinery are a release, and so is a path it doesn't know" {
    expect 3 release lamboot-core/src/main.rs lamboot-modules/manifest.toml Cargo.lock build.sh \
        package-release.sh tools/lamboot-install tools/completions/_lamboot-inspect lib/esp-deploy.sh \
        systemd/a.service kernel-hooks/a examples/policy.toml packaging/sbat.csv \
        packaging/installers/calamares/lamboot/main.py packaging/installers/opensuse/usr/lib/bootloader/lamboot/install \
        something-new
}

@test "each recipe names its channels" {
    expect 0 "packaging copr obs rpm" packaging/rpm/lamboot.spec packaging/rpm/x.patch
    expect 0 "packaging obs" packaging/obs/_service
    expect 0 "packaging apt" packaging/deb/debian/control packaging/deb/debian/patches/x.patch
    expect 0 "packaging debian" packaging/debian-main/debian/rules
    expect 0 "packaging aur-bin" packaging/aur/lamboot-bin/PKGBUILD packaging/aur/lamboot-bin/95-lamboot.hook
    expect 0 "packaging aur-source" packaging/aur/lamboot/PKGBUILD
    expect 0 "packaging archinstall" packaging/aur/lamboot-archinstall/PKGBUILD \
        packaging/installers/archinstall/lamboot_plugin.py packaging/installers/archinstall/README.md
    expect 0 "packaging gentoo" packaging/gentoo/sys-boot/lamboot/lamboot-1.ebuild
    expect 0 "packaging nix" packaging/nix/lamboot.nix
}

@test "hand-kept man pages and notices are installed text" {
    expect 0 installed-text tools/man/lamboot-sign.1 packaging/tarball-README.md LICENSE-MIT THIRD_PARTY_NOTICES.md
}

@test "documents are documentation, and development files are nothing" {
    expect 0 documentation README.md CHANGELOG.md docs/USER-GUIDE.md packaging/PACKAGING.md \
        packaging/rpm/README.md packaging/installers/opensuse/README.md
    expect 0 nothing tools/tests/x.bats .github/workflows/ci.yml lamboot-fs-tests/src/a.rs \
        packaging/installers/archinstall/tests/t.py tools/sync-versions.sh
}

@test "a mix gives every answer, and release decides the exit code" {
    changed tools/lamboot-install packaging/deb/debian/control README.md
    [ "$status" -eq 3 ]
    [ "${lines[0]}" = release ]
    [[ "$output" == *"packaging apt"* && "$output" == *documentation* ]]
}

@test "a mode change alone counts" {
    mkdir -p "$R/tools"
    echo x > "$R/tools/lamboot-install"
    git -C "$R" add -A
    git -C "$R" commit -qm tool
    git -C "$R" update-index --chmod=+x tools/lamboot-install
    git -C "$R" commit -qm mode
    run "$W" HEAD~1
    [ "$status" -eq 3 ]
}

@test "it can't tell without the commit" {
    run "$W" v9
    [ "$status" -eq 2 ]
}

# What package-release.sh copies into the tarball has to be program or installed
# text; a list above that let one of them pass as anything else would ship a
# change without a release.
@test "every file package-release.sh copies is a release or installed text" {
    local p n=0
    for p in $(grep -v '^[[:space:]]*#' "$ROOT/package-release.sh" |
               grep -oE '(cp|help-to-man|registry-to-man).*"\$REPO_ROOT/[A-Za-z0-9_./-]+"' |
               grep -oE '\$REPO_ROOT/[A-Za-z0-9_./-]+' | sed 's/^\$REPO_ROOT\///' | sort -u); do
        case "$p" in
            dist/* | CHANGELOG.md | SECURITY.md) continue ;;                 # built, or a document
            packaging/installers/archinstall/*) continue ;;                  # the recipe's copy is what's packaged
            packaging/aur/lamboot-bin/95-lamboot.hook) continue ;;           # likewise
        esac
        [ -d "$ROOT/$p" ] && p="${p%/.}/file"
        changed "$p"
        [[ "${lines[0]}" == release || "${lines[0]}" == installed-text ]] || { echo "$p: $output" >&2; return 1; }
        n=$((n + 1))
    done
    [ "$n" -ge 15 ]
}
