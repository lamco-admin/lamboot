#!/bin/bash
# Sign LamBoot EFI binaries for Secure Boot.
#
# Prerequisites:
#   - keys/db.key and keys/db.crt must exist (see https://lamco.ai/products/lamboot/docs/key-generation/)
#   - sbsign, sbverify, objcopy, openssl installed
#
# Usage:
#   source tools/sign-unlock          # once per terminal session
#   ./tools/sign-lamboot.sh           # sign using unlocked key
#
# Or (prompts for passphrase every invocation):
#   ./tools/sign-lamboot.sh --interactive

set -e

# Per-arch source binaries — both are signed in a single invocation
# so a release ships consistent signed artifacts for every platform
# the PKGBUILD declares (arch=('x86_64' 'aarch64')). v0.11.7 and prior
# only signed x86_64, which left lambootaa64.efi unsigned in every
# release tarball — invisible breakage for any aarch64 Secure Boot
# user. Track 1 (lambootaa64 signing) fixed in v0.11.8.
# Note: the cargo bin is named `lambootx64` in lamboot-core's Cargo.toml,
# so the aarch64 build artifact lands at `lambootx64.efi` under the
# aarch64-unknown-uefi target dir (not `lambootaa64.efi`). build.sh
# renames at copy-to-dist time. Worth fixing the bin name post-v0.11.8
# but out-of-scope for this release.
declare -A ARCH_BINARIES=(
    [x86_64]="target/x86_64-unknown-uefi/release/lambootx64.efi"
    [aarch64]="target/aarch64-unknown-uefi/release/lambootx64.efi"
)
declare -A ARCH_DIST_NAMES=(
    [x86_64]="lambootx64-signed.efi"
    [aarch64]="lambootaa64-signed.efi"
)
SBAT_CSV="dist/sbat.csv"
DIST_DIR="dist/EFI/LamBoot"
DB_CERT="keys/db.crt"

# The db cert was reissued on 2026-06-21 with the same key and the LLC's name
# (O=Lamco Development LLC). Hosts that enrolled LamBoot's cert from 0.16.5 or
# earlier hold the April cert (O=Lamco Development), and firmware matches a db
# entry against the signing certificate, so a binary signed only with the new
# cert is refused there ("Access Denied" in OVMF, measured 2026-10-15). Every
# binary therefore carries a second signature made with the archived cert.
# LAMBOOT_SINGLE_CERT=1 skips it for a dev build that will never meet such a host.
LEGACY_DB_CERT="keys-archive/pre-llc-rename/db.crt"
if [ "${LAMBOOT_SINGLE_CERT:-0}" = "1" ]; then
    echo "WARNING: LAMBOOT_SINGLE_CERT=1, signing with $DB_CERT only." >&2
    echo "         Hosts that enrolled the pre-rename cert will refuse these binaries." >&2
    LEGACY_DB_CERT=""
fi

# Use session-unlocked key if available, else fall back to the encrypted one
if [ -n "${LAMBOOT_SIGN_KEY:-}" ] && [ -f "$LAMBOOT_SIGN_KEY" ]; then
    DB_KEY="$LAMBOOT_SIGN_KEY"
else
    DB_KEY="keys/db.key"
    echo "Note: signing with encrypted keys/db.key (sbsign will prompt per binary)."
    echo "To avoid prompts for the rest of this session: source tools/sign-unlock"
fi

# Sanity checks
if [ ! -f "$DB_KEY" ]; then
    echo "ERROR: signing key not found at $DB_KEY" >&2
    echo "Generate production keys per https://lamco.ai/products/lamboot/docs/key-generation/ first." >&2
    exit 1
fi

if [ ! -f "$DB_CERT" ]; then
    echo "ERROR: signing cert not found at $DB_CERT" >&2
    exit 1
fi

if [ -n "$LEGACY_DB_CERT" ]; then
    if [ ! -f "$LEGACY_DB_CERT" ]; then
        echo "ERROR: pre-rename cert not found at $LEGACY_DB_CERT" >&2
        echo "       Without it, hosts that enrolled LamBoot's cert from 0.16.5 or" >&2
        echo "       earlier refuse the binaries. Set LAMBOOT_SINGLE_CERT=1 only for" >&2
        echo "       a dev build you will not deploy to such a host." >&2
        exit 1
    fi
    # Both certs must carry the db key's public half, or the second signature
    # would be made with a key the cert doesn't certify.
    if [ "$(openssl x509 -in "$DB_CERT" -noout -pubkey)" != \
         "$(openssl x509 -in "$LEGACY_DB_CERT" -noout -pubkey)" ]; then
        echo "ERROR: $DB_CERT and $LEGACY_DB_CERT certify different keys." >&2
        exit 1
    fi
fi

# sign_pe IN OUT: Sign with the current cert, then add the pre-rename signature,
# then check that each cert verifies the result.
sign_pe() {
    sbsign --key "$DB_KEY" --cert "$DB_CERT" "$1" --output "$2"
    if [ -n "$LEGACY_DB_CERT" ]; then
        sbsign --key "$DB_KEY" --cert "$LEGACY_DB_CERT" "$2" --output "$2.second"
        mv "$2.second" "$2"
    fi
    local cert
    for cert in "$DB_CERT" $LEGACY_DB_CERT; do
        if ! sbverify --cert "$cert" "$2" >/dev/null 2>&1; then
            echo "ERROR: sbverify against $cert failed on $2" >&2
            exit 1
        fi
    done
}

# Resolve which objcopy to use for SBAT-section addition. GNU objcopy
# corrupts UEFI PE binaries when adding sections; llvm-objcopy handles
# PE correctly. Resolved once and reused per-arch.
#
# Resolved ONLY when there is an SBAT section to embed (dist/sbat.csv present).
# objcopy is needed for nothing else, so a build with no SBAT csv must sign fine
# on a host without LLVM tools rather than hard-error on a tool it won't use.
#
# Missing llvm-objcopy is a HARD ERROR (when SBAT IS being embedded): the GNU
# fallback can produce a signed, sbverify-passing binary that firmware rejects
# (brick-on-deploy). Set LAMBOOT_ALLOW_GNU_OBJCOPY=1 to opt into the GNU path
# knowingly (e.g. a throwaway dev build you will not deploy).
objcopy_bin=""
if [ -f "$SBAT_CSV" ]; then
    if command -v llvm-objcopy >/dev/null 2>&1; then
        objcopy_bin=llvm-objcopy
    elif [ "${LAMBOOT_ALLOW_GNU_OBJCOPY:-0}" = "1" ]; then
        echo "WARNING: llvm-objcopy not found; using GNU objcopy (LAMBOOT_ALLOW_GNU_OBJCOPY=1)." >&2
        echo "GNU objcopy is known to produce PE binaries that firmware rejects — do NOT deploy." >&2
        objcopy_bin=objcopy
    else
        echo "ERROR: llvm-objcopy not found. GNU objcopy corrupts UEFI PE binaries when" >&2
        echo "       adding the SBAT section, producing a signed binary that firmware rejects." >&2
        echo "       Install LLVM tools (sudo apt install llvm), or set" >&2
        echo "       LAMBOOT_ALLOW_GNU_OBJCOPY=1 for a dev build you will not deploy." >&2
        exit 1
    fi
fi

# Assert a non-empty .sbat section exists in a signed PE, parsing the PE
# section table directly (GNU objdump misreads aarch64 PE). Exit 0 = present.
assert_sbat_section() {
    python3 - "$1" <<'PYEOF'
import struct, sys
d = open(sys.argv[1], "rb").read()
pe = struct.unpack("<I", d[0x3c:0x40])[0]
if d[pe:pe+4] != b"PE\0\0":
    sys.exit(1)
coff = pe + 4
nsec = struct.unpack("<H", d[coff+2:coff+4])[0]
optsz = struct.unpack("<H", d[coff+16:coff+18])[0]
sectab = coff + 20 + optsz
for i in range(nsec):
    off = sectab + i*40
    name = d[off:off+8].rstrip(b"\0")
    rawsize, rawptr = struct.unpack("<II", d[off+16:off+24])
    if name == b".sbat" and rawsize > 0 and d[rawptr:rawptr+rawsize].strip(b"\0"):
        sys.exit(0)
sys.exit(1)
PYEOF
}

# sign_with_sbat IN OUT: sign_pe, with the .sbat section embedded first when
# there is a csv. Shim refuses an image that has no .sbat, whoever signed it,
# so a module signed without one loads with Secure Boot off and is rejected
# under shim. The modules ride on LamBoot's entry: they're built, versioned and
# revoked with it.
sign_with_sbat() {
    local src="$1" out="$2"
    if [ ! -f "$SBAT_CSV" ]; then
        sign_pe "$src" "$out"
        return
    fi
    local work padded size
    work=$(mktemp --suffix=.efi)
    padded=$(mktemp)
    cp "$src" "$work"
    cp "$SBAT_CSV" "$padded"
    size=$(stat -c %s "$SBAT_CSV" 2>/dev/null || stat -f %z "$SBAT_CSV")
    truncate -s $(( (size + 511) / 512 * 512 )) "$padded"
    "$objcopy_bin" --add-section .sbat="$padded" \
            --set-section-flags .sbat=contents,alloc,load,readonly,data \
            "$work"
    rm -f "$padded"
    sign_pe "$work" "$out"
    rm -f "$work"
    if ! assert_sbat_section "$out"; then
        echo "ERROR: .sbat section missing or empty in $out" >&2
        exit 1
    fi
}

SIGNED_BOOTLOADERS=()
for arch in x86_64 aarch64; do
    BINARY="${ARCH_BINARIES[$arch]}"
    DIST_OUTPUT="${DIST_DIR}/${ARCH_DIST_NAMES[$arch]}"

    if [ ! -f "$BINARY" ]; then
        # An arch-specific binary may be absent on dev hosts that only
        # built one target. Warn and skip rather than abort — the
        # release pipeline runs both builds and will surface a missing
        # target as a build error before reaching sign.
        echo "WARNING: $arch bootloader not built at $BINARY — skipping." >&2
        continue
    fi

    # Stage binary and add SBAT section
    WORK_BINARY="$BINARY"
    if [ -f "$SBAT_CSV" ]; then
        WORK_BINARY="${BINARY%.efi}-sbat.efi"
        cp "$BINARY" "$WORK_BINARY"

        SBAT_SIZE=$(stat -c %s "$SBAT_CSV" 2>/dev/null || stat -f %z "$SBAT_CSV")
        PADDED_SIZE=$(( (SBAT_SIZE + 511) / 512 * 512 ))
        SBAT_PADDED=$(mktemp)
        cp "$SBAT_CSV" "$SBAT_PADDED"
        truncate -s "$PADDED_SIZE" "$SBAT_PADDED"

        "$objcopy_bin" --add-section .sbat="$SBAT_PADDED" \
                --set-section-flags .sbat=contents,alloc,load,readonly,data \
                "$WORK_BINARY"
        rm "$SBAT_PADDED"
        echo "[$arch] Added .sbat section ($PADDED_SIZE bytes, via $objcopy_bin)"
    fi

    # Sign — output to BOTH target/ and dist/ for release packaging
    TARGET_OUTPUT="${BINARY%.efi}-signed.efi"

    sign_pe "$WORK_BINARY" "$TARGET_OUTPUT"
    cp "$TARGET_OUTPUT" "$DIST_OUTPUT"
    echo "[$arch] Signed: $DIST_OUTPUT"

    if [ "$WORK_BINARY" != "$BINARY" ]; then
        rm "$WORK_BINARY"
    fi

    for cert in "$DB_CERT" $LEGACY_DB_CERT; do
        if ! sbverify --cert "$cert" "$DIST_OUTPUT" >/dev/null 2>&1; then
            echo "ERROR: sbverify against $cert failed on $DIST_OUTPUT" >&2
            exit 1
        fi
    done
    echo "[$arch]   sbverify OK ($DB_CERT${LEGACY_DB_CERT:+, $LEGACY_DB_CERT})"

    # Assert the .sbat section is actually present + non-empty. sbverify only
    # checks the Authenticode signature, not section presence — a future tool
    # that strips .sbat post-sign (the v0.11.8 failure mode) would still pass
    # sbverify while shipping an un-revocable binary. We parse the PE section
    # table directly rather than via `objdump -h`, which misreads aarch64 PE
    # (it reports a phantom .sbat with no extractable contents).
    if [ -f "$SBAT_CSV" ]; then
        if ! assert_sbat_section "$DIST_OUTPUT"; then
            echo "ERROR: .sbat section missing or empty in $DIST_OUTPUT" >&2
            echo "       (expected because $SBAT_CSV exists; the embed step must have failed)" >&2
            exit 1
        fi
        echo "[$arch]   .sbat section present"
    fi
    SIGNED_BOOTLOADERS+=("$DIST_OUTPUT")
done

if [ ${#SIGNED_BOOTLOADERS[@]} -eq 0 ]; then
    echo "ERROR: no bootloader binaries were signed (no target built)." >&2
    exit 1
fi

# Sign diagnostic modules
SIGNED_COUNT=0
# modules/ holds the x86_64 builds and modules-aa64/ the aarch64 ones.
for MODULE_DIR in "${DIST_DIR}/modules" "${DIST_DIR}/modules-aa64"; do
    [ -d "$MODULE_DIR" ] || continue
    for mod_file in "$MODULE_DIR"/*.efi; do
        [ -f "$mod_file" ] || continue
        case "$mod_file" in *-signed.efi) continue;; esac

        signed_file="${mod_file%.efi}-signed.efi"
        sign_with_sbat "$mod_file" "$signed_file"
        echo "  Signed module: $(basename "$MODULE_DIR")/$(basename "$mod_file")"
        SIGNED_COUNT=$((SIGNED_COUNT + 1))
    done
done

# Sign filesystem drivers
DRIVER_DIR="${DIST_DIR}/drivers"
if [ -d "$DRIVER_DIR" ]; then
    for drv_file in "$DRIVER_DIR"/*.efi; do
        [ -f "$drv_file" ] || continue
        case "$drv_file" in *-signed.efi) continue;; esac

        signed_file="${drv_file%.efi}-signed.efi"
        # No SBAT here: these are other projects' drivers, kept for local
        # testing and never shipped, and LamBoot's entry isn't theirs to carry.
        sign_pe "$drv_file" "$signed_file"
        echo "  Signed driver: $(basename "$drv_file")"
        SIGNED_COUNT=$((SIGNED_COUNT + 1))
    done
fi

# Copy db.der into dist for MOK enrollment by the install script
if [ -f keys/db.der ]; then
    cp keys/db.der "$DIST_DIR/db.der"
    echo "  Published: $DIST_DIR/db.der (for MOK enrollment)"
fi

echo ""
echo "=== Signing Summary ==="
for b in "${SIGNED_BOOTLOADERS[@]}"; do
    sz=$(stat -c %s "$b" 2>/dev/null || stat -f %z "$b")
    echo "  Bootloader: $b ($sz bytes)"
done
echo "  Modules/drivers signed: $SIGNED_COUNT"
for cert in "$DB_CERT" $LEGACY_DB_CERT; do
    echo "  Signed with: $cert ($(openssl x509 -in "$cert" -noout -subject | sed 's/^subject=//'))"
done
echo ""
echo "For installation on an SB-enabled target:"
echo "  lamboot-install --signed"
