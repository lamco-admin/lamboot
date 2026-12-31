#!/bin/bash
# Package LamBoot release tarball.
#
# Outputs:
#   dist/lamboot-<VERSION>-<ARCH>.tar.gz
#   dist/lamboot-<VERSION>-<ARCH>.tar.gz.sha256
#   dist/lamboot-<VERSION>-<ARCH>.spdx.json   component list, also in the tarball
#   dist/lamboot-<VERSION>-<ARCH>.cdx.json    the same as CycloneDX
#
# Prerequisites:
#   - ./build.sh completed (signed + unsigned binaries present in dist/)
#   - ./tools/sign-lamboot.sh completed (signed modules present)
#   - dist/OVMF_VARS_lamboot.fd built with production keys
#   - Cargo.toml version matches the tarball version

set -euo pipefail

# The tree this script sits in is the tree that gets packaged. It used to name
# one checkout's path throughout, so a run from a worktree or another
# checkout quietly packaged the main checkout's files.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

# One date for everything that records one, so the same dist/ packages to the
# same tarball (docs/REPRODUCIBLE-BUILDS.md).
. tools/repro-env.sh
repro_env .

VERSION=$(awk -F'"' '/^version/ {print $2; exit}' Cargo.toml)
# x86_64 unless --arch aarch64. Each architecture gets its own tarball: the
# loader and the modules are that architecture's, and everything else is shared.
ARCH="x86_64"
if [[ "${1:-}" == "--arch" ]]; then
    ARCH="${2:?--arch needs x86_64 or aarch64}"
    shift 2
fi
case "$ARCH" in
    x86_64)  LOADER="lambootx64" ;;
    aarch64) LOADER="lambootaa64" ;;
    *) echo "ABORT: unknown architecture '$ARCH' (x86_64 or aarch64)" >&2; exit 1 ;;
esac
# Not /tmp: on the build host that is RAM shared by every session.
STAGING="/var/tmp/lamboot-release-${VERSION}-${ARCH}"
TARBALL_NAME="lamboot-${VERSION}-${ARCH}.tar.gz"
OUTPUT_DIR="${1:-dist}"

echo "══ Packaging LamBoot v${VERSION} (${ARCH}) ══"

# Sanity checks
REQUIRED=(
    "dist/EFI/LamBoot/${LOADER}.efi"
    dist/rustc-version
    "dist/EFI/LamBoot/${LOADER}-signed.efi"
    dist/EFI/LamBoot/db.der
    dist/EFI/LamBoot/modules/manifest.toml
    dist/EFI/LamBoot/policy.toml
    dist/kernel-hooks/zz-lamboot-postinst
    dist/kernel-hooks/zz-lamboot-postrm
    dist/pacman-hooks/95-lamboot.hook
    dist/apt-hooks/99lamboot-bootorder-guard
    dist/systemd/lamboot-bootorder-guard.service
    dist/systemd/lamboot-update.service
    tools/lamboot-install
    tools/lamboot-bootorder-guard
    tools/lamboot-trust-rotate
    tools/lamboot-pcrlock
    tools/lamboot-inspect-alternative
    lib/esp-deploy.sh
    CHANGELOG.md
    SECURITY.md
    LICENSE
    LICENSE-MIT
    LICENSE-APACHE
    THIRD_PARTY_NOTICES.md
    packaging/tarball-README.md
)

if [[ "$ARCH" == x86_64 ]]; then
    # The pre-enrolled OVMF variable store is an x86_64 firmware image.
    REQUIRED+=(dist/OVMF_VARS_lamboot.fd)
else
    for m in nvme-diag mem-quick pci-inventory diag-shell; do
        REQUIRED+=("dist/EFI/LamBoot/modules-aa64/${m}-signed.efi")
    done
fi

missing=0
for f in "${REQUIRED[@]}"; do
    if [[ ! -f "$f" ]]; then
        echo "❌ Missing: $f"
        missing=1
    fi
done
if (( missing )); then
    echo
    echo "Refusing to package. Fix missing artifacts first."
    exit 1
fi
echo "✓ All required artifacts present"

# The binaries carry third-party crates whose licences require their notices in
# every copy; a THIRD_PARTY_NOTICES.md that lags Cargo.lock would leave one out.
if ! (cd "$REPO_ROOT" && tools/gen-third-party-notices.py --check); then
    echo
    echo "Refusing to package. Regenerate THIRD_PARTY_NOTICES.md and commit it first."
    exit 1
fi

# Build staging tree
rm -rf "$STAGING"
mkdir -p "$STAGING/lamboot-${VERSION}"
cd "$STAGING/lamboot-${VERSION}"

# Install script + supporting tools
cp -a "$REPO_ROOT/tools/lamboot-install" ./lamboot-install
cp -a "$REPO_ROOT/tools/lamboot-kernel-hook" ./lamboot-kernel-hook
cp -a "$REPO_ROOT/tools/lamboot-bootorder-guard" ./lamboot-bootorder-guard
cp -a "$REPO_ROOT/tools/lamboot-trust-rotate" ./lamboot-trust-rotate
cp -a "$REPO_ROOT/tools/lamboot-pcrlock" ./lamboot-pcrlock
cp -a "$REPO_ROOT/tools/lamboot-inspect-alternative" ./lamboot-inspect-alternative
cp -a "$REPO_ROOT/tools/lamboot-monitor.py" ./lamboot-monitor.py
# v0.11.13 — Proxmox-host runtime metrics sampler
cp -a "$REPO_ROOT/tools/lamboot-host-sampler" ./lamboot-host-sampler 2>/dev/null || true
cp -a "$REPO_ROOT/tools/sign-lamboot.sh" ./sign-lamboot.sh
cp -a "$REPO_ROOT/tools/sign-unlock" ./sign-unlock
cp -a "$REPO_ROOT/tools/sign-lock" ./sign-lock
cp -a "$REPO_ROOT/tools/build-ovmf-vars.sh" ./build-ovmf-vars.sh 2>/dev/null || true

# lamboot-inspect — diagnostic suite (trust log / boot log / verify / dump).
# Bundled with the implementation package so the script can import
# lamboot_inspect.cli without an install step.
cp -a "$REPO_ROOT/tools/lamboot-inspect" ./lamboot-inspect
cp -a "$REPO_ROOT/tools/lamboot_inspect" ./lamboot_inspect
mkdir -p man/man1 completions
# Generate the man page from lamboot-inspect's help registry (--dump-registry)
# rather than copying a tracked .1 — the tracked page drifted to 0.8.3 once. The
# vendored generator is byte-compatible with the toolkit's, so the lamboot and
# lamboot-tools packages ship an identical inspect(1).
"$REPO_ROOT/tools/registry-to-man" \
    "$REPO_ROOT/tools/lamboot-inspect" ./man/man1 >/dev/null
# lamboot-install's page is its own --help text, so it can't fall behind the
# options. lamboot-sign's is short and kept by hand.
mkdir -p man/man8
"$REPO_ROOT/tools/help-to-man" "$REPO_ROOT/tools/lamboot-install" \
    lamboot-install 8 "$VERSION" "install, update or remove the LamBoot UEFI bootloader" \
    ./man/man8/lamboot-install.8
"$REPO_ROOT/tools/help-to-man" "$REPO_ROOT/tools/lamboot-pcrlock" \
    lamboot-pcrlock 8 "$VERSION" "write the systemd-pcrlock component files for LamBoot" \
    ./man/man8/lamboot-pcrlock.8
cp -a "$REPO_ROOT/tools/man/lamboot-sign.1" ./man/man1/lamboot-sign.1
cp -a "$REPO_ROOT/tools/completions/lamboot-inspect.bash" ./completions/lamboot-inspect.bash
cp -a "$REPO_ROOT/tools/completions/_lamboot-inspect" ./completions/_lamboot-inspect

# Shell library — canonical ESP file-layout primitives.
# lamboot-install sources this from <self-dir>/lib/esp-deploy.sh
# (third candidate in its lib search order); shipping it here is what
# makes the tarball self-contained for fresh extracts.
mkdir -p lib
cp -a "$REPO_ROOT/lib/esp-deploy.sh" ./lib/esp-deploy.sh

# EFI artifacts
mkdir -p EFI/LamBoot
cp -a "$REPO_ROOT/dist/EFI/LamBoot"/* EFI/LamBoot/

# No third-party filesystem drivers ship from 0.17.0 on (SDS-6).
# dist/EFI/LamBoot/drivers/ may still hold the rEFInd and EfiFs builds for
# local testing; they must never reach a release.
rm -rf EFI/LamBoot/drivers
# Nor the TOML entry samples an early prototype left in dist/: Nothing reads
# EFI/LamBoot/entries/, and their placeholder root= would only mislead.
rm -rf EFI/LamBoot/entries

# One architecture per tarball. The aarch64 one carries the aarch64 loader and
# the aarch64 modules under the usual names; the x86_64 one keeps the aarch64
# loader it has always carried and never the aarch64 modules.
if [[ "$ARCH" == aarch64 ]]; then
    rm -f EFI/LamBoot/lambootx64.efi EFI/LamBoot/lambootx64-signed.efi
    rm -rf EFI/LamBoot/modules
    mv EFI/LamBoot/modules-aa64 EFI/LamBoot/modules
else
    rm -rf EFI/LamBoot/modules-aa64
    # OVMF VARS (Proxmox zero-touch, Config 4)
    cp "$REPO_ROOT/dist/OVMF_VARS_lamboot.fd" ./OVMF_VARS_lamboot.fd
fi

# Signing cert (public, for MOK enrollment by users)
cp "$REPO_ROOT/dist/EFI/LamBoot/db.der" ./lamboot-signing.der

# Kernel-install plugin + kernel hooks + Arch alpm hook
mkdir -p kernel-install kernel-hooks pacman-hooks apt-hooks
cp -a "$REPO_ROOT/dist/kernel-install"/* kernel-install/ 2>/dev/null || true
cp -a "$REPO_ROOT/dist/kernel-hooks"/* kernel-hooks/ 2>/dev/null || true
cp -a "$REPO_ROOT/dist/pacman-hooks"/* pacman-hooks/ 2>/dev/null || true
cp -a "$REPO_ROOT/dist/apt-hooks"/* apt-hooks/ 2>/dev/null || true

# Systemd
mkdir -p systemd
cp -a "$REPO_ROOT/dist/systemd"/* systemd/ 2>/dev/null || true

# No builder's home directory in the shipped loader (build.sh remaps them).
# Looks for what a build path looks like, not for any "/root/": The loader
# holds btrfs snapshot paths such as /.snapshots/root/.
if strings -a "$REPO_ROOT/dist/EFI/LamBoot/${LOADER}-signed.efi" | grep -q -F \
        -e "$REPO_ROOT/" -e "${CARGO_HOME:-$HOME/.cargo}/" -e "${RUSTUP_HOME:-$HOME/.rustup}/" ||
   strings -a "$REPO_ROOT/dist/EFI/LamBoot/${LOADER}-signed.efi" | grep -q -E '/(home/[^/ ]+|root)/\.(cargo|rustup)/'; then
    echo "ABORT: ${LOADER}-signed.efi embeds build-machine paths; build with ./build.sh" >&2
    exit 1
fi

# The copies above end in `|| true`, so a wrong path there packages an empty
# directory and nothing says so (a quoting slip did exactly that once). Each
# of these has to hold something, or the installer has no hooks or units.
for required in kernel-install kernel-hooks pacman-hooks apt-hooks systemd; do
    if [ -z "$(ls -A "$required" 2>/dev/null)" ]; then
        echo "ABORT: nothing was packaged into ${required}/" >&2
        exit 1
    fi
done
[ -f systemd/lamboot-mark-success.service ] && [ -f systemd/lamboot-bootorder-guard.service ] \
    || { echo "ABORT: the systemd units are missing from the package" >&2; exit 1; }

# v0.11.15 — archinstall plugin + AUR alpm hook. PKGBUILD's package()
# references these paths inside the extracted tarball (lines that copy
# packaging/installers/archinstall/ and packaging/aur/lamboot/
# 95-lamboot.hook). Before v0.11.15 the tarball did not stage these
# and the AUR build would have failed on those install -Dm0644 lines.
mkdir -p packaging/installers/archinstall packaging/installers/calamares packaging/installers/opensuse packaging/installers/proxmox
mkdir -p packaging/aur/lamboot

cp -a "$REPO_ROOT/packaging/installers/archinstall/." \
    packaging/installers/archinstall/ 2>/dev/null || true
cp -a "$REPO_ROOT/packaging/installers/calamares/." \
    packaging/installers/calamares/ 2>/dev/null || true
cp -a "$REPO_ROOT/packaging/installers/opensuse/." \
    packaging/installers/opensuse/ 2>/dev/null || true
# Not the whole directory: The lab plan stays out of the public tarball.
cp -a "$REPO_ROOT"/packaging/installers/proxmox/{lamboot-first-boot.sh,answer-example.toml} \
    packaging/installers/proxmox/ 2>/dev/null || true
cp -a "$REPO_ROOT/packaging/aur/lamboot-bin/95-lamboot.hook" \
    packaging/aur/lamboot/95-lamboot.hook 2>/dev/null || true

# Documentation — THIN tarball (S1, 2026-06-08). The -bin tarball ships only the
# legal files + CHANGELOG + SECURITY + a STUB README that points to the canonical
# docs at lamco.ai. The full docs/ tree is intentionally NOT bundled: it lives in
# the public repo and on the website, so a docs/README content or link change no
# longer forces a tarball rebuild + re-sign. See packaging/PACKAGING.md
# "three publish tracks" (Code / Packaging-metadata / Presentation).
cp "$REPO_ROOT/CHANGELOG.md" ./CHANGELOG.md
cp "$REPO_ROOT/SECURITY.md" ./SECURITY.md
cp "$REPO_ROOT/packaging/tarball-README.md" ./README.md
cp "$REPO_ROOT/LICENSE" ./LICENSE
cp "$REPO_ROOT/LICENSE-MIT" ./LICENSE-MIT
cp "$REPO_ROOT/LICENSE-APACHE" ./LICENSE-APACHE
cp "$REPO_ROOT/THIRD_PARTY_NOTICES.md" ./THIRD_PARTY_NOTICES.md

# ── Cross-reference scan ───────────────────────────────────────────────
# THIN-tarball model (S1): docs are no longer bundled — they live on the website
# and in the public repo. The allow-list below is the set of PUBLIC doc names
# that may legitimately be referenced (a bundled tool or CHANGELOG entry naming
# one is fine; the user follows it to lamco.ai / the repo). Any docs/<NAME>.md
# reference NOT in this list is an INTERNAL-doc leak and aborts the build. New
# user-facing references should prefer a https://lamco.ai/... URL (which this
# scan does not flag) over a docs/<NAME>.md path.
echo
echo "══ Cross-reference scan ══"
TARBALL_DOCS=(
    SECURE-BOOT-DEPLOYMENT.md
    SECURE-BOOT-AND-SIGNING-STRATEGY.md
    SECURITY-MODEL.md
    SECURITY-GUIDE.md
    MOK-ENROLLMENT-GUIDE.md
    OVMF-VARS-PROXMOX.md
    PROXMOX-GUIDE.md
    PROXMOX-GUEST-INTEGRATION-LAYER.md
    PROXMOX-AUTOMATED-INSTALL.md
    KEY-GENERATION.md
    INSTALL-REFERENCE.md
    CONFIGURATION-GUIDE.md
    TROUBLESHOOTING-GUIDE.md
    USER-GUIDE.md
    UBUNTU-BOOT-GUIDE.md
    DEVELOPER-GUIDE.md
    DIAGNOSTIC-MODULES.md
    ARCHITECTURE.md
    ARCHITECTURE-LAYERS.md
    LAMBOOT-TOOLS-OVERVIEW.md
    LAMBOOT-INSPECT.md
    PCRLOCK-GUIDE.md
    REPRODUCIBLE-BUILDS.md
)
declare -A _ALLOWED_DOC=()
for _d in "${TARBALL_DOCS[@]}"; do _ALLOWED_DOC["$_d"]=1; done

_LEAK_REPORT=""
while IFS= read -r -d '' _f; do
    while IFS=: read -r _line _ref; do
        _name="${_ref#docs/}"
        if [[ -z "${_ALLOWED_DOC[$_name]:-}" ]]; then
            _rel="${_f#$STAGING/}"
            _LEAK_REPORT+="  ${_rel}:${_line}: refers to docs/${_name} (NOT in tarball)"$'\n'
        fi
    done < <(grep -niEo '\bdocs/[A-Z][A-Z0-9_.-]*\.md\b' "$_f" 2>/dev/null | head -100)
# THIRD_PARTY_NOTICES.md is left out: it quotes the crates' own NOTICE files,
# whose docs/ paths name files in those crates, not ours.
done < <(find "$STAGING" -type f -not -name 'THIRD_PARTY_NOTICES.md' \
            \( -name '*.md' -o -name 'LICENSE' -o -name 'LICENSE-*' \
               -o -name 'CONTRIBUTING' -o -name 'README' -o -name 'NOTICE' \
               -o -name '*.sh' -o -name '*.py' -o -name '*.pl' \
               -o -name '*.toml' -o -name '*.rs' \) \
            -print0)

if [[ -n "$_LEAK_REPORT" ]]; then
    echo "ABORT: tarball staging tree references docs not bundled in the tarball."
    echo "$_LEAK_REPORT" | sort -u
    echo
    echo "Fix the offending files in dev source, then re-run package-release.sh."
    rm -rf "$STAGING"
    exit 1
fi
echo "✓ no cross-reference leaks in tarball tree"

# ── Third-party driver gate ────────────────────────────────────────────
# The rm above is the mechanism; this proves it, so a later change to the
# copy step can't quietly start shipping GPL driver binaries again.
_drivers=$(find . -path '*/drivers/*' -type f | sort)
if [[ -n "$_drivers" ]]; then
    echo "ABORT: the staging tree holds filesystem drivers, which no release ships:"
    echo "$_drivers"
    rm -rf "$STAGING"
    exit 1
fi
echo "✓ no third-party filesystem drivers in the tarball"

# ── Signature integrity gate ───────────────────────────────────────────
# v0.11.9: defense-in-depth. Re-verify every signed binary in the
# staging tree right before we tar. Any non-write-intent process that
# happens to strip a PE signature (e.g. `llvm-objcopy --dump-section`,
# which we discovered the hard way mutates its input file even though
# it's nominally read-only) gets caught HERE rather than shipping a
# corrupt tarball.
#
# This was the v0.11.8 mystery: signed binaries became "unsigned with
# SBAT" some time after sign-lamboot.sh ran, and we only discovered
# it post-tarball. With this gate, any future strip-on-read bug fails
# the release loudly at packaging time.
echo
echo "══ Signature integrity gate ══"
sig_failures=0
DB_CERT_ABS="$REPO_ROOT/keys/db.crt"
# The pre-rename cert's signature is what hosts enrolled from 0.16.5 or earlier
# check (see sign-lamboot.sh), so a binary missing it fails the gate too.
LEGACY_DB_CERT_ABS="$REPO_ROOT/keys-archive/pre-llc-rename/db.crt"
for signed in $(find . -name '*-signed.efi' | sort); do
    if sbverify --cert "$DB_CERT_ABS" "$signed" >/dev/null 2>&1 &&
       sbverify --cert "$LEGACY_DB_CERT_ABS" "$signed" >/dev/null 2>&1; then
        echo "  ✓ $signed"
    else
        echo "  ✗ $signed — SIGNATURE INVALID OR MISSING ONE CERT"
        sig_failures=$((sig_failures + 1))
    fi
done
if (( sig_failures > 0 )); then
    echo
    echo "ABORT: $sig_failures signed binary/binaries failed sbverify in staging."
    echo "       Re-run sign-lamboot.sh and avoid touching dist/EFI/LamBoot/"
    echo "       between sign and re-run of package-release.sh."
    echo "       NEVER use llvm-objcopy --dump-section on a signed binary;"
    echo "       it mutates the input file even when targeting /dev/stdout."
    rm -rf "$STAGING"
    exit 1
fi
echo "✓ all signed binaries verify against $DB_CERT_ABS and $LEGACY_DB_CERT_ABS"

# ── SBAT gate ──────────────────────────────────────────────────────────
# The signature gate proves a binary is signed, not that shim can account for
# it. Every signed binary must carry a .sbat section that is exactly the
# generated dist/sbat.csv, naming this release's version: a binary signed
# before the csv was regenerated would otherwise ship with the last release's
# SBAT entry. The section is read straight from the PE headers, since
# llvm-objcopy --dump-section rewrites its input.
echo
echo "══ SBAT gate ══"
SBAT_CSV_ABS="$REPO_ROOT/dist/sbat.csv"
if [[ ! -s "$SBAT_CSV_ABS" ]]; then
    echo "ABORT: $SBAT_CSV_ABS is missing or empty; the signed binaries can't be checked against it."
    rm -rf "$STAGING"
    exit 1
fi
if ! grep -q "^lamboot,[0-9][0-9]*,[^,]*,lamboot,${VERSION}," "$SBAT_CSV_ABS"; then
    echo "ABORT: $SBAT_CSV_ABS has no lamboot entry for version ${VERSION}."
    rm -rf "$STAGING"
    exit 1
fi
sbat_failures=0
for signed in $(find . -name '*-signed.efi' | sort); do
    if python3 - "$signed" "$SBAT_CSV_ABS" <<'PYEOF'
import struct, sys
d = open(sys.argv[1], "rb").read()
want = open(sys.argv[2], "rb").read().rstrip(b"\0")
pe = struct.unpack_from("<I", d, 0x3C)[0]
nsec = struct.unpack_from("<H", d, pe + 6)[0]
opt = struct.unpack_from("<H", d, pe + 20)[0]
off = pe + 24 + opt
for i in range(nsec):
    name = d[off:off + 8].rstrip(b"\0")
    rawsize, rawptr = struct.unpack_from("<II", d, off + 16)
    if name == b".sbat":
        sys.exit(0 if d[rawptr:rawptr + rawsize].rstrip(b"\0") == want else 1)
    off += 40
sys.exit(2)
PYEOF
    then
        echo "  ✓ $signed"
    else
        echo "  ✗ $signed — .sbat SECTION MISSING OR NOT dist/sbat.csv"
        sbat_failures=$((sbat_failures + 1))
    fi
done
if (( sbat_failures > 0 )); then
    echo
    echo "ABORT: $sbat_failures signed binary/binaries don't carry this release's SBAT."
    echo "       Re-run sign-lamboot.sh after the csv is regenerated for ${VERSION}."
    rm -rf "$STAGING"
    exit 1
fi
echo "✓ every signed binary carries the SBAT entry for ${VERSION}"

# ── VARS file gate ─────────────────────────────────────────────────────
# OVMF_VARS_lamboot.fd is what makes a Proxmox VM boot LamBoot under Secure
# Boot with no enrollment step, so what it holds is part of the release. An
# earlier build shipped one made with the superseded signing certificate, and
# one before that had no Microsoft 2023 CAs and an empty dbx.
if [[ "$ARCH" == x86_64 ]]; then
echo
echo "══ VARS file gate ══"
VARS_FILE="./OVMF_VARS_lamboot.fd"
vars_listing=$(virt-fw-vars -i "$VARS_FILE" --print --verbose 2>&1) || {
    echo "ABORT: virt-fw-vars can't read $VARS_FILE (is virt-firmware installed?)"
    rm -rf "$STAGING"
    exit 1
}
vars_failures=0
vars_check() {
    if "$@"; then echo "  ✓ $VARS_WHAT"; else echo "  ✗ $VARS_WHAT"; vars_failures=$((vars_failures + 1)); fi
}
cert_in_vars() {
    python3 - "$VARS_FILE" "$1" <<'PYEOF'
import subprocess, sys
der = subprocess.run(["openssl", "x509", "-in", sys.argv[2], "-outform", "der"],
                     check=True, capture_output=True).stdout
sys.exit(0 if der and der in open(sys.argv[1], "rb").read() else 1)
PYEOF
}
# The verbose listing puts a variable's value on the line after its name.
secure_boot_on() { grep -A1 '^name=SecureBootEnable ' <<< "$vars_listing" | grep -q 'bool: ON'; }
VARS_WHAT="Secure Boot is enabled" vars_check secure_boot_on
VARS_WHAT="db holds the current signing certificate (keys/db.crt)" vars_check cert_in_vars "$DB_CERT_ABS"
for ca in "Microsoft UEFI CA 2023" "Windows UEFI CA 2023" "Microsoft Corporation UEFI CA 2011" "Microsoft Corporation KEK 2K CA 2023"; do
    VARS_WHAT="holds ${ca}" vars_check grep -qF "subject CN=${ca}" <<< "$vars_listing"
done
dbx_count=$(grep -o 'EfiCertSha256 count=[0-9]*' <<< "$vars_listing" | tail -1 | cut -d= -f2)
VARS_WHAT="dbx holds Microsoft's revocations (${dbx_count:-0} hashes, at least 200 expected)" vars_check test "${dbx_count:-0}" -ge 200
if (( vars_failures > 0 )); then
    echo
    echo "ABORT: $VARS_FILE failed $vars_failures check(s). Rebuild it with tools/build-ovmf-vars.sh."
    rm -rf "$STAGING"
    exit 1
fi
if grep -q '^name=Boot[0-9A-F]\{4\} ' <<< "$vars_listing" && grep -q 'HARDDISK' <<< "$vars_listing"; then
    echo "  note: the vars file carries a boot entry for a disk, left from booting it; it's harmless, and a rebuild from the template removes it"
fi
echo "✓ the vars file holds the signing certificate, the 2011 and 2023 CAs and dbx"
fi

# Bytecode from running the Python tools and tests in the dev tree is
# build-host residue, not part of the release.
find . -name '__pycache__' -type d -prune -exec rm -rf {} +
find . -name '.pytest_cache' -type d -prune -exec rm -rf {} +
find . -name '*.pyc' -delete

# What the programs are made of, taken from this checkout's Cargo.lock for the
# binaries in the staging tree. tools/verify-reproducible.sh checks both.
echo "══ Writing the component list ══"
SBOM_NAME="lamboot-${VERSION}-${ARCH}"
"$REPO_ROOT/tools/gen-sbom.py" --tree . --arch "$ARCH" \
    --spdx "./${SBOM_NAME}.spdx.json" --cyclonedx "./${SBOM_NAME}.cdx.json"

# Checksum manifest for reproducibility
echo "══ Writing manifest ══"
find . -type f ! -name MANIFEST.sha256 | LC_ALL=C sort | xargs sha256sum > MANIFEST.sha256
echo "✓ MANIFEST.sha256 ($(wc -l < MANIFEST.sha256) files)"

# Tar it
cd "$STAGING"
ABSOLUTE_OUTPUT="$REPO_ROOT/$OUTPUT_DIR"
mkdir -p "$ABSOLUTE_OUTPUT"
echo
echo "══ Creating tarball ══"
# File order, owners, times and modes come from nothing on this machine, and
# gzip records no name or time.
tar --sort=name --format=gnu --owner=0 --group=0 --numeric-owner \
    --mtime="@${SOURCE_DATE_EPOCH}" --mode='u+rwX,go+rX,go-w' \
    -cf - "lamboot-${VERSION}/" | gzip -n > "${ABSOLUTE_OUTPUT}/${TARBALL_NAME}"
cp "lamboot-${VERSION}/${SBOM_NAME}.spdx.json" "lamboot-${VERSION}/${SBOM_NAME}.cdx.json" "${ABSOLUTE_OUTPUT}/"
ls -la "${ABSOLUTE_OUTPUT}/${TARBALL_NAME}"

# SHA256 — emit with bare filename only (not the full build-host path).
# Otherwise the .sha256 file embeds `/home/<builder>/lamboot-dev/dist/...`
# which (a) leaks the build environment into a public artifact and
# (b) breaks `sha256sum -c` for users whose tarball isn't at that
# absolute path.
(cd "${ABSOLUTE_OUTPUT}" && sha256sum "${TARBALL_NAME}") | tee "${ABSOLUTE_OUTPUT}/${TARBALL_NAME}.sha256"

# A detached signature left from an earlier build of this version signs a
# tarball that no longer exists. Leaving it beside the new one invites
# publishing a signature that doesn't verify.
if [[ -e "${ABSOLUTE_OUTPUT}/${TARBALL_NAME}.asc" ]]; then
    if gpg --verify "${ABSOLUTE_OUTPUT}/${TARBALL_NAME}.asc" "${ABSOLUTE_OUTPUT}/${TARBALL_NAME}" >/dev/null 2>&1; then
        echo "✓ existing ${TARBALL_NAME}.asc verifies against the new tarball"
    else
        rm -f "${ABSOLUTE_OUTPUT}/${TARBALL_NAME}.asc"
        echo "removed ${TARBALL_NAME}.asc: it signed an earlier build of this version. Sign the new tarball."
    fi
fi

# Cleanup staging
rm -rf "$STAGING"

echo
echo "✓ Release tarball ready: ${ABSOLUTE_OUTPUT}/${TARBALL_NAME}"
echo "  SHA256: $(awk '{print $1}' ${ABSOLUTE_OUTPUT}/${TARBALL_NAME}.sha256)"
echo
echo "Next steps:"
echo "  1. Tag: git tag -a v${VERSION} -m 'LamBoot v${VERSION}'"
echo "  2. Push tag: git push origin v${VERSION}"
echo "  3. Run the project's publish workflow to stage and ship the release."
