#!/usr/bin/env bats
#
# package-release.sh aborts when the tarball names a guide that isn't on its
# list of public ones. That used to come up on release day, so the same rule is
# checked here over the files that go into the tarball.
#
# flexibility: every guide on the list exists.
# security: no bundled file names a document outside the list.

REPO="${BATS_TEST_DIRNAME}/../../.."

setup() { [ -f "$REPO/package-release.sh" ] || skip "package-release.sh isn't in this tree"; }

listed() { awk '/^TARBALL_DOCS=\(/{f=1; next} f && /^\)/{exit} f{print $1}' "$REPO/package-release.sh"; }

@test "flex: every listed guide is in docs/" {
    [ "$(listed | wc -l)" -gt 10 ]
    while read -r name; do
        [ -f "$REPO/docs/$name" ] || { echo "missing: docs/$name"; return 1; }
    done < <(listed)
}

@test "sec: the changelog, the readme and the bundled files name only listed guides" {
    local bad=0 file ref
    while IFS=: read -r file _ ref; do
        listed | grep -qx "${ref#docs/}" || { echo "${file#"$REPO"/} names $ref"; bad=1; }
    done < <(grep -rnEo --include='*.md' --include='*.sh' --include='*.py' --include='*.toml' \
        --exclude-dir=tests --exclude=LAB-TEST.md '\bdocs/[A-Z][A-Z0-9_.-]*\.md\b' \
        "$REPO/CHANGELOG.md" "$REPO/README.md" "$REPO/packaging/installers" "$REPO/tools/lamboot_inspect")
    [ "$bad" -eq 0 ]
}
