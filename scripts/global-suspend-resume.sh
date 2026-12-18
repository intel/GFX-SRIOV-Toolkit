#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.
#
# VM Power Management Script
#
# Description:
#   Sends a power management command to a running VM, verifies the VM goes
#   offline (network connect -> disconnect), waits for the requested duration,
#   recovers the VM and verifies it comes back online (disconnect -> connect).
#
#   Limitation:
#     Parallel runs are not supported: a single invocation handles one VM and
#     one PM cycle at a time. Do not run multiple VMs/PM types with one command.
#
#   Supported PM types (--pm-type):
#     Ubuntu  : s3, s4, s5, wr
#     Windows : s4, s5, wr
#
#   Command types (--mode), Ubuntu only (ignored on Windows):
#     s3, s4       : systemctl | echo | rtcwake
#     s5           : rtcwake | monitor | default
#     wr           : monitor | default
#
#   Recovery method per PM type:
#     s3       : rtcwake wakes by itself; other modes use QEMU monitor system_wakeup
#     s4, s5   : QEMU exits on power-off; VM is relaunched via launch-vm.sh
#     wr       : guest reboots by itself
#
#   PM state validation (Ubuntu s3, s4 and Windows s4; s5 and wr are skipped):
#     Ubuntu : after recovery, guest dmesg (new lines since before entry) is checked
#              for the PM entry and exit keywords, same patterns as pm_utils/*.py.
#     Windows: after recovery, new System event log records (since before entry) are
#              checked for hibernate entry (Kernel-Power 42) and resume from
#              hibernation (Kernel-Boot 27, boot type 2), and for error events.
#
#   Ubuntu PM prerequisite setup (--setup-ubuntu):
#     Ensures resume=<swap partition> is set in the guest /etc/default/grub and
#     /proc/cmdline; updates grub and reboots the guest if required.
#
#   Windows PM prerequisite setup (--setup-windows):
#     Enables hibernation, disables Fast Startup and the password prompt on wake
#     (same settings as the PM steps in win11_vm.json). The SSH user must be an administrator.
#
# Usage:
#   ./global-suspend-resume.sh -c <config.xml> -P <pm-type> [-m <mode>] [options] [-- <launch-vm.sh args>]
#   ./global-suspend-resume.sh -c <config.xml> [-d <vm-id>] --setup-ubuntu
#   ./global-suspend-resume.sh -c <config.xml> [-d <vm-id>] --setup-windows
#
# Author: Intel Graphics SRIOV Team

################################################################################
# Configuration
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAUNCH_SCRIPT="${SCRIPT_DIR}/launch-vm.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

POLL_INTERVAL=2
SSH_TIMEOUT=15
# Per-run known_hosts: each guest key is pinned on first connect and verified on later ones.
SSH_KNOWN_HOSTS="$(mktemp "${TMPDIR:-/tmp}/global-suspend-resume-known-hosts.XXXXXX")" || {
    echo "Error: cannot create a temporary known_hosts file" >&2
    exit 1
}
trap 'rm -f "$SSH_KNOWN_HOSTS"' EXIT
DEFAULT_USERNAME="user"
DEFAULT_DURATION=20
DEFAULT_TIMEOUT=300

config=""
vm_id=""
username="$DEFAULT_USERNAME"
password="${VM_PASSWORD:-}"
pm_type=""
mode=""
duration="$DEFAULT_DURATION"
timeout_sec="$DEFAULT_TIMEOUT"
setup_ubuntu=0
setup_windows=0
launch_args=()

vm_name=""
resume_in_grub=0
resume_in_cmdline=0
os_type=""
ssh_port=""
monitor_port=""
dmesg_marker=""
event_checkpoint=""

# Windows System log records are normalised to: <EventId>|<Provider>|<first property>|<message>
WIN_EVENT_ENTRY_S4='^42\|Microsoft-Windows-Kernel-Power\|5\|'
WIN_EVENT_EXIT_S4='^27\|Microsoft-Windows-Kernel-Boot\|2\|'
WIN_EVENT_COLD_BOOT='^27\|Microsoft-Windows-Kernel-Boot\|0\|'
WIN_EVENT_ERRORS='^(41\|Microsoft-Windows-Kernel-Power|6008\|EventLog|1001\|Microsoft-Windows-WER-SystemErrorReporting|[0-9]+\|Microsoft-Windows-WHEA-Logger|4101\|Display)\|'
WIN_EVENT_RETRY_SEC=30

# Same patterns as RE_DMESG_PM in pm_utils/{S3,S4}.py (grep -P)
declare -A PM_DMESG_ENTRY=(
    [s3]='(?i:PM.*entry.*deep)'
    [s4]='(?i:PM.*hibernation.*entry)'
)
declare -A PM_DMESG_EXIT=(
    [s3]='(?i:PM.*suspend.*exit)'
    [s4]='(?i:PM.*hibernation.*exit)'
)

################################################################################
# Helper Functions
################################################################################

print_error()   { echo -e "${RED}✗ Error: ${1}${NC}" >&2; }
print_success() { echo -e "${GREEN}✓ ${1}${NC}" >&2; }
print_warn()    { echo -e "${YELLOW}⚠ ${1}${NC}" >&2; }
print_info()    { echo -e "${BLUE}ℹ ${1}${NC}" >&2; }

show_help() {
    echo -e "${BLUE}=== VM Power Management Help ===${NC}\n"
    echo "Usage: $0 [OPTIONS] [-- LAUNCH_VM_ARGS...]"
    echo ""
    echo "Options:"
    echo "  -c, --config FILE      VM XML configuration file (required)"
    echo "  -d, --vm-id ID         VM ID to operate on / recover (default: first VM in config)"
    echo "  -u, --username NAME    VM username (default: ${DEFAULT_USERNAME})"
    echo "  -p, --password PASS    VM password (default: \$VM_PASSWORD)"
    echo "  -P, --pm-type TYPE     Power management type (required): s3, s4, s5, wr"
    echo "                           Ubuntu : s3, s4, s5, wr"
    echo "                           Windows: s4, s5, wr"
    echo "  -m, --mode MODE        Command used for the PM operation (Ubuntu only, ignored on Windows)"
    echo "                           s3, s4      : systemctl | echo | rtcwake"
    echo "                           s5          : rtcwake | monitor | default"
    echo "                           wr          : monitor | default"
    echo "                         Defaults: s3=rtcwake, s4=systemctl, s5=default, wr=default"
    echo "                         monitor sends system_powerdown/system_reset to the QEMU monitor port"
    echo "  -t, --duration SEC     Duration between enter and recover (default: ${DEFAULT_DURATION}s)"
    echo "  -T, --timeout SEC      Timeout for entering and for recovering (default: ${DEFAULT_TIMEOUT}s)"
    echo "      --setup-ubuntu     Set up Ubuntu VM prerequisites for PM (resume=<swap partition> in"
    echo "                         /etc/default/grub and /proc/cmdline; runs update-grub and reboots if needed)"
    echo "                         Does not require --pm-type"
    echo "      --setup-windows    Set up Windows VM prerequisites for PM (enable hibernation, disable Fast"
    echo "                         Startup and the password prompt on wake); does not require --pm-type"
    echo "  -h, --help             Show this help message"
    echo "  --                     Everything after is passed to launch-vm.sh when the VM is relaunched"
    echo "                         (s4/s5 only); -c and -d are always set by this script"
    echo ""
    echo "Notes:"
    echo "  - Ubuntu s3/s4: guest dmesg is checked for PM entry/exit messages after recovery."
    echo "  - Windows s4: the System event log is checked for hibernate entry/resume (hibernation must be enabled)."
    echo "  - The VM must already be running (launched by launch-vm.sh in localhost network mode)."
    echo "  - Connectivity is checked via SSH on 127.0.0.1:<ssh_port> from the config."
    echo "  - For s4/s5 the VM is relaunched with: launch-vm.sh -c <config> -d <vm-id>"
    echo "    Run this script with the same privileges/working directory used for launch-vm.sh."
    echo ""
    echo "Examples:"
    echo "  $0 -c ../config/vm-config/igpu-idv-config.xml -d 3 -P s3 -m rtcwake"
    echo "  $0 -c ../config/vm-config/igpu-idv-config.xml -d 3 -P s3 -m systemctl"
    echo "  $0 -c ../config/vm-config/igpu-idv-config.xml -d 1 -P s4 -t 30s -T 600"
    echo "  $0 -c ../config/vm-config/igpu-idv-config.xml -d 1 -P s4 -- --virsh"
    echo "  $0 -c ../config/vm-config/igpu-idv-config.xml -d 3 --setup-ubuntu"
    echo "  $0 -c ../config/vm-config/igpu-idv-config.xml -d 1 --setup-windows"
}

check_dependencies() {
    local missing=()
    local cmd
    for cmd in xmllint sshpass ssh pgrep timeout nc iconv base64; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if uses_virsh; then
        command -v virsh >/dev/null 2>&1 || missing+=(virsh)
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        print_error "Missing required commands: ${missing[*]} (e.g. sudo apt install libxml2-utils sshpass openssh-client)"
        return 1
    fi
}

get_vm_value() {
    xmllint --xpath "string(//vm[@id='$1']/$2)" "$config" 2>/dev/null
}

vm_ssh() {
    SSHPASS="$password" timeout "$SSH_TIMEOUT" sshpass -e ssh \
        -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$SSH_KNOWN_HOSTS" \
        -o LogLevel=ERROR -o ConnectTimeout=5 \
        -o PubkeyAuthentication=no \
        -o PreferredAuthentications=password,keyboard-interactive \
        -p "$ssh_port" "${username}@127.0.0.1" "$@"
}

is_vm_online() {
    local out
    out=$(vm_ssh "echo pm-online" </dev/null 2>/dev/null)
    [[ "$out" == *pm-online* ]]
}

# wait_for_network <online|offline> <timeout_sec>
wait_for_network() {
    local expected="$1"
    local deadline=$((SECONDS + $2))
    while (( SECONDS < deadline )); do
        if is_vm_online; then
            [[ "$expected" == "online" ]] && return 0
        else
            [[ "$expected" == "offline" ]] && return 0
        fi
        sleep "$POLL_INTERVAL"
    done
    return 1
}

uses_virsh() {
    local arg
    for arg in "${launch_args[@]}"; do
        [[ "$arg" == "--virsh" ]] && return 0
    done
    return 1
}

is_qemu_running() {
    if uses_virsh; then
        local state
        state=$(virsh -c "${LIBVIRT_URI:-qemu:///system}" domstate "$vm_name" 2>/dev/null) || return 1
        [[ "$state" != "shut off" ]]
        return
    fi
    pgrep -f -- "-name ${vm_name},debug-threads=on" >/dev/null 2>&1
}

wait_for_qemu_exit() {
    local deadline=$((SECONDS + $1))
    while (( SECONDS < deadline )); do
        is_qemu_running || return 0
        sleep "$POLL_INTERVAL"
    done
    return 1
}

################################################################################
# Ubuntu PM Prerequisites Setup
################################################################################

# Prints the swap partition of the Ubuntu guest as UUID=<uuid>
get_guest_swap_partition() {
    local out uuid
    out=$(vm_ssh "sudo -S -p '' swapon --noheadings --raw --show=UUID,TYPE" <<< "$password" 2>/dev/null) || return 1
    uuid=$(awk '$2 == "partition" && $1 != "" { print $1; exit }' <<< "$out")
    [[ -n "$uuid" ]] && echo "UUID=${uuid}"
}

# check_resume_params <swap>: sets resume_in_grub / resume_in_cmdline (1 if resume=<swap> is present)
check_resume_params() {
    local swap="$1" grub_conf cmdline
    resume_in_grub=0
    resume_in_cmdline=0

    if ! grub_conf=$(vm_ssh "cat /etc/default/grub" </dev/null 2>/dev/null); then
        print_error "Failed to read /etc/default/grub in the guest"
        return 1
    fi
    if ! cmdline=$(vm_ssh "cat /proc/cmdline" </dev/null 2>/dev/null); then
        print_error "Failed to read /proc/cmdline in the guest"
        return 1
    fi

    grep -Eq "^[[:space:]]*GRUB_CMDLINE_LINUX(_DEFAULT)?=.*[\"'[:space:]]resume=${swap}([\"'[:space:]]|\$)" <<< "$grub_conf" && resume_in_grub=1
    grep -Eq "(^|[[:space:]])resume=${swap}([[:space:]]|\$)" <<< "$cmdline" && resume_in_cmdline=1
    print_info "resume=${swap}: /etc/default/grub=$( ((resume_in_grub)) && echo yes || echo no ), /proc/cmdline=$( ((resume_in_cmdline)) && echo yes || echo no )"
    return 0
}

# add_resume_to_grub <swap>: sets resume=<swap> in GRUB_CMDLINE_LINUX_DEFAULT, replacing any other resume= value
add_resume_to_grub() {
    local swap="$1" body script
    read -r -d '' body <<'EOF'
set -e
f=/etc/default/grub
if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$f"; then
    sed -i -E \
        -e "/^GRUB_CMDLINE_LINUX_DEFAULT=/s|[[:space:]]*resume=[^ \"']*||" \
        -e "/^GRUB_CMDLINE_LINUX_DEFAULT=/s|([\"'])\$| resume=${swap}\1|" \
        -e "/^GRUB_CMDLINE_LINUX_DEFAULT=/s|=([\"'])[[:space:]]+|=\1|" "$f"
else
    echo "GRUB_CMDLINE_LINUX_DEFAULT=\"resume=${swap}\"" >> "$f"
fi
EOF
    script="swap='${swap}'"$'\n'"${body}"
    guest_sudo_script "$script"
}

# guest_sudo_script <script>: runs a bash script as root in the guest (password is fed to sudo via stdin)
guest_sudo_script() {
    local encoded
    encoded=$(printf '%s' "$1" | base64 -w0)
    vm_ssh "sudo -S -p '' bash -c \"\$(echo ${encoded} | base64 -d)\"" <<< "$password" >/dev/null
}

reboot_guest_and_wait() {
    print_info "Rebooting VM ${vm_id} (${vm_name})"
    # sudo -b detaches after authenticating so the SSH session returns before the guest goes down
    vm_ssh "sudo -S -p '' -b sh -c 'sleep 2; reboot' >/dev/null 2>&1" <<< "$password" || {
        print_error "Failed to send reboot command to VM"
        return 1
    }
    print_info "Waiting for VM network to disconnect (timeout: ${timeout_sec}s)"
    wait_for_network offline "$timeout_sec" || { print_error "VM did not go offline within ${timeout_sec}s"; return 1; }
    print_info "Waiting for VM network to reconnect (timeout: ${timeout_sec}s)"
    wait_for_network online "$timeout_sec" || { print_error "VM did not come back online within ${timeout_sec}s"; return 1; }
    print_success "VM rebooted"
}

setup_ubuntu_pm() {
    local swap

    swap=$(get_guest_swap_partition)
    if [[ ! "$swap" =~ ^UUID=[0-9A-Fa-f-]+$ ]]; then
        print_error "No swap partition with a UUID found in the guest (swap files are not supported)"
        return 1
    fi
    print_info "Guest swap partition: ${swap}"

    check_resume_params "$swap" || return 1
    if (( resume_in_grub && resume_in_cmdline )); then
        print_success "resume=${swap} already set in /etc/default/grub and /proc/cmdline; nothing to do"
        return 0
    fi

    if (( ! resume_in_grub )); then
        print_info "Adding resume=${swap} to /etc/default/grub"
        add_resume_to_grub "$swap" || { print_error "Failed to update /etc/default/grub"; return 1; }
    fi

    if (( ! resume_in_cmdline )); then
        print_info "Running update-grub"
        guest_sudo_script "update-grub" || { print_error "update-grub failed"; return 1; }
        reboot_guest_and_wait || return 1
    fi

    check_resume_params "$swap" || return 1
    if (( ! resume_in_grub || ! resume_in_cmdline )); then
        print_error "Failed to set up resume=${swap} (/etc/default/grub=${resume_in_grub}, /proc/cmdline=${resume_in_cmdline})"
        return 1
    fi
    print_success "resume=${swap} set up in /etc/default/grub and /proc/cmdline"
}

################################################################################
# Windows PM Prerequisites Setup
################################################################################

setup_windows_pm() {
    local reg_power='HKLM:/System/CurrentControlSet/Control/Session Manager/Power'
    local reg_wake='HKLM:/System/CurrentControlSet/Control/Power/PowerSettings/0e796bdb-100d-47d6-a2d5-f7d2daa51f51'
    local -a descriptions=(
        "Enable hibernation"
        "Disable Fast Startup"
        "Disable password prompt on wake (AC, powercfg)"
        "Disable password prompt on wake (DC, powercfg)"
        "Apply current power scheme"
        "Disable password prompt on wake (AC, registry)"
        "Disable password prompt on wake (DC, registry)"
    )
    local -a commands=(
        "powercfg /hibernate on"
        "Set-ItemProperty -Path '${reg_power}' -Name HiberBootEnabled -Value 0"
        "powercfg /SETACVALUEINDEX SCHEME_CURRENT SUB_NONE CONSOLELOCK 0"
        "powercfg /SETDCVALUEINDEX SCHEME_CURRENT SUB_NONE CONSOLELOCK 0"
        "powercfg /SETACTIVE SCHEME_CURRENT"
        "Set-ItemProperty -Path '${reg_wake}' -Name ACSettingIndex -Value 0"
        "Set-ItemProperty -Path '${reg_wake}' -Name DCSettingIndex -Value 0"
    )
    local i hib fastboot

    for i in "${!commands[@]}"; do
        print_info "${descriptions[$i]}: ${commands[$i]}"
        # Exit non-zero if the cmdlet or native command failed
        if ! win_ps "\$ErrorActionPreference = 'Stop'; ${commands[$i]}; exit [int](-not \$?)" >/dev/null; then
            print_error "Step failed: ${descriptions[$i]} (the SSH user must be an administrator)"
            return 1
        fi
    done

    hib=$(win_ps "(Get-ItemProperty 'HKLM:/SYSTEM/CurrentControlSet/Control/Power').HibernateEnabled") || hib=""
    fastboot=$(win_ps "(Get-ItemProperty '${reg_power}').HiberBootEnabled") || fastboot=""
    if [[ "$hib" != "1" || "$fastboot" != "0" ]]; then
        print_error "Verification failed (HibernateEnabled=${hib:-?}, HiberBootEnabled=${fastboot:-?})"
        return 1
    fi
    print_success "Windows PM prerequisites set up (HibernateEnabled=1, HiberBootEnabled=0)"
}

################################################################################
# Power Management Operations
################################################################################

needs_pm_validation() {
    [[ "$os_type" == "ubuntu" && "$pm_type" =~ ^(s3|s4)$ ]] ||
        [[ "$os_type" == "windows" && "$pm_type" == "s4" ]]
}

set_pm_checkpoint() {
    if [[ "$os_type" == "windows" ]]; then set_windows_checkpoint; else set_dmesg_checkpoint; fi
}

validate_pm_success() {
    if [[ "$os_type" == "windows" ]]; then validate_windows_pm_success; else validate_ubuntu_pm_success; fi
}

get_guest_dmesg() {
    vm_ssh "sudo -S -p '' dmesg" <<< "$password" 2>/dev/null
}

# Records the last guest dmesg line so only entries logged after it are validated
set_dmesg_checkpoint() {
    local out
    if ! out=$(get_guest_dmesg); then
        print_error "Failed to read guest dmesg for checkpoint"
        return 1
    fi
    dmesg_marker=$(tail -n 1 <<< "$out")
    if [[ -z "$dmesg_marker" ]]; then
        print_error "Guest dmesg is empty; cannot set checkpoint"
        return 1
    fi
}

validate_ubuntu_pm_success() {
    local out new_lines stage regex lines
    if ! out=$(get_guest_dmesg); then
        print_error "Failed to read guest dmesg after ${pm_type} recovery"
        return 1
    fi

    # Lines after the last occurrence of the checkpoint; a missing checkpoint (ring buffer wrap or
    # guest reboot) cannot be validated, as older PM lines would give a false pass
    if ! new_lines=$(MARKER="$dmesg_marker" awk '
        { l[NR] = $0; if ($0 == ENVIRON["MARKER"]) idx = NR }
        END {
            if (!idx) exit 3
            for (i = idx + 1; i <= NR; i++) print l[i]
        }' <<< "$out"); then
        print_error "dmesg checkpoint not found after ${pm_type} recovery (ring buffer wrapped or guest rebooted); cannot validate PM entry/exit"
        return 1
    fi

    for stage in entry exit; do
        if [[ "$stage" == "entry" ]]; then regex="${PM_DMESG_ENTRY[$pm_type]}"; else regex="${PM_DMESG_EXIT[$pm_type]}"; fi
        lines=$(grep -P -- "$regex" <<< "$new_lines")
        if [[ -z "$lines" ]]; then
            print_error "No ${pm_type} ${stage} detected in guest dmesg (pattern: ${regex})"
            return 1
        fi
        print_info "${pm_type} ${stage} detected in guest dmesg:"
        echo "$lines" >&2
    done

    print_success "${pm_type} entry/exit validated via guest dmesg"
}

# win_ps <script>: runs PowerShell in the guest; -EncodedCommand avoids quoting issues with the guest SSH shell
win_ps() {
    local encoded
    encoded=$(printf '%s' "$1" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)
    vm_ssh "powershell -NoProfile -NonInteractive -EncodedCommand ${encoded}" </dev/null 2>/dev/null | tr -d '\r'
    return "${PIPESTATUS[0]}"
}

# Records the newest System log record ID so only later events are validated
set_windows_checkpoint() {
    local hib
    hib=$(win_ps "(Get-ItemProperty 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Power').HibernateEnabled") || hib=""
    if [[ "$hib" == "0" ]]; then
        print_error "Hibernation is disabled in the guest (run 'powercfg /h on' as administrator)"
        return 1
    fi

    event_checkpoint=$(win_ps "(Get-WinEvent -LogName System -MaxEvents 1).RecordId") || event_checkpoint=""
    if [[ ! "$event_checkpoint" =~ ^[0-9]+$ ]]; then
        print_error "Failed to read guest System event log checkpoint"
        return 1
    fi
}

# Prints System log events newer than the checkpoint as <Id>|<Provider>|<first property>|<message>
get_windows_events() {
    win_ps "Get-WinEvent -LogName System -FilterXPath '*[System[EventRecordID>${event_checkpoint}]]' -ErrorAction SilentlyContinue | Sort-Object RecordId | ForEach-Object { \$p = ''; if (\$_.Properties.Count) { \$p = \$_.Properties[0].Value }; '{0}|{1}|{2}|{3}' -f \$_.Id, \$_.ProviderName, \$p, ([string]\$_.Message -replace '\s+', ' ') }"
}

validate_windows_pm_success() {
    local deadline=$((SECONDS + WIN_EVENT_RETRY_SEC))
    local events errors entry exit_lines

    # Resume events can be logged shortly after SSH comes back, so retry until found
    while true; do
        if ! events=$(get_windows_events); then
            events=""
        fi
        exit_lines=$(grep -E -- "$WIN_EVENT_EXIT_S4" <<< "$events")
        [[ -n "$exit_lines" ]] && break
        (( SECONDS >= deadline )) && break
        sleep "$POLL_INTERVAL"
    done

    errors=$(grep -E -- "$WIN_EVENT_ERRORS" <<< "$events")
    if [[ -n "$errors" ]]; then
        print_error "Error events detected in guest System log after ${pm_type} recovery:"
        echo "$errors" >&2
        return 1
    fi

    entry=$(grep -E -- "$WIN_EVENT_ENTRY_S4" <<< "$events")
    if [[ -z "$entry" ]]; then
        print_error "No ${pm_type} entry detected in guest System log (pattern: ${WIN_EVENT_ENTRY_S4})"
        print_info "Events after checkpoint ${event_checkpoint}:"
        echo "${events:-<none>}" >&2
        return 1
    fi
    print_info "${pm_type} entry detected in guest System log:"
    echo "$entry" >&2

    if [[ -z "$exit_lines" ]]; then
        if grep -qE -- "$WIN_EVENT_COLD_BOOT" <<< "$events"; then
            print_error "Guest cold booted instead of resuming from hibernation"
        else
            print_error "No ${pm_type} exit detected in guest System log (pattern: ${WIN_EVENT_EXIT_S4})"
        fi
        print_info "Events after checkpoint ${event_checkpoint}:"
        echo "${events:-<none>}" >&2
        return 1
    fi
    print_info "${pm_type} exit detected in guest System log:"
    echo "$exit_lines" >&2

    print_success "${pm_type} entry/exit validated via guest System log"
}

validate_pm_type() {
    case "${os_type}:${pm_type}" in
        ubuntu:s3|ubuntu:s4|ubuntu:s5|ubuntu:wr) return 0 ;;
        windows:s4|windows:s5|windows:wr) return 0 ;;
    esac
    print_error "PM type '${pm_type}' is not supported on ${os_type} VMs"
    return 1
}

# Resolves the default command type and validates it for the PM type (Ubuntu only)
resolve_mode() {
    local allowed default_mode
    case "$pm_type" in
        s3)   allowed="systemctl echo rtcwake"; default_mode="rtcwake" ;;
        s4)   allowed="systemctl echo rtcwake"; default_mode="systemctl" ;;
        s5)   allowed="rtcwake monitor default"; default_mode="default" ;;
        wr)   allowed="monitor default";         default_mode="default" ;;
    esac
    [[ -z "$mode" ]] && mode="$default_mode"
    if [[ " ${allowed} " != *" ${mode} "* ]]; then
        print_error "Mode '${mode}' is not supported for ${pm_type} (allowed: ${allowed})"
        return 1
    fi
}

# Prints the guest shell command for the selected pm-type and mode
get_ubuntu_command() {
    local state sysd rtc cmd
    case "$pm_type" in
        s3)   state="mem";    sysd="suspend";   rtc="mem" ;;
        s4)   state="disk";   sysd="hibernate"; rtc="disk" ;;
        s5)   rtc="off" ;;
    esac
    case "$mode" in
        systemctl) cmd="systemctl ${sysd}" ;;
        echo)      cmd="echo ${state} > /sys/power/state" ;;
        rtcwake)   cmd="rtcwake -m ${rtc} -s ${duration}" ;;
        default)
            case "$pm_type" in
                s5) cmd="shutdown now" ;;
                wr) cmd="reboot" ;;
            esac
            ;;
    esac
    [[ "$pm_type" == "s3" ]] && cmd="echo deep > /sys/power/mem_sleep; ${cmd}"
    echo "$cmd"
}

# send_monitor_command <qemu-monitor-command>
send_monitor_command() {
    print_info "QEMU monitor (localhost:${monitor_port}): $1"
    { echo "$1"; sleep 1; } | nc -N localhost "$monitor_port" >/dev/null 2>&1
}

send_pm_command() {
    local cmd rc

    if [[ "$os_type" == "ubuntu" && "$mode" == "monitor" ]]; then
        case "$pm_type" in
            s5) send_monitor_command "system_powerdown" ;;
            wr) send_monitor_command "system_reset" ;;
        esac
        rc=$?
    elif [[ "$os_type" == "ubuntu" ]]; then
        cmd=$(get_ubuntu_command)
        print_info "Command: ${cmd}"
        # sudo -b detaches after authenticating so the SSH session returns before the guest goes down
        vm_ssh "sudo -S -p '' -b sh -c 'sleep 2; ${cmd}' >/dev/null 2>&1" <<< "$password"
        rc=$?
    else
        case "$pm_type" in
            s4) cmd="shutdown /h" ;;
            s5) cmd="shutdown /s /t 0" ;;
            wr) cmd="shutdown /r /t 0" ;;
        esac
        print_info "Command: ${cmd}"
        vm_ssh "$cmd" </dev/null
        rc=$?
        # 124 (timeout) / 255 (connection dropped) are expected when the guest goes down immediately
        [[ $rc -eq 124 || $rc -eq 255 ]] && rc=0
    fi

    if [[ $rc -ne 0 ]]; then
        print_error "Failed to send ${pm_type} command to VM (exit code ${rc})"
        return 1
    fi
}

relaunch_vm() {
    local log_file
    log_file=$(mktemp "/tmp/global-suspend-resume-${vm_id}-XXXXXX.log")
    local cmd=(bash "$LAUNCH_SCRIPT" -c "$config" -d "$vm_id" "${launch_args[@]}")
    print_info "Relaunching VM: $(printf '%q ' "${cmd[@]:1}")(log: ${log_file})"
    setsid nohup "${cmd[@]}" >"$log_file" 2>&1 </dev/null &
}

enter_pm_state() {
    print_info "Entering ${pm_type} on VM ${vm_id} (${vm_name}, ${os_type}, mode: ${mode})"
    send_pm_command || return 1

    print_info "Waiting for VM network to disconnect (timeout: ${timeout_sec}s)"
    if ! wait_for_network offline "$timeout_sec"; then
        print_error "VM did not go offline within ${timeout_sec}s"
        return 1
    fi

    if [[ "$pm_type" == "s4" || "$pm_type" == "s5" ]]; then
        print_info "Waiting for QEMU process to exit (timeout: ${timeout_sec}s)"
        if ! wait_for_qemu_exit "$timeout_sec"; then
            print_error "QEMU process for ${vm_name} did not exit within ${timeout_sec}s"
            return 1
        fi
    fi

    print_success "VM entered ${pm_type} (network disconnected)"
}

recover_pm_state() {
    if [[ "$pm_type" == "wr" ]]; then
        print_info "Warm reset recovers automatically; skipping duration wait"
    else
        print_info "Waiting ${duration}s before recovery"
        sleep "$duration"
    fi

    if [[ "$pm_type" == "s4" || "$pm_type" == "s5" ]]; then
        relaunch_vm
    elif [[ "$pm_type" != "wr" && "$mode" != "rtcwake" ]]; then
        # No RTC alarm was set, so wake the guest through QEMU
        send_monitor_command "system_wakeup" || print_warn "Failed to send system_wakeup"
    fi

    print_info "Waiting for VM network to reconnect (timeout: ${timeout_sec}s)"
    if ! wait_for_network online "$timeout_sec"; then
        print_error "VM did not come back online within ${timeout_sec}s"
        return 1
    fi

    print_success "VM recovered from ${pm_type} (network connected)"
}

################################################################################
# Main
################################################################################

main() {
    local error_msg=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            --setup-ubuntu)
                setup_ubuntu=1
                shift
                ;;
            --setup-windows)
                setup_windows=1
                shift
                ;;
            --)
                shift
                launch_args=("$@")
                break
                ;;
            -c|--config|-d|--vm-id|-u|--username|-p|--password|-P|--pm-type|-m|--mode|-t|--duration|-T|--timeout)
                if [[ -z "$2" || "$2" == -* ]]; then
                    error_msg="Missing value for $1"
                    break
                fi
                case "$1" in
                    -c|--config)   config="$2" ;;
                    -d|--vm-id)    vm_id="$2" ;;
                    -u|--username) username="$2" ;;
                    -p|--password) password="$2" ;;
                    -P|--pm-type)  pm_type="${2,,}" ;;
                    -m|--mode)     mode="${2,,}" ;;
                    -t|--duration) duration="${2%s}" ;;
                    -T|--timeout)  timeout_sec="${2%s}" ;;
                esac
                shift 2
                ;;
            *)
                error_msg="Unknown option $1"
                break
                ;;
        esac
    done

    if [[ -z "$error_msg" ]]; then
        if [[ -z "$config" ]]; then
            error_msg="XML file not specified"
        elif [[ -z "$password" ]]; then
            error_msg="VM password not set (use -p or the VM_PASSWORD environment variable)"
        elif (( setup_ubuntu && setup_windows )); then
            error_msg="--setup-ubuntu and --setup-windows cannot be used together"
        elif [[ -z "$pm_type" && $setup_ubuntu -eq 0 && $setup_windows -eq 0 ]]; then
            error_msg="Power management type not specified"
        elif [[ -n "$pm_type" && ! "$pm_type" =~ ^(s3|s4|s5|wr)$ ]]; then
            error_msg="Invalid pm-type '$pm_type' (expected: s3, s4, s5, wr)"
        elif [[ -n "$mode" && ! "$mode" =~ ^(systemctl|echo|rtcwake|monitor|default)$ ]]; then
            error_msg="Invalid mode '$mode' (expected: systemctl, echo, rtcwake, monitor, default)"
        elif [[ ! "$duration" =~ ^[0-9]+$ ]]; then
            error_msg="Invalid duration '$duration' (expected seconds, e.g. 20 or 20s)"
        elif [[ ! "$timeout_sec" =~ ^[1-9][0-9]*$ ]]; then
            error_msg="Invalid timeout '$timeout_sec' (expected positive seconds)"
        elif [[ -n "$vm_id" && ! "$vm_id" =~ ^[0-9]+$ ]]; then
            error_msg="Invalid VM ID '$vm_id'"
        fi
    fi

    if [[ -n "$error_msg" ]]; then
        echo -e "${RED}Error: $error_msg${NC}"
        show_help
        exit 1
    fi

    check_dependencies || exit 1

    if [[ ! -f "$config" ]]; then
        print_error "Config file not found: $config"
        exit 1
    fi

    if [[ -z "$vm_id" ]]; then
        vm_id=$(xmllint --xpath '//vm[@id]/@id' "$config" 2>/dev/null | grep -oP 'id="\K[0-9]+' | head -n1)
        if [[ -z "$vm_id" ]]; then
            print_error "No VM entries found in $config"
            exit 1
        fi
        print_warn "No VM ID specified; using first VM in config (ID ${vm_id})"
    fi

    vm_name=$(get_vm_value "$vm_id" name)
    os_type=$(get_vm_value "$vm_id" os_type)
    os_type="${os_type,,}"
    ssh_port=$(get_vm_value "$vm_id" ssh_port)
    monitor_port=$(get_vm_value "$vm_id" monitor_port)

    if [[ -z "$vm_name" ]]; then
        print_error "VM ID ${vm_id} not found in $config"
        exit 1
    fi
    if [[ "$os_type" != "ubuntu" && "$os_type" != "windows" ]]; then
        print_error "Unsupported os_type '${os_type}' for VM ${vm_id} (expected: ubuntu, windows)"
        exit 1
    fi
    if [[ ! "$ssh_port" =~ ^[0-9]+$ ]]; then
        print_error "Invalid or missing ssh_port for VM ${vm_id}"
        exit 1
    fi

    if (( setup_ubuntu || setup_windows )); then
        local setup_os="ubuntu"
        (( setup_windows )) && setup_os="windows"
        if [[ "$os_type" != "$setup_os" ]]; then
            print_error "--setup-${setup_os} requires a ${setup_os} VM (VM ${vm_id} is ${os_type})"
            exit 1
        fi
        print_info "Checking VM ${vm_id} (${vm_name}) is online on 127.0.0.1:${ssh_port}"
        if ! is_vm_online; then
            print_error "VM is not reachable over SSH; launch it first and verify credentials"
            exit 1
        fi
        "setup_${setup_os}_pm" || exit 1
        exit 0
    fi

    validate_pm_type || exit 1

    if [[ "$os_type" == "windows" ]]; then
        [[ -n "$mode" ]] && print_warn "Mode '${mode}' ignored on Windows VMs"
        mode="default"
    else
        resolve_mode || exit 1
    fi

    if [[ "$os_type" == "ubuntu" && ( "$mode" == "monitor" || ( "$pm_type" == "s3" && "$mode" != "rtcwake" ) ) ]]; then
        if uses_virsh; then
            print_error "Mode '${mode}' for ${pm_type} needs the QEMU monitor, which --virsh does not provide (use -m rtcwake or the default mode where allowed)"
            exit 1
        fi
        if [[ ! "$monitor_port" =~ ^[0-9]+$ ]]; then
            print_error "Invalid or missing monitor_port for VM ${vm_id} (required by mode '${mode}')"
            exit 1
        fi
    fi

    if [[ "$pm_type" == "s3" && "$duration" -lt 10 ]]; then
        print_warn "Short duration (${duration}s) may let the VM wake before the disconnect is detected"
    fi

    print_info "Checking VM ${vm_id} (${vm_name}) is online on 127.0.0.1:${ssh_port}"
    if ! is_vm_online; then
        print_error "VM is not reachable over SSH; launch it first and verify credentials"
        exit 1
    fi

    if needs_pm_validation; then
        set_pm_checkpoint || exit 1
    fi

    enter_pm_state || exit 1
    recover_pm_state || exit 1

    if needs_pm_validation; then
        validate_pm_success || exit 1
    fi

    print_success "${pm_type} cycle completed successfully for VM ${vm_id} (${vm_name})"
    exit 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
