#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
set -euo pipefail

export XDG_SESSION_TYPE=wayland

# Default to hardware acceleration. Set FORCE_SOFTWARE_GL=1 to force llvmpipe.
if [[ "${FORCE_SOFTWARE_GL:-0}" == "1" ]]; then
  export LIBGL_ALWAYS_SOFTWARE=1
  export MESA_LOADER_DRIVER_OVERRIDE=llvmpipe
else
  unset LIBGL_ALWAYS_SOFTWARE || true
  unset MESA_LOADER_DRIVER_OVERRIDE || true
fi

# Host compositor's runtime dir must be bind-mounted at the same path so the
# Wayland socket path matches what WAYLAND_DISPLAY refers to.
if [[ -z "${XDG_RUNTIME_DIR:-}" ]]; then
  echo "XDG_RUNTIME_DIR is not set. Pass the host's runtime dir, for example: -e XDG_RUNTIME_DIR=/run/user/1000"
  exit 1
fi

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

# Render to the host compositor via forwarded WAYLAND_DISPLAY and its socket.
if [[ -z "${WAYLAND_DISPLAY:-}" ]]; then
  echo "WAYLAND_DISPLAY is not set. Pass host display, for example: -e WAYLAND_DISPLAY=wayland-0"
  exit 1
fi

wayland_socket="$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
if [[ ! -S "$wayland_socket" ]]; then
  echo "Host Wayland socket $wayland_socket was not found."
  echo "Run container with: -v \$XDG_RUNTIME_DIR:\$XDG_RUNTIME_DIR:rw"
  exit 1
fi

if [[ ! -d /dev/dri ]]; then
  echo "Warning: /dev/dri is not available in the container."
  echo "Hardware acceleration needs: --device /dev/dri:/dev/dri"
fi

echo "Host-render mode enabled on WAYLAND_DISPLAY=$WAYLAND_DISPLAY."
echo "Not starting a compositor by default; launch GUI apps directly from this shell."
exec /bin/bash
