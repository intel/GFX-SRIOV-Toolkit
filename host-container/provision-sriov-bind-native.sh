#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.

################################################################################
# Intel GPU SR-IOV Provisioning Script (native driver bind variant)
#
# Description:
#   Configures SR-IOV Virtual Functions (VFs) for Intel GPUs with resource
#   allocation for GGTT, contexts, doorbells, and scheduler parameters.
#   Configuration is read from a vGPU profile XML file.
#
#   Identical to scripts/provision-sriov.sh, except VFs are bound directly to
#   their native driver (i915 or xe) instead of vfio-pci, for host-side
#   workloads (e.g. containers) instead of VM passthrough.
#
# Usage:
#   ./provision-sriov-bind-native.sh -n <num_vfs> [-s <scheduler>] [-c <config>]
# Version: 1.6
################################################################################

set -e

################################################################################
# CONSTANTS AND CONFIGURATION
################################################################################

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Default values
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE_DEFAULT="${SCRIPT_DIR}/../config/vgpu-profile/bmg-idv-profile.xml"
GPU_BASE_PATH_DEFAULT="/sys/kernel/debug/dri"

# Configurable paths (can be overridden via command line)
CONFIG_FILE="${CONFIG_FILE_DEFAULT}"
GPU_BASE_PATH="${GPU_BASE_PATH_DEFAULT}"
GT_NAME="gt0"  # Common: gt0, gt, tile0/gt0
PF_SUBPATH="pf"  # Common: pf, iov/pf
VF_SUBPATH="vf"  # Common: vf, iov/vf
MUTTER_RULE_FILE="/etc/udev/rules.d/62-mutter-ignore-sriov-vf.rules"

# Device variables
PCI_DEVICE=""
PCI_SYSFS=""
DRI_CARD=""
GT_PATH=""
GT1_PATH=""  # Optional secondary GT (gt1)
GPU_DRIVER=""  # Detected driver: "xe" or "i915"
RESOURCE_SUBPATH=""  # Extra subdir for resource files: "" for xe, "gt0" for i915

# Configuration variables (populated from XML or command line)
VF_PROFILE=""
GGTT_BYTES=0
LMEM_BYTES=0
CONTEXTS=0
DOORBELLS=0
EXEC_QUANTUM=0
PREEMPT_TIMEOUT=0
PF_GGTT_SPARE_BYTES=0
PF_LMEM_SPARE=0
PF_CONTEXTS_SPARE=0
PF_DOORBELLS_SPARE=0
PF_EXEC_QUANTUM=0
PF_PREEMPT_TIMEOUT=0
SCHEDULER_PROFILE=""
ECC_MODE="off"

################################################################################
# OUTPUT FUNCTIONS
################################################################################

# Print formatted header banner
print_header() {
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}  GPU SR-IOV Provisioning (native driver)${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo ""
}

# Print success message with checkmark
print_success() {
    echo -e "${GREEN}✓${NC} $1"
}

# Print error message with X mark
print_error() {
    echo -e "${RED}✗${NC} $1"
}

# Print info message with info icon
print_info() {
    echo -e "${YELLOW}ℹ${NC} $1"
}

# Get scheduler profile names from XML config for help text
get_scheduler_options() {
    local scheduler_options=""

    if [ ! -f "${CONFIG_FILE}" ] || ! command -v xmllint &> /dev/null; then
        echo "from XML vGPUScheduler/Profile"
        return 0
    fi

    local count
    count=$(xmllint --xpath "count(//vGPUScheduler/Profile/*)" "${CONFIG_FILE}" 2>/dev/null | cut -d'.' -f1)

    if [ -z "${count}" ] || [ "${count}" -eq 0 ] 2>/dev/null; then
        echo "from XML vGPUScheduler/Profile"
        return 0
    fi

    local i
    for ((i=1; i<=count; i++)); do
        local scheduler_name
        scheduler_name=$(xmllint --xpath "name((//vGPUScheduler/Profile/*)[${i}])" "${CONFIG_FILE}" 2>/dev/null)
        [ -z "${scheduler_name}" ] && continue

        if [ -z "${scheduler_options}" ]; then
            scheduler_options="${scheduler_name}"
        else
            scheduler_options="${scheduler_options}, ${scheduler_name}"
        fi
    done

    [ -n "${scheduler_options}" ] && echo "${scheduler_options}" || echo "from XML vGPUScheduler/Profile"
}

################################################################################
# USAGE AND HELP
################################################################################

usage() {
    local scheduler_options
    scheduler_options=$(get_scheduler_options)

    cat << EOF
Usage: $0 [OPTIONS]

Options:
    -n, --num-vfs NUM           Number of VFs to enable
    -s, --scheduler NAME        Scheduler profile (default: from XML vGPUScheduler/Default)
                                Options: ${scheduler_options}
    -e, --ecc MODE              ECC mode: on or off (default: off)
    -c, --config FILE           XML configuration file (default: ${CONFIG_FILE_DEFAULT})
    --pci-device DEVICE         PCI device address (e.g., 0000:00:02.0, auto-detected if not specified)
    --disable                   Disable SR-IOV and remove all VFs
    --no-mutter-ignore          Do not install the udev rule that hides VFs from
                                GNOME/mutter (${MUTTER_RULE_FILE})
    -h, --help                  Show this help message

Examples:
    # Enable 4 VFs using the iGPU profile
    $0 -n 4 -c ../config/vgpu-profile/igpu-idv-profile.xml

    # Disable SR-IOV
    $0 --disable

VFs are bound directly to the PF's native driver (i915 or xe), not vfio-pci.
EOF
    exit 0
}

################################################################################
# SYSTEM VALIDATION FUNCTIONS
################################################################################

# --- Privilege and Filesystem Checks ---

# Check if script is running with root privileges
check_root() {
    if [ "$EUID" -ne 0 ]; then
        print_error "This script must be run as root"
        exit 1
    fi
}

check_debugfs() {
    if [ ! -d "/sys/kernel/debug" ]; then
        print_error "debugfs not mounted"
        print_info "Mount it with: mount -t debugfs none /sys/kernel/debug"
        exit 1
    fi
}

# --- Configuration File Validation ---

# Verify XML configuration file exists and xmllint is available
check_xml_config() {
    if [ ! -f "${CONFIG_FILE}" ]; then
        print_error "Configuration file not found: ${CONFIG_FILE}"
        exit 1
    fi

    if ! command -v xmllint &> /dev/null; then
        print_error "xmllint is not installed. Please install libxml2-utils"
        print_info "Run: sudo apt-get install libxml2-utils"
        exit 1
    fi
}

################################################################################
# GPU DEVICE DETECTION
################################################################################

# --- DRI Card Detection ---

find_dri_card() {
    local pci_dev=$1
    local pci_real
    pci_real=$(readlink -f "/sys/bus/pci/devices/${pci_dev}" 2>/dev/null)

    for card_path in /sys/class/drm/card*; do
        if [ -L "${card_path}/device" ]; then
            local card_dev
            card_dev=$(readlink -f "${card_path}/device" 2>/dev/null)
            if [ "$card_dev" = "$pci_real" ]; then
                echo "${card_path##*/card}"
                return 0
            fi
        fi
    done
    return 1
}

# --- Path Detection Helpers ---

detect_gt_path() {
    local dri_card=$1

    if [ "$GPU_DRIVER" = "xe" ]; then
        # xe: PF/VF paths are under debugfs
        local base_path="${GPU_BASE_PATH}/${dri_card}"
        local gt_variations=("$GT_NAME" "gt0" "gt" "tile0/gt0" "tile0/gt")

        for gt_var in "${gt_variations[@]}"; do
            if [ -d "${base_path}/${gt_var}" ]; then
                echo "${base_path}/${gt_var}"
                return 0
            fi
        done

        # Not found, return default and let validation handle it
        echo "${base_path}/${GT_NAME}"
        return 1
    else
        # i915 (fallback): PF/VF paths are under sysfs prelim_iov
        local iov_path="${PCI_SYSFS}/drm/card${dri_card}/prelim_iov"
        if [ -d "$iov_path" ]; then
            echo "$iov_path"
            return 0
        fi
        # Not found, return expected path and let validation handle it
        echo "$iov_path"
        return 1
    fi
}

detect_pf_path() {
    local gt_path=$1

    # Try common PF path variations
    local pf_variations=("$PF_SUBPATH" "pf" "iov/pf" "sriov/pf")

    for pf_var in "${pf_variations[@]}"; do
        if [ -d "${gt_path}/${pf_var}" ]; then
            echo "${pf_var}"
            return 0
        fi
    done

    echo "$PF_SUBPATH"
    return 1
}

detect_vf_path() {
    local gt_path=$1

    # Try common VF path variations (check for vf1 as indicator)
    local vf_variations=("${VF_SUBPATH}1" "vf1" "iov/vf1" "sriov/vf1")

    for vf_var in "${vf_variations[@]}"; do
        if [ -d "${gt_path}/${vf_var}" ]; then
            # Extract the base path (remove the '1')
            echo "${vf_var%1}"
            return 0
        fi
    done

    echo "$VF_SUBPATH"
    return 1
}

# --- Driver Detection ---

# Detect whether the GPU is using the xe or i915 driver
detect_gpu_driver() {
    local pci_dev=$1
    local driver_link="/sys/bus/pci/devices/${pci_dev}/driver"

    if [ -L "$driver_link" ]; then
        local driver_name
        driver_name=$(basename "$(readlink -f "$driver_link")")
        case "$driver_name" in
            xe)
                GPU_DRIVER="xe"
                ;;
            i915)
                GPU_DRIVER="i915"
                RESOURCE_SUBPATH="gt0"
                ;;
            *)
                print_error "Unsupported GPU driver: ${driver_name} (expected xe or i915)"
                exit 1
                ;;
        esac
    else
        print_error "No driver bound to GPU device ${pci_dev}"
        print_info "Ensure xe or i915 driver is loaded"
        exit 1
    fi
}

# --- Main GPU Detection ---

detect_intel_gpu() {
    print_info "Detecting Intel GPU device..."

    local gpu_devices=()
    for device in /sys/bus/pci/devices/*; do
        [ -f "${device}/vendor" ] || continue
        local vendor
        vendor=$(cat "${device}/vendor" 2>/dev/null)
        [ "$vendor" = "0x8086" ] || continue
        [ -f "${device}/class" ] || continue
        local class
        class=$(cat "${device}/class" 2>/dev/null)
        [[ "$class" == 0x03* ]] && gpu_devices+=("$(basename "$device")")
    done

    [ ${#gpu_devices[@]} -eq 0 ] && { print_error "No Intel GPU device found"; exit 1; }

    if [ ${#gpu_devices[@]} -gt 1 ]; then
        print_info "Multiple Intel GPUs found: ${gpu_devices[*]}"
        print_info "Using first device (use --pci-device to select different one)"
    fi

    PCI_DEVICE="${gpu_devices[0]}"
    PCI_SYSFS="/sys/bus/pci/devices/${PCI_DEVICE}"
    print_success "Found Intel GPU: ${PCI_DEVICE}"

    # Detect driver type
    detect_gpu_driver "$PCI_DEVICE"
    print_info "Detected GPU driver: ${GPU_DRIVER}"

    DRI_CARD=$(find_dri_card "$PCI_DEVICE") || { print_error "DRI card not found for ${PCI_DEVICE}"; exit 1; }
    print_success "Found DRI card: ${DRI_CARD}"

    GT_PATH=$(detect_gt_path "$DRI_CARD")
    print_info "Using ${GPU_DRIVER} GT path: ${GT_PATH}"

    # Check for secondary GT (gt1) - xe only
    if [ "$GPU_DRIVER" = "xe" ]; then
        local base_path="${GPU_BASE_PATH}/${DRI_CARD}"
        if [ -d "${base_path}/gt1" ]; then
            GT1_PATH="${base_path}/gt1"
            print_info "Found secondary GT: ${GT1_PATH}"
        fi
    fi
}

# --- GPU Device Validation ---

check_gpu_device() {
    if [ ! -d "${PCI_SYSFS}" ]; then
        print_error "GPU device ${PCI_DEVICE} not found in sysfs"
        exit 1
    fi

    if [ "$GPU_DRIVER" = "i915" ]; then
        # i915: validate the prelim_iov sysfs path
        if [ ! -d "${GT_PATH}" ]; then
            print_error "i915 IOV path not found: ${GT_PATH}"
            print_info "Ensure i915 driver is loaded with SR-IOV (prelim_iov) support"
            exit 1
        fi
    else
        # xe: validate debugfs paths
        check_debugfs

        if [ ! -d "${GPU_BASE_PATH}/${DRI_CARD}" ]; then
            print_error "GPU device DRI card ${DRI_CARD} not found in debugfs"
            exit 1
        fi

        if [ ! -d "${GT_PATH}" ]; then
            print_error "GT path ${GT_PATH} not found in debugfs"
            exit 1
        fi
    fi

    # Check if SR-IOV is supported
    if [ ! -f "${PCI_SYSFS}/sriov_totalvfs" ]; then
        print_error "SR-IOV not supported on device ${PCI_DEVICE}"
        exit 1
    fi

    local max_vfs
    max_vfs=$(cat "${PCI_SYSFS}/sriov_totalvfs" 2>/dev/null || echo "0")
    print_success "SR-IOV supported with maximum ${max_vfs} VFs"
}

################################################################################
# XML CONFIGURATION PARSING
################################################################################

# --- Configuration Parsing ---

parse_config_from_xml() {
    local num_vfs=$1 scheduler=$2
    num_vfs=$(echo "$num_vfs" | tr -d '[:space:]')

    # Parse PF resources
    PF_GGTT_SPARE_BYTES=$(xmllint --xpath "string(//PFResources/Profile/MinimumPFResources/GGTTSize)" "${CONFIG_FILE}" 2>/dev/null)
    PF_CONTEXTS_SPARE=$(xmllint --xpath "string(//PFResources/Profile/MinimumPFResources/Contexts)" "${CONFIG_FILE}" 2>/dev/null)
    PF_DOORBELLS_SPARE=$(xmllint --xpath "string(//PFResources/Profile/MinimumPFResources/Doorbells)" "${CONFIG_FILE}" 2>/dev/null)

    # Parse PF LMEM spare based on ECC mode
    if [ "$ECC_MODE" = "on" ]; then
        PF_LMEM_SPARE=$(xmllint --xpath "string(//PFResources/Profile/MinimumPFResources/LocalMemoryEccOn)" "${CONFIG_FILE}" 2>/dev/null)
    else
        PF_LMEM_SPARE=$(xmllint --xpath "string(//PFResources/Profile/MinimumPFResources/LocalMemoryEccOff)" "${CONFIG_FILE}" 2>/dev/null)
    fi

    # Default to 0 if not specified in XML
    [ -z "$PF_LMEM_SPARE" ] && PF_LMEM_SPARE=0
    [ -z "$PF_CONTEXTS_SPARE" ] && PF_CONTEXTS_SPARE=0
    [ -z "$PF_DOORBELLS_SPARE" ] && PF_DOORBELLS_SPARE=0

    # Resolve profile by VFCount
    local profile
    profile=$(xmllint --xpath "name(//vGPUResources/Profile/*[normalize-space(VFCount)='${num_vfs}'][1])" "${CONFIG_FILE}" 2>/dev/null)
    [ -z "$profile" ] && { print_error "No vGPU profile found for VFCount=${num_vfs}"; return 1; }
    VF_PROFILE="$profile"

    GGTT_BYTES=$(xmllint --xpath "string(//vGPUResources/Profile/${profile}/GGTTSize)" "${CONFIG_FILE}" 2>/dev/null)
    CONTEXTS=$(xmllint --xpath "string(//vGPUResources/Profile/${profile}/Contexts)" "${CONFIG_FILE}" 2>/dev/null)
    DOORBELLS=$(xmllint --xpath "string(//vGPUResources/Profile/${profile}/Doorbells)" "${CONFIG_FILE}" 2>/dev/null)

    # Parse LocalMemory based on ECC mode
    if [ "$ECC_MODE" = "on" ]; then
        LMEM_BYTES=$(xmllint --xpath "string(//vGPUResources/Profile/${profile}/LocalMemoryEccOn)" "${CONFIG_FILE}" 2>/dev/null)
    else
        LMEM_BYTES=$(xmllint --xpath "string(//vGPUResources/Profile/${profile}/LocalMemoryEccOff)" "${CONFIG_FILE}" 2>/dev/null)
    fi

    # Default LMEM to 0 if not specified
    [ -z "$LMEM_BYTES" ] && LMEM_BYTES=0

    [ -z "$GGTT_BYTES" ] || [ -z "$CONTEXTS" ] || [ -z "$DOORBELLS" ] && { print_error "Failed to parse profile ${profile}"; return 1; }

    # Parse scheduler
    PF_EXEC_QUANTUM=$(xmllint --xpath "string(//vGPUScheduler/Profile/${scheduler}/GPUTimeSlicing/PFExecutionQuantum)" "${CONFIG_FILE}" 2>/dev/null)
    PF_PREEMPT_TIMEOUT=$(xmllint --xpath "string(//vGPUScheduler/Profile/${scheduler}/GPUTimeSlicing/PFPreemptionTimeout)" "${CONFIG_FILE}" 2>/dev/null)
    EXEC_QUANTUM=$(xmllint --xpath "string(//vGPUScheduler/Profile/${scheduler}/GPUTimeSlicing/VFAttributes/VF[@VFCount='${num_vfs}']/ExecutionQuantum)" "${CONFIG_FILE}" 2>/dev/null)
    PREEMPT_TIMEOUT=$(xmllint --xpath "string(//vGPUScheduler/Profile/${scheduler}/GPUTimeSlicing/VFAttributes/VF[@VFCount='${num_vfs}']/PreemptionTimeout)" "${CONFIG_FILE}" 2>/dev/null)

    # Default PF scheduler if not specified
    [ -z "$PF_EXEC_QUANTUM" ] && PF_EXEC_QUANTUM=0
    [ -z "$PF_PREEMPT_TIMEOUT" ] && PF_PREEMPT_TIMEOUT=0

    [ -z "$EXEC_QUANTUM" ] || [ -z "$PREEMPT_TIMEOUT" ] && { print_error "Failed to parse scheduler ${scheduler}"; return 1; }

    print_success "Configuration loaded: Profile=${profile}, Scheduler=${scheduler}"
}

################################################################################
# NATIVE DRIVER BINDING (i915/xe, instead of vfio-pci)
################################################################################

# Stops vfio-pci from auto-claiming VFs with this PF's device ID, in case a
# previous run (or another tool) registered it via vfio-pci/new_id.
unregister_vfio_id_for_pf() {
    local device_id

    [ -f "${PCI_SYSFS}/device" ] || return 0
    [ -w "/sys/bus/pci/drivers/vfio-pci/remove_id" ] || return 0

    device_id=$(sed 's/0x//' < "${PCI_SYSFS}/device")
    echo "8086 ${device_id}" > /sys/bus/pci/drivers/vfio-pci/remove_id 2>/dev/null || true
}

# Binds a single VF to the given driver (i915 or xe), unbinding it from
# whatever it is currently on first, with retries for transient VF states.
bind_vf_to_driver() {
    local driver_name=$1 vf_bdf=$2
    local vf_sysfs="/sys/bus/pci/devices/${vf_bdf}"

    [ -d "${vf_sysfs}" ] || { print_error "VF not found in sysfs: ${vf_bdf}"; return 1; }

    if [ -e "${vf_sysfs}/driver_override" ]; then
        echo "${driver_name}" > "${vf_sysfs}/driver_override"
    fi

    if [ -L "${vf_sysfs}/driver" ]; then
        local cur_driver
        cur_driver=$(basename "$(readlink -f "${vf_sysfs}/driver")")
        if [ "${cur_driver}" != "${driver_name}" ]; then
            echo "${vf_bdf}" > "${vf_sysfs}/driver/unbind"
        fi
    fi

    modprobe "${driver_name}" 2>/dev/null || true

    if [ ! -d "/sys/bus/pci/drivers/${driver_name}" ]; then
        print_error "${driver_name} driver sysfs path not found"
        return 1
    fi

    local attempt
    for attempt in {1..10}; do
        # First try explicit bind to the target driver.
        echo "${vf_bdf}" > "/sys/bus/pci/drivers/${driver_name}/bind" 2>/dev/null || \
            echo "${vf_bdf}" > /sys/bus/pci/drivers_probe 2>/dev/null || true

        if [ -L "${vf_sysfs}/driver" ] && [ "$(basename "$(readlink -f "${vf_sysfs}/driver")")" = "${driver_name}" ]; then
            return 0
        fi

        sleep 0.2
    done

    print_error "Failed to bind ${vf_bdf} to ${driver_name} after retries"
    return 1
}

# GNOME's compositor (mutter) tries to hot-plug every new DRM device. VF nodes
# created while it runs make gnome-shell crash, which ends the desktop session.
# Tag the DRM nodes of every SR-IOV VF (only VFs have device/physfn) so mutter
# ignores them; the PF and other GPUs are not affected. Needs mutter >= 42.
install_mutter_ignore_rule() {
    local rule='SUBSYSTEM=="drm", TEST=="device/physfn", TAG+="mutter-device-ignore"'

    if [ ! -d "$(dirname "$MUTTER_RULE_FILE")" ]; then
        print_info "No $(dirname "$MUTTER_RULE_FILE"), skipping mutter udev rule"
        return 0
    fi

    if grep -qxF "$rule" "$MUTTER_RULE_FILE" 2>/dev/null; then
        print_info "mutter udev rule already present (${MUTTER_RULE_FILE})"
    else
        printf '# Installed by %s: keep GNOME/mutter from using SR-IOV VF DRM nodes\n%s\n' \
            "$(basename "$0")" "$rule" > "$MUTTER_RULE_FILE"
        print_success "Installed mutter udev rule: ${MUTTER_RULE_FILE}"
    fi

    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules
    fi
}

# Binds all enabled VFs on the current PF to its native driver (i915 or xe).
bind_all_vfs_to_native_driver() {
    local num_vfs=$1
    local i vf_link vf_bdf

    unregister_vfio_id_for_pf

    print_info "Binding VF devices to ${GPU_DRIVER} driver..."

    for ((i=0; i<num_vfs; i++)); do
        vf_link="${PCI_SYSFS}/virtfn${i}"
        if [ ! -L "${vf_link}" ]; then
            print_error "Missing VF link: ${vf_link}"
            continue
        fi

        vf_bdf=$(basename "$(readlink -f "${vf_link}")")
        bind_vf_to_driver "${GPU_DRIVER}" "${vf_bdf}"
    done

    print_success "VF devices bound to ${GPU_DRIVER} driver"
}

################################################################################
# SR-IOV ENABLE/DISABLE OPERATIONS
################################################################################

# Disable SR-IOV and remove all VFs
disable_sriov() {
    print_info "Disabling SR-IOV..."

    [ ! -f "${PCI_SYSFS}/sriov_numvfs" ] && { print_error "SR-IOV not supported on this device"; exit 1; }

    # Clear VF resource quotas before disabling SR-IOV
    clear_all_vf_quotas

    # Disable SR-IOV (kernel unbinds/removes VF devices automatically)
    echo 0 > "${PCI_SYSFS}/sriov_numvfs"
    print_success "SR-IOV disabled"

    # Clear PF spare allocations
    local pf_path
    pf_path="${GT_PATH}/$(detect_pf_path "$GT_PATH")${RESOURCE_SUBPATH:+/${RESOURCE_SUBPATH}}"
    [ -d "${pf_path}" ] && clear_pf_spare "$pf_path"

    # Also clear secondary GT if present
    if [ -n "$GT1_PATH" ]; then
        local pf1_path
        pf1_path="${GT1_PATH}/$(detect_pf_path "$GT1_PATH")${RESOURCE_SUBPATH:+/${RESOURCE_SUBPATH}}"
        [ -d "${pf1_path}" ] && clear_pf_spare "$pf1_path"
    fi
}

# Restore PF auto-provisioning (left disabled from a prior disable/clear cycle); if still off when
# VFs are enabled, Windows VF guest drivers fail to initialize (yellow-bang/Code 43)
# This attribute only exists on i915 (prelim_iov); xe has no equivalent.
enable_pf_auto_provisioning() {
    [ "$GPU_DRIVER" = "i915" ] || return 0

    local gt_path=${1:-$GT_PATH}
    local pf_path="${gt_path}/$(detect_pf_path "$gt_path")"
    local auto_prov_file="${pf_path}/auto_provisioning"

    [ -f "$auto_prov_file" ] || return 0

    if echo 1 > "$auto_prov_file" 2>/dev/null; then
        print_success "Re-enabled PF auto-provisioning (${auto_prov_file})"
    else
        print_error "Failed to re-enable PF auto-provisioning at ${auto_prov_file}"
    fi
}

# Enable specified number of VFs and wait for debugfs paths
enable_vfs() {
    local num_vfs=$1

    print_info "Enabling ${num_vfs} Virtual Functions..."

    # Disable driver autoprobe to prevent xe driver from binding to VFs (avoids register access warnings)
    if [ -f "${PCI_SYSFS}/sriov_drivers_autoprobe" ]; then
        echo 0 > "${PCI_SYSFS}/sriov_drivers_autoprobe" 2>/dev/null || true
        print_info "Disabled driver autoprobe for VFs"
    fi

    # Ensure PF auto-provisioning is on before VFs come up, regardless of prior disable state
    enable_pf_auto_provisioning "$GT_PATH"
    if [ -n "$GT1_PATH" ] && [ "$GT1_PATH" != "$GT_PATH" ]; then
        enable_pf_auto_provisioning "$GT1_PATH"
    fi

    # Enable VFs
    echo "${num_vfs}" > "${PCI_SYSFS}/sriov_numvfs"
    sleep 2

    # Re-enable autoprobe (VFs are explicitly bound to the native driver below)
    if [ -f "${PCI_SYSFS}/sriov_drivers_autoprobe" ]; then
        echo 1 > "${PCI_SYSFS}/sriov_drivers_autoprobe" 2>/dev/null || true
    fi

    print_success "Enabled ${num_vfs} VFs in sysfs"

    # Auto-detect VF path structure
    print_info "Detecting SR-IOV debugfs structure..."
    local detected_vf_path
    detected_vf_path=$(detect_vf_path "$GT_PATH")
    if [ "$detected_vf_path" != "$VF_SUBPATH" ]; then
        print_info "Detected VF path: ${detected_vf_path}"
        VF_SUBPATH="$detected_vf_path"
    fi

    local retries=10
    while [ $retries -gt 0 ]; do
        if [ -d "${GT_PATH}/${VF_SUBPATH}1" ]; then
            print_success "SR-IOV debugfs paths ready: ${GT_PATH}/${VF_SUBPATH}#"

            # Temporarily claim VFs with an inert placeholder driver (vfio-pci)
            # so i915/xe does not initialize them before quotas are
            # provisioned via GuC; rebound to the native driver afterward.
            print_info "Temporarily claiming VF devices with vfio-pci..."
            modprobe vfio-pci 2>/dev/null || print_info "vfio-pci already loaded"
            if [ -f "${PCI_SYSFS}/device" ] && [ -d "/sys/bus/pci/drivers/vfio-pci" ]; then
                local device_id
                device_id=$(sed 's/0x//' < "${PCI_SYSFS}/device")
                echo "8086 ${device_id}" > /sys/bus/pci/drivers/vfio-pci/new_id 2>/dev/null || \
                    print_info "Device ID already registered with vfio-pci"
            fi

            return 0
        fi
        sleep 1
        ((retries--))
    done

    # Check if at least the base GT/IOV path exists
    if [ ! -d "${GT_PATH}" ]; then
        print_error "GT/IOV base path not found: ${GT_PATH}"
        print_info "Please ensure ${GPU_DRIVER} driver is loaded with SR-IOV support"
        exit 1
    fi

    # VF paths not found
    print_error "SR-IOV VF paths not created under: ${GT_PATH}"
    print_info "Possible causes:"
    print_info "  - ${GPU_DRIVER} driver doesn't support SR-IOV VF interface"
    print_info "  - Wrong PCI device selected"
    print_info "  - SR-IOV not enabled in kernel/BIOS"
    print_info ""
    print_info "Available paths under ${GT_PATH}:"
    ls -la "${GT_PATH}/" 2>/dev/null || echo "  (unable to list)"
    exit 1
}

################################################################################
# RESOURCE PROVISIONING FUNCTIONS
################################################################################

# --- Helper Functions ---

# Helper to write VF quota value if different from current
write_vf_quota() {
    local vf_path=$1 file=$2 value=$3

    [ ! -f "${vf_path}/${file}" ] && return 0

    local current
    current=$(cat "${vf_path}/${file}" 2>/dev/null || echo "0")
    [ "$current" = "$value" ] && return 0

    echo "$value" > "${vf_path}/${file}" 2>/dev/null || {
        print_error "Failed to write ${value} to ${vf_path}/${file}"
        return 1
    }
}

# Helper to write PF spare value if non-zero
write_pf_spare() {
    local pf_path=$1 resource=$2 value=$3 display_value=$4

    [ ! -f "${pf_path}/${resource}_spare" ] && return 0
    [ "$value" -eq 0 ] && return 0

    echo "$value" > "${pf_path}/${resource}_spare" 2>/dev/null && echo "$display_value"
}

# --- PF Resource Management ---

# Clear/reset PF spare allocations to 0 (GGTT, contexts, doorbells)
clear_pf_spare() {
    local pf_path=$1

    local cleared_resources=()

    # Reset GGTT spare to 0
    if [ -f "${pf_path}/ggtt_spare" ]; then
        echo "67108864" > "${pf_path}/ggtt_spare" 2>/dev/null && cleared_resources+=("ggtt=67108864")
    fi

    # Reset LMEM spare to 0
    if [ -f "${pf_path}/lmem_spare" ]; then
        echo "0" > "${pf_path}/lmem_spare" 2>/dev/null && cleared_resources+=("lmem=0")
    fi

    # Reset contexts spare to 0
    if [ -f "${pf_path}/contexts_spare" ]; then
        echo "256" > "${pf_path}/contexts_spare" 2>/dev/null && cleared_resources+=("contexts=256")
    fi

    # Reset doorbells spare to 0
    if [ -f "${pf_path}/doorbells_spare" ]; then
        echo "0" > "${pf_path}/doorbells_spare" 2>/dev/null && cleared_resources+=("doorbells=0")
    fi

    if [ ${#cleared_resources[@]} -gt 0 ]; then
        print_success "Cleared PF spare: ${cleared_resources[*]}"
    fi
}

# --- VF Resource Management ---

# Clear all VF resource quotas
clear_all_vf_quotas() {
    local current_vfs
    current_vfs=$(cat "${PCI_SYSFS}/sriov_numvfs" 2>/dev/null || echo "0")
    [ "$current_vfs" -eq 0 ] && return 0

    print_info "Clearing VF resource quotas for ${current_vfs} VFs..."

    # Clear quotas for both GT0 and GT1 (if present) in one loop
    for ((vf=1; vf<=current_vfs; vf++)); do
        for gt_path in "$GT_PATH" ${GT1_PATH:+"$GT1_PATH"}; do
            local vf_path="${gt_path}/${VF_SUBPATH}${vf}${RESOURCE_SUBPATH:+/${RESOURCE_SUBPATH}}"
            [ ! -d "$vf_path" ] && continue

            if [ -f "$vf_path/ggtt_quota" ]; then echo "0" > "$vf_path/ggtt_quota" 2>/dev/null; fi
            if [ -f "$vf_path/lmem_quota" ]; then echo "0" > "$vf_path/lmem_quota" 2>/dev/null; fi
            if [ -f "$vf_path/contexts_quota" ]; then echo "0" > "$vf_path/contexts_quota" 2>/dev/null; fi
            if [ -f "$vf_path/doorbells_quota" ]; then echo "0" > "$vf_path/doorbells_quota" 2>/dev/null; fi
        done
    done

    print_success "Cleared resource quotas for ${current_vfs} VFs"
}

# Configure PF resources with specified spare allocations
provision_pf_resources() {
    local pf_path
    pf_path="${GT_PATH}/$(detect_pf_path "$GT_PATH")${RESOURCE_SUBPATH:+/${RESOURCE_SUBPATH}}"

    if [ ! -d "${pf_path}" ]; then
        print_info "PF path not found (${pf_path}), skipping PF spare configuration"
        return 0
    fi

    # Set configured spare values (only if > 0)
    local configured=()
    configured+=("$(write_pf_spare "$pf_path" "ggtt" "$PF_GGTT_SPARE_BYTES" "ggtt=$((PF_GGTT_SPARE_BYTES / 1024 / 1024))MiB")")
    configured+=("$(write_pf_spare "$pf_path" "lmem" "$PF_LMEM_SPARE" "lmem=$((PF_LMEM_SPARE / 1024 / 1024))MiB")")
    configured+=("$(write_pf_spare "$pf_path" "contexts" "$PF_CONTEXTS_SPARE" "contexts=${PF_CONTEXTS_SPARE}")")
    configured+=("$(write_pf_spare "$pf_path" "doorbells" "$PF_DOORBELLS_SPARE" "doorbells=${PF_DOORBELLS_SPARE}")")

    # Set PF scheduler parameters
    if [ -f "${pf_path}/exec_quantum_ms" ] && [ "$PF_EXEC_QUANTUM" -gt 0 ]; then
        echo "$PF_EXEC_QUANTUM" > "${pf_path}/exec_quantum_ms" 2>/dev/null && \
            configured+=("exec_quantum=${PF_EXEC_QUANTUM}ms")
    fi

    if [ -f "${pf_path}/preempt_timeout_us" ] && [ "$PF_PREEMPT_TIMEOUT" -gt 0 ]; then
        echo "$PF_PREEMPT_TIMEOUT" > "${pf_path}/preempt_timeout_us" 2>/dev/null && \
            configured+=("preempt_timeout=${PF_PREEMPT_TIMEOUT}us")
    fi

    if [ ${#configured[@]} -gt 0 ]; then
        print_success "Configured PF spare: ${configured[*]}"
    fi
}

# --- VF Resource Provisioning ---

# Provision resources for a single VF
provision_single_vf() {
    local vf_num=$1
    local vf_path="${GT_PATH}/${VF_SUBPATH}${vf_num}${RESOURCE_SUBPATH:+/${RESOURCE_SUBPATH}}"

    [ -d "${vf_path}" ] || { print_error "VF${vf_num} path not found: ${vf_path}"; return 1; }

    write_vf_quota "$vf_path" "ggtt_quota" "$GGTT_BYTES"
    write_vf_quota "$vf_path" "lmem_quota" "$LMEM_BYTES"
    write_vf_quota "$vf_path" "contexts_quota" "$CONTEXTS"
    write_vf_quota "$vf_path" "doorbells_quota" "$DOORBELLS"
    write_vf_quota "$vf_path" "exec_quantum_ms" "$EXEC_QUANTUM"
    write_vf_quota "$vf_path" "preempt_timeout_us" "$PREEMPT_TIMEOUT"
}

################################################################################
# COMMAND LINE ARGUMENT PARSING
################################################################################

NUM_VFS=""
VF_PROFILE=""
SCHEDULER_PROFILE=""
ECC_MODE="off"
DISABLE_SRIOV=false
INSTALL_MUTTER_RULE=true

while [[ $# -gt 0 ]]; do
    case $1 in
        -n|--num-vfs)
            NUM_VFS="$2"
            shift 2
            ;;
        -s|--scheduler)
            SCHEDULER_PROFILE="$2"
            shift 2
            ;;
        -e|--ecc)
            ECC_MODE="$2"
            shift 2
            ;;
        -c|--config)
            CONFIG_FILE="$2"
            shift 2
            ;;
        --pci-device)
            PCI_DEVICE="$2"
            shift 2
            ;;
        --disable)
            DISABLE_SRIOV=true
            shift
            ;;
        --no-mutter-ignore)
            INSTALL_MUTTER_RULE=false
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            print_error "Unknown option: $1"
            usage
            ;;
    esac
done

################################################################################
# MAIN EXECUTION
################################################################################

# Validate prerequisites
check_root

# Detect or validate GPU device
if [ -z "$PCI_DEVICE" ]; then
    detect_intel_gpu
else
    print_info "Using specified PCI device: ${PCI_DEVICE}"
    PCI_SYSFS="/sys/bus/pci/devices/${PCI_DEVICE}"

    # Detect driver type
    detect_gpu_driver "$PCI_DEVICE"
    print_info "Detected GPU driver: ${GPU_DRIVER}"

    DRI_CARD=$(find_dri_card "$PCI_DEVICE") || { print_error "DRI card not found for ${PCI_DEVICE}"; exit 1; }
    print_success "Found DRI card: ${DRI_CARD}"

    GT_PATH=$(detect_gt_path "$DRI_CARD")
    print_info "Using ${GPU_DRIVER} IOV path: ${GT_PATH}"

    # Check for secondary GT (gt1) - xe only
    if [ "$GPU_DRIVER" = "xe" ]; then
        base_path="${GPU_BASE_PATH}/${DRI_CARD}"
        if [ -d "${base_path}/gt1" ]; then
            GT1_PATH="${base_path}/gt1"
            print_info "Found secondary GT: ${GT1_PATH}"
        fi
    fi
fi

check_gpu_device

# Handle disable request
[ "$DISABLE_SRIOV" = true ] && { disable_sriov; exit 0; }

# Validate parameters
[ -z "$NUM_VFS" ] && { print_error "Number of VFs not specified"; usage; }
[ "$ECC_MODE" != "on" ] && [ "$ECC_MODE" != "off" ] && { print_error "Invalid ECC mode: ${ECC_MODE}"; exit 1; }

check_xml_config
print_header

# Read default scheduler from XML if not specified
if [ -z "$SCHEDULER_PROFILE" ]; then
    SCHEDULER_PROFILE=$(xmllint --xpath "string(//vGPUScheduler/Default)" "${CONFIG_FILE}" 2>/dev/null)
    [ -n "$SCHEDULER_PROFILE" ] && print_info "Using default scheduler from profile: ${SCHEDULER_PROFILE}"
fi

# Load configuration
parse_config_from_xml "$NUM_VFS" "$SCHEDULER_PROFILE" || exit 1
echo ""

# Cleanup existing VFs if any by calling disable_sriov
if [ -f "${PCI_SYSFS}/sriov_numvfs" ]; then
    current_vfs=$(cat "${PCI_SYSFS}/sriov_numvfs" 2>/dev/null || echo "0")
    if [ "$current_vfs" -gt 0 ]; then
        disable_sriov
    else
        # No active VFs, but still reset PF spare to defaults to ensure clean state
        pf_path="${GT_PATH}/$(detect_pf_path "$GT_PATH")${RESOURCE_SUBPATH:+/${RESOURCE_SUBPATH}}"
        [ -d "${pf_path}" ] && clear_pf_spare "$pf_path"
        if [ -n "$GT1_PATH" ]; then
            pf1_path="${GT1_PATH}/$(detect_pf_path "$GT1_PATH")${RESOURCE_SUBPATH:+/${RESOURCE_SUBPATH}}"
            [ -d "${pf1_path}" ] && clear_pf_spare "$pf1_path"
        fi
    fi
fi

# The rule must be loaded before VFs are bound to the native driver, which is
# when their DRM nodes appear.
if [ "$INSTALL_MUTTER_RULE" = true ]; then
    install_mutter_ignore_rule
else
    print_info "Skipping mutter udev rule (--no-mutter-ignore)"
fi

# Configure PF resources and enable VFs
# xe: PF spare → enable VFs → VF quotas
# i915: enable VFs → VF quotas → PF spare (kernel reserves from available pool on PF spare write)
if [ "$GPU_DRIVER" = "i915" ]; then
    enable_vfs "${NUM_VFS}"
else
    provision_pf_resources
    if [ -n "$GT1_PATH" ]; then
        saved_gt_path="$GT_PATH"
        GT_PATH="$GT1_PATH"
        provision_pf_resources
        GT_PATH="$saved_gt_path"
        print_success "PF resources configured for gt1"
    fi
    echo ""
    enable_vfs "${NUM_VFS}"
fi
echo ""

# Provision VF resources
print_info "Provisioning ${NUM_VFS} VFs with resources:"
if [ "$LMEM_BYTES" -gt 0 ]; then
    print_info "  LMEM: $((LMEM_BYTES / 1024 / 1024)) MiB | GGTT: $((GGTT_BYTES / 1024 / 1024)) MiB | Contexts: ${CONTEXTS} | Doorbells: ${DOORBELLS}"
else
    print_info "  GGTT: $((GGTT_BYTES / 1024 / 1024)) MiB | Contexts: ${CONTEXTS} | Doorbells: ${DOORBELLS}"
fi
print_info "  Exec Quantum: ${EXEC_QUANTUM} ms | Preempt Timeout: ${PREEMPT_TIMEOUT} us"
echo ""

for ((i=1; i<=NUM_VFS; i++)); do
    provision_single_vf "${i}" && print_success "VF${i} provisioned on gt0" || exit 1

    if [ -n "$GT1_PATH" ]; then
        saved_gt_path="$GT_PATH"
        GT_PATH="$GT1_PATH"
        provision_single_vf "${i}" && print_success "VF${i} provisioned on gt1" || exit 1
        GT_PATH="$saved_gt_path"
    fi
done

# i915: set PF spare AFTER VF quotas (kernel reserves from available pool on PF spare write)
if [ "$GPU_DRIVER" = "i915" ]; then
    echo ""
    provision_pf_resources
fi

# Rebind VFs from the temporary vfio-pci placeholder to the native driver,
# now that GuC quota provisioning above has completed.
echo ""
bind_all_vfs_to_native_driver "${NUM_VFS}"

# Summary
echo ""
print_success "SR-IOV provisioning completed!"
print_info "Profile: ${VF_PROFILE} | Scheduler: ${SCHEDULER_PROFILE} | ECC: ${ECC_MODE} | VFs: ${NUM_VFS} | Device: ${PCI_DEVICE} (card${DRI_CARD})"
print_info "VF devices are bound directly to the ${GPU_DRIVER} driver (no vfio-pci)"
print_info "Verify with: ./read-sriov-resources.sh"
