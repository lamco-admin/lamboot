#!/usr/bin/env bats
#
# Dual contract for lamboot-pcrlock, the systemd-pcrlock component generator.
#
# flexibility: it describes LamBoot's loader, kernels, entries and command
#   lines under a root, follows the hook's add and remove, and refreshes a
#   policy that exists.
# security: it never touches a file it doesn't own, never creates a policy,
#   writes nothing on a dry run, and skips cleanly without systemd-pcrlock.

load helper

PCRLOCK_TOOL="${BATS_TEST_DIRNAME}/../../lamboot-pcrlock"
KERNEL_HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"

setup() {
    setup_mock_path
    ROOT="${BATS_TEST_TMPDIR}/root"
    ESP="${ROOT}/boot/efi"
    VARLIB="${ROOT}/var/lib"
    LOCK="${VARLIB}/pcrlock.d"
    mkdir -p "${ESP}/EFI/LamBoot" "${ESP}/loader/entries" "${ROOT}/boot" "${VARLIB}/systemd"
    printf 'lamboot-image-v1' > "${ESP}/EFI/LamBoot/lambootx64.efi"
    printf 'kernel-a' > "${ROOT}/boot/vmlinuz-a"
    printf 'kernel-b' > "${ROOT}/boot/vmlinuz-b"
    write_entry a "linux      /boot/vmlinuz-a" "options    root=/dev/vda1 rw quiet"
    write_entry b "linux      /boot/vmlinuz-b" "options    root=/dev/vda1 rw \$tuned  debug"

    # A stand-in for systemd-pcrlock: the digest field is the sha256 of the
    # input, which is all the tests need to tell variants apart.
    MOCK_LOG="${BATS_TEST_TMPDIR}/pcrlock.log"
    export MOCK_LOG
    cat > "${MOCK_BIN}/systemd-pcrlock" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$MOCK_LOG"
cmd="" out="" pcr="" input=""
for a in "$@"; do
    case "$a" in
        --version) echo "systemd 262 (262.2)"; exit 0 ;;
        --pcrlock=*) out="${a#--pcrlock=}" ;;
        --pcr=*) pcr="${a#--pcr=}" ;;
        lock-pe|lock-raw|make-policy) cmd="$a" ;;
        log) cat "${MOCK_EVENTS:-/dev/null}"; exit 0 ;;
        --help) echo "  --strict=BOOL"; exit 0 ;;
        --*) ;;
        *) input="$a" ;;
    esac
done
case "$cmd" in
    lock-pe|lock-raw)
        [ -n "${MOCK_FAIL_LOCK:-}" ] && { echo "boom" >&2; exit 1; }
        printf '{"records":[{"pcr":%s,"digests":[{"hashAlg":"sha256","digest":"%s"},{"hashAlg":"sha512","digest":"%s"}]}]}\n' \
            "$pcr" "$(sha256sum < "$input" | cut -d' ' -f1)" "$(sha512sum < "$input" | cut -d' ' -f1)" > "$out" ;;
    make-policy)
        [ -n "${MOCK_FAIL_POLICY:-}" ] && { echo "policy boom" >&2; exit 1; }
        exit 0 ;;
esac
EOF
    chmod +x "${MOCK_BIN}/systemd-pcrlock"
    export LAMBOOT_PCRLOCK_VARLIB="$VARLIB"
    export LAMBOOT_PCRLOCK_LIBDIRS="${BATS_TEST_TMPDIR}/nolibdir"
    export TMPDIR="${BATS_TEST_TMPDIR}"
    export LAMBOOT_PCRLOCK_TPM="${BATS_TEST_TMPDIR}/tpm0"
    : > "$LAMBOOT_PCRLOCK_TPM"
}

write_entry() {
    local id="$1" linux="$2" options="$3"
    printf 'title      Test %s\nversion    1\nsort-key   t\n%s\ninitrd     /boot/initrd-%s\n%s\n' \
        "$id" "$linux" "$id" "$options" > "${ESP}/loader/entries/t-${id}.conf"
}

pcrlock() { "$PCRLOCK_TOOL" --root "$ROOT" "$@"; }

@test "flex: generate describes the loader, both kernels, both entries and both command lines" {
    run pcrlock generate --quiet
    [ "$status" -eq 0 ]
    for f in 610-lamboot-loader.pcrlock.d/current.pcrlock \
             620-lamboot-kernel.pcrlock.d/t-a.pcrlock 620-lamboot-kernel.pcrlock.d/t-b.pcrlock \
             660-lamboot-entry.pcrlock.d/t-a.pcrlock 660-lamboot-entry.pcrlock.d/t-b.pcrlock \
             670-lamboot-cmdline.pcrlock.d/t-a.pcrlock 670-lamboot-cmdline.pcrlock.d/t-b.pcrlock; do
        [ -f "${LOCK}/${f}" ]
    done
}

@test "flex: the entry variant locks the entry file's bytes into PCR 5" {
    pcrlock generate --quiet
    grep -q '"pcr":5' "${LOCK}/660-lamboot-entry.pcrlock.d/t-a.pcrlock"
    grep -q "$(sha256sum < "${ESP}/loader/entries/t-a.conf" | cut -d' ' -f1)" "${LOCK}/660-lamboot-entry.pcrlock.d/t-a.pcrlock"
}

@test "flex: the command line is locked as LamBoot measures it, UTF-16LE with the \$ tokens dropped" {
    pcrlock generate --quiet
    grep -q '"pcr":12' "${LOCK}/670-lamboot-cmdline.pcrlock.d/t-b.pcrlock"
    want=$(printf '%s\0' 'root=/dev/vda1 rw debug' | iconv -f UTF-8 -t UTF-16LE | sha256sum | cut -d' ' -f1)
    grep -q "$want" "${LOCK}/670-lamboot-cmdline.pcrlock.d/t-b.pcrlock"
}

@test "flex: policy.toml and the module manifest get components when they exist" {
    mkdir -p "${ESP}/EFI/LamBoot/modules"
    printf 'x=1\n' > "${ESP}/EFI/LamBoot/policy.toml"
    printf 'y=2\n' > "${ESP}/EFI/LamBoot/modules/manifest.toml"
    pcrlock generate --quiet
    [ -f "${LOCK}/650-lamboot-policy.pcrlock.d/current.pcrlock" ]
    [ -f "${LOCK}/655-lamboot-manifest.pcrlock.d/current.pcrlock" ]
}

@test "flex: loader.conf gets a component in PCR 5" {
    printf 'default t-a*\n' > "${ESP}/loader/loader.conf"
    pcrlock generate --quiet
    grep -q "$(sha256sum < "${ESP}/loader/loader.conf" | cut -d' ' -f1)" "${LOCK}/645-lamboot-loader-conf.pcrlock.d/current.pcrlock"
    [ ! -e "${LOCK}/645-lamboot-loader-conf.pcrlock.d/before-0.18.pcrlock" ]
}

@test "flex: a UKI and a uki entry are described, with empty variants where nothing is measured" {
    mkdir -p "${ESP}/EFI/Linux"
    printf 'uki-image' > "${ESP}/EFI/Linux/u+3.efi"
    printf 'title U\nuki /EFI/Linux/u+3.efi\nprofile 1\n' > "${ESP}/loader/entries/t-u.conf"
    export LAMBOOT_PCRLOCK_MAX_VARIANTS=4096
    pcrlock generate --quiet
    grep -q "$(sha256sum < "${ESP}/EFI/Linux/u+3.efi" | cut -d' ' -f1)" "${LOCK}/620-lamboot-kernel.pcrlock.d/uki-u.pcrlock"
    grep -q "$(printf '@1\0' | iconv -f UTF-8 -t UTF-16LE | sha256sum | cut -d' ' -f1)" "${LOCK}/670-lamboot-cmdline.pcrlock.d/t-u.pcrlock"
    [ "$(cat "${LOCK}/660-lamboot-entry.pcrlock.d/none.pcrlock")" = '{"records":[]}' ]
    [ "$(cat "${LOCK}/670-lamboot-cmdline.pcrlock.d/none.pcrlock")" = '{"records":[]}' ]
}

@test "flex: right after an update from 0.17 the running entry keeps the old command-line form" {
    local vars="${BATS_TEST_TMPDIR}/efivars" id=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
    mkdir -p "$vars"
    { printf '\6\0\0\0'; printf 'LamBoot 0.17.1\0' | iconv -f UTF-8 -t UTF-16LE; } > "${vars}/LoaderInfo-${id}"
    { printf '\6\0\0\0'; printf 't-a.conf\0' | iconv -f UTF-8 -t UTF-16LE; } > "${vars}/LoaderEntrySelected-${id}"
    export LAMBOOT_PCRLOCK_EFIVARS="$vars"
    mkdir -p "${ESP}/boot" && cp "${ROOT}/boot/vmlinuz-a" "${ROOT}/boot/vmlinuz-b" "${ESP}/boot/"
    run "$PCRLOCK_TOOL" --esp "$ESP" --quiet --no-policy generate
    [ "$status" -ne 1 ]
    local old
    old=$(printf '%s' 'root=/dev/vda1 rw quiet' | iconv -f UTF-8 -t UTF-16LE | sha256sum | cut -d' ' -f1)
    grep -q "$old" "${LOCK}/670-lamboot-cmdline.pcrlock.d/t-a-before-0.18.pcrlock"
    [ ! -e "${LOCK}/670-lamboot-cmdline.pcrlock.d/t-b-before-0.18.pcrlock" ]
}

@test "flex: firmware variables are read without seeking, which newer kernels refuse" {
    ! grep -nE '(tail|dd)[^|]*"\$var"' "$PCRLOCK_TOOL"
}

@test "flex: under Secure Boot a kernel is described as measured twice" {
    LAMBOOT_PCRLOCK_SECURE_BOOT=1 pcrlock generate --quiet
    d=$(sha256sum < "${ROOT}/boot/vmlinuz-a" | cut -d' ' -f1)
    [ "$(grep -o "$d" "${LOCK}/620-lamboot-kernel.pcrlock.d/t-a.pcrlock" | wc -l)" -eq 2 ]
}

@test "sec: with measured boot off nothing is described" {
    pcrlock generate --quiet
    printf '[security]\nmeasured_boot = false\n' > "${ESP}/EFI/LamBoot/policy.toml"
    run pcrlock generate
    [[ "$output" == *"measured_boot = false"* ]]
    [ ! -e "${LOCK}/660-lamboot-entry.pcrlock.d/t-a.pcrlock" ]
}

@test "flex: boot-counting suffixes don't change an entry's id" {
    mv "${ESP}/loader/entries/t-a.conf" "${ESP}/loader/entries/t-a+2-1.conf"
    pcrlock generate --quiet
    [ -f "${LOCK}/660-lamboot-entry.pcrlock.d/t-a.pcrlock" ]
}

@test "flex: add makes room for the entry it names, within what a policy holds" {
    printf 'k' > "${ROOT}/boot/vmlinuz-c"
    write_entry c "linux      /boot/vmlinuz-c" "options    root=/dev/vda1"
    for id in a b c; do
        LAMBOOT_PCRLOCK_MAX_VARIANTS=8 pcrlock add "t-$id" --quiet
        [ -f "${LOCK}/660-lamboot-entry.pcrlock.d/t-${id}.pcrlock" ]
        [ "$(ls "${LOCK}/660-lamboot-entry.pcrlock.d" | wc -l)" -eq 2 ]
    done
}

@test "flex: remove --now drops the entry's variants and keeps the others" {
    pcrlock generate --quiet
    rm "${ESP}/loader/entries/t-a.conf"
    pcrlock remove t-a --now --quiet
    [ ! -e "${LOCK}/620-lamboot-kernel.pcrlock.d/t-a.pcrlock" ]
    [ ! -e "${LOCK}/660-lamboot-entry.pcrlock.d/t-a.pcrlock" ]
    [ ! -e "${LOCK}/670-lamboot-cmdline.pcrlock.d/t-a.pcrlock" ]
    [ -f "${LOCK}/660-lamboot-entry.pcrlock.d/t-b.pcrlock" ]
}

@test "flex: remove without --now keeps a possibly running entry's variants for this boot" {
    pcrlock generate --quiet
    rm "${ESP}/loader/entries/t-a.conf"
    pcrlock remove t-a --quiet
    [ -f "${LOCK}/660-lamboot-entry.pcrlock.d/t-a.pcrlock" ]
    pcrlock generate --quiet
    [ -f "${LOCK}/660-lamboot-entry.pcrlock.d/t-a.pcrlock" ]
}

@test "flex: the running entry is known by the identifier with .conf" {
    pcrlock generate --quiet
    mkdir -p "${BATS_TEST_TMPDIR}/efivars"
    { printf '\006\000\000\000'; printf 't-a.conf' | iconv -f UTF-8 -t UTF-16LE; printf '\000\000'; } \
        > "${BATS_TEST_TMPDIR}/efivars/LoaderEntrySelected-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"
    run bash -c 'eval "$(sed -n "/^entry_id()/,/^}/p;/^entry_files()/,/^}/p;/^running_entry_id()/,/^}/p" "$1")"
        OPT_ROOT="" ESP="$2" LAMBOOT_PCRLOCK_EFIVARS="$3" running_entry_id' \
        _ "$PCRLOCK_TOOL" "$ESP" "${BATS_TEST_TMPDIR}/efivars"
    [ "$output" = t-a ]
}

@test "flex: a retirement from an earlier boot expires at the next run" {
    pcrlock generate --quiet
    rm "${ESP}/loader/entries/t-a.conf"
    pcrlock remove t-a --quiet
    printf 't-a 00000000-0000-0000-0000-000000000000\n' > "${LOCK}/lamboot-pcrlock.retired"
    pcrlock generate --quiet
    [ ! -e "${LOCK}/660-lamboot-entry.pcrlock.d/t-a.pcrlock" ]
}

# The tool on the running system: What this boot measured is in $MOCK_EVENTS.
live_setup() {
    export LAMBOOT_PCRLOCK_VARLIB="${BATS_TEST_TMPDIR}/hostvar" MOCK_EVENTS="${BATS_TEST_TMPDIR}/events"
    export LAMBOOT_PCRLOCK_EFIVARS="${BATS_TEST_TMPDIR}/noefivars" LAMBOOT_PCRLOCK_MAX_VARIANTS=4096
    LIVE="${LAMBOOT_PCRLOCK_VARLIB}/pcrlock.d"
    mkdir -p "${LAMBOOT_PCRLOCK_VARLIB}/systemd" "${ESP}/boot"
    cp "${ROOT}"/boot/vmlinuz-* "${ESP}/boot/"
    printf 'x = 1\n' > "${ESP}/EFI/LamBoot/policy.toml"
}
live() { "$PCRLOCK_TOOL" --esp "$ESP" "$@"; }
measured() { for f in "$@"; do printf '{"sha256":"%s"}\n' "$(sha256sum < "$f" | cut -d' ' -f1)"; done; }

@test "flex: what this boot measured stays described beside its successor, until the next start" {
    live_setup
    live generate --quiet
    measured "${ESP}/EFI/LamBoot/lambootx64.efi" "${ESP}/EFI/LamBoot/policy.toml" "${ESP}/loader/entries/t-a.conf" "${ESP}/boot/vmlinuz-a" > "$MOCK_EVENTS"
    # Twice: The version in between was never started.
    for v in 2 3; do
        printf 'lamboot-image-v%s' "$v" > "${ESP}/EFI/LamBoot/lambootx64.efi"
        printf 'x = %s\n' "$v" > "${ESP}/EFI/LamBoot/policy.toml"
        printf '# %s\n' "$v" >> "${ESP}/loader/entries/t-a.conf"
        printf '# %s\n' "$v" >> "${ESP}/loader/entries/t-b.conf"
        live generate --quiet
    done
    [ "$(digests "${LIVE}/610-lamboot-loader.pcrlock.d/current.booted.pcrlock")" = "$(printf 'lamboot-image-v1' | sha256sum | cut -d' ' -f1)" ]
    [ "$(digests "${LIVE}/650-lamboot-policy.pcrlock.d/current.booted.pcrlock")" = "$(printf 'x = 1\n' | sha256sum | cut -d' ' -f1)" ]
    [ -f "${LIVE}/660-lamboot-entry.pcrlock.d/t-a.booted.pcrlock" ]
    # This boot didn't measure entry b.
    [ ! -e "${LIVE}/660-lamboot-entry.pcrlock.d/t-b.booted.pcrlock" ]
    # After the next start the log has the new ones.
    measured "${ESP}/EFI/LamBoot/lambootx64.efi" "${ESP}/EFI/LamBoot/policy.toml" "${ESP}/loader/entries/t-a.conf" > "$MOCK_EVENTS"
    live generate --quiet
    [ -z "$(find "$LIVE" -name '*.booted.pcrlock')" ]
    [ -f "${LIVE}/650-lamboot-policy.pcrlock.d/current.pcrlock" ]
}

@test "flex: a kept variant takes its share of what a policy holds" {
    live_setup
    export LAMBOOT_PCRLOCK_MAX_VARIANTS=8
    live generate --quiet
    [ "$(ls "${LIVE}/660-lamboot-entry.pcrlock.d" | wc -l)" -eq 2 ]
    measured "${ESP}/EFI/LamBoot/policy.toml" > "$MOCK_EVENTS"
    printf 'x = 2\n' > "${ESP}/EFI/LamBoot/policy.toml"
    live generate --quiet
    [ "$(ls "${LIVE}/650-lamboot-policy.pcrlock.d" | wc -l)" -eq 2 ]
    [ "$(ls "${LIVE}/660-lamboot-entry.pcrlock.d" | wc -l)" -eq 1 ]
}

@test "flex: the policy.toml component of an older LamBoot becomes this boot's variant" {
    live_setup
    live generate --quiet
    mv "${LIVE}/650-lamboot-policy.pcrlock.d/current.pcrlock" "${LIVE}/650-lamboot-policy.pcrlock"
    rmdir "${LIVE}/650-lamboot-policy.pcrlock.d"
    perl -pi -e 's{650-lamboot-policy\.pcrlock\.d/current\.pcrlock}{650-lamboot-policy.pcrlock}' "${LIVE}/lamboot-pcrlock.manifest"
    measured "${ESP}/EFI/LamBoot/policy.toml" > "$MOCK_EVENTS"
    printf 'x = 2\n' > "${ESP}/EFI/LamBoot/policy.toml"
    live generate --quiet
    [ "$(ls "${LIVE}/650-lamboot-policy.pcrlock.d" | xargs)" = "current.booted.pcrlock current.pcrlock" ]
    [ ! -e "${LIVE}/650-lamboot-policy.pcrlock" ]
}

@test "sec: a PCR that falls out of the policy is reported, and asked for again" {
    live_setup
    json="${LAMBOOT_PCRLOCK_VARLIB}/systemd/pcrlock.json"
    printf '{"pcrValues":[{"pcr":4},{"pcr":5}]}' > "$json"
    # As systemd before --strict: It leaves PCR 5 out and succeeds.
    perl -pi -e 's{^        exit 0 ;;$}{        [ -z "\$MOCK_KEEPS" ] || printf "%s" "\$MOCK_KEEPS" > "\${LAMBOOT_PCRLOCK_VARLIB}/systemd/pcrlock.json"; exit 0 ;;}' "${MOCK_BIN}/systemd-pcrlock"
    MOCK_KEEPS='{"pcrValues":[{"pcr":4}]}' run live generate
    [[ "$output" == *"no longer covers PCR 5"* ]]
    : > "$MOCK_LOG"
    MOCK_KEEPS='{"pcrValues":[{"pcr":4},{"pcr":5}]}' run live generate
    grep -q 'make-policy --pcr=4 --pcr=5' "$MOCK_LOG"
    [[ "$output" == *"refreshed the pcrlock policy (PCRs: 4 5)"* ]]
    [ ! -e "${LIVE}/lamboot-pcrlock.wanted" ]
}

@test "flex: only as many entries as the variant cap allows are described, and the others are named" {
    for i in c d e; do printf 'kernel-%s' "$i" > "${ROOT}/boot/vmlinuz-$i"; write_entry "$i" "linux      /boot/vmlinuz-$i" "options    root=/dev/vda1 $i=1"; done
    run pcrlock generate
    [ "$status" -eq 0 ]
    [[ "$output" == *"left out"* ]]
    n=$(ls "${LOCK}/660-lamboot-entry.pcrlock.d" | wc -l)
    [ "$n" -eq 2 ]
}

@test "flex: an entry past the cap is a warning with a policy, and a plain line without one" {
    for i in c d e; do printf 'kernel-%s' "$i" > "${ROOT}/boot/vmlinuz-$i"; write_entry "$i" "linux      /boot/vmlinuz-$i" "options    root=/dev/vda1 $i=1"; done
    run pcrlock generate
    [[ "$output" == *"left out"* ]]
    [[ "$output" != *WARNING*"left out"* ]]
    # As the installer and the kernel hook call it.
    run pcrlock generate --quiet
    [[ "$output" != *"left out"* ]]
    mkdir -p "${VARLIB}/systemd"
    printf '{"pcrValues":[{"pcr":4}]}' > "${VARLIB}/systemd/pcrlock.json"
    run pcrlock generate --quiet
    [[ "$output" == *"WARNING: entry "*"left out"* ]]
}

@test "flex: without a TPM the entries past the cap aren't warned about" {
    rm "$LAMBOOT_PCRLOCK_TPM"
    for i in c d e; do printf 'kernel-%s' "$i" > "${ROOT}/boot/vmlinuz-$i"; write_entry "$i" "linux      /boot/vmlinuz-$i" "options    root=/dev/vda1 $i=1"; done
    run pcrlock generate
    [ "$status" -eq 0 ]
    [[ "$output" != *"left out"* ]]
    [ "$(ls "${LOCK}/660-lamboot-entry.pcrlock.d" | wc -l)" -eq 2 ]
}

@test "flex: the cap is lifted on systemd 263 and later" {
    sed -i 's/systemd 262 (262\.2)/systemd 263 (263.0)/g' "${MOCK_BIN}/systemd-pcrlock" 2>/dev/null \
        || perl -pi -e 's/systemd 262 \(262.2\)/systemd 263 (263.0)/' "${MOCK_BIN}/systemd-pcrlock"
    run pcrlock generate
    [[ "$output" != *"left out"* ]]
    [ -f "${LOCK}/660-lamboot-entry.pcrlock.d/t-b.pcrlock" ]
}

@test "flex: --root puts every file under the root" {
    unset LAMBOOT_PCRLOCK_VARLIB
    run pcrlock generate --quiet
    [ "$status" -eq 0 ]
    [ -f "${ROOT}/var/lib/pcrlock.d/660-lamboot-entry.pcrlock.d/t-a.pcrlock" ]
    [ -f "${ROOT}/var/lib/pcrlock.d/lamboot-pcrlock.manifest" ]
}

@test "flex: status names what's described and whether the policy covers 4, 5 and 12" {
    pcrlock generate --quiet
    printf '{"pcrValues":[{"pcr":4},{"pcr":5},{"pcr":12}]}' > "${VARLIB}/systemd/pcrlock.json"
    run pcrlock status --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"covers_4_5_12":true'* ]]
    printf '{"pcrValues":[{"pcr":4}]}' > "${VARLIB}/systemd/pcrlock.json"
    run pcrlock status
    [[ "$output" == *"does NOT cover all of PCRs 4, 5 and 12"* ]]
}

@test "sec: --dry-run writes nothing" {
    run pcrlock generate --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would write"* ]]
    [ ! -e "${LOCK}" ]
}

@test "sec: without systemd-pcrlock it skips with a clear message and exit 7" {
    rm "${MOCK_BIN}/systemd-pcrlock"
    run env PATH="${MOCK_BIN}:/usr/bin:/bin" "$PCRLOCK_TOOL" --root "$ROOT" generate
    [ "$status" -eq 7 ]
    [[ "$output" == *"skipped: systemd-pcrlock isn't installed"* ]]
    [ ! -e "${LOCK}" ]
}

@test "sec: a file it doesn't own is never touched, by generate, remove or clean" {
    pcrlock generate --quiet
    printf 'foreign' > "${LOCK}/700-foreign.pcrlock"
    printf 'foreign' > "${LOCK}/620-lamboot-kernel.pcrlock.d/foreign.pcrlock"
    mkdir -p "${LOCK}/650-vendor.pcrlock.d"
    printf 'foreign' > "${LOCK}/650-vendor.pcrlock.d/x.pcrlock"
    rm "${ESP}/loader/entries/t-a.conf"
    pcrlock generate --quiet
    pcrlock remove t-b --now --quiet
    pcrlock clean --quiet
    [ "$(cat "${LOCK}/700-foreign.pcrlock")" = foreign ]
    [ "$(cat "${LOCK}/620-lamboot-kernel.pcrlock.d/foreign.pcrlock")" = foreign ]
    [ "$(cat "${LOCK}/650-vendor.pcrlock.d/x.pcrlock")" = foreign ]
    [ ! -e "${LOCK}/660-lamboot-entry.pcrlock.d" ]
}

@test "sec: a failing systemd-pcrlock leaves a partial result and exit 2, not a crash" {
    MOCK_FAIL_LOCK=1 run pcrlock generate
    [ "$status" -eq 2 ]
    [[ "$output" == *"WARNING"* ]]
}

@test "sec: make-policy with no policy creates none and runs nothing" {
    unset LAMBOOT_PCRLOCK_VARLIB
    export LAMBOOT_PCRLOCK_VARLIB="${BATS_TEST_TMPDIR}/hostvar"
    mkdir -p "$LAMBOOT_PCRLOCK_VARLIB"
    run "$PCRLOCK_TOOL" --esp "$ESP" make-policy
    [ "$status" -eq 3 ]
    ! grep -q make-policy "$MOCK_LOG" 2>/dev/null
    [ ! -e "${LAMBOOT_PCRLOCK_VARLIB}/systemd/pcrlock.json" ]
}

@test "sec: generate and add run make-policy only when a policy exists" {
    unset LAMBOOT_PCRLOCK_VARLIB
    export LAMBOOT_PCRLOCK_VARLIB="${BATS_TEST_TMPDIR}/hostvar"
    mkdir -p "${LAMBOOT_PCRLOCK_VARLIB}/systemd"
    "$PCRLOCK_TOOL" --esp "$ESP" generate --quiet
    ! grep -q make-policy "$MOCK_LOG"
    printf '{"pcrValues":[{"pcr":4},{"pcr":5},{"pcr":12}]}' > "${LAMBOOT_PCRLOCK_VARLIB}/systemd/pcrlock.json"
    "$PCRLOCK_TOOL" --esp "$ESP" add t-a --quiet
    grep -q 'make-policy --pcr=4 --pcr=5 --pcr=12 --strict=true' "$MOCK_LOG"
}

@test "sec: --no-policy skips the refresh even when a policy exists" {
    unset LAMBOOT_PCRLOCK_VARLIB
    export LAMBOOT_PCRLOCK_VARLIB="${BATS_TEST_TMPDIR}/hostvar"
    mkdir -p "${LAMBOOT_PCRLOCK_VARLIB}/systemd"
    printf '{"pcrValues":[{"pcr":4}]}' > "${LAMBOOT_PCRLOCK_VARLIB}/systemd/pcrlock.json"
    "$PCRLOCK_TOOL" --esp "$ESP" generate --quiet --no-policy
    ! grep -q make-policy "$MOCK_LOG"
}

@test "sec: a failing make-policy warns, exits 2 and doesn't undo the components" {
    unset LAMBOOT_PCRLOCK_VARLIB
    export LAMBOOT_PCRLOCK_VARLIB="${BATS_TEST_TMPDIR}/hostvar"
    mkdir -p "${LAMBOOT_PCRLOCK_VARLIB}/systemd" "${ESP}/boot"
    cp "${ROOT}"/boot/vmlinuz-* "${ESP}/boot/"
    printf '{"pcrValues":[{"pcr":4}]}' > "${LAMBOOT_PCRLOCK_VARLIB}/systemd/pcrlock.json"
    MOCK_FAIL_POLICY=1 run "$PCRLOCK_TOOL" --esp "$ESP" generate
    [ "$status" -eq 2 ]
    [[ "$output" == *"the previous policy stays in place"* ]]
    [ -f "${LAMBOOT_PCRLOCK_VARLIB}/pcrlock.d/660-lamboot-entry.pcrlock.d/t-a.pcrlock" ]
}

@test "flex: the kernel hook asks lamboot-pcrlock to follow each add and remove" {
    source "$KERNEL_HOOK"
    printf '#!/bin/sh\necho "$*" >> "%s/hook.log"\n' "$BATS_TEST_TMPDIR" > "${BATS_TEST_TMPDIR}/fake-pcrlock"
    chmod +x "${BATS_TEST_TMPDIR}/fake-pcrlock"
    LAMBOOT_PCRLOCK_TOOL="${BATS_TEST_TMPDIR}/fake-pcrlock"
    ESP=/esp
    refresh_pcrlock add arch-1.2
    refresh_pcrlock remove arch-1.2
    grep -q -- '--quiet --esp /esp add arch-1.2' "${BATS_TEST_TMPDIR}/hook.log"
    grep -q -- '--quiet --esp /esp remove arch-1.2' "${BATS_TEST_TMPDIR}/hook.log"
}

@test "sec: a failing lamboot-pcrlock only warns inside the kernel hook" {
    source "$KERNEL_HOOK"
    printf '#!/bin/sh\nexit 2\n' > "${BATS_TEST_TMPDIR}/fake-pcrlock"
    chmod +x "${BATS_TEST_TMPDIR}/fake-pcrlock"
    LAMBOOT_PCRLOCK_TOOL="${BATS_TEST_TMPDIR}/fake-pcrlock"
    ESP=/esp
    run refresh_pcrlock add arch-1.2
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING"* ]]
}

@test "flex: the installer installs the generator, runs generate, and --remove takes both back" {
    load_installer
    set +u
    OPT_DRY_RUN=0
    OPT_ROOT="$ROOT"
    mkdir -p "${BATS_TEST_TMPDIR}/dist"
    printf '#!/bin/sh\necho "$*" >> "%s/installer.log"\n' "$BATS_TEST_TMPDIR" > "${BATS_TEST_TMPDIR}/dist/lamboot-pcrlock"
    SRC_DIR="${BATS_TEST_TMPDIR}/dist"
    lbq install_pcrlock_tool
    [ -x "${ROOT}/usr/local/bin/lamboot-pcrlock" ]
    ESP="${ROOT}/boot/efi"
    lbq generate_pcrlock_components
    grep -q -- "--root ${ROOT} --esp ${ROOT}/boot/efi generate" "${BATS_TEST_TMPDIR}/installer.log"
    # An existing policy has to follow the LamBoot just installed.
    ! grep -q -- "--no-policy" "${BATS_TEST_TMPDIR}/installer.log"
    lbq remove_pcrlock_components
    grep -q -- "clean" "${BATS_TEST_TMPDIR}/installer.log"
    [ ! -e "${ROOT}/usr/local/bin/lamboot-pcrlock" ]
}

@test "sec: the installer's generate step never fails the install when the generator does" {
    load_installer
    set +u
    OPT_DRY_RUN=0
    OPT_ROOT="$ROOT"
    mkdir -p "${ROOT}/usr/local/bin"
    printf '#!/bin/sh\nexit 2\n' > "${ROOT}/usr/local/bin/lamboot-pcrlock"
    chmod +x "${ROOT}/usr/local/bin/lamboot-pcrlock"
    generate_pcrlock_components >/dev/null 2>&1
    [ "$?" -eq 0 ]
}

@test "flex: without systemd-pcrlock (exit 7) neither the installer nor the kernel hook warns" {
    printf '#!/bin/sh\nexit 7\n' > "${BATS_TEST_TMPDIR}/fake-pcrlock"
    chmod +x "${BATS_TEST_TMPDIR}/fake-pcrlock"
    (   source "$KERNEL_HOOK"
        LAMBOOT_PCRLOCK_TOOL="${BATS_TEST_TMPDIR}/fake-pcrlock" ESP=/esp
        refresh_pcrlock add arch-1.2 ) > "${BATS_TEST_TMPDIR}/hook.out" 2>&1
    [ ! -s "${BATS_TEST_TMPDIR}/hook.out" ]
    load_installer
    set +u
    OPT_DRY_RUN=0 OPT_ROOT="$ROOT"
    install -D "${BATS_TEST_TMPDIR}/fake-pcrlock" "${ROOT}/usr/local/bin/lamboot-pcrlock"
    generate_pcrlock_components > "${BATS_TEST_TMPDIR}/installer.out" 2>&1
    ! grep -q "WARNING" "${BATS_TEST_TMPDIR}/installer.out"
}

digest_of() { sha256sum < "$1" | cut -d' ' -f1; }
digests() { grep -o '"[0-9a-f]\{64\}"' "$1" | tr -d '"' | xargs; }

@test "flex: where shim starts LamBoot, shim comes first in PCR 4" {
    printf 'shim' > "${ESP}/EFI/LamBoot/shimx64.efi"
    pcrlock generate --quiet
    [ "$(digests "${LOCK}/610-lamboot-loader.pcrlock.d/current.pcrlock")" = \
      "$(digest_of "${ESP}/EFI/LamBoot/shimx64.efi") $(digest_of "${ESP}/EFI/LamBoot/lambootx64.efi")" ]
}

@test "flex: when room is short, the newest versions are described and the rescue entry isn't" {
    rm -f "${ESP}"/loader/entries/*
    for v in 7.9.1 7.10.0 0-rescue; do
        printf 'k-%s' "$v" > "${ROOT}/boot/vmlinuz-$v"
        # The rescue entry with the newest kernel's version, as Fedora writes it.
        printf 'title T\nversion %s\nlinux /boot/vmlinuz-%s\noptions root=x\n' "${v/0-rescue/7.10.0}" "$v" > "${ESP}/loader/entries/m-$v.conf"
    done
    touch -d '2020-01-01' "${ESP}/loader/entries/m-7.9.1.conf" "${ESP}/loader/entries/m-7.10.0.conf"
    LAMBOOT_PCRLOCK_MAX_VARIANTS=8 pcrlock generate --quiet
    [ "$(ls "${LOCK}/620-lamboot-kernel.pcrlock.d" | xargs)" = "m-7.10.0.pcrlock m-7.9.1.pcrlock" ]
}

@test "flex: once kernel-install is through, the entry somebody else wrote is described" {
    entries="${BATS_TEST_TMPDIR}/esp/loader/entries"
    mkdir -p "$entries"
    for name in machine-0-rescue machine-7.3.11; do
        printf 'title T\nversion 7.3.11\nlinux /x\noptions a\n' > "${entries}/${name}.conf"
    done
    . "$KERNEL_HOOK"
    locate_entries() { ESP="${BATS_TEST_TMPDIR}/esp" BLS_DIR="${BATS_TEST_TMPDIR}/esp/loader/entries"; }
    refresh_pcrlock() { echo "pcrlock $*"; }
    [ "$(do_settled 7.3.11)" = "pcrlock add machine-7.3.11" ]
    [ "$(do_settled 7.4.0)" = "pcrlock generate" ]
}

@test "flex: the kernel-install plugin's last step only refreshes the policy" {
    printf '#!/bin/sh\necho "$*"\n' > "${MOCK_BIN}/lamboot-kernel-hook"
    chmod +x "${MOCK_BIN}/lamboot-kernel-hook"
    for name in 90 zz; do cp "${BATS_TEST_DIRNAME}/../../../kernel-install/90-lamboot.install" "${BATS_TEST_TMPDIR}/${name}-lamboot.install"; done
    [ "$(sh "${BATS_TEST_TMPDIR}/90-lamboot.install" add 7.3.11 /e /image)" = "add 7.3.11 /image" ]
    [ "$(sh "${BATS_TEST_TMPDIR}/zz-lamboot.install" add 7.3.11 /e /image)" = "settled 7.3.11" ]
    [ -z "$(sh "${BATS_TEST_TMPDIR}/zz-lamboot.install" remove 7.3.11 /e)" ]
}
