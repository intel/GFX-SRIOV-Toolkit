# Guest Tools

Post-VM-creation tooling: once a VM is running, the toolkit can deploy helper scripts into it, apply OS settings, and trigger workloads from the host over SSH.

| Where | What |
| --- | --- |
| `guest/windows/` | Scripts that run **inside** a Windows guest (deployed to `C:\workloads`) |
| `config/workloads/workloads.xml` | Workloads the host can trigger by ID |
| `scripts/push-to-vm.sh` | Copy files from the host into guests |
| `scripts/run-workload.sh` | Run a workload from `workloads.xml` in guests |
| `scripts/vm-status.sh` | Show which guests are reachable over SSH |
| `scripts/guest-common.sh` | Shared helpers sourced by the three scripts above (not run directly) |

## Prerequisites

- Host: `xmllint`, `sshpass`, `ssh`/`scp`, `iconv`, `base64` (`sudo apt install libxml2-utils sshpass openssh-client`).
- The VM is running and has an SSH server. Each VM entry in the VM config needs `ssh_port` (VM launched with `--network localhost`, the default; the guest is reached on `127.0.0.1:<ssh_port>`). With `--network dynamic` the guest IP is looked up from its `mac_address` in the host neighbor table, which only lists a VM that has already talked to the host.
- Guest credentials: `--username` / `--password` (default username `user`; no default password). Set the password with the `VM_PASSWORD` environment variable (preferred) or `--password`, which is visible in `ps`.
- All VMs addressed in one run share one username and password.

## Workflow (Windows guest)

1. **Enable SSH once, from the VM console.** Get `guest/windows/windows-bootstrap-update.bat` into the guest by any means (ISO, shared folder, copy/paste), run it as administrator and choose `[6] Enable OpenSSH Server`.
2. **Check connectivity**

   ```bash
   ./scripts/vm-status.sh -c config/vm-config/igpu-idv-config.xml
   ```

3. **Deploy the guest scripts** to `C:\workloads`

   ```bash
   ./scripts/push-to-vm.sh -c config/vm-config/igpu-idv-config.xml -d 1
   ```

4. **Apply OS settings and run workloads** from the host

   ```bash
   ./scripts/run-workload.sh --list
   ./scripts/run-workload.sh -c config/vm-config/igpu-idv-config.xml -d 1 -k os-settings-all
   ./scripts/run-workload.sh -c config/vm-config/igpu-idv-config.xml -d 1 -k youtube
   ./scripts/run-workload.sh -c config/vm-config/igpu-idv-config.xml -k kill-browser   # all VMs
   ```

Use `-d <id>` to target one VM or omit it (or `-d all`) for every VM in the config. The scripts exit non-zero if any VM failed.

## Pushing other files

`push-to-vm.sh` copies any file or directory with `--src`; a directory's contents land in `--dest`, which is created if missing.

```bash
# Video clips used by the video-* workloads
./scripts/push-to-vm.sh -c config/vm-config/igpu-idv-config.xml -d 1 -s ~/videos -t C:/workloads/video

# Ubuntu guests have no default files, so --src is required
./scripts/push-to-vm.sh -c config/vm-config/igpu-idv-config.xml -d 3 -s ./my-tool -t tools
```

## `workloads.xml`

```xml
<workload id="youtube" session="desktop">
    <description>Loop a YouTube video fullscreen</description>
    <command>{guest_dir}\open-url.bat "https://www.youtube.com/watch?v=...&amp;loop=1" "--start-fullscreen"</command>
</workload>
```

| Item | Meaning |
| --- | --- |
| `id` | Unique ID passed with `-k` (letters, digits, `_`, `.`, `-`) |
| `session="desktop"` | GUI workload. Run through a one-shot scheduled task so the window shows in the **logged-on user's** desktop session; a plain SSH command runs in a background session without a desktop. The SSH user must be the user logged on at the VM console. |
| `session="ssh"` (default) | Console workload, run directly in the SSH session |
| `<command>` | Run in the guest. `{guest_dir}` expands to `C:\workloads`. Quote arguments that contain spaces, `=` or `,`, and write `&` as `&amp;` in the XML. |

To add a workload, add an entry and, if needed, a script in `guest/windows/`; `push-to-vm.sh` deploys it. `-w <file>` selects another workloads file.

## Guest scripts (`guest/windows/`)

| Script | Purpose |
| --- | --- |
| `windows-bootstrap-update.bat` | Interactive menu, or `windows-bootstrap-update.bat <action>` without prompts. Actions: `proxy <http-url> [https-url]`, `disable-updates`, `disable-fast-startup`, `screen-timeout`, `rdp`, `openssh`, `install-updates`, `autologon <user> [domain]` (password prompted, or `AUTOLOGON_PASSWORD` when non-interactive), `all`. Needs administrator. |
| `play-video.bat <file>` | Loop a video fullscreen in PotPlayer (`POTPLAYER_PATH` overrides the install path), or in the default player |
| `open-url.bat <url> [flag]` | Open a URL in Chrome, else Edge, else the default browser |
| `set-resolution.bat [w] [h]` | Set the display resolution (needs NirCmd) |
| `screenshot.bat [file]` | Save a screenshot (needs NirCmd) |
| `tab-player.bat` | Send TAB to PotPlayer |
| `storage-stress.bat` | Read/write stress on the secondary virtio-blk disk |

Windows batch files are kept with CRLF line endings (`.gitattributes`).

## Third-party tools (not shipped)

- **NirCmd** (`set-resolution.bat`, `screenshot.bat`): download it from <https://www.nirsoft.net/utils/nircmd.html> and place `nircmd.exe` in `guest/windows/` before pushing, or set `NIRCMD` in the guest. The file is git-ignored.
- **PotPlayer** (`play-video.bat`): optional; without it videos open in the default player.

## Limitations

- Workloads run on Windows guests only; other guests are skipped with a warning.
- SSH host keys are not stored or checked (`UserKnownHostsFile=/dev/null`), because guests are reinstalled often. Use these scripts on a trusted host-local network only.
- `install-updates` reboots nothing by itself; reboot with `-k reboot` and run it again to continue with the second update.
- The guest-side `.bat` files are not covered by automated tests; try a new workload on one VM first.
