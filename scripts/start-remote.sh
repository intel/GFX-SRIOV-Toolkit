#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.
# Version: 1.0
#
# Start Remote Viewer Script
#
# Description:
#   Starts a SPICE client (remote-viewer) against a VM launched in a SPICE
#   display mode (see config/vm-config/igpu-spice-config.xml), logs the session
#   with timestamps and records the settings the run was really started with.
#
#   Run it as the desktop user on the client machine (not with sudo). When
#   started from ssh or a terminal without desktop variables, the display
#   variables are borrowed from the desktop session's systemd user environment;
#   variables already set are never overridden.
#
# Usage:
#   ./start-remote.sh [-h|--help] [SERVER]
#
# Settings (environment variables; can be given for one run only):
#   SERVER       SPICE URI (default: spice://localhost:5901); a positional
#                argument overrides it
#   LOG          log file (default: ~/spice-client-logs/spice-client-<time>.log);
#                an existing log is never overwritten
#   BACKEND      auto | wayland | x11 (default: auto, follows the desktop session)
#   PROFILE      diag = GStreamer debug on, for diagnosing (default)
#                lean = SPICE trace only, for measuring fps/latency
#   FULLSCREEN   1 = fullscreen (-f), keeps the window size the same across runs
#   STATS        1 = --spice-stats overlay (only for a client build that has it)
#   GST_DOT_DIR  GStreamer pipeline dot-file directory for PROFILE=diag
#                (default: /tmp/gst-dots-spice-gtk)
#
# Examples:
#   ./start-remote.sh
#   ./start-remote.sh spice://192.168.1.10:5902
#   FULLSCREEN=1 PROFILE=lean ./start-remote.sh
#   BACKEND=x11 ./start-remote.sh
#
# Requirements:
#   sudo apt install virt-viewer moreutils   (remote-viewer, ts)

RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

show_help() {
    sed -n '/^# Usage:/,/^# Requirements:/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
    echo "Requirements:"
    echo "  sudo apt install virt-viewer moreutils   (remote-viewer, ts)"
}

case "${1:-}" in
    -h|--help) show_help; exit 0 ;;
    -*) echo -e "${RED}Error: unknown option '$1'${NC}" >&2; show_help >&2; exit 1 ;;
esac

# ============================ SETTINGS ============================
# SPICE server: edit the default below for a remote host, e.g. spice://192.168.1.10:5901
# (port = spice_port of the VM in the XML config; a positional argument or SERVER=... overrides it)
SERVER=${1:-${SERVER:-spice://localhost:5901}}
LOG=${LOG:-$HOME/spice-client-logs/spice-client-$(date +%Y%m%d-%H%M%S).log}   # unique per second
BACKEND=${BACKEND:-auto}
PROFILE=${PROFILE:-diag}
FULLSCREEN=${FULLSCREEN:-0}
STATS=${STATS:-0}
GST_DOT_DIR=${GST_DOT_DIR:-/tmp/gst-dots-spice-gtk}
# ==================================================================

if [[ "$PROFILE" != "diag" && "$PROFILE" != "lean" ]]; then
    echo -e "${RED}Error: PROFILE must be diag or lean (got '$PROFILE')${NC}" >&2
    exit 1
fi

if ! command -v remote-viewer &>/dev/null; then
    echo -e "${RED}Error: remote-viewer not found. Install it with: sudo apt install virt-viewer${NC}" >&2
    exit 1
fi

# Borrow the desktop variables GNOME publishes in the systemd user environment
BORROWED=
while IFS='=' read -r key val; do
    case "$key" in
        WAYLAND_DISPLAY|DISPLAY|XAUTHORITY|XDG_RUNTIME_DIR|DBUS_SESSION_BUS_ADDRESS)
            if [[ -z "${!key:-}" ]]; then
                export "$key=$val"
                BORROWED="$BORROWED $key"
            fi
            ;;
    esac
done < <(systemctl --user show-environment 2>/dev/null)

# auto: an exported GDK_BACKEND wins, then the session type, then whichever display variable is set
if [[ "$BACKEND" == "auto" ]]; then
    case "${GDK_BACKEND:-}" in wayland|x11) BACKEND=$GDK_BACKEND ;; esac
fi
if [[ "$BACKEND" == "auto" ]]; then
    if [[ "${XDG_SESSION_TYPE:-}" == "x11" && -n "${DISPLAY:-}" ]]; then BACKEND=x11
    elif [[ -n "${WAYLAND_DISPLAY:-}" ]]; then BACKEND=wayland
    elif [[ -n "${DISPLAY:-}" ]]; then BACKEND=x11
    fi
fi
case "$BACKEND" in
    wayland)
        [[ -n "${WAYLAND_DISPLAY:-}" ]] || { echo -e "${RED}Error: BACKEND=wayland but there is no WAYLAND_DISPLAY, and none could be borrowed from the desktop session (is anyone logged in on the desktop?)${NC}" >&2; exit 1; } ;;
    x11)
        [[ -n "${DISPLAY:-}" ]] || { echo -e "${RED}Error: BACKEND=x11 but there is no DISPLAY, and none could be borrowed from the desktop session (is anyone logged in on the desktop?)${NC}" >&2; exit 1; } ;;
    auto)
        echo -e "${RED}Error: BACKEND=auto found no display (no WAYLAND_DISPLAY or DISPLAY, and none could be borrowed from the desktop session)${NC}" >&2; exit 1 ;;
    *)
        echo -e "${RED}Error: BACKEND must be auto, wayland or x11 (got '$BACKEND')${NC}" >&2; exit 1 ;;
esac

# GDK and GStreamer pick their GL window backend independently, so always set both to the same value.
# x11 under a Wayland desktop runs the viewer through XWayland.
export GDK_BACKEND=$BACKEND GST_GL_WINDOW=$BACKEND

# The SPICE trace needs both: SPICE_DEBUG for spice-gtk, G_MESSAGES_DEBUG so GLib prints debug messages
export SPICE_DEBUG=1 G_MESSAGES_DEBUG=all
if [[ "$PROFILE" == "diag" ]]; then
    export GST_DEBUG="${GST_DEBUG:-*:2,spicedec*:5,vaapi*:4,va*:4,msdk*:4,glcontext:7,glwindow:7,h264parse:6,GST_CAPS:5}"
    export GST_DEBUG_DUMP_DOT_DIR="$GST_DOT_DIR"
    mkdir -p "$GST_DOT_DIR"
else
    unset GST_DEBUG GST_DEBUG_DUMP_DOT_DIR   # the GStreamer debug output slows the viewer and skews fps
fi

ARGS=(--spice-debug)
[[ "$FULLSCREEN" == "1" ]] && ARGS+=(-f)
[[ "$STATS" == "1" ]] && ARGS+=(--spice-stats)

mkdir -p "$(dirname "$LOG")"
if [[ -e "$LOG" ]]; then
    echo -e "${RED}Error: log already exists, not overwriting: $LOG${NC}" >&2
    exit 1
fi

# Timestamp each line when ts (moreutils) is available
if command -v ts &>/dev/null; then
    timestamp() { ts '[%H:%M:%.S]'; }
else
    echo -e "${YELLOW}Warning: ts not found (sudo apt install moreutils); log lines will not be timestamped${NC}" >&2
    timestamp() { cat; }
fi

# The first log lines record what this run was really started with
{
    echo "[start-remote] backend=$BACKEND profile=$PROFILE fullscreen=$FULLSCREEN stats=$STATS server=$SERVER"
    echo "[start-remote] GDK_BACKEND=$GDK_BACKEND GST_GL_WINDOW=$GST_GL_WINDOW SPICE_DEBUG=$SPICE_DEBUG G_MESSAGES_DEBUG=$G_MESSAGES_DEBUG GST_DEBUG=${GST_DEBUG:-<unset>}"
    echo "[start-remote] display: WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-<unset>} DISPLAY=${DISPLAY:-<unset>} borrowed from the desktop session:${BORROWED:- none}"
    remote-viewer "${ARGS[@]}" "$SERVER" 2>&1
} | timestamp | tee "$LOG"
exit "${PIPESTATUS[0]}"
