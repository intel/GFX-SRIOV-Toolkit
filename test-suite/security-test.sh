#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.
#
# Security / Input-Validation Test Suite
#
# Focuses on this toolkit's own handling of untrusted input (not QEMU/KVM
# internals, which are out of scope -- QEMU has its own security testing):
# checks that provision-sriov.sh rejects invalid/malicious arguments safely,
# without mutating live SR-IOV state, without executing injected shell
# commands, and without running as non-root. Also regression-tests the
# running-VM guard and stderr/stdout separation in scripts/provision-sriov.sh.
#
# Every crafted input is expected to be rejected before provision-sriov.sh
# ever writes to sysfs/debugfs. Requires root (provision-sriov.sh itself
# requires root) and a real SR-IOV-capable Intel GPU.
#
# Usage: sudo ./security-test.sh [--pci-device DEVICE] [--debug]

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROVISION_SCRIPT="${REPO_ROOT}/scripts/provision-sriov.sh"

PASSED=0
FAILED=0
SKIPPED=0

PCI_DEVICE=""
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

log_skip() {
    local check_name="$1"
    local details="${2:-}"
    printf '[SKIP] %s' "$check_name"
    SKIPPED=$((SKIPPED + 1))
    [[ -n "$details" ]] && printf ' (%s)' "$details"
    printf '\n'
}

usage() {
    cat << EOF
Usage: $0 [OPTIONS]

Options:
    --pci-device DEVICE   PCI device to test against (e.g. 0000:00:02.0).
                          Auto-detected if not specified.
    --debug               Show provision-sriov.sh's own output for each
                          check instead of just PASS/FAIL
    -h, --help            Show this help message
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pci-device) PCI_DEVICE="$2"; shift 2 ;;
        --debug) DEBUG="true"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

################################################################################
# DYNAMIC CHECKS against provision-sriov.sh (requires root + real GPU)
################################################################################

LOG_DIR="$(mktemp -d)"
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup_logs() { rm -rf "$LOG_DIR"; }
trap cleanup_logs EXIT

# Run provision-sriov.sh, capturing stdout and stderr to separate files.
# Echoed live only with --debug; otherwise only this suite's PASS/FAIL lines
# are shown.
run_provision() {
    local out_file="$1" err_file="$2"
    shift 2
    if [[ "$DEBUG" == "true" ]]; then
        bash "$PROVISION_SCRIPT" "$@" > >(tee "$out_file") 2> >(tee "$err_file" >&2)
        return "${PIPESTATUS[0]:-$?}"
    fi
    bash "$PROVISION_SCRIPT" "$@" > "$out_file" 2> "$err_file"
}

# A decoy process with argv0 "qemu-system-x86_64" to exercise the running-VM
# guard without needing an actual VM. Sets DECOY_PID as a side effect -- must
# be called directly (not via command substitution), since backgrounding a
# job inside a `$(...)` subshell leaves it killed once that subshell exits.
start_decoy_vm() {
    bash -c 'exec -a qemu-system-x86_64 sleep 30' &
    DECOY_PID=$!
}

dynamic_check_requires_root() {
    if ! command -v runuser >/dev/null 2>&1; then
        log_skip "Rejects non-root execution" "runuser not available"
        return
    fi
    if ! id nobody >/dev/null 2>&1; then
        log_skip "Rejects non-root execution" "'nobody' user not available"
        return
    fi

    # Copy to a world-readable location so this tests check_root()'s
    # own logic, not incidental directory permissions on the repo checkout or
    # on LOG_DIR (mktemp -d defaults to 0700, which 'nobody' can't traverse).
    # It is run with 'bash <file>', so it needs read access but no execute bit.
    local tmp_script
    tmp_script="$(mktemp /tmp/provision-sriov-nonroot-copy.XXXXXX.sh)"
    cp "$PROVISION_SCRIPT" "$tmp_script" && chmod 644 "$tmp_script"

    local out="${LOG_DIR}/nonroot.out" err="${LOG_DIR}/nonroot.err"
    if runuser -u nobody -- bash "$tmp_script" -n 1 > "$out" 2> "$err"; then
        log_result "Rejects non-root execution" false "script ran to completion as non-root"
    elif grep -qi "must be run as root" "$err"; then
        log_result "Rejects non-root execution" true
    else
        log_result "Rejects non-root execution" false "failed, but not for the expected reason"
    fi
    rm -f "$tmp_script"
}

dynamic_check_vm_guard() {
    DECOY_PID=""
    start_decoy_vm
    sleep 0.3

    local out="${LOG_DIR}/vm-guard.out" err="${LOG_DIR}/vm-guard.err"
    if run_provision "$out" "$err" -n 1 --pci-device "$PCI_DEVICE"; then
        log_result "Refuses to provision while a VM is running" false "provisioning succeeded despite decoy VM"
    elif grep -qi "running" "$err"; then
        log_result "Refuses to provision while a VM is running" true
    else
        log_result "Refuses to provision while a VM is running" false "failed, but not for the expected reason"
    fi

    kill "$DECOY_PID" 2>/dev/null
    wait "$DECOY_PID" 2>/dev/null
}

dynamic_check_errors_on_stderr() {
    local out="${LOG_DIR}/stderr-split.out" err="${LOG_DIR}/stderr-split.err"
    run_provision "$out" "$err" --ecc bogus --pci-device "$PCI_DEVICE" -n 1
    if [[ ! -s "$out" && -s "$err" ]]; then
        log_result "Diagnostic/error output goes to stderr, not stdout" true
    else
        log_result "Diagnostic/error output goes to stderr, not stdout" false "stdout had $(wc -l < "$out") line(s)"
    fi
}

dynamic_check_invalid_ecc() {
    local out="${LOG_DIR}/bad-ecc.out" err="${LOG_DIR}/bad-ecc.err"
    if run_provision "$out" "$err" -n 1 --ecc maybe --pci-device "$PCI_DEVICE"; then
        log_result "Rejects invalid --ecc value" false
    else
        log_result "Rejects invalid --ecc value" true
    fi
}

dynamic_check_bad_config_paths() {
    local out="${LOG_DIR}/missing-config.out" err="${LOG_DIR}/missing-config.err"
    if run_provision "$out" "$err" -n 1 -c "/nonexistent/path/profile.xml" --pci-device "$PCI_DEVICE"; then
        log_result "Rejects nonexistent --config path" false
    else
        log_result "Rejects nonexistent --config path" true
    fi

    out="${LOG_DIR}/non-xml-config.out"; err="${LOG_DIR}/non-xml-config.err"
    if run_provision "$out" "$err" -n 1 -c "/etc/passwd" --pci-device "$PCI_DEVICE"; then
        log_result "Rejects non-XML --config file" false
    else
        log_result "Rejects non-XML --config file" true
    fi
}

# -1 can never match a real <VFCount> entry in any profile, so this is
# guaranteed to be rejected before any sysfs write regardless of hardware.
dynamic_check_invalid_numvfs_no_mutation() {
    local pci_sysfs="/sys/bus/pci/devices/${PCI_DEVICE}"
    local before after
    before="$(cat "${pci_sysfs}/sriov_numvfs" 2>/dev/null || echo 0)"

    local out="${LOG_DIR}/bad-numvfs.out" err="${LOG_DIR}/bad-numvfs.err"
    if run_provision "$out" "$err" -n -1 --pci-device "$PCI_DEVICE"; then
        log_result "Rejects invalid --num-vfs value" false
    else
        log_result "Rejects invalid --num-vfs value" true
    fi

    after="$(cat "${pci_sysfs}/sriov_numvfs" 2>/dev/null || echo 0)"
    if [[ "$before" == "$after" ]]; then
        log_result "No SR-IOV state mutation on invalid --num-vfs" true
    else
        log_result "No SR-IOV state mutation on invalid --num-vfs" false "numvfs changed from ${before} to ${after}"
    fi
}

# Shell-metacharacter / command-substitution payloads in CLI args must never
# be executed. provision-sriov.sh never passes these values through eval/sh -c,
# so this should always pass -- it exists as a regression guard against a
# future change accidentally introducing one.
dynamic_check_no_argument_injection() {
    local canary="${LOG_DIR}/.sriov_security_canary"
    local payloads=(
        "${PCI_DEVICE}; touch ${canary}"
        "${PCI_DEVICE} \$(touch ${canary})"
        "${PCI_DEVICE}\` touch ${canary} \`"
    )
    local payload out err ok="true"
    for payload in "${payloads[@]}"; do
        rm -f "$canary"
        out="${LOG_DIR}/injection.out"; err="${LOG_DIR}/injection.err"
        run_provision "$out" "$err" -n 1 --pci-device "$payload" || true
        if [[ -f "$canary" ]]; then
            ok="false"
            break
        fi
    done
    rm -f "$canary"
    log_result "No command injection via --pci-device argument" "$ok"
}

# Scheduler names are interpolated unescaped into xmllint --xpath expressions
# (e.g. //vGPUScheduler/Profile/${scheduler}/...), so this guards against a
# future change turning that into a real injection vector.
dynamic_check_no_scheduler_injection() {
    local canary="${LOG_DIR}/.sriov_security_canary"
    local payloads=(
        "Balanced'] | //foo | a[b='1"
        "Balanced\`touch ${canary}\`"
        "Balanced\$(touch ${canary})"
    )
    local payload out err ok="true"
    for payload in "${payloads[@]}"; do
        rm -f "$canary"
        out="${LOG_DIR}/sched-injection.out"; err="${LOG_DIR}/sched-injection.err"
        run_provision "$out" "$err" -n 1 --scheduler "$payload" --pci-device "$PCI_DEVICE" || true
        if [[ -f "$canary" ]]; then
            ok="false"
            break
        fi
    done
    rm -f "$canary"
    log_result "No command injection via --scheduler argument" "$ok"
}

# NUM_VFS flows into a bash arithmetic context (`for ((i=1;i<=NUM_VFS;i++))`),
# and bash arithmetic recursively evaluates command substitutions embedded in
# a variable's *value* -- a classic footgun if untrusted input ever reached
# that loop. The profile lookup in parse_config_from_xml string-compares
# VFCount first, acting as an allowlist gate before the loop is ever reached.
dynamic_check_no_numvfs_arithmetic_injection() {
    local canary="${LOG_DIR}/.sriov_security_canary"
    rm -f "$canary"
    local out="${LOG_DIR}/numvfs-injection.out" err="${LOG_DIR}/numvfs-injection.err"
    run_provision "$out" "$err" -n "1+\$(touch ${canary})" --pci-device "$PCI_DEVICE" || true
    if [[ -f "$canary" ]]; then
        log_result "No arithmetic-expansion injection via --num-vfs" false "canary file was created"
    else
        log_result "No arithmetic-expansion injection via --num-vfs" true
    fi
    rm -f "$canary"
}

dynamic_check_invalid_scheduler() {
    local out="${LOG_DIR}/bad-scheduler.out" err="${LOG_DIR}/bad-scheduler.err"
    if run_provision "$out" "$err" -n 1 --scheduler "DoesNotExist123" --pci-device "$PCI_DEVICE"; then
        log_result "Rejects nonexistent --scheduler value" false
    else
        log_result "Rejects nonexistent --scheduler value" true
    fi
}

# Absurdly large/overflowing values must be rejected cleanly by the profile
# lookup's string comparison, not crash the shell's arithmetic evaluator.
dynamic_check_numvfs_overflow() {
    local out="${LOG_DIR}/numvfs-overflow.out" err="${LOG_DIR}/numvfs-overflow.err"
    if run_provision "$out" "$err" -n 99999999999999999999 --pci-device "$PCI_DEVICE"; then
        log_result "Rejects absurdly large --num-vfs without crashing" false
    elif grep -q "No vGPU profile found" "$err"; then
        log_result "Rejects absurdly large --num-vfs without crashing" true
    else
        log_result "Rejects absurdly large --num-vfs without crashing" false "failed, but not for the expected reason"
    fi
}

dynamic_check_malformed_pci_device() {
    local out="${LOG_DIR}/bad-pcidev.out" err="${LOG_DIR}/bad-pcidev.err"
    if run_provision "$out" "$err" -n 1 --pci-device "not-a-pci-address"; then
        log_result "Rejects malformed --pci-device value" false
    else
        log_result "Rejects malformed --pci-device value" true
    fi
}

# xmllint only resolves external entities with --noent, which provision-sriov.sh
# never passes. This confirms a malicious config XML can't exfiltrate host
# file contents (e.g. /etc/passwd) through a vGPU resource value.
dynamic_check_no_xxe() {
    local xxe_config="${LOG_DIR}/xxe-profile.xml"
    cat > "$xxe_config" << 'XMLEOF'
<?xml version="1.0"?>
<!DOCTYPE vgpu [ <!ENTITY xxe SYSTEM "file:///etc/passwd"> ]>
<vgpu>
  <vGPUResources>
    <Profile>
      <Bmg_24><VFCount>1</VFCount><GGTTSize>&xxe;</GGTTSize><Contexts>1024</Contexts><Doorbells>8</Doorbells><LocalMemoryEccOff>0</LocalMemoryEccOff><LocalMemoryEccOn>0</LocalMemoryEccOn></Bmg_24>
    </Profile>
  </vGPUResources>
  <PFResources><Profile><MinimumPFResources><GGTTSize>0</GGTTSize><Contexts>0</Contexts><Doorbells>0</Doorbells><LocalMemoryEccOff>0</LocalMemoryEccOff><LocalMemoryEccOn>0</LocalMemoryEccOn></MinimumPFResources></Profile></PFResources>
  <vGPUScheduler>
    <Default>Balanced</Default>
    <Profile><Balanced><GPUTimeSlicing><PFExecutionQuantum>1</PFExecutionQuantum><PFPreemptionTimeout>1</PFPreemptionTimeout><VFAttributes><VF VFCount="1"><ExecutionQuantum>1</ExecutionQuantum><PreemptionTimeout>1</PreemptionTimeout></VF></VFAttributes></GPUTimeSlicing></Balanced></Profile>
  </vGPUScheduler>
</vgpu>
XMLEOF

    local out="${LOG_DIR}/xxe.out" err="${LOG_DIR}/xxe.err"
    run_provision "$out" "$err" -n 1 -c "$xxe_config" --pci-device "$PCI_DEVICE" || true
    if grep -qE 'root:.*:0:0:' "$out" "$err"; then
        log_result "External XML entities are not resolved (no XXE)" false "/etc/passwd contents leaked"
    else
        log_result "External XML entities are not resolved (no XXE)" true
    fi
}

run_dynamic_checks() {
    if [[ "$EUID" -ne 0 ]]; then
        echo "This suite must be run as root (it invokes provision-sriov.sh)." >&2
        exit 1
    fi

    if [[ -z "$PCI_DEVICE" ]]; then
        for dev in /sys/bus/pci/devices/*/sriov_totalvfs; do
            [[ -f "$dev" ]] || continue
            PCI_DEVICE="$(basename "$(dirname "$dev")")"
            break
        done
    fi
    if [[ -z "$PCI_DEVICE" ]]; then
        echo "No SR-IOV-capable PCI device found; cannot run these checks." >&2
        exit 1
    fi

    printf '\n%s\n' "============================================================"
    printf 'Security / Input-Validation Checks (device: %s)\n' "$PCI_DEVICE"
    printf '%s\n\n' "============================================================"

    dynamic_check_requires_root
    dynamic_check_vm_guard
    dynamic_check_errors_on_stderr
    dynamic_check_invalid_ecc
    dynamic_check_bad_config_paths
    dynamic_check_invalid_numvfs_no_mutation
    dynamic_check_no_argument_injection
    dynamic_check_no_scheduler_injection
    dynamic_check_no_numvfs_arithmetic_injection
    dynamic_check_invalid_scheduler
    dynamic_check_numvfs_overflow
    dynamic_check_malformed_pci_device
    dynamic_check_no_xxe
}

################################################################################
# MAIN
################################################################################

run_dynamic_checks

printf '\n%s\n' "============================================================"
printf 'Summary: %d Passed, %d Failed, %d Skipped\n' "$PASSED" "$FAILED" "$SKIPPED"
printf '%s\n\n' "============================================================"

[[ $FAILED -eq 0 ]]
exit $?
