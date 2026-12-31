#!/usr/bin/env bash
# what-changed.sh RELEASE [COMMIT]: does COMMIT (default HEAD) need a new
# release, or is it a correction to RELEASE (a tag such as v0.17.1)?
#
# The program is the signed EFI binaries and everything package-release.sh puts
# beside them. The binaries can't be rebuilt without the signing keys, and the
# other files are copied as they are, so the answer comes from the paths whose
# content or mode differs. A path that isn't listed below is program.
#
# Prints one line per answer, then the files behind it, indented:
#   release                  the program differs: a new version, every channel
#   packaging CHANNEL...     a recipe differs: a new package number there
#   installed-text           a hand-kept man page, license or notice that packages
#                            install differs: with the next release, or by a patch
#                            in the recipe
#   documentation            a document differs: sync-docs-to-public.sh
#   nothing                  none of these
# Exit 0 without "release", 3 with it, 2 when it can't tell. It reads commits
# only, never the working tree, and writes nothing to the repository.
set -euo pipefail

[[ $# -ge 1 && $# -le 2 && "$1" != -* ]] || { echo "usage: ${0##*/} RELEASE [COMMIT]" >&2; exit 2; }
repo="${WHAT_CHANGED_REPO:-$(cd "$(dirname "$0")/.." && pwd)}"
cant() { echo "${0##*/}: $*" >&2; exit 2; }
old=$(git -C "$repo" rev-parse --verify -q "$1^{commit}") || cant "no such commit: $1"
new=$(git -C "$repo" rev-parse --verify -q "${2:-HEAD}^{commit}") || cant "no such commit: ${2:-HEAD}"
changed=$(git -C "$repo" diff --name-only --no-renames "$old" "$new") || cant "git diff failed"

declare -A channel=()
program=() recipes=() texts=() documents=()
recipe() {
    local c
    for c in "$@"; do channel[$c]=1; done
    recipes+=("$path")
}

while read -r path; do
    [[ -n "$path" ]] || continue
    case "$path" in
        # The archinstall package takes the plugin from the recipes, not the tarball.
        packaging/installers/archinstall/tests/*) ;;
        packaging/installers/archinstall/* | packaging/aur/lamboot-archinstall/*) recipe archinstall ;;
        packaging/tarball-README.md) texts+=("$path") ;;
        packaging/*.md) documents+=("$path") ;;
        packaging/rpm/*) recipe rpm obs copr ;;
        packaging/obs/*) recipe obs ;;
        packaging/copr/*) recipe copr ;;
        packaging/deb/debian/*) recipe apt ;;
        packaging/debian-main/debian/*) recipe debian ;;
        packaging/aur/lamboot-bin/*) recipe aur-bin ;;
        packaging/aur/lamboot/*) recipe aur-source ;;
        packaging/gentoo/*) recipe gentoo ;;
        packaging/nix/*) recipe nix ;;
        packaging/release.toml) ;;
        tools/man/* | LICENSE | LICENSE-* | THIRD_PARTY_NOTICES.md) texts+=("$path") ;;
        docs/* | README.md | CHANGELOG.md | QUICKSTART.md | SECURITY.md | CONTRIBUTING.md) documents+=("$path") ;;
        # Development only: No release artifact and no package holds these.
        # ([a]nalysis, because the check before publishing refuses the plain name.)
        tools/tests/* | tools/what-changed.sh | tools/package-revision.py | tools/sync-versions.sh) ;;
        tools/check-layers.py | tools/layer-map.toml | tools/ci/* | tools/verify-claims.sh) ;;
        .github/* | .githooks/* | lamboot-fs-tests/* | fuzz/* | [a]nalysis/* | CLAUDE.md | .gitignore) ;;
        .editorconfig | clippy.toml | .rustfmt.toml | deny.toml | run-qemu*.sh | HANDOVER-*.md) ;;
        *) program+=("$path") ;;
    esac
done <<< "$changed"

say() {
    local head="$1"
    shift
    echo "$head"
    printf '  %s\n' "$@"
}
found=0 rc=0
if [[ ${#program[@]} -gt 0 ]]; then say release "${program[@]}"; found=1; rc=3; fi
if [[ ${#recipes[@]} -gt 0 ]]; then
    names=$(printf '%s\n' "${!channel[@]}" | sort | tr '\n' ' ')
    say "packaging ${names% }" "${recipes[@]}"; found=1
fi
if [[ ${#texts[@]} -gt 0 ]]; then say installed-text "${texts[@]}"; found=1; fi
if [[ ${#documents[@]} -gt 0 ]]; then say documentation "${documents[@]}"; found=1; fi
[[ $found -eq 1 ]] || echo nothing
exit "$rc"
