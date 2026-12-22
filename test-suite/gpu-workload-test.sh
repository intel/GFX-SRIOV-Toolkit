#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.
#
# GPU Workload Test
#
# Unlike validate-environment.sh (which only checks driver/capability
# *presence*), this script actually runs a short GPU workload and checks the
# result came from the Intel GPU rather than a silent software fallback
# (llvmpipe/swrast). Requires real GPU hardware -- not runnable in hosted CI.
#
# Usage: ./gpu-workload-test.sh

set -u

PASSED=0
FAILED=0
SKIPPED=0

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

    if [[ -n "$details" ]]; then
        printf ' (%s)' "$details"
    fi
    printf '\n'
}

log_skip() {
    local check_name="$1"
    local details="${2:-}"
    printf '[SKIP] %s' "$check_name"
    SKIPPED=$((SKIPPED + 1))
    if [[ -n "$details" ]]; then
        printf ' (%s)' "$details"
    fi
    printf '\n'
}

run_cmd() {
    local cmd="$1"
    if command -v timeout >/dev/null 2>&1; then
        timeout 20s bash -c "$cmd"
    else
        bash -c "$cmd"
    fi
}

# Asks before installing anything -- never silently escalates with sudo.
# Returns 1 (no install) if not run from an interactive terminal or declined.
prompt_install() {
    local pkg="$1"
    [[ -t 0 ]] || return 1
    local reply
    read -r -p "${pkg} not installed. Install it now via 'sudo apt-get install -y ${pkg}'? [y/N] " reply
    [[ "$reply" =~ ^[Yy]$ ]] || return 1
    sudo apt-get install -y "$pkg" >/dev/null 2>&1
}

# Recovers DISPLAY/XAUTHORITY from an existing desktop session when running
# headless over SSH with no DISPLAY forwarded. Only sees processes owned by
# the current user, so this only works when SSH'd in as the same user who is
# logged into the local desktop session -- a no-op if DISPLAY is already set.
detect_display() {
    [[ -n "${DISPLAY:-}" ]] && return 0

    local pid env_content display_val xauth_val
    for pid in /proc/[0-9]*; do
        env_content=$(tr '\0' '\n' 2>/dev/null < "${pid}/environ") || continue
        display_val=$(grep '^DISPLAY=' <<< "$env_content" | head -1 | cut -d= -f2-)
        [[ -n "$display_val" ]] || continue
        xauth_val=$(grep '^XAUTHORITY=' <<< "$env_content" | head -1 | cut -d= -f2-)
        export DISPLAY="$display_val"
        [[ -n "$xauth_val" ]] && export XAUTHORITY="$xauth_val"
        return 0
    done
    return 1
}

# --- OpenGL: render a frame and check the renderer string isn't a software fallback ---
check_opengl_renders_on_gpu() {
    if ! command -v glxinfo >/dev/null 2>&1; then
        if ! (prompt_install mesa-utils && command -v glxinfo >/dev/null 2>&1); then
            log_skip "OpenGL GPU render" "glxinfo not installed (apt install mesa-utils)"
            return
        fi
    fi
    if [[ -z "${DISPLAY:-}" ]]; then
        log_skip "OpenGL GPU render" "no DISPLAY set, cannot open a GL context"
        return
    fi

    local renderer
    renderer=$(run_cmd "glxinfo -B 2>/dev/null | grep -i 'OpenGL renderer'" || true)

    if [[ -z "$renderer" ]]; then
        log_result "OpenGL GPU render" false "glxinfo produced no renderer string"
        return
    fi
    if echo "$renderer" | grep -qiE 'llvmpipe|softpipe|swrast'; then
        log_result "OpenGL GPU render" false "rendered on software fallback: ${renderer}"
        return
    fi
    if echo "$renderer" | grep -qi 'intel'; then
        log_result "OpenGL GPU render" true "${renderer}"
        return
    fi

    log_result "OpenGL GPU render" false "unexpected renderer: ${renderer}"
}

# --- VA-API: confirm the Intel Media Driver (iHD) is the active decode/encode driver ---
check_vaapi_driver_is_intel() {
    if ! command -v vainfo >/dev/null 2>&1; then
        log_skip "VA-API driver" "vainfo not installed (apt install vainfo)"
        return
    fi

    local output
    output=$(run_cmd "vainfo 2>&1" || true)

    if echo "$output" | grep -qi 'iHD driver'; then
        local profile_count
        profile_count=$(echo "$output" | grep -c 'VAProfile' || true)
        log_result "VA-API driver" true "iHD driver active, ${profile_count} profiles reported"
        return
    fi

    log_result "VA-API driver" false "iHD (Intel Media Driver) not active: ${output}"
}

# --- OpenCL: confirm an Intel GPU compute device is actually enumerated ---
check_opencl_gpu_device() {
    if ! command -v clinfo >/dev/null 2>&1; then
        log_skip "OpenCL GPU device" "clinfo not installed (apt install clinfo)"
        return
    fi

    local output
    output=$(run_cmd "clinfo 2>/dev/null" || true)

    if [[ -z "$output" ]]; then
        log_result "OpenCL GPU device" false "clinfo produced no output"
        return
    fi
    if echo "$output" | grep -qi 'Intel.*Graphics\|Intel.*GPU'; then
        log_result "OpenCL GPU device" true "Intel GPU compute device found"
        return
    fi

    log_result "OpenCL GPU device" false "no Intel GPU compute device enumerated"
}

# --- glxgears: run a short real render workload and check it produced a non-zero FPS ---
check_glxgears_workload() {
    if ! command -v glxgears >/dev/null 2>&1; then
        if ! (prompt_install mesa-utils && command -v glxgears >/dev/null 2>&1); then
            log_skip "glxgears render workload" "glxgears not installed (apt install mesa-utils)"
            return
        fi
    fi
    if [[ -z "${DISPLAY:-}" ]]; then
        log_skip "glxgears render workload" "no DISPLAY set, cannot open a GL context"
        return
    fi

    local output fps
    output=$(timeout 6s glxgears -display "$DISPLAY" 2>&1 || true)
    fps=$(echo "$output" | grep -oP '[0-9.]+(?= FPS)' | tail -1)

    if [[ -z "$fps" ]]; then
        log_result "glxgears render workload" false "no FPS reported in 6s"
        return
    fi
    if [[ "${fps%.*}" -le 0 ]]; then
        log_result "glxgears render workload" false "FPS was 0"
        return
    fi

    log_result "glxgears render workload" true "${fps} FPS"
}

run_all_checks() {
    printf '\n%s\n' "============================================================"
    printf 'GPU Workload Test\n'
    printf '%s\n\n' "============================================================"

    if [[ -z "${DISPLAY:-}" ]] && detect_display; then
        printf '[INFO] No DISPLAY set -- recovered %s from an existing desktop session.\n\n' "$DISPLAY"
    fi

    check_opengl_renders_on_gpu
    check_vaapi_driver_is_intel
    check_opencl_gpu_device
    check_glxgears_workload

    printf '\n%s\n' "============================================================"
    printf 'Summary: %d Passed, %d Failed, %d Skipped\n' "$PASSED" "$FAILED" "$SKIPPED"
    printf '%s\n\n' "============================================================"

    [[ $FAILED -eq 0 ]]
}

main() {
    if [[ "$(uname -s)" != "Linux" ]]; then
        printf 'Error: This script is designed to run on Linux/Ubuntu systems\n'
        exit 1
    fi

    run_all_checks
    exit $?
}

main "$@"

