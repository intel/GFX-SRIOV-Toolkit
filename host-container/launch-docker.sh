#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
set -euo pipefail

usage() {
	cat <<EOF
Usage: $0 -n <count> [-d x11|wayland]

Launches <count> containers (1-7), each bound to its own SR-IOV VF
(card\${i}/renderD\$((128+i))), named ubuntu1..ubuntu<count>.

Options:
  -n NUM     Number of containers to launch (1-7, default: 1)
  -d SERVER  Display server: x11 (default) or wayland, to render through a
             host Wayland compositor instead. Pair with IMAGE_TAG=ubuntu24-wayland.
  -h         Show this help message

With NUM=1 the container runs interactively (attached).
With NUM>1 containers run detached; attach with: docker attach ubuntu<N>
EOF
}

COUNT=1
SESSION_TYPE="x11"
while getopts ":n:d:h" opt; do
	case "$opt" in
		n) COUNT="$OPTARG" ;;
		d) SESSION_TYPE="$OPTARG" ;;
		h) usage; exit 0 ;;
		*) usage; exit 1 ;;
	esac
done

if ! [[ "$COUNT" =~ ^[1-7]$ ]]; then
	echo "-n must be between 1 and 7 (got: $COUNT)"
	exit 1
fi

if [[ "$SESSION_TYPE" != "x11" && "$SESSION_TYPE" != "wayland" ]]; then
	echo "-d must be 'x11' or 'wayland' (got: $SESSION_TYPE)"
	exit 1
fi

IMAGE_TAG="${IMAGE_TAG:-ubuntu24-$SESSION_TYPE}"

# The desktop user the container runs as; under sudo, id -u would be root.
HOST_UID="${SUDO_UID:-$(id -u)}"
HOST_GID="${SUDO_GID:-$(id -g)}"
if ! [[ "$HOST_UID" =~ ^[0-9]+$ && "$HOST_GID" =~ ^[0-9]+$ ]]; then
	echo "Cannot determine the host user (uid '$HOST_UID', gid '$HOST_GID')"
	exit 1
fi
if [[ "$HOST_UID" -eq 0 ]]; then
	echo "Warning: running the container as root; launch from your desktop user (directly or via sudo) instead."
fi

# Resolves the PCI BDF backing a DRM node, to verify card/render pairing.
resolve_bdf_for_drm_node() {
	local sysfs_link
	sysfs_link="/sys/class/drm/$(basename "$1")/device"
	[[ -e "$sysfs_link" ]] || return 1
	basename "$(readlink -f "$sysfs_link")"
}

launch_instance() {
	local vf_index="$1"
	local vf_render_node="/dev/dri/renderD$((128 + vf_index))"
	local container_name="ubuntu${vf_index}"

	[[ -e "$vf_render_node" ]] || { echo "Missing DRM node: $vf_render_node"; return 1; }

	local render_bdf
	render_bdf="$(resolve_bdf_for_drm_node "$vf_render_node")" || { echo "Unable to resolve PCI device for $vf_render_node"; return 1; }

	echo "Launching $container_name on VF device: $render_bdf ($vf_render_node)"

	local run_mode=(-it)
	# -i -t keeps stdin/tty open so the container's shell stays alive detached;
	# without it, bash exits immediately (and --rm removes the container).
	local rm_flag=(--rm)
	if [[ "$COUNT" -gt 1 ]]; then
		run_mode=(-d -it)
		# Keep detached containers around on exit so failures can be inspected
		# with: docker logs <name>
		rm_flag=()
	fi

	# Avoid a name conflict if a previous run of this instance is still around.
	docker rm -f "$container_name" >/dev/null 2>&1 || true

	local session_args=()
	if [[ "$SESSION_TYPE" == "wayland" ]]; then
		local host_runtime_dir="${XDG_RUNTIME_DIR:-/run/user/$HOST_UID}"
		local wayland_display="${WAYLAND_DISPLAY:-wayland-0}"
		local wayland_socket="$host_runtime_dir/$wayland_display"
		[[ -S "$wayland_socket" ]] || { echo "Missing Wayland socket: $wayland_socket"; return 1; }
		session_args=(
			-e XDG_RUNTIME_DIR="$host_runtime_dir"
			-e WAYLAND_DISPLAY="$wayland_display"
			-v "$host_runtime_dir:$host_runtime_dir:rw"
		)
	else
		session_args=(
			-e DISPLAY="${DISPLAY:-:0}"
			-v /tmp/.X11-unix:/tmp/.X11-unix:rw
		)
	fi

	local pf_render_node="/dev/dri/renderD128"
	# PF node isn't used for rendering (that's all on the VF) but Mesa's
	# wayland-egl backend still needs it openable to match the compositor's
	# advertised main device, or it falls back to a legacy wl_drm auth path
	# that fails (drmGetMagic EACCES) on the VF.
	# Map the VF at its own path (not over the PF node, where only one device
	# node can exist) and select it for rendering with DRI_PRIME.
	local dri_prime="pci-${render_bdf//[:.]/_}"
	# DRI_PRIME does not steer Level Zero/OpenCL (or OpenVINO on top of them).
	# Inside the container the PF enumerates as GPU 0 and the VF as GPU 1, so
	# pin them to GPU 1. Vulkan apps on Wayland may still default to the PF
	# (the compositor's device); select the VF in the app if needed.
	# VA-API/GStreamer/FFmpeg have no device env var and open renderD128 (the
	# PF) by default; VF_RENDER_NODE tells media apps which node to use.
	# Optional: add -e START_OPENBOX=1 when using a free display like :1.
	# Optional: add -e FORCE_SOFTWARE_GL=1 to force llvmpipe software rendering.
	# Run as the host user (not root) so the Wayland socket and X11 SI:localuser auth match.
	local docker_run_cmd=(
		docker run "${rm_flag[@]}" "${run_mode[@]}"
		--name "$container_name"
		--user "$HOST_UID:$HOST_GID"
		-e HOME=/tmp
		"${session_args[@]}"
		--device "$pf_render_node:$pf_render_node"
		--device "$vf_render_node:$vf_render_node"
		--group-add "$(stat -c %g "$pf_render_node")"
		--group-add "$(stat -c %g "$vf_render_node")"
		-e DRI_PRIME="$dri_prime"
		-e ZE_AFFINITY_MASK=1
		-e VF_RENDER_NODE="$vf_render_node"
		"$IMAGE_TAG"
	)

	# Dump a copy-pasteable version (one flag per line) so it can be re-run
	# verbatim in a different terminal.
	local cmd_str
	cmd_str="$(printf '%q ' "${docker_run_cmd[@]}")"
	echo "Running:"
	echo "${cmd_str% }" | sed -E 's/ (--?[A-Za-z][A-Za-z0-9-]*)/ \\\n  \1/g'

	"${docker_run_cmd[@]}"
}

for ((i = 1; i <= COUNT; i++)); do
	launch_instance "$i"
done

if [[ "$COUNT" -gt 1 ]]; then
	echo "Launched $COUNT containers: ubuntu1..ubuntu${COUNT}"
	echo "Attach with: docker attach ubuntu<N>"
	echo "If one exited immediately, check why with: docker logs ubuntu<N>"
fi
