#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.
#
# Real QEMU Launch Test
#
# Drives scripts/launch-vm.sh to launch a real throwaway QEMU VM, using the
# real IDV display mode (-display gtk,gl=on,...), with a real SR-IOV VF
# passed through, confirms the process starts and its monitor responds,
# then shuts it down and cleans up.
#
# This MUTATES live GPU/host state (provisions a VF if none is active, adds
# hugepages for the duration of the test, binds a VF to vfio-pci, grants root
# X11 access via xhost) and requires root. Only run this against a GPU (and
# desktop session) that is safe to reconfigure right now.
#
# Usage: sudo ./qemu-launch-test.sh [--pci-device DEVICE] [--debug]

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROVISION_SCRIPT="${REPO_ROOT}/scripts/provision-sriov.sh"
LAUNCH_SCRIPT="${REPO_ROOT}/scripts/launch-vm.sh"

PASSED=0
FAILED=0
PCI_DEVICE=""
DEBUG="false"
WE_PROVISIONED="false"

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

usage() {
    cat << EOF
Usage: $0 [OPTIONS]

Options:
    --pci-device DEVICE   PCI device to test against (e.g. 0000:00:02.0).
                          Auto-detected if not specified.
    --debug               Show scripts/launch-vm.sh and provision-sriov.sh's
                          own verbose output live.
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

if [[ "$EUID" -ne 0 ]]; then
    echo "This script must be run as root (it calls provision-sriov.sh and launch-vm.sh)." >&2
    exit 1
fi

if pgrep -f qemu-system-x86_64 >/dev/null 2>&1; then
    echo "A qemu-system-x86_64 process is already running -- it may be using the only available VF." >&2
    echo "Stop it first so this test has a free VF to passthrough to its own throwaway VM." >&2
    exit 1
fi

run_quiet() {
    local logfile="$1"
    shift
    if [[ "$DEBUG" == "true" ]]; then
        "$@" 2>&1 | tee "$logfile"
        return "${PIPESTATUS[0]}"
    fi
    "$@" > "$logfile" 2>&1
}

# IDV (-display gtk,...) needs a real X11 display. Direct-QEMU launches (no
# --virsh) don't get launch-vm.sh's grant_idv_display_access() -- that's only
# called for libvirt domains -- so a caller running as root (like this test,
# or ui/app.py's create_vm route) must recover DISPLAY/XAUTHORITY from the
# invoking desktop session and grant root X11 access itself.
#
# Returns 1 (and leaves DISPLAY unset) when no desktop session is found, so
# the caller can fall back to a headless display mode instead of launching
# IDV with no display to attach to -- this script needs to work both on edge
# hosts with a physical display and on headless CI/SSH-only boxes.
grant_idv_display_access() {
    if [[ -z "${DISPLAY:-}" && -n "${SUDO_USER:-}" ]]; then
        local pid env_content=""
        while IFS= read -r pid; do
            env_content=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null)
            grep -q "^DISPLAY=" <<< "$env_content" && break
            env_content=""
        done < <(pgrep -u "$SUDO_USER" 2>/dev/null)
        if [[ -n "$env_content" ]]; then
            local v val
            for v in DISPLAY XAUTHORITY; do
                val=$(grep "^${v}=" <<< "$env_content" | head -1 | cut -d= -f2-)
                [[ -n "$val" ]] && export "${v}=${val}"
            done
        fi
    fi
    [[ -z "${DISPLAY:-}" ]] && return 1
    if command -v xhost &>/dev/null; then
        xhost +si:localuser:root &>/dev/null || true
    fi
    return 0
}

WORK_DIR="$(mktemp -d)"
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup() {
    [[ -n "${LAUNCH_SCRIPT_PID:-}" ]] && kill -0 "$LAUNCH_SCRIPT_PID" 2>/dev/null && wait "$LAUNCH_SCRIPT_PID" 2>/dev/null
    if [[ "$WE_PROVISIONED" == "true" ]]; then
        bash "$PROVISION_SCRIPT" --disable --pci-device "$PCI_DEVICE" > "${WORK_DIR}/final-disable.log" 2>&1
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# --- Detect the target device and its current VF state -------------------
if [[ -z "$PCI_DEVICE" ]]; then
    for dev in /sys/bus/pci/devices/*/sriov_totalvfs; do
        [[ -f "$dev" ]] || continue
        PCI_DEVICE="$(basename "$(dirname "$dev")")"
        break
    done
fi
if [[ -z "$PCI_DEVICE" ]]; then
    echo "No SR-IOV-capable PCI device found." >&2
    exit 1
fi
PCI_SYSFS="/sys/bus/pci/devices/${PCI_DEVICE}"
MAX_VFS="$(cat "${PCI_SYSFS}/sriov_totalvfs" 2>/dev/null || echo 0)"

if [[ "$MAX_VFS" -gt 4 ]]; then
    PROFILE="${REPO_ROOT}/config/vgpu-profile/igpu-idv-profile.xml"
else
    PROFILE="${REPO_ROOT}/config/vgpu-profile/bmg-idv-profile.xml"
fi

# Prefer the real IDV display mode when a desktop session is available (the
# toolkit's actual primary use case); fall back to headless spice-gtk on a
# server/CI box with no X11 session, rather than failing the whole test for
# an environment reason unrelated to whether QEMU itself launches correctly.
#
# Both choices also depend on how qemu-system-x86_64 itself was built: a
# minimal/stripped package can lack GTK and/or SPICE support entirely, so
# check for that too instead of assuming and letting the launch fail later
# with no clear reason why.
qemu_has_gtk="false"
qemu-system-x86_64 -display help 2>/dev/null | grep -qx "gtk" && qemu_has_gtk="true"
qemu_has_spice="false"
qemu-system-x86_64 -spice help >/dev/null 2>&1 && qemu_has_spice="true"

if grant_idv_display_access && [[ "$qemu_has_gtk" == "true" ]]; then
    DISPLAY_MODE="idv"
elif [[ "$qemu_has_spice" == "true" ]]; then
    DISPLAY_MODE="spice-gtk"
else
    echo "This qemu-system-x86_64 build supports neither GTK (idv) nor SPICE (spice-gtk) display output." >&2
    echo "Install a qemu-system-x86 package built with GTK/SPICE support to run this test." >&2
    exit 1
fi

printf '\n%s\n' "============================================================"
printf 'QEMU Launch Test\n'
printf 'Device: %s | Max VFs: %s | Display mode: %s\n' "$PCI_DEVICE" "$MAX_VFS" "$DISPLAY_MODE"
printf '%s\n\n' "============================================================"
if [[ "$DISPLAY_MODE" == "spice-gtk" ]]; then
    printf '[INFO] No X11 desktop session found for %s -- falling back to headless spice-gtk.\n\n' "${SUDO_USER:-root}"
fi

current_numvfs="$(cat "${PCI_SYSFS}/sriov_numvfs" 2>/dev/null || echo 0)"
if [[ "$current_numvfs" -eq 0 ]]; then
    if run_quiet "${WORK_DIR}/provision.log" bash "$PROVISION_SCRIPT" -n 1 -c "$PROFILE" --pci-device "$PCI_DEVICE"; then
        WE_PROVISIONED="true"
        log_result "VF Available" true "provisioned 1 VF for this test"
    else
        log_result "VF Available" false "provision-sriov.sh -n 1 failed, see ${WORK_DIR}/provision.log"
        printf '\n%s\nSummary: %d Passed, %d Failed\n%s\n\n' "============================================================" "$PASSED" "$FAILED" "============================================================"
        exit 1
    fi
else
    log_result "VF Available" true "reusing the ${current_numvfs} VF(s) already provisioned"
fi

# --- Resolve which lspci list-index is the VF, never the PF --------------
# launch-vm.sh's get_gpu_vf_device() indexes directly into this list, so vm
# id=0 would mean "pass through the PF itself" -- that must never happen.
mapfile -t vga_devices < <(lspci -D | grep -i 'vga' | grep -i intel | awk '{print $1}')
vf_index=-1
for i in "${!vga_devices[@]}"; do
    if [[ "${vga_devices[$i]}" != "$PCI_DEVICE" ]]; then
        vf_index=$i
        break
    fi
done

if [[ "$vf_index" -lt 0 ]]; then
    log_result "VF Resolved" false "only the PF (${PCI_DEVICE}) appears in lspci's VGA device list"
    printf '\n%s\nSummary: %d Passed, %d Failed\n%s\n\n' "============================================================" "$PASSED" "$FAILED" "============================================================"
    exit 1
fi
vf_bdf="${vga_devices[$vf_index]}"
if [[ "$vf_bdf" == "$PCI_DEVICE" ]]; then
    echo "Refusing to continue: resolved VF address equals the PF address (${PCI_DEVICE}). Aborting before passing through the host's own GPU." >&2
    exit 1
fi

# --- Build a throwaway VM: scratch disk + minimal standalone XML config --
DISK_PATH="${WORK_DIR}/scratch.img"
qemu-img create -f raw "$DISK_PATH" 512M > "${WORK_DIR}/qemu-img.log" 2>&1

find_free_port() {
    local port
    for port in $(seq "$1" "$2"); do
        if ! (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
            echo "$port"
            return 0
        fi
        exec 3<&- 2>/dev/null
    done
    return 1
}
SSH_PORT="$(find_free_port 13300 13399)"
MONITOR_PORT="$(find_free_port 13400 13499)"

VM_CONFIG="${WORK_DIR}/vm-config.xml"
cat > "$VM_CONFIG" <<XML
<vm_configuration>
    <virtual_machines>
        <vm id="${vf_index}">
            <name>qemu-launch-test</name>
            <os_type>ubuntu</os_type>
            <memory_size>512</memory_size>
            <cpu_cores>1</cpu_cores>
            <cpu_threads>1</cpu_threads>
            <mac_address>EE:DD:BB:FE:ED:01</mac_address>
            <disk_path>${DISK_PATH}</disk_path>
            <ssh_port>${SSH_PORT}</ssh_port>
            <monitor_port>${MONITOR_PORT}</monitor_port>
            <vm_pid>${WORK_DIR}/qemu.pid</vm_pid>
            <description>Throwaway VM for qemu-launch-test.sh</description>
            <display_configuration>
                <display_mode>${DISPLAY_MODE}</display_mode>
            </display_configuration>
        </vm>
    </virtual_machines>
</vm_configuration>
XML

# --- Launch: launch-vm.sh blocks on `wait` for the whole VM lifetime, so
# --- run it in the background and poll for the pidfile it writes.
launch_log="${WORK_DIR}/launch.log"
run_quiet "$launch_log" bash "$LAUNCH_SCRIPT" -c "$VM_CONFIG" -d "$vf_index" &
LAUNCH_SCRIPT_PID=$!

qemu_pid=""
for _ in $(seq 1 20); do
    if [[ -s "${WORK_DIR}/qemu.pid" ]]; then
        qemu_pid="$(cat "${WORK_DIR}/qemu.pid" 2>/dev/null)"
        [[ -n "$qemu_pid" ]] && kill -0 "$qemu_pid" 2>/dev/null && break
    fi
    sleep 0.5
done

if [[ -n "$qemu_pid" ]] && kill -0 "$qemu_pid" 2>/dev/null; then
    log_result "QEMU Process Started" true "pid=${qemu_pid}"
else
    log_result "QEMU Process Started" false "no pidfile/process after 10s, see ${launch_log}"
fi

if [[ -n "$qemu_pid" ]]; then
    sleep 3
    if kill -0 "$qemu_pid" 2>/dev/null; then
        log_result "QEMU Process Alive" true
    else
        log_result "QEMU Process Alive" false "exited early, see ${launch_log}"
    fi
fi

# Minimal bash-only QEMU HMP monitor client (no nc/socat dependency).
query_monitor() {
    local port="$1" cmd="$2" fd reply=""
    exec {fd}<>"/dev/tcp/127.0.0.1/${port}" 2>/dev/null || return 1
    read -r -t 1 -u "$fd" _ || true
    printf '%s\n' "$cmd" >&"$fd" || { exec {fd}<&-; return 1; }
    local line
    while IFS= read -r -t 1 -u "$fd" line; do
        reply+="${line}"$'\n'
    done
    exec {fd}<&-
    printf '%s' "$reply"
}

monitor_ok="false"
monitor_detail="no response to \"info status\""
if [[ -n "$qemu_pid" ]]; then
    reply="$(query_monitor "$MONITOR_PORT" "info status" 2>/dev/null)"
    if [[ "$reply" == *"qemu"* || -n "$reply" ]]; then
        monitor_ok="true"
        monitor_detail="$(printf '%s' "$reply" | grep -m1 '^VM status:' | tr -d '\r')"
        [[ -z "$monitor_detail" ]] && monitor_detail="responded to \"info status\""
    fi
fi
log_result "QEMU Monitor" "$monitor_ok" "$monitor_detail"

shutdown_ok="false"
if [[ -n "$qemu_pid" ]]; then
    query_monitor "$MONITOR_PORT" "quit" >/dev/null 2>&1
    for _ in $(seq 1 10); do
        kill -0 "$qemu_pid" 2>/dev/null || { shutdown_ok="true"; break; }
        sleep 0.5
    done
    if [[ "$shutdown_ok" != "true" ]]; then
        kill -TERM "$qemu_pid" 2>/dev/null
        sleep 1
        kill -0 "$qemu_pid" 2>/dev/null || shutdown_ok="true"
    fi
fi
log_result "QEMU Shutdown" "$shutdown_ok"

printf '\n%s\n' "============================================================"
printf 'Summary: %d Passed, %d Failed\n' "$PASSED" "$FAILED"
printf '%s\n\n' "============================================================"

[[ $FAILED -eq 0 ]]
exit $?

