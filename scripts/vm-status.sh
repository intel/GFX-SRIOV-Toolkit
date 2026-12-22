#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.
#
# VM Status Script
#
# Description:
#   Lists the VMs of a VM XML config with the SSH endpoint the toolkit would use
#   and whether the guest answers on it. Run it after launch-vm.sh to see which
#   guests are ready for push-to-vm.sh / run-workload.sh.
#
# Usage:
#   ./vm-status.sh -c <config.xml> [-u <username>] [-p <password>]
#
#   -c, --config FILE      VM XML configuration file (required)
#   -u, --username NAME    Guest username (default: user)
#   -p, --password PASS    Guest password (default: $VM_PASSWORD)
#   -h, --help             Show this help message
#
# Author: Intel Graphics SRIOV Team

# shellcheck disable=SC1091,SC2034 # guest_* settings are read by guest-common.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=guest-common.sh
source "${SCRIPT_DIR}/guest-common.sh" || { echo "Cannot source guest-common.sh" >&2; exit 1; }

show_help() {
    sed -n '/^# Usage:/,/^# Author:/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            -c|--config|-u|--username|-p|--password)
                if [[ $# -lt 2 || "$2" == -* ]]; then
                    print_error "Missing value for $1"
                    exit 1
                fi
                case "$1" in
                    -c|--config)   guest_config="$2" ;;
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

    guest_check_dependencies || exit 1
    guest_require_password || exit 1
    guest_select_vms all || exit 1

    printf '%-6s %-14s %-8s %-8s %-22s %s\n' "VM_ID" "NAME" "OS" "PID" "SSH_ENDPOINT" "SSH"

    local id name os_type pid_file pid endpoint state
    for id in "${GUEST_VM_IDS[@]}"; do
        name=$(guest_get_vm_value "$id" name)
        os_type=$(guest_get_vm_value "$id" os_type)
        pid_file=$(guest_get_vm_value "$id" vm_pid)

        # vm_pid is a pid file written by a direct-QEMU launch; libvirt domains have none
        pid="-"
        if [[ -n "$pid_file" && -r "$pid_file" ]]; then
            pid=$(<"$pid_file")
            kill -0 "$pid" 2>/dev/null || pid="-"
        fi

        if guest_resolve_endpoint "$id"; then
            endpoint="${GUEST_HOST}:${GUEST_PORT}"
            if guest_ssh exit >/dev/null 2>&1; then
                state="${GREEN}Connected${NC}"
            else
                state="${RED}No SSH${NC}"
            fi
        else
            endpoint="unknown"
            state="${RED}No endpoint${NC}"
        fi

        printf '%-6s %-14s %-8s %-8s %-22s %b\n' "$id" "$name" "${os_type:--}" "$pid" "$endpoint" "$state"
    done
}

main "$@"
