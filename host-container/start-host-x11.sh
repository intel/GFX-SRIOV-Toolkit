#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
set -euo pipefail

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/xdg-runtime}"
export XDG_SESSION_TYPE=x11

# Default to hardware acceleration. Set FORCE_SOFTWARE_GL=1 to force llvmpipe.
if [[ "${FORCE_SOFTWARE_GL:-0}" == "1" ]]; then
  export LIBGL_ALWAYS_SOFTWARE=1
  export MESA_LOADER_DRIVER_OVERRIDE=llvmpipe
else
  unset LIBGL_ALWAYS_SOFTWARE || true
  unset MESA_LOADER_DRIVER_OVERRIDE || true
fi

mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"

# The image runs as non-root; the system bus and machine-id fixup need root.
if [[ $EUID -eq 0 ]]; then
  mkdir -p /run/dbus

  # Ensure /etc/machine-id exists and contains a valid 32-char hex ID.
  if [[ ! -f /etc/machine-id ]] || ! [[ "$(tr -d '\n' < /etc/machine-id 2>/dev/null)" =~ ^[0-9a-f]{32}$ ]]; then
    rm -f /etc/machine-id
    dbus-uuidgen --ensure=/etc/machine-id
  fi

  if [[ ! -S /run/dbus/system_bus_socket ]]; then
    dbus-daemon --system --fork --nopidfile
  fi
fi

# Render to host X server via forwarded DISPLAY and X11 socket.
if [[ -z "${DISPLAY:-}" ]]; then
  echo "DISPLAY is not set. Pass host display, for example: -e DISPLAY=:0"
  exit 1
fi

# X11 socket names use only the display number, so strip any ".<screen>" suffix.
display_num="${DISPLAY#:}"
display_num="${display_num%%.*}"
if [[ ! -S "/tmp/.X11-unix/X${display_num}" ]]; then
  echo "Host X11 socket for DISPLAY=$DISPLAY was not found in /tmp/.X11-unix"
  echo "Run container with: -v /tmp/.X11-unix:/tmp/.X11-unix:rw"
  exit 1
fi

if [[ ! -d /dev/dri ]]; then
  echo "Warning: /dev/dri is not available in the container."
  echo "Hardware acceleration needs: --device /dev/dri:/dev/dri"
fi

# Default behavior in host-render mode: do not start a WM inside the container.
# Set START_OPENBOX=1 to opt in when using a free display (for example :1).
if [[ "${START_OPENBOX:-0}" == "1" ]]; then
  exec dbus-run-session -- /usr/bin/openbox-session
fi

echo "Host-render mode enabled on DISPLAY=$DISPLAY."
echo "Not starting Openbox by default; launch GUI apps directly from this shell."
exec /bin/bash
