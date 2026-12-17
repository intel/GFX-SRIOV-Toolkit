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
sudo ./provision-sriov-bind-native.sh -n <num_vfs> [-s <scheduler>] [-e on|off] [-c <config.xml>] [--pci-device <bdf>]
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

Internally, each VF is temporarily claimed by the inert `vfio-pci` driver
while GGTT/context/doorbell quotas are written via the PF's GuC interface
(writing quotas to an already-initialized VF fails), then unbound from
`vfio-pci` and bound to the native driver once provisioning is complete.

Verify afterward with `../test-suite/read-sriov-resources.sh` or
`ls -l /dev/dri` (one card/render pair per VF should appear).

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
| `EDGE_PPA_URL` | `https://download.01.org/intel-linux-overlay/ubuntu/` | Intel Edge graphics overlay repo. |
| `EDGE_GPG_KEY_FILE` | `E6FA98203588250569758E97D176E3162086EE4C.gpg` | GPG key filename for the Edge repo. |
| `HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY` | Inherited from the calling shell (lowercase variants also honored); empty if unset | Used for both apt and curl/wget during the build. |

If `.internal/host-container.env` exists at the repository root, `build.sh`
sources it before applying the defaults above, so a site can keep its proxy
settings out of the shell profile. The file is not part of the release.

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

For instance `N`, the container is named `ubuntuN` and mapped to
`/dev/dri/cardN` / `/dev/dri/renderD$((128+N))` — this assumes VFs enumerate
sequentially starting at VF1 = `card1`/`renderD129`. Verify with
`ls -l /sys/class/drm/card*/device` if your platform enumerates differently,
and override per run if needed (see below).

Environment overrides:

| Variable | Default | Description |
| --- | --- | --- |
| `IMAGE_TAG` | `ubuntu24-x11` / `ubuntu24-wayland` (matches `-d`) | Image to run (must match what `build.sh` produced). |
| `PF_CARD_NODE` | `/dev/dri/card0` | Host display GPU's KMS node, also mapped into the container so DRI3 presentation works via the host X server. |
| `DISPLAY` | `:0` | Host X display to render to (X11 only). |
| `WAYLAND_DISPLAY` | `wayland-0` | Host Wayland socket name under `XDG_RUNTIME_DIR` (Wayland only). |
| `XDG_RUNTIME_DIR` | `/run/user/$(id -u)` | Host runtime dir containing the Wayland socket, bind-mounted read-write (Wayland only). |
| `START_OPENBOX` | unset | Set to `1` to start an Openbox session inside the container (X11 only; only useful on a free/dedicated display). |
| `FORCE_SOFTWARE_GL` | unset | Set to `1` to force Mesa's `llvmpipe` software renderer instead of hardware acceleration. |

The script also sets `DRI_PRIME` automatically (derived from the VF's PCI
BDF) so Mesa renders on the VF while presentation uses the host's GPU.

Example, launching against the Wayland image:
```bash
IMAGE_TAG=ubuntu24-wayland ./launch-docker.sh -n 1 -d wayland
```

Example, verifying a container is really using its VF:
```bash
./launch-docker.sh -n 1
# inside the container
glxinfo -B | grep -E "OpenGL vendor|OpenGL renderer"
lsof -p "$(pidof glmark2)" | grep /dev/dri
```

## start-host-x11.sh / start-host-wayland.sh

The container's `CMD` (baked in via `build.sh`'s `DISPLAY_SERVER` arg as
`/usr/local/bin/start-host.sh`, symlinked to one of these). Not normally run
directly — `launch-docker.sh` starts the container with the matching
entrypoint already selected at build time.

`start-host-x11.sh`:
1. Sets up `XDG_RUNTIME_DIR`, `/etc/machine-id`, and a session dbus daemon.
2. Validates `DISPLAY` is set and the host's X11 socket is mounted at
   `/tmp/.X11-unix`.
3. Warns if `/dev/dri` isn't mapped in (no hardware acceleration).
4. Starts Openbox if `START_OPENBOX=1`, otherwise drops into `/bin/bash` so
   you can launch GUI/compute apps directly.

`start-host-wayland.sh`:
1. Sets up `/etc/machine-id` and a session dbus daemon.
2. Validates `XDG_RUNTIME_DIR`/`WAYLAND_DISPLAY` are set and the host's
   Wayland socket is mounted at `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY`.
3. Warns if `/dev/dri` isn't mapped in (no hardware acceleration).
4. Drops into `/bin/bash` so you can launch GUI/compute apps directly.
