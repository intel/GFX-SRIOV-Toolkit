#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DOCKERFILE="$SCRIPT_DIR/ubuntu24-edge-gfx.dockerfile"

usage() {
  cat <<EOF
Usage: $0 [-d x11|wayland]

Options:
  -d SERVER   Display server to build for: x11 (default, tagged ubuntu24-x11)
              or wayland (tagged ubuntu24-wayland)
  -h          Show this help message
EOF
}

DISPLAY_SERVER="x11"
while getopts ":d:h" opt; do
  case "$opt" in
    d) DISPLAY_SERVER="$OPTARG" ;;
    h) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
done

if [[ "$DISPLAY_SERVER" != "x11" && "$DISPLAY_SERVER" != "wayland" ]]; then
  echo "-d must be 'x11' or 'wayland' (got: $DISPLAY_SERVER)"
  exit 1
fi

# Site-specific defaults; not part of the public release
SITE_ENV="$REPO_ROOT/.internal/host-container.env"
if [[ -f "$SITE_ENV" ]]; then
  # shellcheck source=/dev/null
  source "$SITE_ENV"
  echo "Loaded site defaults: $SITE_ENV"
fi

IMAGE_TAG="${IMAGE_TAG:-ubuntu24-$DISPLAY_SERVER}"
INSTALL_PROFILE="${INSTALL_PROFILE:-default}"
USE_APT_PROXY="${USE_APT_PROXY:-false}"
EDGE_PPA_URL="${EDGE_PPA_URL:-https://download.01.org/edge-linux-overlay/ubuntu/}"
EDGE_GPG_KEY_FILE="${EDGE_GPG_KEY_FILE:-9C63745D2A211728B8CE98C5F84B1B6A704E41B2.gpg}"
HTTP_PROXY_ARG="${HTTP_PROXY:-${http_proxy:-}}"
HTTPS_PROXY_ARG="${HTTPS_PROXY:-${https_proxy:-$HTTP_PROXY_ARG}}"
NO_PROXY_ARG="${NO_PROXY:-${no_proxy:-localhost,127.0.0.1}}"

if [[ ! -f "$DOCKERFILE" ]]; then
  echo "Dockerfile not found: $DOCKERFILE"
  exit 1
fi

echo "Building image: $IMAGE_TAG"
echo "Dockerfile: $DOCKERFILE"
echo "Display server: $DISPLAY_SERVER"
echo "Install profile: $INSTALL_PROFILE"
echo "Use apt proxy: $USE_APT_PROXY"

docker build \
  -t "$IMAGE_TAG" \
  -f "$DOCKERFILE" \
  --build-arg DISPLAY_SERVER="$DISPLAY_SERVER" \
  --build-arg USE_APT_PROXY="$USE_APT_PROXY" \
  --build-arg INSTALL_PROFILE="$INSTALL_PROFILE" \
  --build-arg EDGE_PPA_URL="$EDGE_PPA_URL" \
  --build-arg EDGE_PPA_SIGNER_FILE="$EDGE_GPG_KEY_FILE" \
  --build-arg HTTP_PROXY="$HTTP_PROXY_ARG" \
  --build-arg HTTPS_PROXY="$HTTPS_PROXY_ARG" \
  --build-arg NO_PROXY="$NO_PROXY_ARG" \
  "$REPO_ROOT"
