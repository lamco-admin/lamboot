#!/usr/bin/env bats
# Each tool's help registry names the tool's own reference page, not the
# repository: that address is what `help SUBCOMMAND` prints at its foot and what
# the toolkit's mirror carries.

bats_require_minimum_version 1.5.0

TOOLS="${BATS_TEST_DIRNAME}/../.."
BASE="https://lamco.ai/products/lamboot-tools/tools"

registry_of() {
    case "$1" in
        lamboot-pve-monitor) python3 -I "$TOOLS/lamboot-monitor.py" --dump-registry ;;
        lamboot-pve-ovmf-vars) bash "$TOOLS/build-ovmf-vars.sh" --dump-registry ;;
        lamboot-inspect) python3 -I "$TOOLS/lamboot-inspect" --dump-registry ;;
    esac
}

@test "the monitor, the OVMF builder and the inspector name their own reference page" {
    local t out
    for t in lamboot-pve-monitor lamboot-pve-ovmf-vars lamboot-inspect; do
        out=$(registry_of "$t") || { echo "$t: --dump-registry failed"; return 1; }
        grep -qF "$BASE/$t/" <<< "$out" || { echo "$t: its registry doesn't name $BASE/$t/"; return 1; }
        ! grep -qF "github.com/lamco-admin/lamboot-tools" <<< "$out" || { echo "$t: its registry still names the repository"; return 1; }
    done
}
