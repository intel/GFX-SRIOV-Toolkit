#!/bin/bash
# SPDX-License-Identifier: MIT
# VM Manager Web UI Startup Script

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UI_DIR="$(dirname "$SCRIPT_DIR")"  # Parent directory (ui/)
cd "$UI_DIR"
VENV_DIR="$UI_DIR/.venv"

run_apt() {
    if [[ "$EUID" -eq 0 ]]; then
        apt-get "$@"
    elif command -v sudo &> /dev/null; then
        sudo apt-get "$@"
    else
        echo "Error: sudo is required to install system packages."
        return 1
    fi
}

if ! command -v python3 &> /dev/null; then
    if ! command -v apt-get &> /dev/null; then
        echo "Error: Python 3 is missing and this system does not provide apt-get."
        exit 1
    fi
    echo "Python 3 is missing; installing it with apt..."
    run_apt update
    run_apt install -y python3
fi

install_venv_support() {
    echo "Python venv support is missing; installing it with apt..."
    run_apt update
    if ! run_apt install -y python3-venv; then
        PYTHON_VERSION="$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
        run_apt install -y "python${PYTHON_VERSION}-venv"
    fi
}

# Create an isolated environment; distro Python may reject system-wide pip installs.
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
    echo "Creating UI Python environment..."
    if ! python3 -m venv "$VENV_DIR"; then
        install_venv_support
        python3 -m venv "$VENV_DIR"
    fi
fi

echo "Installing UI requirements into $VENV_DIR..."
if ! "$VENV_DIR/bin/python" -m pip install -r requirements.txt; then
    echo "Error: dependency installation failed in $VENV_DIR."
    exit 1
fi

# Create directories if they don't exist
mkdir -p templates static

echo "========================================"
echo "  Starting SR-IOV VM Manager"
echo "========================================"
echo ""
echo "Access the UI at: http://localhost:5000"
echo ""
echo "Press Ctrl+C to stop the server"
echo ""

# Start the Flask app with the isolated environment.
exec "$VENV_DIR/bin/python" app.py
