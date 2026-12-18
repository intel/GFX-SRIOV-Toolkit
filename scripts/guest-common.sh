#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.
#
# Guest Access Library
#
# Description:
#   Shared helpers for the post-VM-creation scripts (vm-status.sh, push-to-vm.sh,
#   run-workload.sh). Resolves a VM's SSH endpoint from the VM XML config and runs
#   ssh/scp/PowerShell against the guest. Source it; do not execute it.
#
#   Before calling the helpers set: guest_config (VM XML file), guest_username and
#   guest_password (taken from $VM_PASSWORD; no default).
#
# Author: Intel Graphics SRIOV Team

# shellcheck disable=SC2034 # settings consumed by the scripts that source this library

GUEST_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLKIT_ROOT="$(dirname "$GUEST_LIB_DIR")"

# Same default username as create-vm-ubuntu.sh and global-suspend-resume.sh
GUEST_DEFAULT_USERNAME="user"

# Where guest/windows/ is deployed inside a Windows guest (see push-to-vm.sh)
GUEST_WIN_DIR='C:\workloads'

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

guest_config=""
guest_username="$GUEST_DEFAULT_USERNAME"
guest_password="${VM_PASSWORD:-}"

# Set by guest_resolve_endpoint
GUEST_HOST=""
GUEST_PORT=""

# Set by guest_select_vms
GUEST_VM_IDS=()

print_error()   { echo -e "${RED}✗ Error: ${1}${NC}" >&2; }
print_success() { echo -e "${GREEN}✓ ${1}${NC}" >&2; }
print_warn()    { echo -e "${YELLOW}⚠ ${1}${NC}" >&2; }
print_info()    { echo -e "${BLUE}ℹ ${1}${NC}" >&2; }

# guest_check_dependencies [extra-command...]
guest_check_dependencies() {
    local missing=() cmd
    for cmd in xmllint sshpass ssh scp "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        print_error "Missing required commands: ${missing[*]} (e.g. sudo apt install libxml2-utils sshpass openssh-client)"
        return 1
    fi
}

# guest_require_password: fails unless a password was given via -p or $VM_PASSWORD
guest_require_password() {
    if [[ -z "$guest_password" ]]; then
        print_error "Guest password not set (use the VM_PASSWORD environment variable or --password)"
        return 1
    fi
}

# guest_get_vm_value <vm-id> <tag>; <vm-id> must already be validated as numeric
guest_get_vm_value() {
    xmllint --xpath "string(//vm[@id='$1']/$2)" "$guest_config" 2>/dev/null
}

# guest_select_vms <id|all>: fills GUEST_VM_IDS, returns 1 on an unknown selection
guest_select_vms() {
    local selection="$1"
    GUEST_VM_IDS=()
    if [[ "$selection" == "all" ]]; then
        mapfile -t GUEST_VM_IDS < <(xmllint --xpath '//vm[@id]/@id' "$guest_config" 2>/dev/null | grep -oP 'id="\K[0-9]+')
        if [[ ${#GUEST_VM_IDS[@]} -eq 0 ]]; then
            print_error "No VM entries found in $guest_config"
            return 1
        fi
    elif [[ "$selection" =~ ^[0-9]+$ ]]; then
        if [[ -z "$(guest_get_vm_value "$selection" name)" ]]; then
            print_error "VM ID ${selection} not found in $guest_config"
            return 1
        fi
        GUEST_VM_IDS=("$selection")
    else
        print_error "Invalid VM ID '${selection}' (expected a number or 'all')"
        return 1
    fi
}

# guest_resolve_endpoint <vm-id>: sets GUEST_HOST/GUEST_PORT, returns 1 if unknown.
# localhost networking uses the ssh_port forward; dynamic (tap) networking falls back to
# the neighbor table, which only has the VM once it has talked to the host.
guest_resolve_endpoint() {
    local id="$1" ssh_port mac
    GUEST_HOST=""
    GUEST_PORT=""

    ssh_port=$(guest_get_vm_value "$id" ssh_port)
    if [[ "$ssh_port" =~ ^[0-9]+$ ]]; then
        GUEST_HOST="127.0.0.1"
        GUEST_PORT="$ssh_port"
        return 0
    fi

    mac=$(guest_get_vm_value "$id" mac_address)
    [[ "$mac" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] || return 1
    GUEST_HOST=$(ip neigh show 2>/dev/null | awk -v m="${mac,,}" '$1 !~ /:/ && tolower($0) ~ m {print $1; exit}')
    [[ -n "$GUEST_HOST" ]] || return 1
    GUEST_PORT=22
}

# Per-run known_hosts: a guest key is trusted on first connect and verified on later ones in
# the same run, so a changed key aborts the connection. The file is created here, not lazily,
# because guest_ssh also runs inside command substitutions, which cannot pass a variable back.
GUEST_KNOWN_HOSTS="$(mktemp "${TMPDIR:-/tmp}/guest-known-hosts.XXXXXX")" || { echo "Cannot create a temporary known_hosts file" >&2; exit 1; }
guest_cleanup_known_hosts() { rm -f -- "$GUEST_KNOWN_HOSTS"; }
trap guest_cleanup_known_hosts EXIT

guest_ssh_opts=(
    -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=${GUEST_KNOWN_HOSTS}"
    -o LogLevel=ERROR -o ConnectTimeout=5
    -o PubkeyAuthentication=no
    -o "PreferredAuthentications=password,keyboard-interactive"
)

# guest_ssh <command...>: the password goes through SSHPASS so it never shows up in ps
guest_ssh() {
    SSHPASS="$guest_password" sshpass -e ssh "${guest_ssh_opts[@]}" \
        -p "$GUEST_PORT" "${guest_username}@${GUEST_HOST}" "$@" </dev/null
}

# guest_scp_to <remote-dir> <local-path...>
guest_scp_to() {
    local dest="$1"
    shift
    SSHPASS="$guest_password" sshpass -e scp "${guest_ssh_opts[@]}" -r \
        -P "$GUEST_PORT" -- "$@" "${guest_username}@${GUEST_HOST}:${dest}" </dev/null
}

# guest_win_ps <script>: runs PowerShell in a Windows guest; -EncodedCommand avoids
# every quoting layer of the guest SSH shell. stdout only, CRs stripped.
guest_win_ps() {
    local encoded
    encoded=$(printf '%s' "$1" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)
    guest_ssh "powershell -NoProfile -NonInteractive -EncodedCommand ${encoded}" 2>/dev/null | tr -d '\r'
    return "${PIPESTATUS[0]}"
}
