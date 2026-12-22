# VM Manager Web UI

A web-based user interface for managing Intel GPU SR-IOV virtual machines. This tool provides an easy-to-use interface for provisioning SR-IOV, creating VMs, and launching them via either direct QEMU or libvirt.

## Features

- 🔧 **SR-IOV Provisioning**: Configure Intel GPU SR-IOV Virtual Functions with customizable profiles (iGPU/dGPU), including a configurable number of VFs up to the platform's maximum
- 📦 **VM Creation**: Create Ubuntu and Windows VMs with custom specifications, with automatic name suggestions (e.g. `ubuntu-guest` → `ubuntu-guest2`) and duplicate-name prevention
- ▶️ **VM Lifecycle Controls**: Start, Pause, Resume, Reboot, Stop, and Delete VMs
  - ⚠️ Clone and Hibernate are currently disabled (stubbed in the UI, not yet supported)
- ⚙️ **VM Configuration (Basic & Advanced)**: Edit VM settings through the GUI — Basic mode for common fields (MAC address, SSH port, SPICE, etc.), and Advanced mode for per-category overrides (CPU, GPU, Memory, USB, SPICE) written directly to the master XML config, with a one-click "Reset Default" to restore template values
- 📝 **Raw XML Editing**: View and validate a VM's underlying libvirt domain XML directly from the UI
- 🗂️ **VM Config Manager**: Add, update, and remove VM entries in the master config (`Configure` tab), regenerate MAC addresses, and rebuild the config from the template
- 📊 **Real-time Monitoring**: Live status updates for SR-IOV and running VMs, including display mode and SPICE port for active VMs, plus host system info (CPU/memory/GPU)
- 📋 **Operations Log**: Track all operations with live output streaming
- 🖥️ **Host Terminal**: Open a terminal emulator on the host directly from the UI
- 🎨 **Modern UI**: Clean, responsive interface

## Quick Start

```bash
# Check for required dependencies
./utils/check-install.sh

# Start the web UI
./utils/start.sh
```

Access at: **http://localhost:5000**

```bash
# Stop the web UI
./utils/stop.sh
```

### Prerequisites

- **Root / passwordless sudo** is required for most operations (SR-IOV provisioning, QEMU/virsh control, disk deletion). `check-install.sh` checks for this.
- For VM GUI windows to appear, **DISPLAY/XAUTHORITY must be forwarded** to the backend process, and `xhost +local:root` must be run beforehand on the host X session.
- The server binds to `127.0.0.1:5000` with Flask debug disabled by default. The UI has **no authentication** and its API runs `sudo` commands, so for remote use keep the default and connect through an SSH tunnel: `ssh -L 5000:127.0.0.1:5000 <host>`, then open `http://127.0.0.1:5000`. A non-loopback `SRIOV_UI_HOST` is refused unless `SRIOV_UI_ALLOW_UNAUTHENTICATED_REMOTE=1` is also set; only do that behind an access-controlled proxy. `SRIOV_UI_DEBUG=1` enables the Werkzeug debugger and is only allowed on loopback.
- Browser protection: every request must carry an allowed `Host` header (`127.0.0.1`, `localhost`, `[::1]` and the `SRIOV_UI_HOST` value, all on port 5000). To reach the UI by another name or address (for example `0.0.0.0` binding, an SSH tunnel with a different name, or a reverse proxy), list the `host[:port]` values in `SRIOV_UI_ALLOWED_HOSTS`, comma separated; an entry without a port means port 5000, and an entry on port 80 or 443 (for example `manager.example:443` behind an HTTPS reverse proxy) also matches the name without a port, as browsers send it. POST, PUT, PATCH and DELETE requests also need an `Origin` (or `Referer`) from an allowed host and the `X-CSRF-Token` header that the served page sends; scripts that call the API directly must read the token from the `csrf-token` meta tag of `/`. This is not a login; the UI still has no user authentication.
- File picker: the browse dialog lists only `/data/vm-images`, `/home/user`, the home of the user running the UI and any absolute directories in `SRIOV_UI_BROWSE_ROOTS` (colon separated). It hides dotfiles and shows only `.iso`, `.img`, `.qcow2`, `.qcow` and `.raw` files.

## Detailed E2E GUI Guide

### Dashboard

- Upon opening the browser we will see the SR-IOV VM Manager Dashboard
![Dashboard placeholder](assets/screenshots/dashboard.png)

### SR-IOV Provisioning

1. To start with SR-IOV provisioning, click on the edit button near the SR-IOV status
![SR-IOV provisioning placeholder](assets/screenshots/sriov-unprovisioning.png)

2. Choose the vGPU Profile from the dropdown, fill in the required VFs, and select `Provision SR-IOV` to initiate SR-IOV provisioning
![SR-IOV provisioning placeholder](assets/screenshots/sriov-provisioning-basic.png)

3. For advanced settings, go to the Advanced tab and update the provisioning values. Once done, click on `Apply Scheduling` to override the default configurations and provision SR-IOV in one step.

    `NOTE: Updating the values in Advanced settings might impact VM performance.`
    ![SR-IOV provisioning placeholder](assets/screenshots/sriov-provisioning-advanced.png)

4. Verify in the Dashboard that the SR-IOV status has updated to `Provisioned`
![SR-IOV provisioning placeholder](assets/screenshots/sriov-provisioned-dashboard.png)

### Create VM

1. To create a new VM, click on the `Create VM` tab and choose the OS type
![Create VM placeholder](assets/screenshots/create-vm.png)

2. Update the VM details (ISO path, VM name, VM memory, etc.) and proceed to create the VM. Monitor the logs at the bottom of the screen to track progress.
`NOTE: If behind a proxy, click the Use Proxy checkbox and fill in the proxy details`
![Create VM placeholder](assets/screenshots/create-vm-ubuntu.png)

### VM Configure (Basic & Advanced)

1. To configure a VM, click on the `Configure` tab and select the VM name from the dropdown.
![VM configure placeholder](assets/screenshots/configure-vm.png)

2. For Basic settings, use the `Basic` sub tab
![VM configure placeholder](assets/screenshots/configure-vm-basic.png)

3. For Advanced settings, click on the `Advanced` sub tab to configure advanced VM parameters.

    - CPU 
![VM configure placeholder](assets/screenshots/configure-vm-adv1.png)

    - GPU/Display
![VM configure placeholder](assets/screenshots/configure-vm-adv2.png)

    - Memory
![VM configure placeholder](assets/screenshots/configure-vm-adv3.png)

    - USB Device Passthrough
![VM configure placeholder](assets/screenshots/configure-vm-adv4.png)

    - Spice Configuration
![VM configure placeholder](assets/screenshots/configure-vm-adv5.png)

### Launch guest VM

- To launch a VM, click on the specific VM and select `Start` from the VM menu
![VM Start](assets/screenshots/vm-start.png)

### Host Terminal

- To access the host terminal, click the terminal button at the top right. This will open the terminal window.
![Host terminal placeholder](assets/screenshots/host-terminal.png)


## Directory Structure

```
ui/
├── app.py                      # Flask backend API server
├── requirements.txt            # Python dependencies
├── README.md                   # This file
├── assets/
│   └── screenshots/            # Images referenced in README (dashboard, SR-IOV, VM config, etc.)
├── templates/
│   └── index.html              # Frontend web UI
└── utils/
    ├── start.sh                # Start the web UI
    ├── stop.sh                 # Stop the web UI
    └── check-install.sh        # Verify installation

```

## Configuration

The UI automatically detects toolkit scripts from the parent directory. No manual path configuration needed.

**Port**: Default 5000 (change in `app.py`, in the `app.run(...)` call, if needed)

## Troubleshooting

The start script creates `ui/.venv` and installs Flask there. On Debian/Ubuntu, if virtual environment creation fails, install the matching venv package:

```bash
sudo apt install python3-venv
# If your distribution requires the version-specific package:
sudo apt install python3.14-venv
./utils/start.sh
```

Common issues:
- **SR-IOV fails**: Check debugfs is mounted, Intel GPU detected
- **VM creation fails**: Check disk space and ISO paths
- **Can't access UI**: Check port 5000 is not in use, firewall allows it
- **VM starts but no window appears**: DISPLAY/XAUTHORITY isn't forwarded to the backend, or `xhost +local:root` wasn't run
- **Clone / Hibernate buttons do nothing**: intentionally disabled for now, not a bug
- **"Device or resource busy" when creating a second VM**: another VM is already using that GPU virtual function; check `num_vfs` and how many VFs are already claimed

