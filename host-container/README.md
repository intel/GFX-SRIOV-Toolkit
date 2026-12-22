# host-container

Tools to build a host-render Ubuntu container that uses an Intel SR-IOV GPU
Virtual Function (VF) for compute/rendering while presenting through the
host's X server, plus a script to provision VFs bound to the native GPU
driver (`i915`/`xe`) instead of `vfio-pci`.

## Files

| File | Purpose |
| --- | --- |
| `ubuntu24-edge-gfx.dockerfile` | Ubuntu 24.04 image with Intel Edge graphics/media stack (Mesa, libva, oneVPL, optional GStreamer/FFmpeg). |
| `build.sh` | Builds the image from the Dockerfile above, for X11 (`ubuntu24-x11`) or Wayland (`ubuntu24-wayland`). |
| `start-host-x11.sh` | X11 entrypoint: sets up dbus/runtime dirs, validates `DISPLAY`/X11 socket, then opens a shell (or Openbox if requested). |
| `start-host-wayland.sh` | Wayland entrypoint: sets up dbus, validates `WAYLAND_DISPLAY`/socket, then opens a shell. |
| `launch-docker.sh` | Runs one or more containers, each pinned to a specific SR-IOV VF's DRM nodes. |
| `provision-sriov-bind-native.sh` | Standalone SR-IOV provisioning script (same XML-driven resource config as `scripts/provision-sriov.sh`) that binds VFs directly to `i915`/`xe` instead of `vfio-pci`. |

## Typical workflow

1. Provision VFs, bound to the native driver (run on the host, as root):
   ```bash
   sudo ./provision-sriov-bind-native.sh -n 4 -c ../config/vgpu-profile/igpu-idv-profile.xml
   ```
2. Build the container image (run once, or after Dockerfile changes):
   ```bash
   ./build.sh
   ```
3. Launch one or more containers, each bound to a VF:
   ```bash
   ./launch-docker.sh -n 4
   ```

## provision-sriov-bind-native.sh

Enables SR-IOV VFs and provisions their GGTT/contexts/doorbells/local-memory
and scheduler (exec quantum / preemption timeout) quotas from a vGPU profile
XML file, exactly like `scripts/provision-sriov.sh`. The only difference is
the driver binding step: VFs are bound directly to their PF's native driver
(`i915` or `xe`) for host-side use (e.g. containers), instead of `vfio-pci`
for VM passthrough.

```bash
sudo ./provision-sriov-bind-native.sh -n <num_vfs> [-s <scheduler>] [-e on|off] [-c <config.xml>] [--pci-device <bdf>] [--no-mutter-ignore]
sudo ./provision-sriov-bind-native.sh --disable
```

Options:

| Option | Description |
| --- | --- |
| `-n, --num-vfs NUM` | Number of VFs to enable. |
| `-s, --scheduler NAME` | Scheduler profile from the XML (default: `vGPUScheduler/Default`). |
| `-e, --ecc on\|off` | ECC mode (default: `off`). |
| `-c, --config FILE` | vGPU profile XML (default: `../config/vgpu-profile/bmg-idv-profile.xml`). |
| `--pci-device DEVICE` | PF PCI address, e.g. `0000:00:02.0` (auto-detected if omitted). |
| `--disable` | Disable SR-IOV and remove all VFs. |
| `--no-mutter-ignore` | Do not install the GNOME/mutter udev rule (see below). |

Internally, each VF is temporarily claimed by the inert `vfio-pci` driver
while GGTT/context/doorbell quotas are written via the PF's GuC interface
(writing quotas to an already-initialized VF fails), then unbound from
`vfio-pci` and bound to the native driver once provisioning is complete.

Because the VFs end up initialized by the native driver, `--disable` (and
re-running the script while VFs exist) currently fails: the kernel rejects
clearing their quotas (`EIO`) and the script exits with status 1, leaving the
VFs in place. Until that is handled, disable SR-IOV directly:

```bash
echo 0 | sudo tee /sys/bus/pci/devices/0000:00:02.0/sriov_numvfs
```

Verify afterward with `../test-suite/read-sriov-resources.sh` or
`ls -l /dev/dri` (one card/render pair per VF should appear).

### GNOME desktop

When the VFs are bound to `xe`/`i915`, each one gets its own `/dev/dri/card*`
and `renderD*` node. GNOME's compositor (mutter) tries to use every new GPU
it sees; with VF nodes appearing while the desktop runs, gnome-shell crashes
and the session (including GNOME Remote Desktop) is lost.

To prevent this, the script installs this udev rule before the VFs are bound,
then reloads the udev rules:

```
# /etc/udev/rules.d/62-mutter-ignore-sriov-vf.rules
SUBSYSTEM=="drm", TEST=="device/physfn", TAG+="mutter-device-ignore"
```

It tags the DRM nodes of every SR-IOV VF (only VFs have `device/physfn`), so
mutter ignores them. The PF and other GPUs are untouched, and containers
still open the VF nodes directly. It works the same for VFs bound to `xe` or
`i915`. Only mutter reads this tag (mutter 42 and later, i.e. Ubuntu 22.04
and newer). It does not help a GNOME on Xorg session, where Xorg handles the
GPUs.

Use `--no-mutter-ignore` to skip it. To remove the rule:

```bash
sudo rm /etc/udev/rules.d/62-mutter-ignore-sriov-vf.rules
sudo udevadm control --reload-rules
```

## build.sh

Builds the Docker image from `ubuntu24-edge-gfx.dockerfile`, using the repo
root as build context.

```bash
./build.sh [-d x11|wayland]
```

Options:

| Option | Description |
| --- | --- |
| `-d SERVER` | Display server to build for: `x11` (default, tagged `ubuntu24-x11`) or `wayland` (tagged `ubuntu24-wayland`; installs libwayland/libxkbcommon and bakes in the Wayland entrypoint). |

Environment overrides:

| Variable | Default | Description |
| --- | --- | --- |
| `IMAGE_TAG` | `ubuntu24-x11` / `ubuntu24-wayland` (matches `-d`) | Tag applied to the built image. |
| `INSTALL_PROFILE` | `default` | `default` installs the core graphics/media stack only; `full` also installs Weston/GStreamer/FFmpeg/linux-firmware. |
| `USE_APT_PROXY` | `false` | Write `HTTP_PROXY`/`HTTPS_PROXY` into the image's apt config during build; each `NO_PROXY` entry is set to bypass the proxy (`.example.com` becomes `*.example.com`). |
| `EDGE_PPA_URL` | `https://download.01.org/edge-linux-overlay/ubuntu/` | Intel Edge graphics overlay repo (noble). |
| `EDGE_GPG_KEY_FILE` | `9C63745D2A211728B8CE98C5F84B1B6A704E41B2.gpg` | GPG key filename for the Edge repo. |
| `HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY` | Inherited from the calling shell (lowercase variants also honored); empty if unset | Used for both apt and curl/wget during the build. |

If `.internal/host-container.env` exists at the repository root, `build.sh`
sources it before applying the defaults above, so a site can keep its proxy
settings out of the shell profile. The file is not part of the release.

The Edge GPG key is downloaded with certificate verification on, using the
image's `ca-certificates` store. If `EDGE_PPA_URL` points at a host signed by a
private CA, add that CA to the image trust store (copy it to
`/usr/local/share/ca-certificates/` and run `update-ca-certificates`) before the
key download step. Do not turn verification off.

Examples:
```bash
./build.sh                              # builds ubuntu24-x11 (default)
./build.sh -d wayland                   # builds ubuntu24-wayland
INSTALL_PROFILE=full IMAGE_TAG=ubuntu24-full ./build.sh
```

## launch-docker.sh

Runs `COUNT` containers (1-7), each mapped to a single SR-IOV VF's DRM nodes
so the container renders/computes on that VF while presentation still goes
through the host's X server (`DISPLAY`).

```bash
./launch-docker.sh -n <count> [-d x11|wayland]
```

- `-n 1` (default): runs interactively, attached to your terminal.
- `-n >1`: runs all containers detached (`-d -it`, kept alive); attach to any
  with `docker attach ubuntu<N>`, or inspect a failed one with
  `docker logs ubuntu<N>`.
- `-d`: display server to render through: `x11` (default) mounts
  `/tmp/.X11-unix` and forwards `DISPLAY`; `wayland` mounts the host's
  `XDG_RUNTIME_DIR` and forwards `WAYLAND_DISPLAY` instead. Pair with an
  image built using the matching `build.sh -d` option.

For instance `N`, the container is named `ubuntuN` and gets two render nodes,
each at its own path: the PF (`/dev/dri/renderD128`, needed by Mesa to match
the compositor's device) and VF `N` (`/dev/dri/renderD$((128+N))`). This
assumes VFs enumerate sequentially starting at VF1 = `renderD129`. Verify with
`ls -l /sys/class/drm/card*/device` if your platform enumerates differently,
and override per run if needed (see below).

Environment overrides:

| Variable | Default | Description |
| --- | --- | --- |
| `IMAGE_TAG` | `ubuntu24-x11` / `ubuntu24-wayland` (matches `-d`) | Image to run (must match what `build.sh` produced). |
| `PF_CARD_NODE` | `/dev/dri/card0` | Host display GPU's KMS node, also mapped into the container so DRI3 presentation works via the host X server. |
| `DISPLAY` | `:0` | Host X display to render to (X11 only). |
| `WAYLAND_DISPLAY` | `wayland-0` | Host Wayland socket name under `XDG_RUNTIME_DIR` (Wayland only). |
| `XDG_RUNTIME_DIR` | `/run/user/<host uid>` | Host runtime dir containing the Wayland socket, bind-mounted read-write (Wayland only). |
| `START_OPENBOX` | unset | Set to `1` to start an Openbox session inside the container (X11 only; only useful on a free/dedicated display). |
| `FORCE_SOFTWARE_GL` | unset | Set to `1` to force Mesa's `llvmpipe` software renderer instead of hardware acceleration. |

### GPU selection inside the container

The container sees both the PF and its VF, so each API needs to be pointed at
the VF. The script sets these variables in every container:

| Variable | Example (`ubuntu1`) | Purpose |
| --- | --- | --- |
| `DRI_PRIME` | `pci-0000_00_02_1` | Mesa OpenGL/EGL renders on the VF; presentation stays on the host GPU. |
| `ZE_AFFINITY_MASK` | `1` | Level Zero/OpenCL (and OpenVINO GPU) only see the VF. Inside the container the PF is GPU 0 and the VF is GPU 1. |
| `VF_RENDER_NODE` | `/dev/dri/renderD129` | The VF's render node, for apps that need an explicit device (media). |

Resulting default device per API (Wayland image, PTL `xe`, Mesa 26.0.3,
compute-runtime 26.40, OpenVINO 2026.4.1):

| API / app | Default device | How to get the VF |
| --- | --- | --- |
| OpenGL / GLES (`glmark2-wayland`, `es2gears_wayland`) | VF | Automatic (`DRI_PRIME`). |
| OpenCL (`clinfo`, pyopencl) | VF | Automatic (`ZE_AFFINITY_MASK`). |
| Level Zero | VF | Automatic (`ZE_AFFINITY_MASK`). |
| OpenVINO `-d GPU` | VF | Automatic (`ZE_AFFINITY_MASK`); only one GPU is listed. |
| Vulkan, `vulkaninfo` | VF is GPU 0 | Automatic (`DRI_PRIME`). |
| Vulkan, `vkcube-wayland` | **PF** | `vkcube-wayland --gpu_number 1`. On Wayland, Mesa's device-select layer picks the compositor's GPU for some apps. |
| VA-API (`vainfo`, FFmpeg `h264_vaapi`) | **PF** | Name the device: `vainfo --display drm --device $VF_RENDER_NODE`, `ffmpeg -vaapi_device $VF_RENDER_NODE ...`. |
| GStreamer `va` plugin | **PF** (`vah264enc` etc.) | Use the VF-named elements, e.g. `varenderD129h264enc` / `varenderD129h264dec`. |

Example, launching against the Wayland image. Ubuntu 26.04 uses `sudo-rs`,
which ignores `sudo -E`, so pass the session variables explicitly:
```bash
sudo XDG_RUNTIME_DIR=/run/user/$(id -u) WAYLAND_DISPLAY=wayland-0 \
    ./launch-docker.sh -n 1 -d wayland
```

Example, verifying which GPU a process really uses. The PF and the VF report
the same renderer string, so check the DRM handles from the host while the
app runs (`0000:00:02.0` is the PF):
```bash
# on the host
pid=$(pgrep -n glmark2)
sudo sh -c "grep -h -E 'drm-pdev|drm-cycles-rcs' /proc/$pid/fdinfo/*" | sort | uniq -c
```
Handles on the PF are expected (presentation), but their `drm-cycles-rcs`
should not increase.

## start-host-x11.sh / start-host-wayland.sh

The container's `CMD` (baked in via `build.sh`'s `DISPLAY_SERVER` arg as
`/usr/local/bin/start-host.sh`, symlinked to one of these). Not normally run
directly — `launch-docker.sh` starts the container with the matching
entrypoint already selected at build time.

The image runs as the non-root `ubuntu` user; `launch-docker.sh` runs it as
the host user (`--user`, taken from `SUDO_UID`/`SUDO_GID` when launched via
`sudo`, else `id -u`/`id -g`) and adds the render nodes' group.
When run as root (`--user root`), the entrypoints also start a system dbus
daemon and repair `/etc/machine-id`; otherwise the build-time machine-id is used.

`start-host-x11.sh`:
1. Sets up `XDG_RUNTIME_DIR`.
2. Validates `DISPLAY` is set and the host's X11 socket is mounted at
   `/tmp/.X11-unix`.
3. Warns if `/dev/dri` isn't mapped in (no hardware acceleration).
4. Starts Openbox if `START_OPENBOX=1`, otherwise drops into `/bin/bash` so
   you can launch GUI/compute apps directly.

`start-host-wayland.sh`:
1. Validates `XDG_RUNTIME_DIR`/`WAYLAND_DISPLAY` are set and the host's
   Wayland socket is mounted at `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY`.
2. Warns if `/dev/dri` isn't mapped in (no hardware acceleration).
3. Drops into `/bin/bash` so you can launch GUI/compute apps directly.
