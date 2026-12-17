#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.
#
# Push To VM Script
#
# Description:
#   Copies files from the host into running guests over SSH/SCP. Without --src a
#   Windows guest receives the toolkit's guest/windows/ scripts (windows-bootstrap-update.bat,
#   workload launchers, ...) in C:\workloads, which run-workload.sh expects.
#
#   The guest needs an SSH server; on a fresh Windows guest enable it once from
#   the VM console with guest/windows/windows-bootstrap-update.bat (option 6).
#
# Usage:
#   ./push-to-vm.sh -c <config.xml> [-d <vm-id>|all] [-s <path>] [-t <dir>] [options]
#
#   -c, --config FILE      VM XML configuration file (required)
#   -d, --vm-id ID         VM ID to push to, or 'all' (default: all)
#   -s, --src PATH         File or directory to push; a directory's contents are
#                          copied into --dest (default for Windows VMs: guest/windows)
#   -t, --dest DIR         Destination directory in the guest, created if missing
#                          (default: C:/workloads on Windows, the home directory on Ubuntu)
#   -u, --username NAME    Guest username (default: user)
#   -p, --password PASS    Guest password (default: $VM_PASSWORD)
#   -h, --help             Show this help message
#
# Examples:
#   ./push-to-vm.sh -c config/vm-config/igpu-idv-config.xml -d 1
#   ./push-to-vm.sh -c config/vm-config/igpu-idv-config.xml -d 1 -s ~/videos -t C:/workloads/video
#
# Author: Intel Graphics SRIOV Team

# shellcheck disable=SC1091,SC2034 # guest_* settings are read by guest-common.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=guest-common.sh
source "${SCRIPT_DIR}/guest-common.sh" || { echo "Cannot source guest-common.sh" >&2; exit 1; }

DEFAULT_WIN_SRC="${TOOLKIT_ROOT}/guest/windows"

vm_selection="all"
src=""
dest=""

show_help() {
    sed -n '/^# Usage:/,/^# Author:/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

# push_one <vm-id>: returns 0 on success
push_one() {
    local id="$1" name os_type vm_src vm_dest items=()

    name=$(guest_get_vm_value "$id" name)
    os_type=$(guest_get_vm_value "$id" os_type)
    os_type="${os_type,,}"

    vm_src="$src"
    vm_dest="$dest"
    if [[ -z "$vm_src" ]]; then
        if [[ "$os_type" != "windows" ]]; then
            print_warn "VM ${id} (${name}): no default files for '${os_type:-unknown}' guests, use --src; skipping"
            return 1
        fi
        vm_src="$DEFAULT_WIN_SRC"
    fi
    if [[ -z "$vm_dest" ]]; then
        if [[ "$os_type" == "windows" ]]; then
            vm_dest="${GUEST_WIN_DIR//\\//}"
        else
            vm_dest="."
        fi
    fi

    if ! guest_resolve_endpoint "$id"; then
        print_error "VM ${id} (${name}): SSH endpoint unknown (needs ssh_port in the config or a running VM)"
        return 1
    fi

    if [[ -d "$vm_src" ]]; then
        shopt -s nullglob dotglob
        items=("$vm_src"/*)
        shopt -u nullglob dotglob
        if [[ ${#items[@]} -eq 0 ]]; then
            print_error "Source directory is empty: $vm_src"
            return 1
        fi
    else
        items=("$vm_src")
    fi

    print_info "VM ${id} (${name}): pushing ${vm_src} -> ${guest_username}@${GUEST_HOST}:${vm_dest} (port ${GUEST_PORT})"

    if ! guest_ssh exit >/dev/null 2>&1; then
        print_error "VM ${id} (${name}): SSH login failed (guest not running, SSH server off, or wrong username/password)"
        return 1
    fi

    # The directory is created through the guest's own tooling so the shell it uses doesn't matter
    local mkdir_failed=0
    if [[ "$os_type" == "windows" ]]; then
        guest_win_ps "if (-not (Test-Path -LiteralPath '${vm_dest}' -PathType Container)) { New-Item -ItemType Directory -Force -Path '${vm_dest}' | Out-Null }" >/dev/null || mkdir_failed=1
    else
        guest_ssh "mkdir -p -- '${vm_dest}'" || mkdir_failed=1
    fi
    if [[ $mkdir_failed -ne 0 ]]; then
        print_error "VM ${id} (${name}): cannot create ${vm_dest} (no permission or invalid path)"
        return 1
    fi

    if ! guest_scp_to "$vm_dest" "${items[@]}"; then
        print_error "VM ${id} (${name}): copy failed"
        return 1
    fi
    print_success "VM ${id} (${name}): done"
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            -c|--config|-d|--vm-id|-s|--src|-t|--dest|-u|--username|-p|--password)
                if [[ $# -lt 2 || "$2" == -* ]]; then
                    print_error "Missing value for $1"
                    exit 1
                fi
                case "$1" in
                    -c|--config)   guest_config="$2" ;;
                    -d|--vm-id)    vm_selection="$2" ;;
                    -s|--src)      src="$2" ;;
                    -t|--dest)     dest="$2" ;;
                    -u|--username) guest_username="$2" ;;
                    -p|--password) guest_password="$2" ;;
                esac
                shift 2
                ;;
            *)
                print_error "Unknown option $1"
                show_help
                exit 1
                ;;
        esac
    done

    if [[ -z "$guest_config" ]]; then
        print_error "XML file not specified"
        show_help
        exit 1
    fi
    if [[ ! -f "$guest_config" ]]; then
        print_error "Config file not found: $guest_config"
        exit 1
    fi
    if [[ -n "$src" && ! -e "$src" ]]; then
        print_error "Source not found: $src"
        exit 1
    fi
    # The destination is placed inside quotes in guest commands
    local dest_re='^[A-Za-z0-9_./:\-]+$'
    if [[ -n "$dest" && ! "$dest" =~ $dest_re ]]; then
        print_error "Invalid destination '${dest}' (allowed: letters, digits and _ . / : \\ -)"
        exit 1
    fi

    guest_check_dependencies iconv base64 || exit 1
    guest_require_password || exit 1
    guest_select_vms "$vm_selection" || exit 1

    local id failed=0
    for id in "${GUEST_VM_IDS[@]}"; do
        push_one "$id" || failed=$((failed + 1))
    done

    if [[ $failed -gt 0 ]]; then
        print_error "${failed} of ${#GUEST_VM_IDS[@]} VM(s) failed"
        exit 1
    fi
}

main "$@"
