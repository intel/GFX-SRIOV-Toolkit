#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.
#
# Run Workload Script
#
# Description:
#   Triggers a named workload (play a video, open a web page, change the display
#   resolution, apply OS settings, ...) inside running Windows guests over SSH.
#   Workloads are defined in config/workloads/workloads.xml; the guest-side
#   scripts they call are in guest/windows/ and must have been deployed with
#   push-to-vm.sh first.
#
#   Each workload has a session type:
#     desktop  GUI workloads. Started through a one-shot scheduled task so the
#              window appears in the logged-on user's desktop session (a plain
#              SSH command runs in a background session with no desktop). The
#              SSH user must be the user logged on at the VM console.
#     ssh      Console workloads, run directly in the SSH session.
#
#   {guest_dir} in a workload command expands to C:\workloads.
#
# Usage:
#   ./run-workload.sh -c <config.xml> [-d <vm-id>|all] -k <workload-id> [options]
#   ./run-workload.sh --list [-w <workloads.xml>]
#
#   -c, --config FILE      VM XML configuration file (required unless --list)
#   -d, --vm-id ID         VM ID to target, or 'all' (default: all)
#   -k, --workload ID      Workload to run
#   -w, --workloads FILE   Workloads XML (default: config/workloads/workloads.xml)
#   -l, --list             List the available workloads and exit
#   -u, --username NAME    Guest username (default: user)
#   -p, --password PASS    Guest password (default: $VM_PASSWORD)
#   -h, --help             Show this help message
#
# Examples:
#   ./run-workload.sh --list
#   ./run-workload.sh -c config/vm-config/igpu-idv-config.xml -d 1 -k video-bbb-1080p60
#   ./run-workload.sh -c config/vm-config/igpu-idv-config.xml -k kill-browser
#
# Author: Intel Graphics SRIOV Team

# shellcheck disable=SC1091,SC2034 # guest_* settings are read by guest-common.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=guest-common.sh
source "${SCRIPT_DIR}/guest-common.sh" || { echo "Cannot source guest-common.sh" >&2; exit 1; }

workloads_xml="${TOOLKIT_ROOT}/config/workloads/workloads.xml"
vm_selection="all"
workload_id=""
list_only=0

show_help() {
    sed -n '/^# Usage:/,/^# Author:/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

# wl_get <tag|@attr>: value of the selected workload
wl_get() {
    xmllint --xpath "string(//workload[@id='${workload_id}']/$1)" "$workloads_xml" 2>/dev/null
}

list_workloads() {
    local ids id session
    mapfile -t ids < <(xmllint --xpath '//workload/@id' "$workloads_xml" 2>/dev/null | grep -oP 'id="\K[^"]+')
    printf '%-24s %-8s %s\n' "WORKLOAD_ID" "SESSION" "DESCRIPTION"
    for id in "${ids[@]}"; do
        workload_id="$id"
        session=$(wl_get '@session')
        printf '%-24s %-8s %s\n' "$id" "${session:-ssh}" "$(wl_get description)"
    done
}

# desktop_ps <command>: PowerShell that runs <command> in the logged-on desktop session
desktop_ps() {
    local escaped=${1//\'/\'\'}
    printf "\$cmd = '%s'\n" "$escaped"
    cat <<'EOF'
$name = 'SriovToolkitWorkload'
# Without Stop, a failed Register/Start-ScheduledTask is non-terminating and only shows up as an empty result
$ErrorActionPreference = 'Stop'
try {
    $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument ('/s /c "' + $cmd + '"')
    # USERDOMAIN is unreliable in OpenSSH sessions (account-name mapping fails); the identity name always resolves
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive
    Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -Force | Out-Null
    Start-ScheduledTask -TaskName $name
    Start-Sleep -Seconds 3
    # 267009 = still running, 0 = already finished successfully
    $result = (Get-ScheduledTaskInfo -TaskName $name).LastTaskResult
    if ($result -ne 0 -and $result -ne 267009) {
        Write-Output "task result $result (is the user logged on at the VM console?)"
        exit 1
    }
} catch {
    Write-Output $_.Exception.Message
    exit 1
} finally {
    Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
}
EOF
}

# run_one <vm-id> <session> <command>: returns 0 on success, 2 if skipped
run_one() {
    local id="$1" session="$2" command="$3" name os_type out

    name=$(guest_get_vm_value "$id" name)
    os_type=$(guest_get_vm_value "$id" os_type)
    if [[ "${os_type,,}" != "windows" ]]; then
        print_warn "VM ${id} (${name}): workloads support Windows guests only; skipping"
        return 2
    fi

    if ! guest_resolve_endpoint "$id"; then
        print_error "VM ${id} (${name}): SSH endpoint unknown (needs ssh_port in the config or a running VM)"
        return 1
    fi

    print_info "VM ${id} (${name}): ${workload_id} [${session}] ${command}"
    local status=0
    if [[ "$session" == "desktop" ]]; then
        out=$(guest_win_ps "$(desktop_ps "$command")") || status=1
    else
        out=$(guest_ssh "$command" 2>&1) || status=1
    fi
    if [[ $status -ne 0 ]]; then
        [[ -n "$out" ]] && echo "$out" >&2
        print_error "VM ${id} (${name}): ${workload_id} failed"
        return 1
    fi
    [[ -n "$out" ]] && echo "$out"
    print_success "VM ${id} (${name}): ${workload_id} done"
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            -l|--list)
                list_only=1
                shift
                ;;
            -c|--config|-d|--vm-id|-k|--workload|-w|--workloads|-u|--username|-p|--password)
                if [[ $# -lt 2 || "$2" == -* ]]; then
                    print_error "Missing value for $1"
                    exit 1
                fi
                case "$1" in
                    -c|--config)    guest_config="$2" ;;
                    -d|--vm-id)     vm_selection="$2" ;;
                    -k|--workload)  workload_id="$2" ;;
                    -w|--workloads) workloads_xml="$2" ;;
                    -u|--username)  guest_username="$2" ;;
                    -p|--password)  guest_password="$2" ;;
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

    if [[ ! -f "$workloads_xml" ]]; then
        print_error "Workloads file not found: $workloads_xml"
        exit 1
    fi
    if (( list_only )); then
        command -v xmllint >/dev/null 2>&1 || { print_error "Missing required command: xmllint"; exit 1; }
        list_workloads
        exit 0
    fi

    if [[ -z "$guest_config" ]]; then
        print_error "XML file not specified"
        show_help
        exit 1
    fi
    if [[ ! -f "$guest_config" ]]; then
        print_error "Config file not found: $guest_config"
        exit 1
    fi
    if [[ -z "$workload_id" ]]; then
        print_error "Workload not specified (see --list)"
        exit 1
    fi
    # The ID is placed inside an XPath expression
    if [[ ! "$workload_id" =~ ^[A-Za-z0-9_.-]+$ ]]; then
        print_error "Invalid workload ID '${workload_id}'"
        exit 1
    fi

    guest_check_dependencies iconv base64 || exit 1
    guest_require_password || exit 1

    local command session
    command=$(wl_get command)
    session=$(wl_get '@session')
    session="${session:-ssh}"
    if [[ -z "$command" ]]; then
        print_error "Workload '${workload_id}' not found in $workloads_xml (see --list)"
        exit 1
    fi
    if [[ "$session" != "desktop" && "$session" != "ssh" ]]; then
        print_error "Workload '${workload_id}': invalid session '${session}' (expected: desktop, ssh)"
        exit 1
    fi
    command="${command//'{guest_dir}'/$GUEST_WIN_DIR}"

    guest_select_vms "$vm_selection" || exit 1

    local id rc failed=0 skipped=0
    for id in "${GUEST_VM_IDS[@]}"; do
        run_one "$id" "$session" "$command"
        rc=$?
        if [[ $rc -eq 2 ]]; then
            skipped=$((skipped + 1))
        elif [[ $rc -ne 0 ]]; then
            failed=$((failed + 1))
        fi
    done

    if [[ $failed -gt 0 ]]; then
        print_error "${failed} of ${#GUEST_VM_IDS[@]} VM(s) failed"
        exit 1
    fi
    if [[ $skipped -eq ${#GUEST_VM_IDS[@]} ]]; then
        print_error "No Windows VM selected"
        exit 1
    fi
}

main "$@"
