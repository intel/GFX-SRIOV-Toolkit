#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.
#
# Real Provision/Unprovision Test
#
# Drives scripts/provision-sriov.sh against a real Intel SR-IOV GPU: enables
# N VFs, verifies sysfs/debugfs reflect the requested profile, disables
# SR-IOV, verifies cleanup, then restores whatever VF count was active
# before the test ran.
#
# This MUTATES live GPU state (temporarily removes any VFs currently in use)
# and requires root. Only run this against a GPU that is safe to reconfigure
# right now.
#
# Usage: sudo ./provision-unprovision-test.sh [--pci-device DEVICE] [--vfs NUM]

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROVISION_SCRIPT="${REPO_ROOT}/scripts/provision-sriov.sh"

PASSED=0
FAILED=0

PCI_DEVICE=""
TEST_VFS=2
PROFILE=""
FORCE="false"
DEBUG="false"

log_result() {
    local check_name="$1"
    local status="$2"
    local details="${3:-}"

    if [[ "$status" == "true" ]]; then
        printf '[PASS] %s' "$check_name"
        PASSED=$((PASSED + 1))
    else
        printf '[FAIL] %s' "$check_name"
        FAILED=$((FAILED + 1))
    fi
    [[ -n "$details" ]] && printf ' (%s)' "$details"
    printf '\n'
}

# Run a provision-sriov.sh invocation, capturing its combined output to a
# logfile. Only echoed live when --debug is set; otherwise this script's own
# itemized [PASS]/[FAIL] lines are the only output, and a failure still shows
# its diagnosed cause via diagnose_failure() below.
run_provision() {
    local logfile="$1"
    shift
    if [[ "$DEBUG" == "true" ]]; then
        bash "$PROVISION_SCRIPT" "$@" 2>&1 | tee "$logfile"
        return "${PIPESTATUS[0]}"
    fi
    bash "$PROVISION_SCRIPT" "$@" > "$logfile" 2>&1
}

# Translate a known failure signature in a captured logfile into one concrete
# next step, instead of leaving a bare "exit code 1" for the user to guess at.
diagnose_failure() {
    local logfile="$1"
    if grep -q 'Input/output error' "$logfile"; then
        HINTS+=("Kernel rejected a debugfs write (I/O error) while reconfiguring VF resources. The driver's SR-IOV state is likely wedged -- try: sudo modprobe -r xe && sudo modprobe xe (or i915), or reboot the host, then retry.")
    elif grep -qi 'Device or resource busy' "$logfile"; then
        HINTS+=("A VF is still claimed by another process (e.g. a running VM). Stop whatever is using it, then retry.")
    elif grep -qi 'Permission denied' "$logfile"; then
        HINTS+=("A sysfs/debugfs write was rejected as Permission denied -- confirm debugfs is mounted (mount -t debugfs none /sys/kernel/debug) and the script is actually running as root.")
    fi
}

HINTS=()

usage() {
    cat << EOF
Usage: $0 [OPTIONS]

Options:
    --pci-device DEVICE   PCI device to test against (e.g. 0000:00:02.0).
                          Auto-detected if not specified -- pass this
                          explicitly on multi-GPU systems.
    --vfs NUM             Number of VFs to provision during the test
                          (default: ${TEST_VFS})
    --force                Proceed even if a qemu-system-x86_64 process is
                          currently running (it is likely using a VF via
                          passthrough; disabling SR-IOV under it can break
                          that VM's GPU access)
    --debug               Show provision-sriov.sh's own verbose output live,
                          instead of just the itemized PASS/FAIL checklist
    -h, --help            Show this help message
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pci-device) PCI_DEVICE="$2"; shift 2 ;;
        --vfs) TEST_VFS="$2"; shift 2 ;;
        --force) FORCE="true"; shift ;;
        --debug) DEBUG="true"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

if [[ "$EUID" -ne 0 ]]; then
    echo "This script must be run as root (it calls provision-sriov.sh)." >&2
    exit 1
fi

# A running QEMU VM is very likely using a VF via passthrough right now; tearing
# down SR-IOV underneath it can break that VM's GPU access mid-flight. Found by
# running this against a sandbox that turned out to have a live VM on the GPU.
# `-f` (not `-x`) because /proc/<pid>/comm truncates to 15 chars ("qemu-system-x86"),
# so matching the full command line is what actually catches qemu-system-x86_64.
if [[ "$FORCE" != "true" ]] && pgrep -f qemu-system-x86_64 >/dev/null 2>&1; then
    echo "A qemu-system-x86_64 process is currently running -- it may be using a VF via passthrough." >&2
    echo "Disabling SR-IOV now could break that VM's GPU access. Stop it first, or pass --force to proceed anyway." >&2
    exit 1
fi

# --- Detect the target device up front so sysfs checks below don't have to
# --- re-implement provision-sriov.sh's own auto-detection logic.
if [[ -z "$PCI_DEVICE" ]]; then
    for dev in /sys/bus/pci/devices/*/sriov_totalvfs; do
        [[ -f "$dev" ]] || continue
        PCI_DEVICE="$(basename "$(dirname "$dev")")"
        break
    done
fi

if [[ -z "$PCI_DEVICE" ]]; then
    echo "No SR-IOV-capable PCI device found (no sriov_totalvfs file under /sys/bus/pci/devices)." >&2
    exit 1
fi

PCI_SYSFS="/sys/bus/pci/devices/${PCI_DEVICE}"
MAX_VFS="$(cat "${PCI_SYSFS}/sriov_totalvfs" 2>/dev/null || echo 0)"

if [[ "$TEST_VFS" -gt "$MAX_VFS" ]]; then
    echo "Requested ${TEST_VFS} VFs but ${PCI_DEVICE} supports a maximum of ${MAX_VFS}." >&2
    exit 1
fi

# Pick a profile whose max VF tier covers the device (dGPU profile goes up to
# 4, iGPU profile up to 7); use the iGPU one whenever the device supports more
# VFs than the dGPU profile defines, since that's what a real iGPU needs.
if [[ "$MAX_VFS" -gt 4 ]]; then
    PROFILE="${REPO_ROOT}/config/vgpu-profile/igpu-idv-profile.xml"
else
    PROFILE="${REPO_ROOT}/config/vgpu-profile/bmg-idv-profile.xml"
fi

ORIGINAL_NUMVFS="$(cat "${PCI_SYSFS}/sriov_numvfs" 2>/dev/null || echo 0)"

LOG_DIR="$(mktemp -d)"
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup_logs() { rm -rf "$LOG_DIR"; }
trap cleanup_logs EXIT

printf '\n%s\n' "============================================================"
printf 'Provision/Unprovision Test\n'
printf 'Device: %s | Max VFs: %s | Profile: %s\n' "$PCI_DEVICE" "$MAX_VFS" "$(basename "$PROFILE")"
printf 'Current VFs before test: %s (will be restored at the end)\n' "$ORIGINAL_NUMVFS"
printf '%s\n\n' "============================================================"

# Find the debugfs card directory the same way provision-sriov.sh does; this
# is static for the device, so it only needs to be resolved once.
dri_card=""
pci_real="$(readlink -f "$PCI_SYSFS" 2>/dev/null)"
for card_path in /sys/class/drm/card*; do
    [[ -L "${card_path}/device" ]] || continue
    if [[ "$(readlink -f "${card_path}/device" 2>/dev/null)" == "$pci_real" ]]; then
        dri_card="${card_path##*/card}"
        break
    fi
done

# Provision $1 VFs via provision-sriov.sh and check: exit code, sriov_numvfs
# reflects the request, and the last VF got a non-zero GGTT quota.
provision_and_verify() {
    local num_vfs="$1"
    local log="${LOG_DIR}/enable-${num_vfs}.log"

    if run_provision "$log" -n "$num_vfs" -c "$PROFILE" --pci-device "$PCI_DEVICE"; then
        log_result "Provision ${num_vfs} VFs" true
    else
        log_result "Provision ${num_vfs} VFs" false "see hint below"
        diagnose_failure "$log"
    fi

    local current_numvfs
    current_numvfs="$(cat "${PCI_SYSFS}/sriov_numvfs" 2>/dev/null || echo -1)"
    if [[ "$current_numvfs" == "$num_vfs" ]]; then
        log_result "VF Count" true "numvfs=${current_numvfs}"
    else
        log_result "VF Count" false "expected ${num_vfs}, got ${current_numvfs}"
    fi

    local vf_quota_ok="false" vf_quota_detail="vf${num_vfs} quota missing or zero"
    if [[ -n "$dri_card" ]]; then
        local gt_vf_dir quota
        for gt_vf_dir in "/sys/kernel/debug/dri/${dri_card}/gt0/vf${num_vfs}" "/sys/kernel/debug/dri/${dri_card}/vf${num_vfs}"; do
            if [[ -f "${gt_vf_dir}/ggtt_quota" ]]; then
                quota="$(cat "${gt_vf_dir}/ggtt_quota" 2>/dev/null || echo 0)"
                if [[ "$quota" -gt 0 ]]; then
                    vf_quota_ok="true"
                    vf_quota_detail="vf${num_vfs} quota=${quota}"
                fi
                break
            fi
        done
    fi
    log_result "GGTT Quota" "$vf_quota_ok" "$vf_quota_detail"
}

# --- Step 1: provision TEST_VFS VFs and verify ----------------------------
provision_and_verify "$TEST_VFS"

# --- Step 1b: also provision the device's maximum VF count and verify ----
if [[ "$MAX_VFS" != "$TEST_VFS" ]]; then
    provision_and_verify "$MAX_VFS"
fi

# --- Step 2: disable and verify cleanup -----------------------------------
disable_log="${LOG_DIR}/disable.log"
if run_provision "$disable_log" --disable --pci-device "$PCI_DEVICE"; then
    log_result "Disable SR-IOV" true
else
    log_result "Disable SR-IOV" false "see hint below"
    diagnose_failure "$disable_log"
fi

current_numvfs="$(cat "${PCI_SYSFS}/sriov_numvfs" 2>/dev/null || echo -1)"
if [[ "$current_numvfs" == "0" ]]; then
    log_result "VF Count" true "numvfs=0"
else
    log_result "VF Count" false "got ${current_numvfs}"
fi

# --- Step 3: restore the VF count that was active before this test -------
if [[ "$ORIGINAL_NUMVFS" -gt 0 ]]; then
    restore_log="${LOG_DIR}/restore.log"
    if run_provision "$restore_log" -n "$ORIGINAL_NUMVFS" -c "$PROFILE" --pci-device "$PCI_DEVICE"; then
        log_result "Restore Original VFs" true "${ORIGINAL_NUMVFS} VFs"
    else
        log_result "Restore Original VFs" false "see hint below"
        diagnose_failure "$restore_log"
    fi
else
    printf '[INFO] No VFs were active before this test; leaving SR-IOV disabled.\n'
fi

printf '\n%s\n' "============================================================"
printf 'Summary: %d Passed, %d Failed\n' "$PASSED" "$FAILED"
printf '%s\n\n' "============================================================"

if [[ ${#HINTS[@]} -gt 0 ]]; then
    printf 'Likely cause(s):\n'
    printf -- '- %s\n' "${HINTS[@]}" | sort -u
    printf '\n'
fi

[[ $FAILED -eq 0 ]]
exit $?

