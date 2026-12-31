#!/bin/bash
# build-ovmf-vars.sh: build the OVMF variable store LamBoot ships for Secure Boot VMs.
#
# The output starts from a distribution's Microsoft-enrolled OVMF VARS template,
# keeps that template's PK, and holds:
#
#   KEK  Microsoft Corporation KEK CA 2011 and Microsoft Corporation KEK 2K CA 2023,
#        next to whatever the template's KEK already held (Debian's own key on
#        Debian's template)
#   db   Microsoft Windows Production PCA 2011 and Windows UEFI CA 2023,
#        Microsoft Corporation UEFI CA 2011 and Microsoft UEFI CA 2023,
#        Microsoft Option ROM UEFI CA 2023, and LamBoot's signing certificate
#   dbx  Microsoft's current x64 revocation list, replacing the template's dbx
#
# Both generations of Microsoft CA are needed: shims and Windows boot managers
# signed before mid-2026 chain only to the 2011 CAs, and everything Microsoft
# has signed since chains only to the 2023 CAs. The template's dbx is replaced
# because Debian's trixie template carries a stand-in dbx (the hash of an
# empty file) that revokes nothing.
#
# Run with --help for options. Prerequisites: virt-firmware 26.10 or later
# (earlier releases lack some of the 2023 certificates; pip install
# 'virt-firmware>=26.10' into a venv works), openssl, curl, and an OVMF VARS
# template with a PK enrolled (Debian/Ubuntu: /usr/share/OVMF/OVMF_VARS_4M.ms.fd).

set -euo pipefail

usage() { print_listing; }

CERT="keys/db.crt"
OUTPUT="dist/OVMF_VARS_lamboot.fd"
VARS_TEMPLATE=""
VIRT_FW_VARS="${VIRT_FW_VARS:-}"
MS_CERT_DIR=""
DBX_FILES=()

# ── help registry ─────────────────────────────────────────────────────────────
#
# The contract every lamboot-tools shell tool follows (summary, syntax,
# arguments, examples, notes, markers, see-also, maturity), written out here
# because this file is one script with no library beside it. `--help` and `help`
# list the entries, `help NAME` shows one, `--dump-registry` prints them as JSON
# and `--dump-registry=records` as the line format scripts/registry-to-man reads.
# build is the first-word-less form, and the five verbs take a VMID.

OVMF_VARS_VERSION="0.18.0"
TOOL_NAME="lamboot-pve-ovmf-vars"
DOC_URL="https://lamco.ai/products/lamboot-tools/tools/lamboot-pve-ovmf-vars/"
REGISTRY_FS=$'\x1f'
REGISTRY=()

# registry_add NAME SUMMARY SYNTAX ARGS EXAMPLES NOTES OFFLINE ROOT SEE_ALSO MATURITY
# ARGS is "flag:description" items joined by "|", EXAMPLES items joined by "||".
registry_add() {
    REGISTRY+=("$1${REGISTRY_FS}${REGISTRY_FS}Commands${REGISTRY_FS}$2${REGISTRY_FS}$3${REGISTRY_FS}$4${REGISTRY_FS}$5${REGISTRY_FS}$6${REGISTRY_FS}$7${REGISTRY_FS}$8${REGISTRY_FS}$9${REGISTRY_FS}${DOC_URL}${REGISTRY_FS}${10}")
}

registry_load() {
    registry_add build "Build an OVMF VARS file whose db trusts LamBoot's certificate next to Microsoft's CAs" \
        "lamboot-pve-ovmf-vars [--cert FILE] [--output FILE] [--template FILE] [--dbx FILE]... [--ms-certs DIR] [--virt-fw-vars PATH] [CERT]" \
        "--cert FILE:LamBoot db certificate, PEM or DER (default: keys/db.crt). A bare CERT argument means the same, for older callers|--output FILE:Where to write the result (default: dist/OVMF_VARS_lamboot.fd). The file is replaced only after the build is verified|--template FILE:OVMF VARS template with a PK enrolled; its PK is kept. Default: the first of /usr/share/OVMF/OVMF_VARS_4M.ms.fd, /usr/share/qemu/OVMF_VARS_4M.ms.fd, /usr/share/edk2/ovmf/OVMF_VARS.ms.fd|--dbx FILE:Authenticated dbx update (.efiauth2 or DBXUpdate.bin) from github.com/microsoft/secureboot_objects. Repeatable: the first replaces dbx, later ones are merged into it. Default: the dbx at a pinned commit, downloaded into \${XDG_CACHE_HOME:-~/.cache}/lamboot/secureboot_objects/ and refused unless its sha256 matches the pinned value. Use this option when building offline|--ms-certs DIR:Directory holding the seven Microsoft certificates, PEM or DER, under any names (for example a secureboot_objects checkout's PreSignedObjects). Default: the certificates bundled with virt-firmware. Each one is matched by its pinned SHA-256 fingerprint|--virt-fw-vars PATH:virt-fw-vars to run. Default: \$VIRT_FW_VARS, then ~/.local/bin, then PATH. A ~/.local/bin copy is used only if it and its directory belong to root or to you and nobody else can write them. Anything in /tmp or /var/tmp needs this option, because the file runs as whoever runs the build, which on a Proxmox host is root" \
        "lamboot-pve-ovmf-vars --cert keys/db.der||lamboot-pve-ovmf-vars --cert keys/db.der --output /var/tmp/OVMF_VARS_lamboot.fd --virt-fw-vars /var/tmp/virt-fw-venv/bin/virt-fw-vars" \
        "Starts from a distribution's Microsoft-enrolled OVMF VARS template and keeps its PK. The result holds the Microsoft KEK CA 2011 and KEK 2K CA 2023 next to the template's own KEK, db with the Windows, UEFI and Option ROM CAs of both generations and LamBoot's certificate, and Microsoft's current x64 dbx in place of the template's. It needs virt-firmware 26.10 or later, openssl, curl (without --dbx) and a template. It reads no VM and changes no VM." \
        false false "apply,list" beta
    registry_add list "Show a VM's efidisk, its LamBoot variables and whether db holds LamBoot's certificate" \
        "lamboot-pve-ovmf-vars list VMID [--json]" \
        "VMID:The VM to read|--json:Print one JSON record" \
        "sudo lamboot-pve-ovmf-vars list 101||sudo lamboot-pve-ovmf-vars list 101 --json" \
        "Reads only. Shows the efidisk volume, its format and size, whether the VM runs, the LamBoot variables it holds and whether db has LamBoot's certificate. It never starts or stops a VM." \
        false true "export,apply" experimental
    registry_add export "Copy a VM's efidisk to a file" \
        "lamboot-pve-ovmf-vars export VMID FILE [--force]" \
        "VMID:The VM to read|FILE:Where to write the copy (mode 0600)|--force:Replace FILE when it exists" \
        "sudo lamboot-pve-ovmf-vars export 101 /var/tmp/ovmf-101.fd" \
        "Reads only, so it works on a running VM. The copy is a variable store you can pass to import, or read with virt-fw-vars." \
        false true "import,list" experimental
    registry_add import "Replace a stopped VM's efidisk content with a variable store file" \
        "lamboot-pve-ovmf-vars import VMID FILE [--backup-dir DIR] [--dry-run]" \
        "VMID:The VM to change|FILE:A variable store of the same size as the efidisk|--backup-dir DIR:Where the old content is saved first (default /var/backups/lamboot-ovmf-vars)|--dry-run:Say what would be written and change nothing" \
        "sudo lamboot-pve-ovmf-vars import 101 /var/tmp/ovmf-101.fd --dry-run||sudo lamboot-pve-ovmf-vars import 101 /var/tmp/ovmf-101.fd" \
        "Saves the old content in the backup directory before it writes. Refuses a running VM with exit 4. It never starts or stops a VM: stop it yourself first." \
        false true "export,apply,reset" experimental
    registry_add apply "Write LamBoot's variable store into a stopped VM's efidisk" \
        "lamboot-pve-ovmf-vars apply VMID [--vars FILE] [--backup-dir DIR] [--dry-run]" \
        "VMID:The VM to change|--vars FILE:The store to write (default: OVMF_VARS_lamboot.fd in /usr/share/lamboot or /usr/lib/lamboot)|--backup-dir DIR:Where the old content is saved first (default /var/backups/lamboot-ovmf-vars)|--dry-run:Say what would be written and change nothing" \
        "sudo lamboot-pve-ovmf-vars apply 101 --dry-run||sudo lamboot-pve-ovmf-vars apply 101 --vars ./OVMF_VARS_lamboot.fd" \
        "The same as import, with LamBoot's store. Refuses a running VM with exit 4 and never starts or stops one." \
        false true "import,build,reset" experimental
    registry_add reset "Recreate a stopped VM's efidisk from the firmware template" \
        "lamboot-pve-ovmf-vars reset VMID [--backup-dir DIR] [--dry-run]" \
        "VMID:The VM to change|--backup-dir DIR:Where the old content is saved first (default /var/backups/lamboot-ovmf-vars)|--dry-run:Say what would be done and change nothing" \
        "sudo lamboot-pve-ovmf-vars reset 101 --dry-run" \
        "Recreates efidisk0 on the same storage with the same efitype, pre-enrolled-keys setting and format (a qcow2 efidisk stays qcow2), after saving the old content. Proxmox detaches the old volume into the next free unusedN slot; the tool reads the configuration back and names that slot and volume, and suggests no delete command it can't tie to the old volume. Refuses a running VM and never starts or stops one." \
        false true "import,apply" experimental
}

toolkit_version() {
    local d line
    if [[ -n "${LAMBOOT_TOOLKIT_VERSION:-}" ]]; then printf '%s' "$LAMBOOT_TOOLKIT_VERSION"; return; fi
    for d in "${LAMBOOT_LIB_DIR:-}" /usr/lib/lamboot-tools /usr/local/lib/lamboot-tools; do
        [[ -n "$d" && -r "$d/lamboot-toolkit-lib.sh" ]] || continue
        while IFS= read -r line; do
            if [[ "$line" =~ ^(readonly\ )?LAMBOOT_TOOLKIT_VERSION=\"([^\"]*)\" ]]; then printf '%s' "${BASH_REMATCH[2]}"; return; fi
        done < "$d/lamboot-toolkit-lib.sh"
    done
    printf 'unknown'
}

print_version() {
    local tk; tk=$(toolkit_version)
    if [[ "$tk" == unknown ]]; then printf '%s %s\n' "$TOOL_NAME" "$OVMF_VARS_VERSION"
    else printf '%s %s (lamboot-tools %s)\n' "$TOOL_NAME" "$OVMF_VARS_VERSION" "$tk"; fi
}

json_str() {
    local s=$1
    s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; s=${s//$'\r'/\\r}
    printf '"%s"' "$s"
}

# json_list TEXT SEP: TEXT split on SEP as a JSON array of strings.
json_list() {
    local text=$1 sep=$2 out="" part
    local -a parts
    if [[ -n "$text" ]]; then
        IFS=$'\x1e' read -ra parts <<< "${text//"$sep"/$'\x1e'}"
        for part in "${parts[@]}"; do out+="${out:+,}$(json_str "$part")"; done
    fi
    printf '[%s]' "$out"
}

json_args() {
    local text=$1 out="" part an ad
    local -a parts
    if [[ -n "$text" ]]; then
        IFS='|' read -ra parts <<< "$text"
        for part in "${parts[@]}"; do
            an=${part%%:*}; ad=${part#*:}
            [[ "$part" == *:* ]] || ad=""
            out+="${out:+,}{\"name\":$(json_str "$an"),\"description\":$(json_str "$ad")}"
        done
    fi
    printf '[%s]' "$out"
}

dump_registry() {
    local rec name alias cat summary syntax args examples notes offline root see doc maturity first=1
    if [[ "${1:-json}" == records ]]; then
        printf 'TOOL_NAME=%s\nTOOL_VERSION=%s\nTOOLKIT_VERSION=%s\n---REGISTRY-BEGIN---\n' "$TOOL_NAME" "$OVMF_VARS_VERSION" "$(toolkit_version)"
        for rec in "${REGISTRY[@]}"; do printf '%s\n' "$rec"; done
        printf -- '---REGISTRY-END---\n'
        return
    fi
    printf '{"schema_version":"v1","tool":"%s","version":"%s","toolkit_version":"%s","subcommands":[' "$TOOL_NAME" "$OVMF_VARS_VERSION" "$(toolkit_version)"
    for rec in "${REGISTRY[@]}"; do
        IFS=$'\x1f' read -r name alias cat summary syntax args examples notes offline root see doc maturity <<< "$rec"
        (( first )) || printf ','
        first=0
        printf '{"name":%s,"aliases":[],"category":%s,"summary":%s,"syntax":%s,"args":%s,"examples":%s,"notes":%s,"offline_capable":%s,"requires_root":%s,"see_also":%s,"doc_url":%s,"maturity":%s}' \
            "$(json_str "$name")" "$(json_str "$cat")" "$(json_str "$summary")" "$(json_str "$syntax")" "$(json_args "$args")" \
            "$(json_list "$examples" '||')" "$(json_str "$notes")" "$offline" "$root" "$(json_list "$see" ',')" "$(json_str "$doc")" "$(json_str "$maturity")"
    done
    printf ']}\n'
}

print_listing() {
    local rec name alias cat summary syntax args examples notes offline root see doc maturity tags
    printf '%s: subcommand reference\n\nCommands:\n' "$TOOL_NAME"
    for rec in "${REGISTRY[@]}"; do
        IFS=$'\x1f' read -r name alias cat summary syntax args examples notes offline root see doc maturity <<< "$rec"
        tags=""
        [[ "$root" == true ]] && tags+=" [root]"
        [[ "$maturity" != stable ]] && tags+=" [$maturity]"
        printf '  %-28s %s%s\n' "$name" "$summary" "$tags"
    done
    printf '\nThe build form takes no word: lamboot-pve-ovmf-vars --cert FILE. The five verbs take a VMID.\n'
    printf '\nFlags:\n'
    printf '  --help, -h             Show this list (help NAME shows one command)\n'
    printf '  --version              Print the tool and toolkit version\n'
    printf '  --dump-registry[=records]  Print this registry as JSON (or the line format)\n'
    printf '  --json                 list: print one JSON record\n'
    printf '  --dry-run              import, apply, reset: change nothing\n'
    printf '  --force                export: replace an existing file\n'
    printf '\nExit codes:\n  0 done   1 error   4 refused: the VM is running\n'
}

print_detail() {
    local want=$1 rec name alias cat summary syntax args examples notes offline root see doc maturity part an ad width=0 ex
    local -a parts
    for rec in "${REGISTRY[@]}"; do
        IFS=$'\x1f' read -r name alias cat summary syntax args examples notes offline root see doc maturity <<< "$rec"
        [[ "$name" == "$want" ]] || continue
        printf '%s %s\nCategory: %s\nMaturity: %s\n\n  %s\n\nSYNTAX:\n  %s\n\n' "$TOOL_NAME" "$name" "$cat" "$maturity" "$summary" "$syntax"
        printf 'ARGUMENTS:\n'
        IFS='|' read -ra parts <<< "$args"
        for part in "${parts[@]}"; do an=${part%%:*}; (( ${#an} > width )) && width=${#an}; done
        for part in "${parts[@]}"; do an=${part%%:*}; ad=${part#*:}; printf '  %-*s  %s\n' "$width" "$an" "$ad"; done
        printf '\nEXAMPLES:\n'
        IFS=$'\x1e' read -ra parts <<< "${examples//||/$'\x1e'}"
        for ex in "${parts[@]}"; do printf '  %s\n' "$ex"; done
        printf '\nNOTES:\n'
        printf '%s\n' "$notes" | fold -s -w 76 | while IFS= read -r ex; do printf '  %s\n' "$ex"; done
        printf '\nOFFLINE:\n  No: needs a Proxmox node, or a template for build\n'
        printf '\nPRIVILEGE:\n  %s\n' "$([[ "$root" == true ]] && printf 'Requires root (sudo)' || printf 'Runs unprivileged')"
        printf '\nSEE ALSO:\n  %s\n\nDOCUMENTATION:\n  %s\n' "$see" "$doc"
        return 0
    done
    printf 'error: unknown subcommand: %s\ntry: %s help\n' "$want" "$TOOL_NAME" >&2
    return 1
}

registry_load

die() { echo "ERROR: $*" >&2; exit 1; }

need_arg() { [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value (see --help)"; }


# ── per-VM verbs ──────────────────────────────────────────────────────────────

# vm_tool NAME: the path of a Proxmox or qemu tool. Looked up in the system
# directories only, so the caller's PATH never decides what a root process
# runs. An unprivileged test run may name a directory instead.
vm_tool() {
    local name="$1" d
    if [[ $EUID -ne 0 && -n "${LAMBOOT_OVMF_VARS_TEST_BIN:-}" ]]; then
        [[ -x "$LAMBOOT_OVMF_VARS_TEST_BIN/$name" ]] || return 1
        printf '%s' "$LAMBOOT_OVMF_VARS_TEST_BIN/$name"
        return 0
    fi
    for d in /usr/sbin /usr/bin /sbin /bin; do
        if [[ -x "$d/$name" ]]; then printf '%s' "$d/$name"; return 0; fi
    done
    return 1
}

vm_need_tool() { vm_tool "$1" || die "$1 not found${2:+ ($2)}"; }

# The efidisk0 line of the VM's current settings: not a note, not a [PENDING]
# or snapshot section.
vm_cfg_value() {
    "$QM" config "$VMID" 2>/dev/null | awk -v key="$1" '
        /^#/ { next }
        /^\[/ { exit }
        { i = index($0, ":"); if (i < 2) next
          if (substr($0, 1, i - 1) == key) { v = substr($0, i + 1); sub(/^[ \t]+/, "", v); sub(/[ \t\r]+$/, "", v); print v; exit } }'
}

# vm_unused_slot VOLID: the unusedN key of the VM's current settings that holds
# VOLID, or nothing. qm gives a detached volume the next free slot, so the slot
# is read back from the configuration and never assumed.
vm_unused_slot() {
    "$QM" config "$VMID" 2>/dev/null | awk -v vol="$1" '
        /^#/ { next }
        /^\[/ { exit }
        { i = index($0, ":"); if (i < 2) next
          k = substr($0, 1, i - 1); if (k !~ /^unused[0-9]+$/) next
          v = substr($0, i + 1); sub(/^[ \t]+/, "", v); sub(/,.*/, "", v); sub(/[ \t\r]+$/, "", v)
          if (v == vol) { print k; exit } }'
}

vm_running() { "$QM" status "$VMID" 2>/dev/null | grep -q '^status: running'; }

# vm_resolve_efidisk: sets EFI_VOLID, EFI_PATH, EFI_FORMAT (raw or qcow2),
# EFI_SIZE (bytes), EFI_TYPE and EFI_PEK from the VM's configuration. The
# volume must be this VM's own: a line copied from another VM's config would
# otherwise aim a root process at that VM's disk.
vm_resolve_efidisk() {
    local spec opts magic
    "$QM" config "$VMID" >/dev/null 2>&1 || die "VM $VMID not found, or qm can't read it (it needs root and a quorum)"
    spec=$(vm_cfg_value efidisk0)
    [[ -n "$spec" ]] || die "VM $VMID has no efidisk0 (it isn't an OVMF guest, or its NVRAM isn't on a disk)"
    EFI_VOLID="${spec%%,*}"
    opts="${spec#"$EFI_VOLID"}"
    [[ "$EFI_VOLID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || die "efidisk0 isn't a storage:volume id"
    if ! [[ "${EFI_VOLID#*:}" =~ (^|/)(vm|base)-${VMID}- || "${EFI_VOLID#*:}" == "${VMID}/"* ]]; then
        die "efidisk0 names a volume that belongs to another VM"
    fi
    EFI_PATH=$("$PVESM" path "$EFI_VOLID" 2>/dev/null) || die "pvesm can't resolve $EFI_VOLID"
    [[ "$EFI_PATH" == /* && "$EFI_PATH" != *$'\n'* ]] || die "$EFI_VOLID isn't a file or block device on this host"
    [[ -b "$EFI_PATH" || -f "$EFI_PATH" ]] || die "$EFI_PATH isn't there: an inactive volume has to be activated first"
    magic=$(head -c 4 -- "$EFI_PATH" | od -An -tx1 | tr -d ' \n')
    if [[ "$magic" == 514649fb ]]; then
        EFI_FORMAT=qcow2
        EFI_SIZE=$((16#$(od -An -tx1 -j24 -N8 -- "$EFI_PATH" | tr -d ' \n')))
    else
        EFI_FORMAT=raw
        if [[ -b "$EFI_PATH" ]]; then EFI_SIZE=$(blockdev --getsize64 "$EFI_PATH"); else EFI_SIZE=$(stat -c %s -- "$EFI_PATH"); fi
    fi
    (( EFI_SIZE > 0 && EFI_SIZE <= 16777216 )) || die "$EFI_PATH is $EFI_SIZE bytes, which isn't an efidisk"
    EFI_TYPE=2m
    [[ "$opts" =~ efitype=([0-9a-z]+) ]] && EFI_TYPE="${BASH_REMATCH[1]}"
    EFI_PEK=0
    [[ "$opts" =~ pre-enrolled-keys=([01]) ]] && EFI_PEK="${BASH_REMATCH[1]}"
    return 0
}

# vm_read_efidisk DEST: the efidisk's content as a raw file at DEST, mode 0600.
vm_read_efidisk() {
    local dest="$1" tmp
    tmp="$dest.part.$$"
    ( umask 077
      if [[ "$EFI_FORMAT" == qcow2 ]]; then
          "$(vm_need_tool qemu-img "needed for a qcow2 efidisk")" convert -U -f qcow2 -O raw "$EFI_PATH" "$tmp" >/dev/null
      else
          dd if="$EFI_PATH" of="$tmp" bs=64K status=none
      fi ) || { rm -f -- "$tmp"; die "can't read $EFI_PATH"; }
    chmod 0600 "$tmp"
    mv -f -- "$tmp" "$dest"
}

vm_check_store() {
    local f="$1" vfv
    vfv=$(vm_need_tool virt-fw-vars "install python3-virt-firmware")
    "$vfv" --input "$f" --print >/dev/null 2>&1 || die "$f isn't an edk2 variable store"
}

vm_require_stopped() {
    if vm_running; then
        echo "ERROR: VM $VMID is running, and QEMU holds its NVRAM open. Shut it down yourself (this tool never stops a VM), then run this again." >&2
        exit 4
    fi
}

vm_backup() {
    local dir="$1" stamp out
    stamp=$(date +%Y%m%dT%H%M%S)
    # install -d sets the mode on the directory itself; mkdir -p -m only does for the last one.
    install -d -m 0700 -- "$dir" || die "can't create $dir"
    out="$dir/ovmf-vars-$VMID-$stamp.fd"
    vm_read_efidisk "$out"
    BACKUP_FILE="$out"
}

vm_write_store() {
    local file="$1" check
    if [[ "$EFI_FORMAT" == qcow2 ]]; then
        "$(vm_need_tool qemu-img "needed for a qcow2 efidisk")" convert -n -f raw -O qcow2 "$file" "$EFI_PATH" >/dev/null \
            || { vm_restore; die "writing $EFI_PATH failed; the saved copy was put back"; }
    else
        dd if="$file" of="$EFI_PATH" bs=64K conv=notrunc,fsync status=none \
            || { vm_restore; die "writing $EFI_PATH failed; the saved copy was put back"; }
    fi
    check=$(mktemp)
    vm_read_efidisk "$check.raw"
    rm -f -- "$check"
    if ! cmp -s -- "$file" "$check.raw"; then
        rm -f -- "$check.raw"
        vm_restore
        die "the volume doesn't hold what was written; the saved copy was put back"
    fi
    rm -f -- "$check.raw"
}

vm_restore() {
    [[ -n "${BACKUP_FILE:-}" ]] || return 0
    if [[ "$EFI_FORMAT" == qcow2 ]]; then
        "$(vm_need_tool qemu-img)" convert -n -f raw -O qcow2 "$BACKUP_FILE" "$EFI_PATH" >/dev/null 2>&1 || true
    else
        dd if="$BACKUP_FILE" of="$EFI_PATH" bs=64K conv=notrunc,fsync status=none 2>/dev/null || true
    fi
}

vm_list() {
    local running=false copy vfv names="" db="null" json="$1"
    vm_running && running=true
    copy=$(mktemp)
    vm_read_efidisk "$copy.raw"
    rm -f -- "$copy"
    if vfv=$(vm_tool virt-fw-vars) && "$vfv" --input "$copy.raw" --output-json "$copy.json" >/dev/null 2>&1; then
        read -r names db < <(python3 -I - "$copy.json" <<'PY'
import json, sys, uuid
dump = json.load(open(sys.argv[1]))
lamboot = str(uuid.UUID("4c414d42-4f4f-5400-0000-000000000001")).lower()
cert = uuid.UUID("4c414d42-4f4f-5400-0000-000000000002").bytes_le.hex()
names = sorted(v["name"] for v in dump["variables"] if str(v.get("guid", "")).lower() == lamboot)
db = any(v["name"] == "db" and cert in v.get("data", "") for v in dump["variables"])
print(",".join(names) or "-", "true" if db else "false")
PY
)
    fi
    rm -f -- "$copy.raw" "$copy.json"
    [[ "$names" == "-" ]] && names=""
    if (( json )); then
        python3 -I - "$VMID" "$EFI_VOLID" "$EFI_PATH" "$EFI_FORMAT" "$EFI_SIZE" "$EFI_TYPE" "$EFI_PEK" "$running" "$names" "$db" <<'PY'
import json, sys
a = sys.argv[1:]
print(json.dumps({
    "vmid": int(a[0]), "volume": a[1], "path": a[2], "format": a[3], "size": int(a[4]),
    "efitype": a[5], "pre_enrolled_keys": a[6] == "1", "running": a[7] == "true",
    "lamboot_variables": [n for n in a[8].split(",") if n],
    "lamboot_db_certificate": {"true": True, "false": False}.get(a[9]),
}))
PY
    else
        printf 'VM %s efidisk0: %s (%s, %s bytes, efitype=%s, pre-enrolled-keys=%s)\n' "$VMID" "$EFI_VOLID" "$EFI_FORMAT" "$EFI_SIZE" "$EFI_TYPE" "$EFI_PEK"
        printf '  path:  %s\n' "$EFI_PATH"
        printf '  state: %s\n' "$([[ $running == true ]] && echo running || echo stopped)"
        printf '  LamBoot variables: %s\n' "${names:-none}"
        printf '  LamBoot db certificate: %s\n' "$([[ $db == true ]] && echo present || { [[ $db == false ]] && echo absent || echo unknown; })"
    fi
}

vm_verb_main() {
    local verb="$1"; VMID="$2"; shift 2
    local file="" force=0 dry=0 json=0 vars="" backup_dir="/var/backups/lamboot-ovmf-vars" c
    while [[ $# -gt 0 ]]; do
        case $1 in
            --force) force=1 ;;
            --dry-run) dry=1 ;;
            --json) json=1 ;;
            --vars) need_arg "$@"; vars="$2"; shift ;;
            --backup-dir) need_arg "$@"; backup_dir="$2"; shift ;;
            -h|--help) print_detail "$verb"; exit 0 ;;
            -*) die "unknown option: $1 (see --help)" ;;
            *) [[ -z "$file" ]] || die "unexpected argument: $1"; file="$1" ;;
        esac
        shift
    done
    QM=$(vm_need_tool qm "this needs a Proxmox host")
    PVESM=$(vm_need_tool pvesm "this needs a Proxmox host")
    BACKUP_FILE=""
    case "$verb" in
        list)   vm_resolve_efidisk; vm_list "$json" ;;
        export)
            [[ -n "$file" ]] || die "export needs a FILE to write"
            if [[ -e "$file" ]] && (( ! force )); then die "$file exists; pass --force to replace it"; fi
            vm_resolve_efidisk
            vm_read_efidisk "$file"
            echo "Wrote $file ($EFI_SIZE bytes) from $EFI_VOLID of VM $VMID" ;;
        import|apply)
            if [[ "$verb" == apply ]]; then
                file="$vars"
                if [[ -z "$file" ]]; then
                    for c in /usr/share/lamboot/OVMF_VARS_lamboot.fd /usr/lib/lamboot/OVMF_VARS_lamboot.fd; do
                        if [[ -f "$c" ]]; then file="$c"; break; fi
                    done
                fi
                [[ -n "$file" ]] || die "no OVMF_VARS_lamboot.fd found. Pass --vars FILE, or build one: build-ovmf-vars.sh --cert keys/db.crt"
            fi
            [[ -n "$file" ]] || die "import needs the FILE to write"
            [[ -f "$file" && ! -L "$file" ]] || die "$file isn't a regular file"
            vm_resolve_efidisk
            [[ "$(stat -c %s -- "$file")" == "$EFI_SIZE" ]] || die "$file is $(stat -c %s -- "$file") bytes and the efidisk is $EFI_SIZE"
            vm_check_store "$file"
            vm_require_stopped
            if (( dry )); then
                echo "DRY-RUN: would save the efidisk of VM $VMID in $backup_dir, then write $file over $EFI_VOLID"
                exit 0
            fi
            vm_backup "$backup_dir"
            vm_write_store "$file"
            echo "Wrote $file over $EFI_VOLID of VM $VMID. The old content is saved in $BACKUP_FILE" ;;
        reset)
            vm_resolve_efidisk
            vm_require_stopped
            local storage="${EFI_VOLID%%:*}"
            # The new disk keeps the old one's format: qm would otherwise pick the
            # storage's default, and a qcow2 efidisk (which can be snapshotted)
            # would come back raw. A block device has no format to name.
            local fmt_opt=""
            if [[ "$EFI_FORMAT" == qcow2 ]]; then fmt_opt=",format=qcow2"; elif [[ -f "$EFI_PATH" ]]; then fmt_opt=",format=raw"; fi
            local spec="${storage}:1,efitype=${EFI_TYPE},pre-enrolled-keys=${EFI_PEK}${fmt_opt}"
            local old_volid="$EFI_VOLID" old_slot
            if (( dry )); then
                echo "DRY-RUN: would save the efidisk of VM $VMID in $backup_dir, then run: qm set $VMID --efidisk0 $spec"
                exit 0
            fi
            vm_backup "$backup_dir"
            "$QM" set "$VMID" --efidisk0 "$spec" >/dev/null || die "qm set failed; the VM's configuration is unchanged. The old content is saved in $BACKUP_FILE"
            old_slot=$(vm_unused_slot "$old_volid")
            echo "Recreated efidisk0 of VM $VMID from the firmware template ($spec). The old content is saved in $BACKUP_FILE."
            if [[ "$old_slot" =~ ^unused[0-9]+$ ]]; then
                echo "The old volume is now $old_slot ($old_volid): remove it with qm set $VMID --delete $old_slot once you have checked the VM"
            else
                echo "The old volume was $old_volid. It isn't listed as an unused disk in the configuration of VM $VMID (see qm config $VMID), so no delete command is suggested: find it and remove it yourself once you have checked the VM"
            fi ;;
    esac
}

case "${1:-}" in
    help)
        if [[ $# -ge 2 ]]; then print_detail "$2"; exit $?; fi
        print_listing; exit 0 ;;
    --version) print_version; exit 0 ;;
    --dump-registry|--dump-registry=json) dump_registry json; exit 0 ;;
    --dump-registry=records) dump_registry records; exit 0 ;;
    --dump-registry=*) die "--dump-registry takes json or records" ;;
esac

if [[ "${1:-}" =~ ^(list|export|import|apply|reset)$ && "${2:-}" =~ ^[1-9][0-9]{2,8}$ ]]; then
    vm_verb_main "$@"
    exit 0
fi

while [[ $# -gt 0 ]]; do
    case $1 in
        --cert) need_arg "$@"; CERT="$2"; shift 2 ;;
        --output) need_arg "$@"; OUTPUT="$2"; shift 2 ;;
        --template) need_arg "$@"; VARS_TEMPLATE="$2"; shift 2 ;;
        --dbx) need_arg "$@"; DBX_FILES+=("$2"); shift 2 ;;
        --ms-certs) need_arg "$@"; MS_CERT_DIR="$2"; shift 2 ;;
        --virt-fw-vars) need_arg "$@"; VIRT_FW_VARS="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) die "unknown option: $1 (see --help)" ;;
        *) CERT="$1"; shift ;;
    esac
done

# Owner GUIDs are informational to the firmware. Microsoft's entries carry
# Microsoft's vendor GUID, as they do in the distribution templates.
MS_OWNER="77fa9abd-0359-4d32-bd60-28f4e78f784b"
LAMBOOT_GUID="4c414d42-4f4f-5400-0000-000000000002"

# SHA-256 fingerprints of the DER certificates, checked against the copies in
# microsoft/secureboot_objects PreSignedObjects (commit daa32713651f, 2026-10-13).
declare -A MS_FP=(
    [kek-2011]=a1117f516a32cefcba3f2d1ace10a87972fd6bbe8fe0d0b996e09e65d802a503
    [kek-2023]=3cd3f0309edae228767a976dd40d9f4affc4fbd5218f2e8cc3c9dd97e8ac6f9d
    [windows-2011]=e8e95f0733a55e8bad7be0a1413ee23c51fcea64b3c8fa6a786935fddcc71961
    [windows-2023]=076f1fea90ac29155ebf77c17682f75f1fdd1be196da302dc8461e350a9ae330
    [uefi-2011]=48e99b991f57fc52f76149599bff0a58c47154229b9f8d603ac40d3500248507
    [uefi-2023]=f6124e34125bee3fe6d79a574eaa7b91c0e7bd9d929c1a321178efd611dad901
    [rom-2023]=e5be3e64c6e66a281457ecdece0d6d0787577aad2a3a0144262c10c14ba8d8f1
)
declare -A MS_NAME=(
    [kek-2011]="Microsoft Corporation KEK CA 2011"
    [kek-2023]="Microsoft Corporation KEK 2K CA 2023"
    [windows-2011]="Microsoft Windows Production PCA 2011"
    [windows-2023]="Windows UEFI CA 2023"
    [uefi-2011]="Microsoft Corporation UEFI CA 2011"
    [uefi-2023]="Microsoft UEFI CA 2023"
    [rom-2023]="Microsoft Option ROM UEFI CA 2023"
)
KEK_CERTS=(kek-2011 kek-2023)
DB_CERTS=(windows-2011 windows-2023 uefi-2011 uefi-2023 rom-2023)

# Pinned to the commit that last changed dbx_x64.efiauth2 (2026-09-01), so a
# rebuild gives the same bytes until someone chooses a newer list. The older
# PostSignedObjects/DBX/amd64/DBXUpdate.bin stopped at its 2026-06-30 contents
# and Microsoft marks it obsolete; docs/OVMF-VARS-PROXMOX.md §7 compares them.
DBX_COMMIT="92b433ecf7154c7bf1b8f45245233bdde6cd14e5"
DBX_REPO_PATH="PostSignedObjects/SignedByKEK2023/dbx_x64.efiauth2"
DBX_SHA256="524c796ade42db0048b656f6cf3863832174ae7f58cad6986d1ccae1e3d3ecd1"
DBX_URL="https://raw.githubusercontent.com/microsoft/secureboot_objects/${DBX_COMMIT}/${DBX_REPO_PATH}"

for tool in openssl sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool not found"
done

# tool_file_problem FILE: says why FILE can't be trusted to run as this user and
# returns 0, or returns 1 when it can. The file and its directory, after
# resolving symlinks, must belong to root or to the user running the build and
# not be writable by group or others: a file anyone else can change is code
# that person gets to run as us, and as root on a Proxmox host.
tool_file_problem() {
    local real path owner mode
    real=$(readlink -f -- "$1") || { echo "can't resolve it"; return 0; }
    for path in "$real" "$(dirname "$real")"; do
        read -r owner mode < <(stat -c '%u %a' -- "$path") || { echo "can't stat $path"; return 0; }
        if [[ "$owner" != 0 && "$owner" != "$(id -u)" ]]; then
            echo "$path is owned by uid $owner"
            return 0
        fi
        if (( (8#$mode & 022) != 0 )); then
            echo "$path is writable by group or others (mode $mode)"
            return 0
        fi
    done
    return 1
}

# A user install comes before PATH because Debian 13's packaged virt-firmware
# (24.11) is too old, and whoever made the newer install meant it. World-writable
# places such as /tmp and /var/tmp are never searched.
if [[ -z "$VIRT_FW_VARS" ]]; then
    for candidate in \
        "${HOME:+$HOME/.local/bin/virt-fw-vars}" \
        "$(command -v virt-fw-vars 2>/dev/null || true)"; do
        [[ -n "$candidate" && -x "$candidate" ]] || continue
        if [[ "$candidate" == "${HOME:-/nonexistent}/.local/bin/"* ]] && problem=$(tool_file_problem "$candidate"); then
            echo "note: ignoring $candidate: $problem. Pass --virt-fw-vars to use it." >&2
            continue
        fi
        VIRT_FW_VARS="$candidate"
        break
    done
fi
[[ -n "$VIRT_FW_VARS" && -x "$VIRT_FW_VARS" ]] \
    || die "virt-fw-vars not found. Install virt-firmware 26.10 or later (pip install 'virt-firmware>=26.10' in a venv) and pass --virt-fw-vars"

WORK=$(mktemp -d)
TMP_OUT=""
cleanup() {
    rm -rf "$WORK"
    [[ -z "$TMP_OUT" ]] || rm -f "$TMP_OUT"
}
trap cleanup EXIT

# virt-fw-vars prints names but not fingerprints, so the checks below read the
# stores through virt-firmware's own parser, run by the interpreter that
# virt-fw-vars itself uses so the same library version does the reading.
VFW_PY=()
read -r shebang < "$VIRT_FW_VARS" || true
if [[ "$shebang" == '#!'*python* ]]; then
    read -r -a VFW_PY <<< "${shebang#\#!}"
else
    VFW_PY=(python3)
fi
cat > "$WORK/lamboot_vars_probe.py" <<'PY'
import hashlib
import sys
from cryptography import x509
from cryptography.hazmat.primitives import serialization
from virt.firmware.efi import efivar, guids, ucs16
from virt.firmware.varstore import autodetect

def cn_of(cert):
    names = cert.subject.get_attributes_for_oid(x509.oid.NameOID.COMMON_NAME)
    return names[0].value if names else cert.subject.rfc4514_string()

def dump_sigdb(prefix, sigdb):
    for siglist in sigdb:
        if siglist.x509 is not None:
            der = siglist.x509.public_bytes(serialization.Encoding.DER)
            print(f'{prefix} x509 {hashlib.sha256(der).hexdigest()} {cn_of(siglist.x509)}')
        elif str(siglist.guid) == guids.EfiCertSha256:
            for sig in siglist:
                print(f'{prefix} sha256 {sig["data"].hex()}')
        else:
            print(f'{prefix} other {guids.name(siglist.guid)} {len(siglist)}')

cmd = sys.argv[1]
if cmd == 'version':
    from importlib.metadata import version
    print(version('virt-firmware'))
elif cmd == 'certs-dir':
    import importlib.resources
    print(importlib.resources.files('virt.firmware') / 'certs')
elif cmd == 'vars':
    store = autodetect.open_varstore(sys.argv[2])
    if store is None:
        sys.exit(f'{sys.argv[2]}: not an edk2 varstore')
    varlist = store.get_varlist()
    for name in ('PK', 'KEK', 'db', 'dbx'):
        var = varlist.get(name)
        if var is not None and var.sigdb is not None:
            dump_sigdb(name, var.sigdb)
elif cmd == 'dbx':
    with open(sys.argv[2], 'rb') as f:
        var = efivar.EfiVar(ucs16.from_string('dbx'), authdata=f.read())
    if var.sigdb is None:
        sys.exit(f'{sys.argv[2]}: no signature list in this update')
    dump_sigdb('dbx', var.sigdb)
PY
probe() { "${VFW_PY[@]}" "$WORK/lamboot_vars_probe.py" "$@"; }
VFW_VERSION=$(probe version 2>/dev/null) \
    || die "cannot import virt-firmware with ${VFW_PY[*]} (the interpreter of $VIRT_FW_VARS)"

# Template: its PK is what makes the result enforce Secure Boot, so refuse one
# in setup mode instead of producing a store that silently trusts everything.
if [[ -z "$VARS_TEMPLATE" ]]; then
    for template in \
        /usr/share/OVMF/OVMF_VARS_4M.ms.fd \
        /usr/share/qemu/OVMF_VARS_4M.ms.fd \
        /usr/share/edk2/ovmf/OVMF_VARS.ms.fd; do
        if [[ -f "$template" ]]; then
            VARS_TEMPLATE="$template"
            break
        fi
    done
fi
[[ -n "$VARS_TEMPLATE" ]] || die "no OVMF VARS template found. Install ovmf, or pass --template"
[[ -f "$VARS_TEMPLATE" ]] || die "template not found: $VARS_TEMPLATE"
probe vars "$VARS_TEMPLATE" > "$WORK/template.lst" 2>/dev/null \
    || die "cannot read $VARS_TEMPLATE as an edk2 varstore"
PK_LINE=$(grep '^PK x509 ' "$WORK/template.lst" || true)
[[ -n "$PK_LINE" ]] || die "$VARS_TEMPLATE has no PK enrolled; the result would not enforce Secure Boot"
[[ $(grep -c '^PK x509 ' "$WORK/template.lst") -eq 1 ]] || die "$VARS_TEMPLATE has more than one PK certificate"
PK_FP=$(cut -d' ' -f3 <<< "$PK_LINE")

[[ -f "$CERT" ]] || die "certificate not found: $CERT (name LamBoot's db certificate with --cert)"
cert_fp() {
    { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null \
        || openssl x509 -inform der -in "$1" -noout -fingerprint -sha256 2>/dev/null; } \
        | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f'
}
cert_subject() {
    openssl x509 -in "$1" -noout -subject 2>/dev/null \
        || openssl x509 -inform der -in "$1" -noout -subject
}
LAMBOOT_FP=$(cert_fp "$CERT" || true)
[[ -n "$LAMBOOT_FP" ]] || die "$CERT is not an X.509 certificate in PEM or DER form"
for key in "${!MS_FP[@]}"; do
    [[ "$LAMBOOT_FP" != "${MS_FP[$key]}" ]] || die "$CERT is ${MS_NAME[$key]}, not LamBoot's certificate"
done

if [[ -z "$MS_CERT_DIR" ]]; then
    MS_CERT_DIR=$(probe certs-dir) || die "cannot locate virt-firmware's bundled certificates"
fi
[[ -d "$MS_CERT_DIR" ]] || die "certificate directory not found: $MS_CERT_DIR"
declare -A MS_FILE=()
while IFS= read -r -d '' file; do
    fp=$(cert_fp "$file") || continue
    for key in "${!MS_FP[@]}"; do
        if [[ "$fp" == "${MS_FP[$key]}" && -z "${MS_FILE[$key]:-}" ]]; then
            MS_FILE[$key]="$file"
        fi
    done
done < <(find "$MS_CERT_DIR" -type f \( -name '*.pem' -o -name '*.der' -o -name '*.crt' -o -name '*.cer' \) -print0)
missing=()
for key in "${KEK_CERTS[@]}" "${DB_CERTS[@]}"; do
    [[ -n "${MS_FILE[$key]:-}" ]] || missing+=("${MS_NAME[$key]}")
done
if [[ ${#missing[@]} -gt 0 ]]; then
    printf 'ERROR: %s lacks:\n' "$MS_CERT_DIR" >&2
    printf '  %s\n' "${missing[@]}" >&2
    die "use virt-firmware 26.10 or later (--virt-fw-vars), or point --ms-certs at Microsoft's certificates"
fi

if [[ ${#DBX_FILES[@]} -eq 0 ]]; then
    command -v curl >/dev/null 2>&1 || die "curl not found; download $DBX_URL yourself and pass --dbx"
    cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/lamboot/secureboot_objects/${DBX_COMMIT:0:12}"
    cached="$cache_dir/dbx_x64.efiauth2"
    if [[ ! -f "$cached" ]] || [[ $(sha256sum < "$cached" | cut -d' ' -f1) != "$DBX_SHA256" ]]; then
        mkdir -p "$cache_dir"
        echo "Downloading Microsoft's x64 dbx update..."
        curl -fsSL --proto '=https' --retry 2 -o "$cached.part" "$DBX_URL" \
            || die "download failed: $DBX_URL (download it yourself and pass --dbx)"
        got=$(sha256sum < "$cached.part" | cut -d' ' -f1)
        if [[ "$got" != "$DBX_SHA256" ]]; then
            rm -f "$cached.part"
            die "$DBX_URL has sha256 $got, expected $DBX_SHA256"
        fi
        mv "$cached.part" "$cached"
    fi
    DBX_FILES=("$cached")
fi
if [[ ${#DBX_FILES[@]} -gt 1 ]] && ! "$VIRT_FW_VARS" --help 2>/dev/null | grep -q -- '--add-dbx'; then
    die "$VIRT_FW_VARS has no --add-dbx, so it cannot merge several --dbx files"
fi
: > "$WORK/dbx-in.lst"
DBX_SUMMARY=()
for f in "${DBX_FILES[@]}"; do
    [[ -s "$f" ]] || die "dbx update not found or empty: $f"
    probe dbx "$f" > "$WORK/dbx-one.lst" 2>/dev/null \
        || die "$f is not an authenticated dbx update"
    count=$(grep -c '^dbx sha256 ' "$WORK/dbx-one.lst" || true)
    [[ "$count" -gt 0 ]] || die "$f holds no revoked hashes"
    DBX_SUMMARY+=("sha256 $(sha256sum < "$f" | cut -d' ' -f1), $count revoked hashes")
    cat "$WORK/dbx-one.lst" >> "$WORK/dbx-in.lst"
done

echo "Building OVMF VARS with LamBoot's key and Microsoft's 2011 and 2023 CAs"
echo "  virt-fw-vars: $VIRT_FW_VARS (virt-firmware $VFW_VERSION)"
echo "  Template:     $VARS_TEMPLATE"
echo "                sha256 $(sha256sum < "$VARS_TEMPLATE" | cut -d' ' -f1)"
echo "                PK kept: $(cut -d' ' -f4- <<< "$PK_LINE")"
echo "  Certificate:  $CERT"
echo "                $(cert_subject "$CERT")"
echo "                sha256 fingerprint $LAMBOOT_FP"
echo "  MS certs:     $MS_CERT_DIR"
for i in "${!DBX_FILES[@]}"; do
    echo "  dbx update:   ${DBX_FILES[$i]}"
    echo "                ${DBX_SUMMARY[$i]}"
done
echo "  Output:       $OUTPUT"
echo ""

args=()
for key in "${KEK_CERTS[@]}"; do
    args+=(--add-kek "$MS_OWNER" "${MS_FILE[$key]}")
done
for key in "${DB_CERTS[@]}"; do
    args+=(--add-db "$MS_OWNER" "${MS_FILE[$key]}")
done
args+=(--add-db "$LAMBOOT_GUID" "$CERT")
args+=(--set-dbx "${DBX_FILES[0]}")
for f in "${DBX_FILES[@]:1}"; do
    args+=(--add-dbx "$f")
done

mkdir -p "$(dirname "$OUTPUT")"
TMP_OUT=$(mktemp -p "$(dirname "$OUTPUT")")
cp "$VARS_TEMPLATE" "$TMP_OUT"
"$VIRT_FW_VARS" --inplace "$TMP_OUT" "${args[@]}" 2> "$WORK/virt-fw-vars.log" \
    || { cat "$WORK/virt-fw-vars.log" >&2; die "virt-fw-vars failed"; }

probe vars "$TMP_OUT" > "$WORK/out.lst" || die "cannot read back $TMP_OUT"
has() { grep -q "^$1 x509 $2 " "$WORK/out.lst"; }
if [[ $(grep -c '^PK x509 ' "$WORK/out.lst") -ne 1 ]] || ! has PK "$PK_FP"; then
    die "PK in the result differs from the template's"
fi
for key in "${KEK_CERTS[@]}"; do
    has KEK "${MS_FP[$key]}" || die "KEK lacks ${MS_NAME[$key]}"
done
for key in "${DB_CERTS[@]}"; do
    has db "${MS_FP[$key]}" || die "db lacks ${MS_NAME[$key]}"
done
has db "$LAMBOOT_FP" || die "db lacks LamBoot's certificate"
grep '^dbx sha256 ' "$WORK/dbx-in.lst" | sort -u > "$WORK/dbx-want"
grep '^dbx sha256 ' "$WORK/out.lst" | sort -u > "$WORK/dbx-have"
lost=$(comm -23 "$WORK/dbx-want" "$WORK/dbx-have" | wc -l)
extra=$(comm -13 "$WORK/dbx-want" "$WORK/dbx-have" | wc -l)
[[ "$lost" -eq 0 ]] || die "$lost revoked hashes from the dbx update are missing from the result"
[[ "$extra" -eq 0 ]] || die "dbx in the result holds $extra hashes that are not in the dbx update"

# mktemp made the file private; the store holds only public certificates and is
# shipped in release tarballs.
chmod 0644 "$TMP_OUT"
mv "$TMP_OUT" "$OUTPUT"
TMP_OUT=""

echo "=== OVMF VARS built and verified ==="
echo "Output: $OUTPUT ($(stat -c %s "$OUTPUT") bytes)"
echo "sha256: $(sha256sum < "$OUTPUT" | cut -d' ' -f1)"
echo ""
"$VIRT_FW_VARS" -i "$OUTPUT" -p -v 2>/dev/null \
    | awk '/^name=/ { show = ($1 ~ /^name=(PK|KEK|db|dbx)$/) } show'
for var in PK KEK db; do
    echo "$var certificates (sha256 fingerprint, CN):"
    grep "^$var x509 " "$WORK/out.lst" | cut -d' ' -f3- | awk '{ printf "  %s\n", $0 }'
done
echo "dbx: $(wc -l < "$WORK/dbx-have") revoked SHA-256 hashes"
echo ""
echo "Deploying to Proxmox VMs, including the warning Proxmox prints for a"
echo "copied-in efidisk: docs/OVMF-VARS-PROXMOX.md"
echo ""
echo "To use with QEMU:"
echo "  qemu-system-x86_64 -machine q35,smm=on \\"
echo "    -global driver=cfi.pflash01,property=secure,value=on \\"
echo "    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd \\"
echo "    -drive if=pflash,format=raw,file=<a writable copy of $OUTPUT>"
