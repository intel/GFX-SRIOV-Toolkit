#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# VM Manager Web UI - Flask Backend

import os
import sys
import ipaddress
import json
import subprocess  # nosec B404 - only argv-list calls without a shell are made
import threading
import time
import shlex
import socket
import functools
import hmac
import secrets
from urllib.parse import urlparse
from flask import Flask, render_template, request, jsonify, Response
from datetime import datetime
import re
import logging
import shutil
# ET only builds and serializes trees; every parse goes through defusedxml.
import xml.etree.ElementTree as ET  # nosec B405
from defusedxml import ElementTree as DefusedET

app = Flask(__name__)

UI_PORT = 5000

# ---------------------------------------------------------------------------
# Browser-to-UI protection. The API runs sudo commands and has no login, so it
# must not be reachable by a web page the operator happens to open (cross-site
# request) or through DNS rebinding. Every request needs an allowed Host header;
# state-changing requests also need a matching Origin/Referer (when sent) and
# the per-process token that the served page sends in X-CSRF-Token.
# ---------------------------------------------------------------------------
CSRF_TOKEN = secrets.token_urlsafe(32)
STATE_CHANGING_METHODS = ('POST', 'PUT', 'PATCH', 'DELETE')


def is_unspecified_address(value):
    """True for a wildcard bind address such as the IPv4 or IPv6 'any' address."""
    try:
        return ipaddress.ip_address(value.strip('[]')).is_unspecified
    except ValueError:
        return False


def build_allowed_hosts():
    """Host header values (host:port, lower case) that may talk to this UI."""
    names = ['127.0.0.1', 'localhost', '[::1]']
    bind_host = os.environ.get('SRIOV_UI_HOST', '').strip()
    if bind_host and not is_unspecified_address(bind_host):
        names.append(f'[{bind_host}]' if ':' in bind_host and not bind_host.startswith('[') else bind_host)
    extra = [h.strip() for h in os.environ.get('SRIOV_UI_ALLOWED_HOSTS', '').split(',') if h.strip()]
    allowed = set()
    for name in names + extra:
        name = name.lower()
        if not re.search(r':\d+$', name):
            name = f'{name}:{UI_PORT}'
        allowed.add(name)
        # Browsers omit the default port from Host and Origin (e.g. behind an HTTPS proxy).
        if name.endswith((':80', ':443')):
            allowed.add(name.rsplit(':', 1)[0])
    return allowed


ALLOWED_HOSTS = build_allowed_hosts()


@app.before_request
def guard_browser_requests():
    host = (request.host or '').lower()
    if host not in ALLOWED_HOSTS:
        return jsonify({'success': False, 'error': 'Host not allowed'}), 403
    if request.method not in STATE_CHANGING_METHODS:
        return None
    origin = request.headers.get('Origin')
    referer = request.headers.get('Referer')
    if origin is not None:
        origin_host = urlparse(origin).netloc.lower() if origin != 'null' else ''
    elif referer:
        origin_host = urlparse(referer).netloc.lower()
    else:
        origin_host = host
    if origin_host not in ALLOWED_HOSTS:
        return jsonify({'success': False, 'error': 'Cross-origin request rejected'}), 403
    sent = request.headers.get('X-CSRF-Token', '')
    if not hmac.compare_digest(sent.encode('utf-8'), CSRF_TOKEN.encode('utf-8')):
        return jsonify({'success': False, 'error': 'Missing or invalid CSRF token'}), 403
    return None


def xauthority_env_args():
    """Return ['XAUTHORITY=<file>'] for sudo, or [] when no cookie file exists (xhost covers that case)."""
    import glob
    candidates = [
        os.environ.get('XAUTHORITY'),
        os.path.expanduser('~/.Xauthority'),
        *sorted(glob.glob(f'/run/user/{os.getuid()}/.mutter-Xwaylandauth.*')),
    ]
    for path in candidates:
        if path and os.path.isfile(path):
            return [f'XAUTHORITY={path}']
    return []


# ---------------------------------------------------------------------------
# Input validators and command helpers. Every external command is run as an
# argv list (never through a shell), and anything that came from a request is
# checked against an allow-list first.
# ---------------------------------------------------------------------------
VM_NAME_RE = re.compile(r'[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}')
SCHEDULER_RE = re.compile(r'[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}')
ECC_MODE_RE = re.compile(r'[A-Za-z0-9_][A-Za-z0-9_-]{0,15}')
DISK_SIZE_RE = re.compile(r'[0-9]+(\.[0-9]+)?[A-Za-z]{0,3}')
PROXY_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._~:/?#@%+=,\[\]-]{0,1023}")
POSITIVE_INT_RE = re.compile(r'[0-9]{1,9}')


def is_valid_vm_name(value):
    """Strict name for a NEW VM, and for any name that becomes part of a file path."""
    return isinstance(value, str) and VM_NAME_RE.fullmatch(value) is not None


def is_valid_existing_vm_name(value):
    """Name of an EXISTING libvirt domain. Passed as a single argv element, so spaces and
    punctuation are fine; only empty, over-long, control-character, option-like or
    padded names are refused."""
    return (isinstance(value, str) and 0 < len(value) <= 255
            and not any(ord(c) < 32 or ord(c) == 127 for c in value)
            and not value.startswith('-')
            and value == value.strip())


def is_deletable_vm_name(value):
    """A VM name that is safe to turn into file names for delete: no '.', '..' or path separators."""
    return (is_valid_existing_vm_name(value) and value not in ('.', '..')
            and '/' not in value and '\\' not in value)


def is_valid_token(value, pattern):
    """True for a str that matches the allow-list `pattern` completely."""
    return isinstance(value, str) and pattern.fullmatch(value) is not None


def is_valid_path_arg(value):
    """A file path safe to pass as one argv element: no NUL/control characters, not an option."""
    return (isinstance(value, str) and bool(value) and not value.startswith('-')
            and not any(ord(c) < 32 for c in value))


def parse_pid(value):
    """Return a positive int PID from an int or digit string, else None."""
    text = str(value).strip() if isinstance(value, (int, str)) and not isinstance(value, bool) else ''
    if POSITIVE_INT_RE.fullmatch(text) and int(text) > 0:
        return int(text)
    return None


def resolve_tool(name):
    """Absolute path of an executable found on PATH, or the bare name if it is not found."""
    return shutil.which(name) or name


def is_loopback_host(host):
    """True for 'localhost' or a loopback IP literal."""
    if host == 'localhost':
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def allow_root_x_access(env=None):
    """Best-effort `xhost +local:root`; output is discarded and failures are ignored."""
    try:
        subprocess.run([resolve_tool('xhost'), '+local:root'], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,  # nosec B603 - argv list, no shell, inputs validated
                       stderr=subprocess.DEVNULL, env=env, timeout=10)
    except (OSError, subprocess.SubprocessError):
        pass


def stream_command(argv, emit, env=None, stderr_to_output=True):
    """Run argv (no shell), pass each output line to emit(), and return the exit code."""
    try:
        process = subprocess.Popen(  # nosec B603 - argv list, no shell, inputs validated
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT if stderr_to_output else subprocess.DEVNULL,
            text=True,
            bufsize=1,
            env=env
        )
    except OSError as e:
        emit(f'{argv[0]}: {e}')
        return 127
    for line in iter(process.stdout.readline, ''):
        if line:
            emit(line.rstrip())
    process.wait()
    return process.returncode


def run_quiet(argv, env=None):
    """Run argv (no shell) with stderr discarded; return (exit code, stdout). 127 when it cannot start."""
    try:
        result = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=env)  # nosec B603 - argv list, no shell, inputs validated
    except OSError:
        return 127, ''
    return result.returncode, result.stdout


def x_session_plan(argv):
    """Plan for run_command_async: allow root on the X display, then run argv (the old `xhost ... || true && argv`)."""
    def plan(emit, env):
        allow_root_x_access(env)
        return stream_command(argv, emit, env)
    return plan


def qemu_ps_output(timeout=5):
    """`ps aux` lines that mention qemu-system-x86_64, minus any grep line (same as the old pipeline)."""
    result = subprocess.run([resolve_tool('ps'), 'aux'], capture_output=True, text=True, timeout=timeout)  # nosec B603 - argv list, no shell, inputs validated
    lines = [ln for ln in result.stdout.split('\n')
             if 'qemu-system-x86_64' in ln and 'grep' not in ln]
    return '\n'.join(lines) + ('\n' if lines else '')


def cpuinfo_model_name():
    """First 'model name' value of /proc/cpuinfo, or 'N/A'."""
    try:
        with open('/proc/cpuinfo') as f:
            for ln in f:
                if 'model name' in ln:
                    parts = ln.rstrip('\n').split(':')
                    return (parts[1] if len(parts) > 1 else ln).strip() or 'N/A'
    except OSError:
        pass
    return 'N/A'


def find_files(roots, accept, maxdepth=2):
    """Regular files (not symlinks) up to `maxdepth` levels under roots whose basename passes accept()."""
    found = []
    for root in roots:
        if not os.path.isdir(root):
            continue
        for current, dirs, files in os.walk(root):
            rel = os.path.relpath(current, root)
            depth = 1 if rel == '.' else rel.count(os.sep) + 2
            for name in files:
                path = os.path.join(current, name)
                if depth <= maxdepth and accept(name) and os.path.isfile(path) and not os.path.islink(path):
                    found.append(path)
            if depth >= maxdepth:
                dirs[:] = []
    return found

log = logging.getLogger(__name__)

# Configuration - Auto-detect libvirt-int path (parent directory of ui/)
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
LIBVIRT_INT_PATH = os.path.dirname(SCRIPT_DIR)  # Parent directory of ui/
PROVISION_SCRIPT = os.path.join(LIBVIRT_INT_PATH, "scripts", "provision-sriov.sh")
CREATE_VM_UBUNTU = os.path.join(LIBVIRT_INT_PATH, "scripts", "create-vm-ubuntu.sh")
CREATE_VM_WIN = os.path.join(LIBVIRT_INT_PATH, "scripts", "create-vm-win.sh")
# Launches both ways: direct QEMU by default, libvirt domains with --virsh.
LAUNCH_VM_SCRIPT = os.path.join(LIBVIRT_INT_PATH, "scripts", "launch-vm.sh")
LAUNCH_METHODS = ('qemu', 'libvirt')
LIBVIRT_URI = 'qemu:///system'
# Without an explicit URI a non-root UI process talks to qemu:///session and sees no domains.
VIRSH = ['virsh', '--connect', LIBVIRT_URI]
# Mirrors VIRTIO_ISO_SEARCH_PATHS in scripts/create-vm-win.sh.
VIRTIO_ISO_SEARCH_PATHS = (
    '/data/vm-images/virtio-win.iso',
    '/usr/share/virtio-win/virtio-win.iso',
    '/var/lib/libvirt/images/virtio-win.iso',
)
CLONE_VM_SCRIPT = os.path.join(LIBVIRT_INT_PATH, "scripts", "clone-vm.sh")
VM_CONFIG_MANAGER = os.path.join(LIBVIRT_INT_PATH, "scripts", "vm-config-manager.sh")
# Single source of truth for VM entries: vm-config-manager.sh's default config
# file, kept in sync automatically by create/delete scripts. CONFIG_XML is the
# name used across launch/advanced-save/config-defaults routes; MASTER_CONFIG_XML
# is the same file, used where the config-manager CLI semantics are relevant.
MASTER_CONFIG_XML = os.path.join(LIBVIRT_INT_PATH, "config", "vm-config", "vm-master-config.xml")
TEMPLATE_CONFIG_XML = os.path.join(LIBVIRT_INT_PATH, "config", "vm-config", "vm-master-config.xml.template")
CONFIG_XML        = MASTER_CONFIG_XML
VGPU_PROFILE_DIR  = os.path.join(LIBVIRT_INT_PATH, "config", "vgpu-profile")

# Global state for tracking operations
operations = {}
operation_id_counter = 0
operation_lock = threading.Lock()


def find_available_port(start_port, end_port):
    """Find an available port in the given range"""
    import socket
    for port in range(start_port, end_port + 1):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
                s.bind(('127.0.0.1', port))
                return port
        except OSError:
            continue
    return None


REDACTED = '***'
_SECRET_WORDS = r'(?:password|passwd|pwd|passphrase|secret|token|api[-_]?key|credential|private[-_]?key)'
_VALUE = r'''(?:'[^']*'|"[^"]*"|\S+)'''
# Order matters: URL and user:pass@ credentials first, then KEY=value, then --flag value.
SECRET_PATTERNS = (
    (re.compile(r'(://)[^/\s@]+@'), r'\1' + REDACTED + '@'),
    (re.compile(r'(?<![\w@/.:-])[\w.~%+-]+:[^\s/@]+@(?=[\w\[])'), REDACTED + '@'),
    (re.compile(r'(?i)(authorization:\s*(?:bearer|basic)\s+)\S+'), r'\1' + REDACTED),
    (re.compile(r'(?i)(\b[\w.-]*' + _SECRET_WORDS + r'[\w.-]*\s*=\s*)' + _VALUE), r'\1' + REDACTED),
    (re.compile(r'(?i)((?<!\S)--?[\w-]*' + _SECRET_WORDS + r'[\w-]*\s+)(?!-)' + _VALUE), r'\1' + REDACTED),
)


def redact_secrets(text):
    """Mask URL credentials, proxy user:pass@, and password/token/secret/key values in a command or output line."""
    if not isinstance(text, str):
        return text
    for pattern, replacement in SECRET_PATTERNS:
        text = pattern.sub(replacement, text)
    return text


def public_operation(op):
    """Copy of an operation record that is safe to return to the browser."""
    shown = dict(op)
    shown['command'] = redact_secrets(shown.get('command'))
    shown['output'] = [redact_secrets(line) for line in list(shown.get('output', []))]
    return shown


def get_next_operation_id():
    global operation_id_counter
    with operation_lock:
        operation_id_counter += 1
        return f"op_{operation_id_counter}"


def run_command_async(operation_id, command, description, on_success=None):
    """Run a command asynchronously and track output.

    `command` is an argv list (run without a shell) or a callable
    command(emit, env) -> exit code for multi-step work done in Python.

    on_success() runs after a zero exit and may return a follow-up operation id,
    which is exposed as next_operation_id before the status flips to completed.
    """
    operations[operation_id] = {
        'status': 'running',
        'description': description,
        'output': [],
        'start_time': datetime.now().isoformat(),
        'command': redact_secrets(description if callable(command) else shlex.join(command))
    }

    def execute():
        try:
            # Preserve X11 environment for GUI applications
            env = os.environ.copy()
            if 'DISPLAY' not in env:
                env['DISPLAY'] = ':0'
            if 'XAUTHORITY' not in env and os.path.exists(os.path.expanduser('~/.Xauthority')):
                env['XAUTHORITY'] = os.path.expanduser('~/.Xauthority')

            def emit(line):
                operations[operation_id]['output'].append(line)

            if callable(command):
                returncode = command(emit, env)
            else:
                returncode = stream_command(command, emit, env=env)
            if returncode == 0 and on_success:
                try:
                    next_id = on_success()
                    if next_id:
                        operations[operation_id]['next_operation_id'] = next_id
                except Exception as e:
                    operations[operation_id]['output'].append(f"Error: {e}")
                    returncode = 1

            operations[operation_id]['status'] = 'completed' if returncode == 0 else 'failed'
            operations[operation_id]['return_code'] = returncode
            operations[operation_id]['end_time'] = datetime.now().isoformat()

        except Exception as e:
            operations[operation_id]['status'] = 'error'
            operations[operation_id]['output'].append(f"Error: {str(e)}")
            operations[operation_id]['end_time'] = datetime.now().isoformat()

    thread = threading.Thread(target=execute)
    thread.daemon = True
    thread.start()

    return operation_id


# Hard ceiling on VFs across all supported GPUs (dGPU/BMG: 24, iGPU: 7).
# The per-profile limit is applied in the UI; this is the backend backstop.
MAX_NUM_VFS = 24


def validate_num_vfs(raw):
    """Coerce a requested VF count to an int within 1..MAX_NUM_VFS.

    Returns (num_vfs, None) on success or (None, error_message) on failure.
    Also keeps non-numeric input out of the provisioning shell command.
    """
    try:
        num_vfs = int(str(raw).strip())
    except (TypeError, ValueError):
        return None, f'Invalid number of VFs: {raw!r}. Enter a whole number between 1 and {MAX_NUM_VFS}.'
    if num_vfs < 1 or num_vfs > MAX_NUM_VFS:
        return None, f'Number of VFs must be between 1 and {MAX_NUM_VFS} (got {num_vfs}).'
    return num_vfs, None


def read_profile_tiers(xml_path):
    """List the <vGPUResources><Profile> tiers declared in a vGPU profile XML.

    Each entry is {'name', 'vf_count', 'selector'}. `selector` is the value the
    user types in the UI to pick that tier: for tiers named <prefix>_<n> (e.g.
    Bmg_24) it is the numeric suffix, otherwise it is the VFCount itself.

    The BMG suffix is LMEM GiB per VF, not a VF count, and it runs opposite to
    VFCount (Bmg_24 = 1 VF x 20 GiB ... Bmg_6 = 4 VFs x 5 GiB), so the selector
    and the number of VFs actually provisioned are deliberately distinct.
    """
    tiers = []
    try:
        root = DefusedET.parse(xml_path).getroot()
    except Exception:
        return tiers
    for el in (root.find('.//vGPUResources/Profile') or []):
        raw_vf = (el.findtext('VFCount') or '').strip()
        if not raw_vf.isdigit():
            continue
        vf_count = int(raw_vf)
        suffix = el.tag.rsplit('_', 1)[-1] if '_' in el.tag else ''
        selector = int(suffix) if suffix.isdigit() else vf_count
        tiers.append({'name': el.tag, 'vf_count': vf_count, 'selector': selector})
    return tiers


def resolve_profile_tier(xml_path, requested):
    """Map a user-entered value to a tier in `xml_path`.

    Returns (tier, None) or (None, error_message). A selector match wins over a
    VFCount match so that on BMG "24" resolves to Bmg_24 (1 VF x 20 GiB) rather
    than being rejected; iGPU profiles name tiers igpu_profile_<n> where the
    suffix equals VFCount, so both keys agree and the behaviour is unchanged.
    """
    tiers = read_profile_tiers(xml_path)
    if not tiers:
        return None, (f'No vGPU resource tiers found in {os.path.basename(xml_path)}. '
                      'The profile XML may be malformed.')

    for key in ('selector', 'vf_count'):
        for tier in tiers:
            if tier[key] == requested:
                return tier, None

    allowed = sorted({t['selector'] for t in tiers} | {t['vf_count'] for t in tiers})
    detail = ', '.join(f"{t['selector']} ({t['name']} -> {t['vf_count']} VF"
                       f"{'s' if t['vf_count'] != 1 else ''})" for t in tiers)
    return None, (f'{requested} is not defined in {os.path.basename(xml_path)}. '
                  f'Defined values: {", ".join(str(a) for a in allowed)}. '
                  f'Tiers: {detail}.')


def check_sriov_status():
    """Check if SR-IOV is currently enabled"""
    try:
        # Check for Intel GPU
        import glob
        matches = sorted(glob.glob('/sys/bus/pci/devices/*/sriov_numvfs'))

        if matches:
            sriov_file = matches[0]
            with open(sriov_file, 'r') as f:
                num_vfs = int(f.read().strip())
                return {
                    'enabled': num_vfs > 0,
                    'num_vfs': num_vfs,
                    'device': sriov_file.split('/')[5]
                }

        return {'enabled': False, 'num_vfs': 0}
    except Exception as e:
        return {'enabled': False, 'error': str(e)}


def sriov_not_provisioned_response(action='starting a VM'):
    """Return a 409 response if SR-IOV has no active VFs, else None.

    A VM is created and launched with a GPU Virtual Function passed through.
    Without one, QEMU gets an empty vfio-pci device and exits immediately, so
    callers must refuse up front instead of reporting a successful operation.
    """
    status = check_sriov_status()
    if not status.get('enabled'):
        return jsonify({
            'success': False,
            'error': ('SR-IOV is not provisioned. No GPU Virtual Function is '
                      f'available to pass through to the VM. Provision Virtual '
                      f'Functions first (SR-IOV settings -> Provision SR-IOV) '
                      f'before {action}.'),
            'sriov_provisioned': False,
        }), 409
    return None


def get_os_type_map():
    """Map VM name -> os_type from the master XML config."""
    os_types = {}
    try:
        tree = DefusedET.parse(CONFIG_XML)
        root = tree.getroot()
        for vm_el in root.findall('.//vm'):
            name_el = vm_el.find('name')
            os_el = vm_el.find('os_type')
            if name_el is not None and name_el.text:
                name = name_el.text.strip()
                os_types[name] = (os_el.text.strip() if os_el is not None and os_el.text else '')
    except Exception as e:
        print(f"Error reading os_type map: {e}")
    return os_types


def guess_os_type(vm_name):
    """Best-effort OS guess from the VM's name, used only as a fallback for
    VMs not yet tracked in the master config (e.g. discovered purely via a
    running process or disk image) so the UI doesn't show a blank OS type."""
    lname = (vm_name or '').lower()
    if 'win' in lname:
        return 'windows'
    if 'ubuntu' in lname or 'linux' in lname:
        return 'ubuntu'
    return ''



# Fields accepted by `vm-config-manager.sh update-vm`, mirrored here so the UI
# can validate before shelling out (the script rejects unknown fields anyway).
CONFIG_MANAGER_FIELDS = (
    'name', 'os_type', 'memory', 'cpu_cores', 'cpu_threads',
    'mac_address', 'disk_path', 'ssh_port', 'monitor_port', 'description',
)

# Fields that may legitimately be saved as empty, i.e. where clearing the input
# means "erase this" rather than "leave it alone". Everything else in
# CONFIG_MANAGER_FIELDS is required for a VM to launch at all.
CLEARABLE_CONFIG_FIELDS = ('description',)


def run_config_manager(args, timeout=30):
    """Run vm-config-manager.sh with an argv list (no shell) and capture output.

    Returns (returncode, stdout, stderr). Using an argv list instead of a
    shell keeps user-supplied values (names, descriptions, paths) out of
    a shell interpreter entirely, avoiding command injection.
    """
    cmd = ['bash', VM_CONFIG_MANAGER] + [str(a) for a in args]
    # Pass the config/template paths explicitly rather than relying on the
    # script's own BASH_SOURCE-relative lookup, which depends on the caller's
    # cwd -- keeps this correct regardless of where the Flask process is run from.
    env = os.environ.copy()
    env['CONFIG_FILE'] = MASTER_CONFIG_XML
    env['TEMPLATE_FILE'] = TEMPLATE_CONFIG_XML
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)  # nosec B603 - argv list, no shell, inputs validated
        return result.returncode, result.stdout.strip(), result.stderr.strip()
    except subprocess.TimeoutExpired:
        return 1, '', 'vm-config-manager.sh command timed out'
    except Exception as e:
        return 1, '', str(e)


def ensure_master_config_ready():
    """Run `vm-config-manager.sh init-config` (no-op if the file already exists).

    Discovers pre-existing libvirt domains, QEMU processes, and disk images so
    they show up in the UI without a manual step. Best-effort: failures are
    logged but never block the page from loading.
    """
    rc, out, err = run_config_manager(['init-config'])
    if rc != 0:
        print(f"Warning: vm-config-manager.sh init-config failed: {err or out}")


def get_master_config_vms():
    """Parse the master VM config XML into a list of plain dicts."""
    vms = []
    if not os.path.exists(MASTER_CONFIG_XML):
        return vms
    try:
        root = DefusedET.parse(MASTER_CONFIG_XML).getroot()
        for vm_el in root.findall('.//virtual_machines/vm'):
            vm = {'id': vm_el.get('id', '')}
            for tag in ('name', 'os_type', 'memory_size', 'cpu_cores', 'cpu_threads',
                        'mac_address', 'disk_path', 'ssh_port', 'monitor_port', 'description',
                        'launch_method'):
                el = vm_el.find(tag)
                vm[tag] = (el.text or '').strip() if el is not None and el.text else ''
            vms.append(vm)
    except Exception as e:
        print(f"Error parsing master config: {e}")
    return vms


# launch-vm.sh emits `-spice addr=<ip>,port=<n>,...` and pairs it with a
# -display mode; both are parsed off the live command line so the UI reports
# how a VM is *actually* running rather than what its XML asked for.
QEMU_SPICE_RE = re.compile(r'-spice\s+\S*?\bport=(\d+)')
QEMU_DISPLAY_RE = re.compile(r'-display\s+(\S+)')


def get_qemu_display_mode(cmdline):
    """Identify how a running QEMU VM presents its display.

    Mirrors the three modes launch-vm.sh builds:
      idv       -> -display gtk,...        (no -spice)
      spice     -> -display egl-headless   + -spice
      spice-gtk -> -display none           + -spice

    Returns (mode, spice_port) with spice_port None outside the SPICE modes.
    """
    spice = QEMU_SPICE_RE.search(cmdline)
    if not spice:
        return 'idv', None

    display = QEMU_DISPLAY_RE.search(cmdline)
    kind = display.group(1) if display else ''
    if kind.startswith('none'):
        return 'spice-gtk', spice.group(1)
    # egl-headless is plain SPICE; anything else still has a SPICE server
    # attached, so report it as SPICE rather than guessing a new mode name.
    return 'spice', spice.group(1)


def get_libvirt_display_mode(cmdline):
    """SPICE detection for a libvirt domain's QEMU process.

    libvirt builds its own -display/-spice arguments, so the idv/spice-gtk
    split get_qemu_display_mode() draws from launch-vm.sh doesn't apply here --
    a libvirt SPICE domain also runs with `-display none` and would be
    mislabelled spice-gtk. Only report whether a SPICE server is attached.
    """
    spice = QEMU_SPICE_RE.search(cmdline)
    return ('spice', spice.group(1)) if spice else (None, None)


def get_vm_list():
    """Get list of VMs (both QEMU and libvirt, running or stopped)"""
    vms = []
    seen_names = set()
    os_type_map = get_os_type_map()
    # display_mode/spice_port for libvirt domains, harvested from their QEMU
    # child processes in the scan below and consumed by the libvirt block.
    libvirt_display = {}
    # Running libvirt domains seen in ps (guest name -> pid), so they still show
    # as libvirt when this user can't query qemu:///system.
    libvirt_pids = {}

    # Check QEMU VMs (running only)
    try:
        ps_stdout = qemu_ps_output()

        for line in ps_stdout.split('\n'):
            if line and 'qemu-system-x86_64' in line:
                pid = line.split()[1]

                # libvirt always launches its qemu child as
                # `-name guest=<name>,debug-threads=on`. Skip these here so
                # they aren't double-counted; the libvirt block below reports
                # them once, with the correct name and domain state. Its
                # display mode is only visible on this command line, though,
                # so grab that on the way past.
                if re.search(r'-name\s+guest=', line):
                    guest_match = re.search(r'-name\s+guest=([^,\s]+)', line)
                    if guest_match:
                        libvirt_display[guest_match.group(1)] = get_libvirt_display_mode(line)
                        libvirt_pids[guest_match.group(1)] = pid
                    continue

                # Try to extract VM name from command line. launch-vm.sh (like
                # libvirt) appends ",debug-threads=on" to -name, so stop at the
                # comma -- otherwise vm_name picks up ",debug-threads=on" and
                # no longer matches the VM's real name, showing up as a
                # duplicate sidebar entry instead of updating the real one.
                match = re.search(r'-name\s+([^,\s]+)', line)
                if match:
                    vm_name = match.group(1)
                else:
                    # Try to extract from disk image name
                    disk_match = re.search(r'file=([^\s,]+\.(?:img|qcow2))', line)
                    if disk_match:
                        disk_path = disk_match.group(1)
                        vm_name = os.path.basename(disk_path).replace('.img', '').replace('.qcow2', '')
                    else:
                        # Use PID as identifier for truly unknown VMs
                        vm_name = f"qemu-{pid}"

                # A live QEMU process can still be paused (HMP `stop`), which
                # `ps` can't tell us -- ask the monitor so the UI can offer
                # Resume instead of Pause. No monitor port means no way to
                # pause it in the first place, so 'running' is correct there.
                port_match = QEMU_MONITOR_RE.search(line)
                monitor_port = port_match.group(1) if port_match else None
                status = get_qemu_run_state(monitor_port) if monitor_port else 'running'

                display_mode, spice_port = get_qemu_display_mode(line)

                # Only add if not already seen
                if vm_name not in seen_names:
                    vms.append({
                        'name': vm_name,
                        'type': 'qemu',
                        'pid': pid,
                        'monitor_port': monitor_port,
                        'display_mode': display_mode,
                        'spice_port': spice_port,
                        'status': status
                    })
                    seen_names.add(vm_name)
    except Exception as e:
        # Log error but continue
        print(f"Error checking QEMU VMs: {e}")

    # Check libvirt VMs (all - running and stopped)
    try:
        # Use --name flag to get just names, which is more reliable
        listing = run_virsh(["list", "--all", "--name"])

        # Get names first
        vm_names = [name.strip() for name in (listing or '').split('\n') if name.strip()]

        # Get detailed info for each VM
        for vm_name in vm_names:
            # Skip domains already reported as a running QEMU process above,
            # otherwise the same VM shows up twice (once running, once as a
            # separate "shut off" libvirt entry) in the sidebar.
            if vm_name in seen_names:
                continue
            try:
                # Get state
                state = (run_virsh(["domstate", vm_name]) or '').strip() or 'unknown'

                # Get domain ID if running
                vm_id = (run_virsh(["domid", vm_name]) or '').strip() or '-'

                display_mode, spice_port = libvirt_display.get(vm_name, (None, None))

                vms.append({
                    'name': vm_name,
                    'type': 'libvirt',
                    'id': vm_id,
                    'display_mode': display_mode,
                    'spice_port': spice_port,
                    'status': state
                })
                seen_names.add(vm_name)
            except Exception as e:
                print(f"Error getting details for VM {vm_name}: {e}")
                # Add with minimal info
                vms.append({
                    'name': vm_name,
                    'type': 'libvirt',
                    'id': '-',
                    'status': 'unknown'
                })
                seen_names.add(vm_name)

    except Exception as e:
        print(f"Error checking libvirt VMs: {e}")

    for vm_name, pid in libvirt_pids.items():
        if vm_name in seen_names:
            continue
        display_mode, spice_port = libvirt_display.get(vm_name, (None, None))
        vms.append({
            'name': vm_name,
            'type': 'libvirt',
            'pid': pid,
            'id': '-',
            'display_mode': display_mode,
            'spice_port': spice_port,
            'status': 'running'
        })
        seen_names.add(vm_name)

    # Check for VM disk images that exist but aren't tracked
    try:
        vm_dirs = ['/data/vm-images', '/home/user']
        for vm_dir in vm_dirs:
            if os.path.exists(vm_dir):
                disk_files = find_files([vm_dir], lambda n: n.endswith(('.img', '.qcow2')))
                for disk_path in disk_files:
                    if disk_path.strip():
                        disk_name = os.path.basename(disk_path).replace('.img', '').replace('.qcow2', '')
                        # Skip common installer/base images
                        if 'installer' in disk_name.lower() or 'base' in disk_name.lower():
                            continue
                        # Only add if not already tracked
                        if disk_name not in seen_names:
                            vms.append({
                                'name': disk_name,
                                'type': 'disk-image',
                                'pid': None,
                                'id': '-',
                                'status': 'stopped (disk image exists)'
                            })
                            seen_names.add(disk_name)
    except Exception as e:
        print(f"Error checking disk images: {e}")

    # Attach OS type (windows/ubuntu) from the master XML config, matched by
    # name; fall back to guessing from the name for VMs not tracked there yet.
    saved_methods = saved_launch_methods()
    for vm in vms:
        vm['os_type'] = os_type_map.get(vm['name']) or guess_os_type(vm['name'])
        vm['launch_method'] = resolve_launch_method(vm['name'], vm['type'],
                                                    saved=saved_methods.get(vm['name']))
        # The installer always runs as a plain QEMU process; report the method it was created for.
        creating = creating_vms.get(vm['name'])
        if creating and operations.get(creating[0], {}).get('status') == 'running':
            vm['installing'] = True
            vm['launch_method'] = creating[1]

    return vms


# States in which a VM still holds a GPU VF (or is mid-install on one).
ACTIVE_VM_STATES = ('running', 'paused', 'pmsuspended', 'in shutdown')


def get_active_vms():
    return [vm for vm in get_vm_list()
            if vm.get('installing') or vm.get('status') in ACTIVE_VM_STATES]


@app.route('/')
def index():
    """Serve the main UI page"""
    ensure_master_config_ready()
    return render_template('index.html', csrf_token=CSRF_TOKEN)


@app.route('/api/system/cpu-count')
def get_cpu_count():
    """Lightweight stand-in for /api/system/info when only the core count is needed."""
    return jsonify({'cpu_total_cores': os.cpu_count() or 256})


@app.route('/api/system/memory')
def get_system_memory():
    """Lightweight endpoint: total + available system memory (MB)."""
    try:
        with open('/proc/meminfo') as f:
            fields = {}
            for line in f:
                if ':' in line:
                    key, val = line.split(':', 1)
                    parts = val.strip().split()
                    if parts and parts[0].isdigit():
                        fields[key.strip()] = int(parts[0])  # kB
        total_kb = fields.get('MemTotal', 0)
        avail_kb = fields.get('MemAvailable', fields.get('MemFree', 0))
        return jsonify({
            'total_mb': total_kb // 1024,
            'available_mb': avail_kb // 1024,
        })
    except Exception as e:
        return jsonify({'error': str(e)}), 500


@app.route('/api/system-info')
def get_system_info():
    """Fetch system hardware and OS information"""
    import platform

    def read_sysfs(path, default='N/A'):
        try:
            with open(path) as f:
                return f.read().strip() or default
        except Exception:
            return default

    def run_cmd(cmd, default='N/A', pick=None):
        # cmd is an argv list; pick filters the output lines in Python (replaces pipes like | head -1).
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=6)  # nosec B603 - argv list, no shell, inputs validated
            out = pick(r.stdout.splitlines()) if pick else r.stdout
            return out.strip() or default
        except Exception:
            return default

    info = {}

    # Hostname & OS
    info['hostname'] = run_cmd(['hostname'], platform.node())
    os_name = 'N/A'
    try:
        with open('/etc/os-release') as f:
            for line in f:
                if line.startswith('PRETTY_NAME='):
                    os_name = line.split('=', 1)[1].strip().strip('"')
                    break
    except Exception:
        os_name = platform.version()
    info['os'] = os_name
    info['kernel'] = run_cmd(['uname', '-r'], platform.release())
    info['uptime'] = run_cmd(['uptime', '-p'], 'N/A')
    # head -1 because --version also prints a copyright line, and run_cmd
    # returns the whole of stdout. Falls back to 'N/A' when QEMU is absent,
    # which the UI's row() helper then omits entirely.
    info['qemu_version'] = run_cmd(['qemu-system-x86_64', '--version'], pick=lambda ls: ls[0] if ls else '')

    # CPU — parse lscpu
    lscpu_out = run_cmd(['lscpu'])
    lscpu = {}
    for line in lscpu_out.splitlines():
        if ':' in line:
            k, v = line.split(':', 1)
            lscpu[k.strip()] = v.strip()

    info['cpu_model']           = lscpu.get('Model name', cpuinfo_model_name())
    info['cpu_architecture']    = lscpu.get('Architecture', 'N/A')
    info['cpu_sockets']         = lscpu.get('Socket(s)', '1')
    info['cpu_cores_per_socket']= lscpu.get('Core(s) per socket', 'N/A')
    info['cpu_threads_per_core']= lscpu.get('Thread(s) per core', 'N/A')
    info['cpu_total_threads']   = lscpu.get('CPU(s)', run_cmd(['nproc']))
    info['cpu_freq_max_mhz']    = lscpu.get('CPU max MHz', lscpu.get('CPU MHz', 'N/A'))
    info['cpu_cache_l3']        = lscpu.get('L3 cache', 'N/A')
    info['cpu_virtualization']  = lscpu.get('Virtualization', 'N/A')

    # Memory
    try:
        with open('/proc/meminfo') as f:
            for line in f:
                if line.startswith('MemTotal:'):
                    kb = int(line.split()[1])
                    info['ram_total'] = f"{kb / (1024*1024):.1f} GB ({kb // 1024} MB)"
                elif line.startswith('MemAvailable:'):
                    kb = int(line.split()[1])
                    info['ram_available'] = f"{kb / (1024*1024):.1f} GB"
    except Exception:
        info['ram_total'] = info['ram_available'] = 'N/A'

    # DMI / SKU (sysfs — no sudo needed)
    info['sys_vendor']      = read_sysfs('/sys/class/dmi/id/sys_vendor')
    info['product_name']    = read_sysfs('/sys/class/dmi/id/product_name')
    info['product_version'] = read_sysfs('/sys/class/dmi/id/product_version')
    info['product_sku']     = read_sysfs('/sys/class/dmi/id/product_sku')
    info['board_vendor']    = read_sysfs('/sys/class/dmi/id/board_vendor')
    info['board_name']      = read_sysfs('/sys/class/dmi/id/board_name')
    info['bios_version']    = read_sysfs('/sys/class/dmi/id/bios_version')
    info['bios_date']       = read_sysfs('/sys/class/dmi/id/bios_date')

    # GPU(s)
    gpu_raw = run_cmd(['lspci'], pick=lambda ls: '\n'.join(
        ln for ln in ls if re.search('VGA|Display|3D controller', ln, re.I)))
    gpus = []
    if gpu_raw and gpu_raw != 'N/A':
        for ln in gpu_raw.splitlines():
            if ln:
                pci_addr = ln.split()[0] if ln.split() else ''
                device_name = ln.split(':', 2)[-1].strip()
                gpus.append({'pci': pci_addr, 'name': device_name})
    info['gpus'] = gpus

    # Total physical CPU cores (sockets × cores-per-socket)
    try:
        _sockets   = int(lscpu.get('Socket(s)', '1'))
        _cores_per = int(lscpu.get('Core(s) per socket', '1'))
        info['cpu_total_cores'] = str(_sockets * _cores_per)
    except Exception:
        info['cpu_total_cores'] = info.get('cpu_cores_per_socket', 'N/A')

    # GPU Execution Unit (EU) count — parsed from sysfs gt_info
    _eu_count = 'N/A'
    try:
        import glob as _glob
        for _gt_path in _glob.glob('/sys/class/drm/card*/gt_info'):
            with open(_gt_path) as _f:
                _content = _f.read()
            _eu_per, _subslice = None, None
            for _ln in _content.splitlines():
                _kv = _ln.split(':')
                if len(_kv) < 2:
                    continue
                _k, _v = _kv[0].strip().lower(), _kv[1].strip()
                if 'eu total' in _k or 'total eu' in _k:
                    _eu_count = _v
                    break
                if 'eu per subslice' in _k or 'eus per subslice' in _k:
                    _eu_per = int(_v) if _v.isdigit() else None
                if 'subslice count' in _k:
                    _subslice = int(_v) if _v.isdigit() else None
            if _eu_count != 'N/A':
                break
            if _eu_per and _subslice:
                _eu_count = str(_eu_per * _subslice)
                break
    except Exception:
        log.debug('GPU EU count probe failed', exc_info=True)
    info['gpu_eu_count'] = _eu_count

    # Connected displays via xrandr --listmonitors
    _monitors, _monitors_raw = [], ''
    try:
        _env = os.environ.copy()
        if 'DISPLAY' not in _env:
            _env['DISPLAY'] = ':0'
        _xr = subprocess.run(  # nosec B603 - argv list, no shell, inputs validated
            [resolve_tool('xrandr'), '--listmonitors'],
            capture_output=True, text=True, timeout=5, env=_env
        )
        _monitors_raw = _xr.stdout.strip()
        for _line in _monitors_raw.splitlines():
            _line = _line.strip()
            if not _line or _line.lower().startswith('monitors:'):
                continue
            _parts = _line.split()
            if len(_parts) < 2:
                continue
            _display_name = _parts[-1]
            _res = ''
            for _p in _parts:
                if 'x' in _p and '/' in _p:
                    try:
                        _pw = _p.split('x')[0].split('+')[0].split('/')[0]
                        _ph = _p.split('x')[1].split('+')[0].split('/')[0]
                        _res = f"{_pw}x{_ph}"
                    except Exception:
                        log.debug('Could not parse monitor resolution', exc_info=True)
                    break
            _monitors.append({'name': _display_name, 'resolution': _res, 'primary': '*' in _line})
    except Exception:
        log.debug('Monitor probe failed', exc_info=True)
    info['monitors'] = _monitors
    info['monitors_raw'] = _monitors_raw

    # Storage (root fs)
    df_out = run_cmd(['df', '-h', '/'], pick=lambda ls: ls[-1] if ls else '')
    if df_out and df_out != 'N/A':
        parts = df_out.split()
        if len(parts) >= 4:
            info['disk_total'] = parts[1]
            info['disk_used']  = parts[2]
            info['disk_free']  = parts[3]
            info['disk_use_pct'] = parts[4] if len(parts) > 4 else 'N/A'

    return jsonify(info)


@app.route('/api/grub-max-vfs')
def get_grub_max_vfs():
    """Read max_vfs value from xe.max_vfs or i915.max_vfs in /etc/default/grub"""
    import re as _re
    try:
        with open('/etc/default/grub') as f:
            content = f.read()
        m = _re.search(r'(?:xe|i915)\.max_vfs=(\d+)', content)
        if m:
            return jsonify({'max_vfs': int(m.group(1))})
    except Exception:
        log.debug('Could not read max_vfs from the kernel command line', exc_info=True)
    return jsonify({'max_vfs': None})


@app.route('/api/status')
def get_status():
    """Get system status"""
    return jsonify({
        'sriov': check_sriov_status(),
        'vms': get_vm_list(),
        'timestamp': datetime.now().isoformat()
    })


@app.route('/api/sriov/profiles')
def get_sriov_profiles():
    """List available vGPU profile XMLs with their metadata"""
    import glob
    results = []
    for xml_path in sorted(glob.glob(os.path.join(VGPU_PROFILE_DIR, '*.xml'))):
        fname = os.path.basename(xml_path)
        scheduling = {}
        try:
            root = DefusedET.parse(xml_path).getroot()
            schedulers = [child.tag for child in (root.find('.//vGPUScheduler/Profile') or [])]
            default_sched = (root.findtext('.//vGPUScheduler/Default') or '').strip()
            vf_counts = sorted(set(
                int(el.text) for el in root.findall('.//vGPUResources/Profile/*/VFCount')
                if el.text and el.text.strip().isdigit()
            ))
            # Per-scheduler PF/VF scheduling parameters
            for sched_el in (root.find('.//vGPUScheduler/Profile') or []):
                ts = sched_el.find('GPUTimeSlicing')
                if ts is None:
                    continue
                vfs = {}
                for vf in ts.findall('VFAttributes/VF'):
                    count = vf.get('VFCount')
                    if count:
                        vfs[count] = {
                            'exec_quantum':    (vf.findtext('ExecutionQuantum') or '').strip(),
                            'preempt_timeout': (vf.findtext('PreemptionTimeout') or '').strip(),
                        }
                scheduling[sched_el.tag] = {
                    'pf_exec_quantum':    (ts.findtext('PFExecutionQuantum') or '').strip(),
                    'pf_preempt_timeout': (ts.findtext('PFPreemptionTimeout') or '').strip(),
                    'vfs': vfs,
                }
        except Exception:
            schedulers, default_sched, vf_counts = [], '', []
        # Resource tiers, so the UI can tell "not defined in XML" from a valid
        # selection without a provisioning round-trip.
        tiers = read_profile_tiers(xml_path)
        # Friendly label: strip .xml, replace - with space, title-case
        label = fname.replace('.xml', '').replace('-', ' ').replace('profile', '').strip().title()
        results.append({
            'file': fname,
            'path': xml_path,
            'label': label,
            'schedulers': schedulers,
            'default_scheduler': default_sched,
            'vf_counts': vf_counts,
            'tiers': tiers,
            'scheduling': scheduling,
        })
    return jsonify(results)


@app.route('/api/sriov/provision', methods=['POST'])
def provision_sriov():
    """Provision SR-IOV VFs"""
    import shlex
    data = request.json
    num_vfs    = data.get('num_vfs', 4)
    scheduler  = data.get('scheduler', '')
    ecc_mode   = data.get('ecc_mode', 'off')
    profile    = data.get('profile', '')   # path to vGPU profile XML

    num_vfs, err = validate_num_vfs(num_vfs)
    if err:
        return jsonify({'success': False, 'error': err}), 400

    # Resolve the requested value against the tiers the profile actually
    # declares. The script matches tiers by VFCount, so pass the tier's VFCount
    # rather than what the user typed -- on BMG "24" means the Bmg_24 tier,
    # which is 1 VF with 20 GiB of local memory.
    tier = None
    if profile and os.path.exists(profile):
        tier, err = resolve_profile_tier(profile, num_vfs)
        if err:
            return jsonify({'success': False, 'error': err, 'undefined_tier': True}), 400
        num_vfs = tier['vf_count']

    # Build command (argv list, no shell)
    if scheduler and not is_valid_token(scheduler, SCHEDULER_RE):
        return jsonify({'success': False, 'error': 'Invalid scheduler name'}), 400
    if ecc_mode and not is_valid_token(ecc_mode, ECC_MODE_RE):
        return jsonify({'success': False, 'error': 'Invalid ECC mode'}), 400
    if profile and not is_valid_path_arg(profile):
        return jsonify({'success': False, 'error': 'Invalid profile path'}), 400

    cmd = ['sudo', PROVISION_SCRIPT, '-n', str(num_vfs)]
    if profile:
        cmd += ['-c', profile]
    if scheduler:
        cmd += ['-s', scheduler]
    if ecc_mode:
        cmd += ['-e', ecc_mode]

    desc = f"Provisioning SR-IOV with {num_vfs} VFs"
    if tier:
        desc += f" (tier {tier['name']})"
    operation_id = run_command_async(get_next_operation_id(), cmd, desc)

    return jsonify({
        'success': True,
        'operation_id': operation_id,
        'tier': tier['name'] if tier else None,
        'num_vfs': num_vfs,
    })


@app.route('/api/sriov/disable', methods=['POST'])
def disable_sriov():
    """Disable SR-IOV (refused while any VM is still active)"""
    active = get_active_vms()
    if active:
        return jsonify({
            'success': False,
            'error': 'Shut down the running VMs before resetting SR-IOV: '
                     + ', '.join(vm['name'] for vm in active),
            'running_vms': [{'name': vm['name'], 'status': vm.get('status'),
                             'launch_method': vm.get('launch_method')} for vm in active],
        }), 409

    cmd = ['sudo', PROVISION_SCRIPT, '--disable']

    operation_id = run_command_async(
        get_next_operation_id(),
        cmd,
        "Disabling SR-IOV"
    )

    return jsonify({
        'success': True,
        'operation_id': operation_id
    })


@app.route('/api/vm/create', methods=['POST'])
def create_vm():
    """Create a new VM"""
    # The create scripts boot the installer with a GPU VF passed through, so
    # SR-IOV must already be provisioned.
    blocked = sriov_not_provisioned_response('creating a VM')
    if blocked:
        return blocked

    data = request.json
    os_type = data.get('os_type', 'ubuntu')
    vm_name = data.get('vm_name', 'vm-guest')
    disk_size = data.get('disk_size', '50G')
    memory = data.get('memory', '8192')
    cpus = data.get('cpus', '4')
    iso_path = data.get('iso_path', '')
    disk_format = data.get('disk_format', 'raw')
    proxy = data.get('proxy', '')
    launch_method = data.get('launch_method', 'qemu')
    auto_launch = bool(data.get('auto_launch'))
    virt_manager = bool(data.get('virt_manager')) and launch_method == 'libvirt'
    virtio_iso = str(data.get('virtio_iso') or '').strip()

    if launch_method not in LAUNCH_METHODS:
        return jsonify({'success': False, 'error': f'Unknown launch method: {launch_method}'}), 400
    if launch_method == 'libvirt':
        libvirt = get_libvirt_status()
        if not libvirt['ready']:
            return jsonify({'success': False, 'error': libvirt['error']}), 400

    # Everything below goes to the create scripts as argv values; check each first.
    if not is_valid_vm_name(vm_name):
        return jsonify({'success': False, 'error': 'Invalid VM name'}), 400
    if not is_valid_token(str(disk_size), DISK_SIZE_RE):
        return jsonify({'success': False, 'error': 'Invalid disk size'}), 400
    if not is_valid_token(str(memory), POSITIVE_INT_RE) or not is_valid_token(str(cpus), POSITIVE_INT_RE):
        return jsonify({'success': False, 'error': 'Memory and CPU count must be whole numbers'}), 400
    if iso_path and iso_path.strip() and not is_valid_path_arg(iso_path):
        return jsonify({'success': False, 'error': 'Invalid ISO path'}), 400
    if proxy and proxy.strip() and not is_valid_token(proxy.strip(), PROXY_RE):
        return jsonify({'success': False, 'error': 'Invalid proxy URL'}), 400
    if virtio_iso and not is_valid_path_arg(virtio_iso):
        return jsonify({'success': False, 'error': 'Invalid virtio-win ISO path'}), 400

    # Build the appropriate command based on OS type
    if os_type == 'ubuntu':
        # The Ubuntu installer forwards a host port to the guest's sshd so the
        # script can drive the post-install setup. It used to be hardcoded to
        # 3333, so a second create failed while another was running -- and the
        # old pre-flight check rejected *Windows* creates too, which never use
        # this port at all. Allocate a free one per create instead.
        install_ssh_port = find_available_port(3333, 3399)
        if install_ssh_port is None:
            return jsonify({
                'success': False,
                'error': 'No free port in 3333-3399 for the installer SSH forward. '
                         'Wait for an in-progress VM creation to finish.'
            }), 409

        # Allow root to use the X display (done by x_session_plan), then run the
        # script with DISPLAY/XAUTHORITY passed explicitly through sudo so the
        # internal `sudo -E qemu-system-x86_64` inside the script can open the GTK window.
        cmd = ['sudo', '-E', 'DISPLAY=:0'] + xauthority_env_args() + [CREATE_VM_UBUNTU]

        # Only add -i flag if ISO path is provided
        # If not provided, the script will auto-download from default URL
        if iso_path and iso_path.strip():
            # Validate that the provided ISO path exists
            if not os.path.exists(iso_path):
                return jsonify({'success': False, 'error': f'ISO file not found: {iso_path}'}), 400
            cmd += ['-i', iso_path]
        # else: script will auto-download Ubuntu ISO from default URL

        cmd += ['-n', vm_name]
        cmd += ['-s', str(disk_size)]
        cmd += ['-m', str(memory)]
        cmd += ['-c', str(cpus)]
        cmd += ['--install-ssh-port', str(install_ssh_port)]
        # launch-vm.sh --virsh expects the qcow2 image the create script builds for libvirt.
        if disk_format == 'qcow2' or launch_method == 'libvirt':
            cmd += ['--qcow2']
        # Optional proxy pass-through for apt/downloads inside the guest
        if proxy and proxy.strip():
            cmd += ['--proxy', proxy.strip()]
    elif os_type == 'windows':
        # Windows script requires ISO path (does not support auto-download)
        if not iso_path or not iso_path.strip():
            return jsonify({'success': False, 'error': 'Windows ISO path is required'}), 400
        if not os.path.exists(iso_path):
            return jsonify({'success': False, 'error': f'ISO file not found: {iso_path}'}), 400

        # Use the create-vm-win.sh script instead of inline QEMU commands
        cmd = ['sudo', '-E', 'DISPLAY=:0'] + xauthority_env_args() + [CREATE_VM_WIN]
        cmd += ['-i', iso_path]
        cmd += ['-n', vm_name]
        cmd += ['-s', str(disk_size)]
        cmd += ['-m', str(memory)]
        cmd += ['-c', str(cpus)]
        # create-vm-win.sh always builds qcow2. A --virsh domain boots from
        # virtio-blk, so the image must be installed with the viostor driver.
        if launch_method == 'libvirt':
            if virtio_iso:
                if not os.path.isfile(virtio_iso):
                    return jsonify({'success': False,
                                    'error': f'virtio-win ISO not found: {virtio_iso}'}), 400
                cmd += ['--virtio-iso', virtio_iso]
            elif not find_virtio_iso():
                return jsonify({'success': False,
                                'error': 'Libvirt Windows VMs need the virtio-win driver ISO. '
                                         'Select it, or place it at one of: '
                                         + ', '.join(VIRTIO_ISO_SEARCH_PATHS)}), 400
            else:
                cmd += ['--virtio']
    else:
        return jsonify({'success': False, 'error': 'Invalid OS type'}), 400
    cmd = x_session_plan(cmd)

    def after_create():
        set_vm_launch_method(vm_name, launch_method)
        if not auto_launch:
            return None
        op_id, _vf, error = launch_vm_by_method(vm_name, 'disk-image', launch_method, virt_manager)
        if error:
            raise RuntimeError(f'Auto-launch failed: {error[0]}')
        return op_id

    # Record the method up front so the VM shows correctly even if creation is interrupted.
    try:
        _save_launch_method(vm_name, launch_method)
    except OSError as e:
        print(f"Could not save launch method for {vm_name}: {e}")
    operation_id = run_command_async(
        get_next_operation_id(),
        cmd,
        f"Creating {os_type} VM: {vm_name} ({launch_method})",
        on_success=after_create
    )
    creating_vms[vm_name] = (operation_id, launch_method)

    return jsonify({
        'success': True,
        'operation_id': operation_id
    })


def resolve_vm_id(root, vm_number, vm_name):
    """Resolve the numeric <vm id="..."> to target: match by name if given,
    since the Configure tab's hidden vm-number fields don't track the actual
    selection and would otherwise always fall back to a stale/default id.
    """
    vm_name = (vm_name or '').strip()
    if vm_name:
        for vm_el in root.findall('.//vm'):
            name_el = vm_el.find('name')
            if name_el is not None and name_el.text and name_el.text.strip() == vm_name:
                return vm_el.get('id', str(vm_number))
    return str(vm_number)


def _is_blank(val):
    """True when a submitted override means "cleared" rather than a value."""
    return val is None or str(val).strip() == ''


def _set_or_clear(parent, tag, val):
    """Write `val` into <tag>, or delete <tag> when the user cleared the field.

    Clearing has to remove the element. Previously an empty value was skipped,
    so the stale value stayed in the XML while the UI still reported "Saved".
    """

    el = parent.find(tag)
    if _is_blank(val):
        if el is not None:
            parent.remove(el)
        return
    if el is None:
        el = ET.SubElement(parent, tag)
    el.text = str(val)


def _prune_if_empty(parent, child):
    """Drop `child` from `parent` once it has no elements left."""
    if child is not None and len(child) == 0:
        parent.remove(child)


# Display tags launch-vm.sh reads (see config/vm-config/README.md). render_sync and
# hw_cursor only apply below QEMU 10; keep_aspect_ratio only from QEMU 10.
DISPLAY_TAGS = ('fullscreen', 'show_fps', 'max_outputs', 'blob',
                'render_sync', 'hw_cursor', 'input', 'keep_aspect_ratio')
USB_DEVICE_FIELDS = ('hostbus', 'hostport', 'hostdevice')
CPU_LIST_RE = re.compile(r'^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$')


@functools.lru_cache(maxsize=1)
def get_qemu_major_version():
    """Same probe as get_qemu_major_version() in launch-vm.sh; 0 when unknown."""
    try:
        out = subprocess.run([resolve_tool('qemu-system-x86_64'), '--version'],  # nosec B603 - argv list, no shell, inputs validated
                             capture_output=True, text=True, timeout=5).stdout
    except Exception:
        return 0
    m = re.search(r'QEMU emulator version (\d+)', out)
    return int(m.group(1)) if m else 0


def _read_vm_affinity_and_usb(vm_el):
    """thread_affinity and usb_devices of a <vm>, falling back to the legacy UI tags."""
    def txt(el):
        return el.text.strip() if el is not None and el.text else ''

    usb_devices = [
        {'type': (d.get('type') or '').strip(),
         **{f: txt(d.find(f)) for f in USB_DEVICE_FIELDS}}
        for d in vm_el.findall('usb_devices/usb_device')
    ]
    legacy_bus, legacy_port = txt(vm_el.find('usb_mouse_hostbus')), txt(vm_el.find('usb_mouse_hostport'))
    if legacy_bus or legacy_port:
        usb_devices.append({'type': 'mouse', 'hostbus': legacy_bus,
                            'hostport': legacy_port, 'hostdevice': ''})
    for d in vm_el.findall('usb_passthrough/device'):
        usb_devices.append({'type': '', 'hostbus': (d.get('hostbus') or '').strip(),
                            'hostport': (d.get('hostport') or '').strip(), 'hostdevice': ''})

    return {
        'vcpu_cpus': txt(vm_el.find('thread_affinity/vcpu_cpus')) or txt(vm_el.find('cpu_assignment')),
        'main_thread': txt(vm_el.find('thread_affinity/main_thread')),
        'usb_devices': usb_devices,
    }


def _apply_advanced_to_root(root, vm_id, advanced):
    """Apply an advanced overrides dict onto an already-parsed XML tree root.

    Kept centralized so `launch_vm_qemu` and `save_vm_advanced_config` stay in sync.

    Key presence is what decides the action, not truthiness:
      - key absent          -> leave the existing XML alone (sparse launch overrides)
      - key present, empty  -> remove the element (the user cleared the field)
      - key present, value  -> create or update the element
    That distinction is what lets the Configure tab's Save reset a field back to
    unset; treating empty as "not supplied" silently kept the old value.
    """

    advanced = dict(advanced)
    if 'cpu_assignment' in advanced and 'vcpu_cpus' not in advanced:
        advanced['vcpu_cpus'] = advanced['cpu_assignment']
    vcpu_cpus = str(advanced.get('vcpu_cpus') or '').strip()
    if vcpu_cpus and not CPU_LIST_RE.match(vcpu_cpus):
        raise ValueError(f"Invalid vCPU pinning '{vcpu_cpus}' (use e.g. 0-3 or 0-3,8-11)")
    main_thread = str(advanced.get('main_thread') or '').strip()
    if main_thread and not main_thread.isdigit():
        raise ValueError(f"Invalid main thread CPU '{main_thread}' (use a single CPU number)")

    vm_id = str(vm_id)
    vm_els = root.findall(f".//vm[@id='{vm_id}']")

    for vm_el in vm_els:
        for tag in ('memory_size', 'cpu_cores', 'cpu_threads', 'disk_path'):
            if tag in advanced:
                _set_or_clear(vm_el, tag, advanced[tag])
        if 'vcpu_cpus' in advanced or 'main_thread' in advanced:
            legacy = vm_el.find('cpu_assignment')
            if legacy is not None:
                vm_el.remove(legacy)
            affinity = vm_el.find('thread_affinity')
            if affinity is None:
                affinity = ET.SubElement(vm_el, 'thread_affinity')
            for tag in ('vcpu_cpus', 'main_thread'):
                if tag in advanced:
                    _set_or_clear(affinity, tag, advanced[tag])
            _prune_if_empty(vm_el, affinity)

    # Only touch USB when it was actually submitted -- this block rebuilds the
    # whole <usb_devices> subtree, so running it on a sparse launch payload
    # would wipe saved USB devices from the temp config.
    if 'usb_devices' in advanced and isinstance(advanced['usb_devices'], list):
        for vm_el in vm_els:
            for legacy_tag in ('usb_mouse_hostbus', 'usb_mouse_hostport', 'usb_passthrough', 'usb_devices'):
                for legacy_el in vm_el.findall(legacy_tag):
                    vm_el.remove(legacy_el)
            # QEMU launches need hostport, libvirt launches need hostdevice.
            valid = [d for d in advanced['usb_devices']
                     if isinstance(d, dict)
                     and str(d.get('hostbus', '')).strip()
                     and (str(d.get('hostport', '')).strip() or str(d.get('hostdevice', '')).strip())]
            if valid:
                usb_root = ET.SubElement(vm_el, 'usb_devices')
                for dev in valid:
                    de = ET.SubElement(usb_root, 'usb_device')
                    de.set('type', str(dev.get('type') or 'other').strip())
                    for field in USB_DEVICE_FIELDS:
                        value = str(dev.get(field) or '').strip()
                        if value:
                            ET.SubElement(de, field).text = value

    for mode_el in root.findall(".//display_configurations/mode[@name='idv']"):
        for tag in DISPLAY_TAGS:
            if tag in advanced:
                _set_or_clear(mode_el, tag, advanced[tag])

    for tag_key in ('display_mode', 'spice_port'):
        if tag_key not in advanced:
            continue
        for vm_el in vm_els:
            disp_cfg = vm_el.find('display_configuration')
            if _is_blank(advanced[tag_key]):
                if disp_cfg is not None:
                    _set_or_clear(disp_cfg, tag_key, '')
                    _prune_if_empty(vm_el, disp_cfg)
                continue
            if disp_cfg is None:
                disp_cfg = ET.SubElement(vm_el, 'display_configuration')
            _set_or_clear(disp_cfg, tag_key, advanced[tag_key])

    if 'connectors' in advanced:
        connectors = advanced['connectors'] or []
        named = [(i, str(c).strip()) for i, c in enumerate(connectors)
                 if c and str(c).strip()]
        for vm_el in vm_els:
            disp_cfg = vm_el.find('display_configuration')
            if not named:
                if disp_cfg is not None:
                    disp_conn = disp_cfg.find('display_connectors')
                    if disp_conn is not None:
                        disp_cfg.remove(disp_conn)
                    _prune_if_empty(vm_el, disp_cfg)
                continue
            if disp_cfg is None:
                disp_cfg = ET.SubElement(vm_el, 'display_configuration')
            disp_conn = disp_cfg.find('display_connectors')
            if disp_conn is None:
                disp_conn = ET.SubElement(disp_cfg, 'display_connectors')
            else:
                for old in list(disp_conn.findall('connector')):
                    disp_conn.remove(old)
            for idx, name in named:
                el = ET.SubElement(disp_conn, 'connector')
                el.set('index', str(idx))
                el.text = name


@app.route('/api/vm/advanced/save', methods=['POST'])
def save_vm_advanced_config():
    """Persist advanced overrides to the master config XML for a given vm_id."""

    data = request.json or {}
    vm_number = data.get('vm_number', 1)
    vm_name   = str(data.get('vm_name') or '').strip()
    config    = data.get('config', CONFIG_XML)

    # Deliberately NOT filtering out empty values here: Save means "make the XML
    # match the form", so a cleared field must arrive as '' and remove its tag.
    # Filtering empties is what made a revert report "Saved" without changing
    # anything. An entirely empty dict still means nothing was submitted.
    advanced = data.get('advanced') or {}

    if not advanced:
        return jsonify({'success': False, 'error': 'No advanced values provided'}), 400
    if not os.path.exists(config):
        return jsonify({'success': False, 'error': f'Config file not found: {config}'}), 404

    try:
        ET.register_namespace('', '')
        tree = DefusedET.parse(config)
        root = tree.getroot()
        vm_id = resolve_vm_id(root, vm_number, vm_name)
        _apply_advanced_to_root(root, vm_id, advanced)
        tree.write(config, encoding='utf-8', xml_declaration=True)
        return jsonify({'success': True, 'config': config, 'vm_id': vm_id})
    except Exception as e:
        return jsonify({'success': False, 'error': f'Failed to save advanced config: {e}'}), 500


# ---------------------------------------------------------------------------
# GPU VF assignment
#
# launch-vm.sh binds VM id N to virtfn<N-1> of the first Intel display PF with
# SR-IOV (get_intel_gpu_pf / get_gpu_vf_device). Nothing there tracks which VFs
# are taken, so the free VF is chosen here and launch-vm.sh is handed a temp
# XML with the VM renumbered to that VF's id. -name and -pidfile come from their
# own tags, so renumbering doesn't rename the VM or move its pidfile.
#
# IMPORTANT: get_intel_gpu_pf() must stay identical to get_intel_gpu_pf() in
# scripts/launch-vm.sh, or the id chosen here binds a different device.
# ---------------------------------------------------------------------------

SYSFS_PCI_DEVICES = '/sys/bus/pci/devices'


def _read_sysfs(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return ''


def get_intel_gpu_pf():
    """BDF of the first Intel display-class PF exposing sriov_numvfs, or ''."""
    try:
        devices = sorted(os.listdir(SYSFS_PCI_DEVICES))
    except OSError:
        return ''
    for bdf in devices:
        dev = os.path.join(SYSFS_PCI_DEVICES, bdf)
        if (_read_sysfs(os.path.join(dev, 'vendor')) == '0x8086'
                and _read_sysfs(os.path.join(dev, 'class')).startswith('0x03')
                and os.path.isfile(os.path.join(dev, 'sriov_numvfs'))):
            return bdf
    return ''


def get_sriov_vf_addresses():
    """VF BDFs of get_intel_gpu_pf(); list index i is virtfn<i>, i.e. launch-vm.sh id i+1."""
    pf = get_intel_gpu_pf()
    if not pf:
        return []
    vfs = []
    index = 0
    while True:
        link = os.path.join(SYSFS_PCI_DEVICES, pf, f'virtfn{index}')
        if not os.path.islink(link):
            return vfs
        vfs.append(os.path.basename(os.path.realpath(link)))
        index += 1


def get_busy_vf_addresses():
    """VF addresses currently bound to a running QEMU process.

    Read off the live command line rather than a bookkeeping file, so it
    reflects what is really claimed even after a crash or an out-of-band
    launch. launch-vm.sh builds `-device vfio-pci,host=<BDF>`; libvirt emits
    JSON (`{"driver":"vfio-pci","host":"<BDF>",...}`), so match both, and
    also ask libvirt directly for the hostdevs of its running domains.
    """
    busy = set()
    try:
        stdout = qemu_ps_output()
        busy.update(re.findall(r'vfio-pci,host=([0-9a-fA-F:.]+)', stdout))
        for blob in re.findall(r'\{[^{}]*"driver":"vfio-pci"[^{}]*\}', stdout):
            m = re.search(r'"host":"([0-9a-fA-F:.]+)"', blob)
            if m:
                busy.add(m.group(1))
    except Exception as e:
        print(f"Error scanning for in-use VFs: {e}")
    busy.update(get_libvirt_hostdev_addresses())
    return busy


def run_virsh(args, timeout=5):
    """stdout of a read-only `virsh <args>` (args: list) on qemu:///system, retried via `sudo -n`; None on failure.

    A UI user outside the libvirt group can't reach the system URI, so domains
    launched through sudo would otherwise be invisible.
    """
    for prefix in (['virsh', '--readonly', '--connect', LIBVIRT_URI], ['sudo', '-n'] + VIRSH):
        try:
            result = subprocess.run(prefix + list(args),  # nosec B603 - argv list, no shell, inputs validated
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL,
                                    text=True, timeout=timeout)
        except Exception:
            log.debug('virsh call failed, trying the next candidate', exc_info=True)
            continue
        if result.returncode == 0:
            return result.stdout
    return None


def get_libvirt_hostdev_addresses():
    """PCI hostdev BDFs of running libvirt domains (empty if virsh is unavailable)."""
    addresses = set()
    try:
        listing = run_virsh(["list", "--name"]) or ''
        for name in (n.strip() for n in listing.split('\n')):
            if not name:
                continue
            xml = run_virsh(["dumpxml", name]) or ''
            for hostdev in re.findall(r'<hostdev[^>]*type=[\'"]pci[\'"].*?</hostdev>', xml, re.S):
                m = re.search(r'<source>\s*<address\s+domain=[\'"]0x([0-9a-fA-F]+)[\'"]\s+'
                              r'bus=[\'"]0x([0-9a-fA-F]+)[\'"]\s+slot=[\'"]0x([0-9a-fA-F]+)[\'"]\s+'
                              r'function=[\'"]0x([0-9a-fA-F]+)[\'"]', hostdev)
                if m:
                    d, b, s, f = (int(x, 16) for x in m.groups())
                    addresses.add(f"{d:04x}:{b:02x}:{s:02x}.{f:x}")
    except Exception as e:
        print(f"Error reading libvirt hostdevs: {e}")
    return addresses


def allocate_vf_index():
    """Pick the lowest free VF as a launch-vm.sh VM id (1-based virtfn number).

    Returns (vm_id, pci_address, None), or (None, None, error_message).
    """
    if not get_intel_gpu_pf():
        return None, None, 'No SR-IOV capable Intel GPU found. Provision SR-IOV first.'
    vfs = get_sriov_vf_addresses()
    if not vfs:
        return None, None, 'The Intel GPU has no VFs enabled. Provision SR-IOV first.'

    busy = get_busy_vf_addresses()
    for index, address in enumerate(vfs):
        if address not in busy:
            return index + 1, address, None

    return None, None, (f'All {len(vfs)} GPU VF(s) are in use. '
                        f'Stop a running VM or provision more VFs.')


# Temp launch configs are written per launch; tag them so stale ones from
# earlier runs can be pruned instead of accumulating in /tmp.
LAUNCH_CONFIG_PREFIX = 'sriov-launch-'
LAUNCH_CONFIG_MAX_AGE = 3600


def _prune_stale_launch_configs():
    """Delete launch configs left behind by previous launches. Best effort."""
    import glob
    import tempfile
    pattern = os.path.join(tempfile.gettempdir(), LAUNCH_CONFIG_PREFIX + '*.xml')
    for path in glob.glob(pattern):
        try:
            if time.time() - os.path.getmtime(path) > LAUNCH_CONFIG_MAX_AGE:
                os.unlink(path)
        except OSError:
            continue


def build_single_vm_launch_config(source_config, vm_id, vf_index, advanced=None):
    """Write a temp XML holding only this VM, renumbered to `vf_index`.

    Dropping the other <vm> entries keeps the new id from colliding with a
    real one. Everything else in the document is preserved -- notably the
    root-level <display_configurations>, which launch-vm.sh also queries.

    Returns (temp_path, None) or (None, error_message).
    """
    import tempfile

    try:
        ET.register_namespace('', '')
        tree = DefusedET.parse(source_config)
        root = tree.getroot()

        # Overrides match on the original id, so apply them before renumbering.
        if advanced:
            _apply_advanced_to_root(root, vm_id, advanced)

        vms_parent = root.find('.//virtual_machines')
        if vms_parent is None:
            return None, f'No <virtual_machines> section in {source_config}'

        target = None
        for vm_el in list(vms_parent.findall('vm')):
            if vm_el.get('id') == str(vm_id):
                target = vm_el
            else:
                vms_parent.remove(vm_el)

        if target is None:
            return None, f'VM id {vm_id} not found in {source_config}'

        target.set('id', str(vf_index))

        _prune_stale_launch_configs()
        tf = tempfile.NamedTemporaryFile(prefix=LAUNCH_CONFIG_PREFIX, suffix='.xml',
                                         delete=False, mode='wb')
        tree.write(tf, encoding='utf-8', xml_declaration=True)
        tf.close()
        return tf.name, None
    except Exception as e:
        return None, f'Failed to build launch config: {e}'


def build_qemu_launch(config, vm_number, vm_name, advanced=None):
    """Resolve the VM, reserve a VF, and build the launch-vm.sh command line.

    Returns (cmd, vf_address, None) or (None, None, (error_message, status)).
    """

    try:
        vm_id = resolve_vm_id(DefusedET.parse(config).getroot(), vm_number, vm_name)
    except Exception as e:
        return None, None, (f'Failed to read VM config: {e}', 500)

    vf_index, vf_address, error = allocate_vf_index()
    if error:
        return None, None, (error, 409)

    config_path, error = build_single_vm_launch_config(config, vm_id, vf_index, advanced)
    if error:
        return None, None, (error, 500)

    # -d is launch-vm.sh's --vm-id, and the VM now carries vf_index as its id.
    cmd = ['sudo', LAUNCH_VM_SCRIPT, '-n', '1', '-d', str(vf_index), '-c', config_path]
    return cmd, vf_address, None


@app.route('/api/vm/launch/qemu', methods=['POST'])
def launch_vm_qemu():
    """Launch VM using QEMU (direct)"""
    blocked = sriov_not_provisioned_response()
    if blocked:
        return blocked

    data = request.json
    vm_number = data.get('vm_number', 1)
    vm_name   = str(data.get('vm_name') or '').strip()
    config    = data.get('config', CONFIG_XML)
    advanced  = {k: v for k, v in data.get('advanced', {}).items() if v not in (None, '')}

    if vm_name:
        _method, mismatch = locked_launch_method(vm_name, 'disk-image', 'qemu')
        if mismatch:
            return mismatch

    cmd, vf_address, error = build_qemu_launch(config, vm_number, vm_name, advanced)
    if error:
        message, status = error
        return jsonify({'success': False, 'error': message}), status

    operation_id = run_command_async(
        get_next_operation_id(),
        cmd,
        f"Launching VM via QEMU: {vm_name or vm_number} (VF {vf_address})"
    )

    return jsonify({
        'success': True,
        'operation_id': operation_id,
        'vf_device': vf_address
    })


def find_vm_disk(vm_name):
    """Return the path to the actual disk image created for a VM, or None.

    Checks the common fixed locations first, then falls back to a recursive
    search under the standard VM image directories.
    """
    if not vm_name:
        return None

    candidates = [
        f"/data/vm-images/{vm_name}.qcow2",
        f"/data/vm-images/{vm_name}.img",
        f"/home/user/{vm_name}.qcow2",
        f"/home/user/{vm_name}.img",
    ]
    for path in candidates:
        if os.path.exists(path):
            return path

    for vm_dir in ['/data/vm-images', '/home/user']:
        if not os.path.isdir(vm_dir):
            continue
        try:
            for found in find_files([vm_dir], lambda n: n in (vm_name + '.img', vm_name + '.qcow2')):
                if found.strip():
                    return found.strip()
        except Exception:
            log.debug('VM disk search failed', exc_info=True)
    return None


def resolve_or_register_vm_id(vm_name, disk_path):
    """Return the real numeric <vm id="..."> for vm_name in the master config.

    IDs are dynamically assigned (gap-filled) by vm-config-manager.sh, so they
    can't be guessed from the VM's name. If the VM isn't tracked yet (started
    outside the create scripts before discovery ran), register it here so
    launch-vm.sh has a config entry to read from.
    Returns (vm_id, None) on success or (None, error_message) on failure.
    """
    match = next((v for v in get_master_config_vms() if v.get('name') == vm_name), None)
    if match:
        return match.get('id'), None

    os_type = 'windows' if 'win' in vm_name.lower() else 'ubuntu'
    rc, vm_id, err = run_config_manager(['next-vm-id'])
    if rc != 0:
        return None, err or 'Failed to allocate a VM ID'
    rc, ssh_port, err = run_config_manager(['next-ssh-port'])
    if rc != 0:
        return None, err or 'Failed to allocate an SSH port'
    rc, monitor_port, err = run_config_manager(['next-monitor-port'])
    if rc != 0:
        return None, err or 'Failed to allocate a monitor port'
    rc, mac_address, err = run_config_manager(['generate-mac', vm_id])
    if rc != 0:
        return None, err or 'Failed to generate a MAC address'
    rc, out, err = run_config_manager(['add-vm', vm_id, vm_name, os_type,
                                       '8192', '4', '2', mac_address, disk_path,
                                       ssh_port, monitor_port, 'Virtual Machine'])
    if rc != 0:
        return None, err or out or 'Failed to add VM to config'
    return vm_id, None


@app.route('/api/vm/config-defaults')
def get_vm_config_defaults():
    """Read default parameter values from the XML config for a given VM ID"""
    vm_id  = request.args.get('vm_id', '1')
    config = request.args.get('config', CONFIG_XML)
    vm_name = request.args.get('vm_name', '').strip()
    try:
        tree = DefusedET.parse(config)
        root = tree.getroot()

        def txt(el): return el.text.strip() if el is not None and el.text else ''

        # Prefer matching by VM name (from the master XML); fall back to slot id.
        vm_el = None
        if vm_name:
            for el in root.findall('.//vm'):
                name_el = el.find('name')
                if name_el is not None and name_el.text and name_el.text.strip() == vm_name:
                    vm_el = el
                    break
        if vm_el is None:
            vm_el = root.find(f".//vm[@id='{vm_id}']")
        vm_data = {}
        if vm_el is not None:
            for tag in ['os_type', 'memory_size', 'cpu_cores', 'cpu_threads', 'disk_path']:
                vm_data[tag] = txt(vm_el.find(tag))
            vm_data.update(_read_vm_affinity_and_usb(vm_el))
            # Connectors
            conn_list = [''] * 4
            for c_el in vm_el.findall('.//display_connectors/connector'):
                try:
                    idx = int(c_el.get('index', -1))
                    if 0 <= idx < 4:
                        conn_list[idx] = (c_el.text or '').strip()
                except (ValueError, TypeError):
                    pass
            vm_data['connectors'] = conn_list

        # Prefer the actual disk image created for this specific VM, if one exists.
        if vm_name:
            actual_disk = find_vm_disk(vm_name)
            if actual_disk:
                vm_data['disk_path'] = actual_disk

        mode_el = root.find(".//display_configurations/mode[@name='idv']")
        disp_data = {}
        if mode_el is not None:
            for tag in DISPLAY_TAGS:
                disp_data[tag] = txt(mode_el.find(tag))

        return jsonify({'vm': vm_data, 'display': disp_data,
                        'qemu_major': get_qemu_major_version()})
    except Exception as e:
        return jsonify({'error': str(e)}), 500


@app.route('/api/vm/template-defaults')
def get_vm_template_defaults():
    """Read "Reset Default" values from vm-master-config.xml.template.

    Matched by os_type (the template's sample VMs use placeholder names/ids
    that don't correspond to real VMs), not by name or id like config-defaults.
    disk_path is deliberately never returned here so Reset can't clobber a
    VM's real disk association.
    """

    vm_name = request.args.get('vm_name', '').strip()
    os_type = request.args.get('os_type', '').strip().lower()

    if not os_type and vm_name:
        match = next((v for v in get_master_config_vms() if v.get('name') == vm_name), None)
        if match:
            os_type = (match.get('os_type') or '').strip().lower()
    os_type = os_type or 'ubuntu'

    if not os.path.exists(TEMPLATE_CONFIG_XML):
        return jsonify({'error': f'Template file not found: {TEMPLATE_CONFIG_XML}'}), 404

    try:
        root = DefusedET.parse(TEMPLATE_CONFIG_XML).getroot()

        def txt(el):
            return el.text.strip() if el is not None and el.text else ''

        vm_el = None
        for el in root.findall('.//vm'):
            if txt(el.find('os_type')).lower() == os_type:
                vm_el = el
                break

        vm_data = {}
        if vm_el is not None:
            for tag in ['os_type', 'memory_size', 'cpu_cores', 'cpu_threads']:
                vm_data[tag] = txt(vm_el.find(tag))
            vm_data.update(_read_vm_affinity_and_usb(vm_el))
            conn_list = [''] * 4
            for c_el in vm_el.findall('.//display_connectors/connector'):
                try:
                    idx = int(c_el.get('index', -1))
                    if 0 <= idx < 4:
                        conn_list[idx] = (c_el.text or '').strip()
                except (ValueError, TypeError):
                    pass
            vm_data['connectors'] = conn_list

        mode_el = root.find(".//display_configurations/mode[@name='idv']")
        disp_data = {}
        if mode_el is not None:
            for tag in DISPLAY_TAGS:
                disp_data[tag] = txt(mode_el.find(tag))

        return jsonify({'vm': vm_data, 'display': disp_data,
                        'qemu_major': get_qemu_major_version()})
    except Exception as e:
        return jsonify({'error': str(e)}), 500



@app.route('/api/libvirt/check')
def libvirt_check():
    """Report whether the host can launch VMs as libvirt domains."""
    try:
        return jsonify(get_libvirt_status())
    except Exception as e:
        return jsonify({'ready': False, 'error': f'libvirt check failed: {e}', 'warnings': []})


@app.route('/api/operations/<operation_id>')
def get_operation_status(operation_id):
    """Get status of a specific operation"""
    if operation_id in operations:
        return jsonify(public_operation(operations[operation_id]))
    return jsonify({'error': 'Operation not found'}), 404


@app.route('/api/operations/<operation_id>/stream')
def stream_operation_output(operation_id):
    """Stream operation output in real-time"""
    def generate():
        if operation_id not in operations:
            yield f"data: {json.dumps({'error': 'Operation not found'})}\n\n"
            return

        last_line = 0
        while True:
            op = operations[operation_id]

            # Send new output lines
            if last_line < len(op['output']):
                for line in op['output'][last_line:]:
                    yield f"data: {json.dumps({'type': 'output', 'line': redact_secrets(line)})}\n\n"
                last_line = len(op['output'])

            # Send status updates
            yield f"data: {json.dumps({'type': 'status', 'status': op['status']})}\n\n"

            # Stop streaming if operation is done
            if op['status'] in ['completed', 'failed', 'error']:
                break

            time.sleep(0.5)

    return Response(generate(), mimetype='text/event-stream')


@app.route('/api/operations')
def list_operations():
    """List all operations"""
    return jsonify({
        'operations': [
            {
                'id': op_id,
                'description': op['description'],
                'status': op['status'],
                'start_time': op['start_time']
            }
            for op_id, op in operations.items()
        ]
    })


BROWSE_DEFAULT_ROOT = '/data/vm-images'
BROWSE_EXTENSIONS = ('.iso', '.img', '.qcow2', '.qcow', '.raw')  # the only types the file picker can select
BROWSE_MAX_ENTRIES = 1000


def browse_roots():
    """Directories the file picker may list: VM images, the user's home, and SRIOV_UI_BROWSE_ROOTS (colon separated)."""
    roots = [BROWSE_DEFAULT_ROOT, '/home/user', os.path.expanduser('~')]
    roots += [r for r in os.environ.get('SRIOV_UI_BROWSE_ROOTS', '').split(os.pathsep) if r.startswith(os.sep)]
    return [os.path.realpath(r) for r in roots]


def browse_path_allowed(real_path, roots):
    """True when real_path (already resolved) is a root or inside one."""
    for root in roots:
        try:
            if os.path.commonpath([real_path, root]) == root:
                return True
        except ValueError:
            continue
    return False


@app.route('/api/browse-files')
def browse_files():
    """Browse files in a directory (for ISO selection)"""
    path = request.args.get('path', BROWSE_DEFAULT_ROOT)

    try:
        roots = browse_roots()
        if '\x00' in path:
            return jsonify({'error': 'Invalid path'}), 400

        # Resolve symlinks first so a link cannot lead out of the allowed roots.
        # A path outside the roots (or missing) falls back to the default root.
        path = os.path.realpath(os.path.abspath(path))
        if (not browse_path_allowed(path, roots) or not os.path.exists(path)
                or any(p.startswith('.') for p in path.split(os.sep) if p)):
            path = os.path.realpath(BROWSE_DEFAULT_ROOT)
            if not browse_path_allowed(path, roots) or not os.path.isdir(path):
                return jsonify({'error': 'No browsable directory is available'}), 403

        if not os.path.isdir(path):
            return jsonify({'error': 'Not a directory'}), 400

        items = []

        # Add a parent link only when the parent is still inside an allowed root
        parent_dir = os.path.dirname(path)
        if parent_dir != path and browse_path_allowed(parent_dir, roots):
            items.append({
                'name': '..',
                'path': parent_dir,
                'type': 'directory',
                'size': ''
            })

        # List directory contents (hidden entries and non-image files are not shown)
        for item in sorted(os.listdir(path)):
            if item.startswith('.'):
                continue
            if len(items) >= BROWSE_MAX_ENTRIES:
                break
            item_path = os.path.join(path, item)
            try:
                is_dir = os.path.isdir(item_path)
                if not browse_path_allowed(os.path.realpath(item_path), roots):
                    continue
                if not is_dir and os.path.splitext(item)[1].lower() not in BROWSE_EXTENSIONS:
                    continue
                stat_info = os.stat(item_path)

                # For files, show size
                size = ''
                if not is_dir:
                    size_bytes = stat_info.st_size
                    if size_bytes < 1024:
                        size = f"{size_bytes} B"
                    elif size_bytes < 1024 * 1024:
                        size = f"{size_bytes / 1024:.1f} KB"
                    elif size_bytes < 1024 * 1024 * 1024:
                        size = f"{size_bytes / (1024 * 1024):.1f} MB"
                    else:
                        size = f"{size_bytes / (1024 * 1024 * 1024):.2f} GB"

                items.append({
                    'name': item,
                    'path': item_path,
                    'type': 'directory' if is_dir else 'file',
                    'size': size,
                    'extension': os.path.splitext(item)[1].lower() if not is_dir else ''
                })
            except (OSError, PermissionError):
                continue

        return jsonify({
            'current_path': path,
            'items': items
        })

    except Exception as e:
        return jsonify({'error': str(e)}), 500


@app.route('/api/vm/disk-info/<vm_name>')
def get_vm_disk_info(vm_name):
    """Get disk information for a VM"""
    # Existing names may contain spaces; only block what could leave the image directories.
    if not is_valid_existing_vm_name(vm_name) or '/' in vm_name or vm_name in ('.', '..'):
        return jsonify({'error': 'Invalid VM name'}), 400
    try:
        # Common disk locations
        disk_paths = [
            f"/data/vm-images/{vm_name}.img",
            f"/data/vm-images/{vm_name}.qcow2",
            f"/home/user/{vm_name}.img",
            f"/home/user/{vm_name}.qcow2",
        ]

        for disk_path in disk_paths:
            if os.path.exists(disk_path):
                # Get disk size
                size_bytes = os.path.getsize(disk_path)
                size_gb = size_bytes / (1024**3)

                # Determine format
                disk_format = 'qcow2' if disk_path.endswith('.qcow2') else 'raw'

                # Try to get actual disk usage with qemu-img
                try:
                    result = subprocess.run(  # nosec B603 - argv list, no shell, inputs validated
                        [resolve_tool('qemu-img'), 'info', disk_path],
                        capture_output=True,
                        text=True
                    )
                    if result.returncode == 0:
                        # Parse qemu-img output for more details
                        for line in result.stdout.split('\n'):
                            if 'virtual size' in line.lower():
                                size_str = line.split(':')[1].strip()
                                return jsonify({
                                    'path': disk_path,
                                    'size': size_str,
                                    'format': disk_format,
                                    'physical_size': f"{size_gb:.2f} GB"
                                })
                except Exception:
                    log.debug('Could not inspect VM disk image', exc_info=True)

                return jsonify({
                    'path': disk_path,
                    'size': f"{size_gb:.2f} GB",
                    'format': disk_format
                })

        return jsonify({'error': 'Disk not found'}), 404

    except Exception as e:
        return jsonify({'error': str(e)}), 500


@app.route('/api/vm/details/<vm_name>')
def get_vm_details(vm_name):
    """Get detailed information about a VM"""
    vm_type = request.args.get('type', 'libvirt')
    if not is_valid_existing_vm_name(vm_name):
        return jsonify({'error': 'Invalid VM name'}), 400

    try:
        if vm_type == 'libvirt':
            # Get libvirt domain info
            result = subprocess.run(  # nosec B603 - argv list, no shell, inputs validated
                VIRSH + ['dominfo', vm_name],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True
            )

            if result.returncode == 0:
                details = {'persistent': False, 'autostart': False}

                for line in result.stdout.split('\n'):
                    if 'Persistent:' in line:
                        details['persistent'] = 'yes' in line.lower()
                    elif 'Autostart:' in line:
                        details['autostart'] = 'enable' in line.lower()

                return jsonify(details)

        return jsonify({'error': 'VM not found or unsupported type'}), 404

    except Exception as e:
        return jsonify({'error': str(e)}), 500


def find_virtio_iso():
    """First virtio-win ISO create-vm-win.sh would auto-detect, or ''."""
    return next((p for p in VIRTIO_ISO_SEARCH_PATHS if os.path.isfile(p)), '')


def get_libvirt_status():
    """Probe the host for what launch-vm.sh --virsh needs.

    `ready` gates the Libvirt option in the UI. Warnings don't block a launch
    (it runs under sudo) but explain degraded behaviour.
    """
    import shutil

    virsh = shutil.which('virsh') is not None
    daemon = False
    # Ubuntu socket-activates libvirtd/virtqemud, so an idle daemon shows inactive.
    for unit in ('libvirtd', 'libvirtd.socket', 'virtqemud', 'virtqemud.socket'):
        try:
            if subprocess.run([resolve_tool('systemctl'), 'is-active', '--quiet', unit], stdin=subprocess.DEVNULL,  # nosec B603 - argv list, no shell, inputs validated
                              capture_output=True, timeout=5).returncode == 0:
                daemon = True
                break
        except Exception:
            log.debug('libvirt daemon probe failed', exc_info=True)
            continue

    connect = False
    if virsh:
        # The read-only socket needs no polkit auth, so this can't block on a password prompt.
        try:
            connect = subprocess.run([resolve_tool('virsh'), '--readonly', '--connect', LIBVIRT_URI, 'list', '--name'],  # nosec B603 - argv list, no shell, inputs validated
                                     stdin=subprocess.DEVNULL, capture_output=True,
                                     timeout=5).returncode == 0
        except Exception:
            log.debug('libvirt connect probe failed', exc_info=True)

    status = {
        'virsh': virsh,
        'daemon': daemon,
        'connect': connect,
        'virt_manager': shutil.which('virt-manager') is not None,
        'virtio_iso': find_virtio_iso(),
        'warnings': [],
        'error': '',
    }
    if not virsh or not daemon:
        status['error'] = ('libvirt is not available on this host. Install and start it with: '
                           'sudo apt-get install libvirt-clients libvirt-daemon-system ovmf && '
                           'sudo systemctl enable --now libvirtd')
    elif not connect:
        status['warnings'].append(f'This UI user cannot reach {LIBVIRT_URI}, so libvirt VMs will '
                                  'not show in the VM list. Run: sudo usermod -aG libvirt $USER '
                                  '(then re-login and restart the UI).')
    status['ready'] = not status['error']
    return status


def _write_master_config(tree):
    """Write the master config, via sudo when a create script left it root-owned."""
    import tempfile
    try:
        tree.write(MASTER_CONFIG_XML, encoding='utf-8', xml_declaration=True)
        return
    except PermissionError:
        pass
    tf = tempfile.NamedTemporaryFile(suffix='.xml', delete=False, mode='wb')
    try:
        tree.write(tf, encoding='utf-8', xml_declaration=True)
        tf.close()
        subprocess.run([resolve_tool('sudo'), '-n', 'cp', tf.name, MASTER_CONFIG_XML], check=True,  # nosec B603 - argv list, no shell, inputs validated
                       capture_output=True, timeout=10)
    finally:
        os.unlink(tf.name)


def set_vm_launch_method(vm_name, method):
    """Persist vm_name's launch method in the UI-owned store, and best-effort in the master XML.

    The master config is usually root-owned (the create scripts run under sudo),
    so the XML write may fail; the UI store is the source of truth.
    """
    _save_launch_method(vm_name, method)
    try:
        _set_master_config_launch_method(vm_name, method)
    except Exception as e:
        print(f"Could not write <launch_method> for {vm_name} to {MASTER_CONFIG_XML}: {e}")
    return True


# vm_name -> 'qemu' | 'libvirt', written by the UI user (no sudo needed).
LAUNCH_METHODS_FILE = os.path.join(SCRIPT_DIR, '.vm-launch-methods.json')
_launch_methods_lock = threading.Lock()


def _load_launch_methods():
    try:
        with open(LAUNCH_METHODS_FILE) as f:
            data = json.load(f)
        return {k: v for k, v in data.items() if v in LAUNCH_METHODS}
    except (OSError, ValueError, AttributeError):
        return {}


def _save_launch_method(vm_name, method):
    with _launch_methods_lock:
        data = _load_launch_methods()
        if method is None:
            data.pop(vm_name, None)
        else:
            data[vm_name] = method
        tmp = LAUNCH_METHODS_FILE + '.tmp'
        with open(tmp, 'w') as f:
            json.dump(data, f, indent=2, sort_keys=True)
        os.replace(tmp, LAUNCH_METHODS_FILE)


def saved_launch_methods():
    """name -> method from the master XML, overridden by the UI store."""
    methods = {v['name']: v.get('launch_method') for v in get_master_config_vms()
               if v.get('launch_method') in LAUNCH_METHODS}
    methods.update(_load_launch_methods())
    return methods


# vm_name -> (create operation id, launch method) for VMs whose installer is running.
creating_vms = {}


def _set_master_config_launch_method(vm_name, method):
    """Write <launch_method> on vm_name's master-config entry. False if not tracked."""
    if not os.path.exists(MASTER_CONFIG_XML):
        return False
    ET.register_namespace('', '')
    tree = DefusedET.parse(MASTER_CONFIG_XML,
                    parser=DefusedET.XMLParser(target=ET.TreeBuilder(insert_comments=True)))
    for vm_el in tree.getroot().findall('.//virtual_machines/vm'):
        if (vm_el.findtext('name') or '').strip() != vm_name:
            continue
        el = vm_el.find('launch_method')
        if el is None:
            last = vm_el[-1] if len(vm_el) else None
            el = ET.SubElement(vm_el, 'launch_method')
            if last is not None:
                el.tail = last.tail
                last.tail = vm_el.text
        el.text = method
        _write_master_config(tree)
        return True
    return False


def resolve_launch_method(vm_name, vm_type, saved=None):
    """The VM's fixed launch method: saved <launch_method> (set at creation), else VM type."""
    if saved is None:
        saved = saved_launch_methods().get(vm_name)
    if saved in LAUNCH_METHODS:
        return saved
    return 'libvirt' if vm_type == 'libvirt' else 'qemu'


def locked_launch_method(vm_name, vm_type, requested=None):
    """Return (method, None), or (None, error_response) if `requested` differs from the VM's method.

    A libvirt-created image (virtio-blk, per-domain NVRAM) and a QEMU-created one
    are not interchangeable, so a VM only launches the way it was created.
    """
    method = resolve_launch_method(vm_name, vm_type)
    if requested and requested != method:
        label = 'Libvirt' if method == 'libvirt' else 'QEMU'
        return None, (jsonify({'success': False,
                               'error': f'"{vm_name}" was created for {label} and can only be '
                                        f'launched via {label}.'}), 409)
    return method, None


def prepare_launch_config(vm_name, vm_type):
    """Reserve a VF and write a single-VM temp config pointing at vm_name's real disk.

    Returns ({'vf_index', 'vf_address', 'config_path', 'disk'}, None)
    or (None, (error_message, http_status)).
    """
    import tempfile

    disk = find_vm_disk(vm_name)
    if not disk and vm_type == 'libvirt':
        # A defined domain's disk may not follow find_vm_disk()'s naming, so read it from the domain XML.
        try:
            result = subprocess.run(  # nosec B603 - argv list, no shell, inputs validated
                VIRSH + ['dumpxml', vm_name],
                capture_output=True, text=True, timeout=5)
            if result.returncode == 0:
                m = re.search(r"<source file=['\"]([^'\"]+)['\"]", result.stdout)
                if m:
                    disk = m.group(1)
        except Exception:
            log.debug('Could not read the domain disk path from virsh', exc_info=True)

    if not disk:
        return None, (f'No disk image found for "{vm_name}"', 400)

    # IDs are gap-filled by vm-config-manager.sh, so look the real one up.
    vm_id, id_err = resolve_or_register_vm_id(vm_name, disk)
    if id_err:
        return None, (id_err, 500)

    if not os.path.exists(CONFIG_XML):
        return None, (f'Config file not found: {CONFIG_XML}', 400)

    # Renumbering the VM to this index is how launch-vm.sh is steered onto the VF.
    vf_index, vf_address, vf_err = allocate_vf_index()
    if vf_err:
        return None, (vf_err, 409)

    try:
        tree = DefusedET.parse(CONFIG_XML)
        root = tree.getroot()
        vm_el = root.find(f".//vm[@id='{vm_id}']")
        if vm_el is None:
            return None, (f'VM id {vm_id} not found in config', 400)
        disk_el = vm_el.find('disk_path')
        if disk_el is None:
            disk_el = ET.SubElement(vm_el, 'disk_path')
        disk_el.text = disk

        # The QEMU process / libvirt domain is named from this tag, so it must match the UI's name.
        name_el = vm_el.find('name')
        if name_el is None:
            name_el = ET.SubElement(vm_el, 'name')
        name_el.text = vm_name

        vms_parent = root.find('.//virtual_machines')
        if vms_parent is None:
            return None, ('No <virtual_machines> section in config', 400)
        for other in list(vms_parent.findall('vm')):
            if other is not vm_el:
                vms_parent.remove(other)
        vm_el.set('id', str(vf_index))

        _prune_stale_launch_configs()
        tf = tempfile.NamedTemporaryFile(prefix=LAUNCH_CONFIG_PREFIX, suffix='.xml',
                                         delete=False, mode='wb')
        tree.write(tf, encoding='utf-8', xml_declaration=True)
        tf.close()
    except Exception as e:
        return None, (f'Failed to build launch config: {e}', 500)

    return {'vf_index': vf_index, 'vf_address': vf_address,
            'config_path': tf.name, 'disk': disk}, None


def launch_vm_by_method(vm_name, vm_type, method, virt_manager=False):
    """Launch vm_name through launch-vm.sh, directly (qemu) or as a libvirt domain.

    Returns (operation_id, vf_address, None) or (None, None, (error_message, http_status)).
    """
    if method not in LAUNCH_METHODS:
        return None, None, (f'Unknown launch method: {method}', 400)

    launch, error = prepare_launch_config(vm_name, vm_type)
    if error:
        return None, None, error

    # --virsh edits /etc/libvirt/qemu.conf and may apt-install deps, so it must run as root too.
    cmd = (['sudo', '-E', 'DISPLAY=:0'] + xauthority_env_args()
           + [LAUNCH_VM_SCRIPT, '-d', str(launch['vf_index']), '-c', launch['config_path']])
    if method == 'libvirt':
        cmd += ['--virsh']
        if virt_manager:
            cmd += ['--virt-manager']
    cmd = x_session_plan(cmd)

    label = 'libvirt' if method == 'libvirt' else 'QEMU'
    operation_id = run_command_async(
        get_next_operation_id(), cmd,
        f"Launching VM: {vm_name} via {label} "
        f"(VF {launch['vf_address']}, {os.path.basename(launch['disk'])})",
        on_success=(lambda: verify_libvirt_domain_running(vm_name)) if method == 'libvirt' else None)
    return operation_id, launch['vf_address'], None


def verify_libvirt_domain_running(vm_name, timeout=15):
    """Fail the launch operation unless the domain actually came up.

    launch-vm.sh --virsh exits 0 even when `virsh define`/`virsh start` fails.
    """
    state = ''
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        state = (run_virsh(["domstate", vm_name]) or '').strip()
        if state == 'running':
            return None
        time.sleep(1)
    raise RuntimeError(f'libvirt domain "{vm_name}" is not running '
                       f'(state: {state or "not defined"}); see the log above')


@app.route('/api/vm/start', methods=['POST'])
def start_vm():
    """Start a VM the way it was created: direct QEMU or libvirt domain.

    The method is the VM's saved <launch_method>, else libvirt for libvirt-type
    VMs and QEMU otherwise; a request for the other method is rejected.
    """
    data = request.json or {}
    vm_name = data.get('vm_name')
    vm_type = data.get('vm_type', 'libvirt')

    if not vm_name:
        return jsonify({'success': False, 'error': 'VM name required'}), 400

    blocked = sriov_not_provisioned_response()
    if blocked:
        return blocked

    method, mismatch = locked_launch_method(vm_name, vm_type, data.get('launch_method'))
    if mismatch:
        return mismatch
    if method == 'libvirt':
        libvirt = get_libvirt_status()
        if not libvirt['ready']:
            return jsonify({'success': False, 'error': libvirt['error']}), 400
    operation_id, vf_address, error = launch_vm_by_method(
        vm_name, vm_type, method, bool(data.get('virt_manager')))
    if error:
        message, status = error
        return jsonify({'success': False, 'error': message}), status
    return jsonify({'success': True, 'operation_id': operation_id,
                    'vf_device': vf_address, 'launch_method': method})


@app.route('/api/vm/start-configured', methods=['POST'])
def start_vm_configured():
    """Start a VM with the launch_method from its saved UI configuration."""
    data = request.json or {}
    vm_name = data.get('vm_name')
    config = data.get('config')

    if not vm_name:
        return jsonify({'success': False, 'error': 'VM name required'}), 400

    if not config:
        return jsonify({'success': False, 'error': 'VM configuration required'}), 400

    blocked = sriov_not_provisioned_response()
    if blocked:
        return blocked

    # The browser-cached config's launch_method may be stale; the VM's own method wins.
    method, _ = locked_launch_method(vm_name, 'disk-image')
    operation_id, vf_address, error = launch_vm_by_method(vm_name, 'disk-image', method)
    if error:
        message, status = error
        return jsonify({'success': False, 'error': message}), status

    return jsonify({
        'success': True,
        'operation_id': operation_id,
        'vf_device': vf_address
    })


@app.route('/api/vm/stop', methods=['POST'])
def stop_vm():
    """Stop a running VM"""
    data = request.json
    vm_name = data.get('vm_name')
    vm_type = data.get('vm_type', 'libvirt')
    pid = data.get('pid')

    if not vm_name:
        return jsonify({'success': False, 'error': 'VM name required'}), 400

    # Build command based on VM type
    if vm_type == 'libvirt':
        if not is_valid_existing_vm_name(vm_name):
            return jsonify({'success': False, 'error': 'Invalid VM name'}), 400
        cmd = libvirt_graceful_stop_cmd(vm_name)
        description = f"Stopping VM (libvirt): {vm_name}"
    elif vm_type == 'qemu' and pid:
        pid_num = parse_pid(pid)
        if pid_num is None:
            return jsonify({'success': False, 'error': 'Invalid PID'}), 400
        cmd = ['sudo', 'kill', '-TERM', str(pid_num)]
        description = f"Stopping VM (QEMU): {vm_name} (PID: {pid_num})"
    else:
        return jsonify({'success': False, 'error': 'Unsupported VM type or missing PID'}), 400

    # Use async operation tracking
    operation_id = run_command_async(
        get_next_operation_id(),
        cmd,
        description
    )

    return jsonify({
        'success': True,
        'operation_id': operation_id
    })


# ---------------------------------------------------------------------------
# QEMU HMP monitor
#
# libvirt VMs are driven through virsh, but QEMU VMs have no such control
# channel -- until now the only thing the UI could do to one was kill its PID
# (see stop_vm above). launch-vm.sh starts every QEMU VM with
#   -monitor telnet:localhost:<monitor_port>,server,nowait
# so pause/resume/reboot are reachable over that socket as the HMP commands
# `stop`, `cont` and `system_reset`.
# ---------------------------------------------------------------------------

MONITOR_HOST = '127.0.0.1'
MONITOR_TIMEOUT = 5

# Matches the -monitor argument launch-vm.sh builds, capturing the port.
QEMU_MONITOR_RE = re.compile(r'-monitor\s+telnet:[^:,\s]*:(\d+)')


def _strip_telnet_iac(data):
    """Drop the telnet IAC negotiation bytes QEMU's telnet chardev sends.

    Without this the connect banner and command echo come back peppered with
    0xFF control sequences, which would show up as mojibake in the operation
    log the UI streams.
    """
    out = bytearray()
    i = 0
    while i < len(data):
        if data[i] == 0xFF:
            if i + 1 < len(data) and data[i + 1] == 0xFA:   # subnegotiation
                end = data.find(b'\xff\xf0', i + 2)
                i = len(data) if end == -1 else end + 2
            else:
                i += 3                                      # IAC + verb + option
            continue
        out.append(data[i])
        i += 1
    return bytes(out)


def _read_monitor(sock, timeout):
    """Read from the monitor until QEMU re-prints its `(qemu)` prompt."""
    data = b''
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        sock.settimeout(max(0.1, deadline - time.monotonic()))
        try:
            chunk = sock.recv(4096)
        except (socket.timeout, TimeoutError):
            break
        if not chunk:
            break
        data += chunk
        if _strip_telnet_iac(data).rstrip().endswith(b'(qemu)'):
            break
    return _strip_telnet_iac(data).decode('utf-8', 'replace')


def qemu_monitor_command(monitor_port, hmp_command, timeout=MONITOR_TIMEOUT):
    """Send one HMP command to a QEMU monitor. Returns (ok, output_text).

    HMP has no exit codes, so "ok" means the socket accepted the command and
    QEMU didn't answer with an error line. The connection is closed rather
    than sent `quit` -- `quit` would terminate the VM.
    """
    try:
        with socket.create_connection((MONITOR_HOST, int(monitor_port)), timeout=timeout) as sock:
            _read_monitor(sock, timeout)          # drain the connect banner
            sock.sendall((hmp_command + '\n').encode())
            reply = _read_monitor(sock, timeout)
    except (OSError, ValueError) as e:
        return False, f"Could not reach the QEMU monitor on port {monitor_port}: {e}"

    for line in reply.splitlines():
        stripped = line.strip()
        if stripped.startswith('Error') or 'unknown command' in stripped:
            return False, reply
    return True, reply


def _qemu_monitor_port_from_ps(vm_name):
    """Find vm_name's monitor port on the live qemu-system-x86_64 command line."""
    try:
        ps_stdout = qemu_ps_output()
    except Exception as e:
        print(f"Error scanning QEMU processes for monitor port: {e}")
        return None

    for line in ps_stdout.split('\n'):
        if 'qemu-system-x86_64' not in line:
            continue
        name_match = re.search(r'-name\s+(\S+)', line)
        if not name_match or name_match.group(1) != vm_name:
            continue
        port_match = QEMU_MONITOR_RE.search(line)
        if port_match:
            return port_match.group(1)
    return None


def resolve_qemu_monitor_port(vm_name):
    """Resolve vm_name's HMP port, or return (None, message) for the UI.

    The running process wins over the master config: the config is what the VM
    *should* have been launched with, the command line is what it actually got.
    """
    port = _qemu_monitor_port_from_ps(vm_name)
    if port:
        return port, None

    for vm in get_master_config_vms():
        if vm.get('name') == vm_name and vm.get('monitor_port'):
            return vm['monitor_port'], None

    return None, (f"No QEMU monitor found for '{vm_name}'. The VM must be running and "
                  f"launched with a monitor port set in its VM configuration.")


def get_qemu_run_state(monitor_port):
    """Map QEMU's `info status` onto the UI's status vocabulary.

    Falls back to 'running' whenever the monitor can't be reached -- the
    process is alive either way, so that matches the previous behaviour.
    """
    ok, output = qemu_monitor_command(monitor_port, 'info status', timeout=1.5)
    if ok and 'vm status: paused' in output.lower():
        return 'paused'
    return 'running'


def run_monitor_command_async(operation_id, monitor_port, hmp_command, description):
    """Run an HMP command in the background, tracked like run_command_async.

    Mirrors run_command_async's `operations` bookkeeping so the UI's
    monitorOperation()/stream endpoints work the same for QEMU and libvirt.
    """
    operations[operation_id] = {
        'status': 'running',
        'description': description,
        'output': [],
        'start_time': datetime.now().isoformat(),
        'command': f"(qemu monitor :{monitor_port}) {hmp_command}"
    }

    def execute():
        try:
            ok, output = qemu_monitor_command(monitor_port, hmp_command)
            for line in output.splitlines():
                if line.strip():
                    operations[operation_id]['output'].append(line.rstrip())
            operations[operation_id]['status'] = 'completed' if ok else 'failed'
            operations[operation_id]['return_code'] = 0 if ok else 1
        except Exception as e:
            operations[operation_id]['status'] = 'error'
            operations[operation_id]['output'].append(f"Error: {str(e)}")
        operations[operation_id]['end_time'] = datetime.now().isoformat()

    thread = threading.Thread(target=execute)
    thread.daemon = True
    thread.start()

    return operation_id


def libvirt_graceful_stop_cmd(vm_name, wait_s=30):
    """Plan for run_command_async: guest-agent/ACPI shutdown, then force off if the guest ignores it.

    A bare `virsh shutdown` only sends an ACPI power-button press, which an
    Ubuntu desktop guest typically answers with an on-screen dialog instead of
    powering off, while virsh still exits 0.
    """
    v = ['sudo'] + VIRSH

    def plan(emit, env):
        emit('Requesting graceful shutdown (guest agent, then ACPI)...')
        if stream_command(v + ['shutdown', '--mode', 'agent,acpi', vm_name], emit, env) != 0:
            emit('Shutdown request failed')
        for _ in range(wait_s):
            _, state = run_quiet(v + ['domstate', vm_name], env)
            if state.rstrip('\n') == 'shut off':
                emit('VM is shut off')
                return 0
            time.sleep(1)
        emit(f'Guest did not shut down within {wait_s}s; forcing power off')
        return stream_command(v + ['destroy', vm_name], emit, env)

    return plan


def libvirt_reboot_cmd(vm_name):
    """Plan for run_command_async: guest-agent reboot, hard reset if the agent isn't reachable.

    The ACPI fallback inside `virsh reboot` is a power-button press that the
    guest may ignore, so an unreachable agent is treated as a failed graceful reboot.
    """
    v = ['sudo'] + VIRSH

    def plan(emit, env):
        emit('Requesting reboot via guest agent...')
        if stream_command(v + ['reboot', '--mode', 'agent', vm_name], emit, env) == 0:
            emit('Reboot requested')
            return 0
        emit('Guest agent unavailable; performing hard reset')
        return stream_command(v + ['reset', vm_name], emit, env)

    return plan


def dispatch_vm_control(action, virsh_command, hmp_command):
    """Shared body for the pause/resume/reboot routes.

    Each dispatches to virsh for libvirt VMs and to the HMP monitor for QEMU
    VMs, the same split stop_vm uses, and returns a Flask response tuple.
    """
    data = request.json
    vm_name = data.get('vm_name')
    vm_type = data.get('vm_type', 'libvirt')

    if not vm_name:
        return jsonify({'success': False, 'error': 'VM name required'}), 400

    if vm_type == 'libvirt':
        if not is_valid_existing_vm_name(vm_name):
            return jsonify({'success': False, 'error': 'Invalid VM name'}), 400
        operation_id = run_command_async(
            get_next_operation_id(),
            (libvirt_reboot_cmd(vm_name) if virsh_command == 'reboot'
             else ['sudo'] + VIRSH + [virsh_command, vm_name]),
            f"{action} VM (libvirt): {vm_name}"
        )
    elif vm_type == 'qemu':
        monitor_port, error = resolve_qemu_monitor_port(vm_name)
        if error:
            return jsonify({'success': False, 'error': error}), 400
        operation_id = run_monitor_command_async(
            get_next_operation_id(),
            monitor_port,
            hmp_command,
            f"{action} VM (QEMU): {vm_name} (monitor :{monitor_port})"
        )
    else:
        return jsonify({'success': False, 'error': f'Unsupported VM type: {vm_type}'}), 400

    return jsonify({'success': True, 'operation_id': operation_id})


@app.route('/api/vm/reboot', methods=['POST'])
def reboot_vm():
    """Reboot a running VM (libvirt or QEMU)"""
    return dispatch_vm_control('Rebooting', 'reboot', 'system_reset')


@app.route('/api/vm/pause', methods=['POST'])
def pause_vm():
    """Pause (suspend CPUs of) a running VM (libvirt or QEMU)"""
    return dispatch_vm_control('Pausing', 'suspend', 'stop')


@app.route('/api/vm/resume', methods=['POST'])
def resume_vm():
    """Resume a paused VM (libvirt or QEMU)"""
    return dispatch_vm_control('Resuming', 'resume', 'cont')


@app.route('/api/vm/hibernate', methods=['POST'])
def hibernate_vm():
    """Hibernate (guest S4) a libvirt VM through qemu-guest-agent.

    QEMU-direct VMs are not supported: their guest-agent socket isn't driven by
    the UI, so there is nothing that would actually hibernate the guest.
    """
    data = request.json or {}
    if data.get('vm_type') != 'libvirt':
        return jsonify({'success': False,
                        'error': 'Hibernate is only available for libvirt VMs.'}), 400
    return run_libvirt_action('hibernate', data.get('vm_name'))


# action -> (log verb, virsh argv template). {name} is replaced by the validated VM name.
LIBVIRT_ACTIONS = {
    'hibernate': ('Hibernating', ['dompmsuspend', '{name}', 'disk']),
    'wakeup':    ('Waking up', ['dompmwakeup', '{name}']),
    'reset':     ('Hard resetting', ['reset', '{name}']),
}


def run_libvirt_action(action, vm_name):
    if not vm_name:
        return jsonify({'success': False, 'error': 'VM name required'}), 400
    if action not in LIBVIRT_ACTIONS:
        return jsonify({'success': False, 'error': f'Unknown libvirt action: {action}'}), 400

    if not is_valid_existing_vm_name(vm_name):
        return jsonify({'success': False, 'error': 'Invalid VM name'}), 400

    verb, template = LIBVIRT_ACTIONS[action]
    cmd = ['sudo'] + VIRSH + [part.format(name=vm_name) for part in template]
    description = f"{verb} VM (libvirt): {vm_name}"
    operation_id = run_command_async(get_next_operation_id(), cmd, description)
    return jsonify({'success': True, 'operation_id': operation_id})


@app.route('/api/vm/libvirt/<action>', methods=['POST'])
def libvirt_vm_action(action):
    """libvirt-only VM controls: hibernate/wakeup/reset."""
    data = request.json or {}
    if data.get('vm_type') != 'libvirt':
        return jsonify({'success': False, 'error': 'This action is only available for libvirt VMs.'}), 400
    return run_libvirt_action(action, data.get('vm_name'))


@app.route('/api/vm/config/<vm_name>')
def get_vm_config(vm_name):
    if not is_valid_existing_vm_name(vm_name):
        return jsonify({'error': 'Invalid VM name'}), 400
    try:
        # Get domain XML
        result = subprocess.run(  # nosec B603 - argv list, no shell, inputs validated
            VIRSH + ['dumpxml', vm_name],
            capture_output=True,
            text=True
        )

        if result.returncode != 0:
            return jsonify({'error': 'Failed to get VM configuration'}), 404

        root = DefusedET.fromstring(result.stdout)

        # Parse basic configuration
        config = {}

        # Memory (in KB, convert to MB)
        memory_elem = root.find('memory')
        if memory_elem is not None:
            config['memory'] = int(int(memory_elem.text) / 1024)

        # vCPUs
        vcpu_elem = root.find('vcpu')
        if vcpu_elem is not None:
            config['vcpus'] = int(vcpu_elem.text)

        # Disk path
        disk_elem = root.find(".//disk[@type='file']/source")
        if disk_elem is not None:
            config['disk_path'] = disk_elem.get('file', '')

        # VF device (try to extract from hostdev if present)
        hostdev_elem = root.find(".//hostdev[@type='pci']")
        if hostdev_elem is not None:
            address_elem = hostdev_elem.find('source/address')
            if address_elem is not None:
                # Extract device number from PCI address if possible
                config['vf_device'] = address_elem.get('device', '0x00').replace('0x', '')

        # Display type
        graphics_elem = root.find('.//graphics')
        if graphics_elem is not None:
            config['display_type'] = graphics_elem.get('type', 'sriov')
        else:
            config['display_type'] = 'sriov'

        return jsonify(config)

    except Exception as e:
        return jsonify({'error': str(e)}), 500


@app.route('/api/vm/xml/<vm_name>')
def get_vm_xml(vm_name):
    """Get VM domain XML"""
    if not is_valid_existing_vm_name(vm_name):
        return jsonify({'error': 'Invalid VM name'}), 400
    try:
        result = subprocess.run(  # nosec B603 - argv list, no shell, inputs validated
            VIRSH + ['dumpxml', vm_name],
            capture_output=True,
            text=True
        )

        if result.returncode != 0:
            return jsonify({'error': 'Failed to get domain XML'}), 404

        return jsonify({'xml': result.stdout})

    except Exception as e:
        return jsonify({'error': str(e)}), 500


@app.route('/api/vm/config', methods=['POST'])
def update_vm_config():
    """Update VM configuration (basic parameters)"""
    data = request.json
    vm_name = data.get('vm_name')

    if not vm_name:
        return jsonify({'success': False, 'error': 'VM name required'}), 400
    if not is_valid_existing_vm_name(vm_name):
        return jsonify({'success': False, 'error': 'Invalid VM name'}), 400

    try:
        # Get current XML
        result = subprocess.run(  # nosec B603 - argv list, no shell, inputs validated
            VIRSH + ['dumpxml', vm_name],
            capture_output=True,
            text=True
        )

        if result.returncode != 0:
            return jsonify({'success': False, 'error': 'Failed to get VM configuration'}), 404

        root = DefusedET.fromstring(result.stdout)

        # Update memory (convert MB to KB)
        if data.get('memory'):
            memory_mb = int(data['memory'])
            memory_kb = memory_mb * 1024
            memory_elem = root.find('memory')
            if memory_elem is not None:
                memory_elem.text = str(memory_kb)
            current_memory_elem = root.find('currentMemory')
            if current_memory_elem is not None:
                current_memory_elem.text = str(memory_kb)

        # Update vCPUs
        if data.get('vcpus'):
            vcpu_elem = root.find('vcpu')
            if vcpu_elem is not None:
                vcpu_elem.text = str(int(data['vcpus']))

        # Update disk path
        if data.get('disk_path'):
            disk_elem = root.find(".//disk[@type='file']/source")
            if disk_elem is not None:
                disk_elem.set('file', data['disk_path'])

        # Convert back to XML string
        updated_xml = ET.tostring(root, encoding='unicode')

        # Write to temp file
        import tempfile
        with tempfile.NamedTemporaryFile(mode='w', suffix='.xml', delete=False) as f:
            f.write(updated_xml)
            temp_xml_path = f.name

        # Redefining in place keeps NVRAM; `undefine` refuses UEFI domains without --nvram.
        result = subprocess.run(VIRSH + ['define', temp_xml_path], capture_output=True, text=True)  # nosec B603 - argv list, no shell, inputs validated
        if result.returncode == 0:
            try:
                os.unlink(temp_xml_path)
            except OSError:
                pass

        if result.returncode == 0:
            return jsonify({'success': True})
        else:
            return jsonify({'success': False, 'error': result.stderr}), 500

    except Exception as e:
        return jsonify({'success': False, 'error': str(e)}), 500


DOMAIN_XML_MAX_BYTES = 256 * 1024
QEMU_NS = '{http://libvirt.org/schemas/domain/qemu/1.0}'
# Host paths that a domain defined through the UI may reference.
DOMAIN_FILE_ROOTS = ('/data/vm-images', '/home/user')
DOMAIN_FIRMWARE_ROOTS = ('/usr/share/OVMF', '/usr/share/qemu', '/usr/share/edk2',
                         '/var/lib/libvirt/qemu/nvram') + DOMAIN_FILE_ROOTS
DOMAIN_CHANNEL_ROOTS = ('/tmp', '/var/lib/libvirt/qemu')  # nosec B108 - allow-list prefix of the guest-agent socket, nothing is created here
DOMAIN_EMULATORS = ('/usr/bin/qemu-system-x86_64', '/usr/bin/qemu-kvm', '/usr/libexec/qemu-kvm')
DOMAIN_SAFE_CHAR_TYPES = ('pty', 'spicevmc', 'spiceport', 'null', 'vc', 'unix')
QEMU_ARG_RULES = {
    '-device': re.compile(r'e1000,[A-Za-z0-9_=,.:-]+'),
    '-netdev': re.compile(r'user,[A-Za-z0-9_=,.:-]+'),
    '-cpu': re.compile(r'[A-Za-z0-9_=,.:-]+'),
    '-display': re.compile(r'(gtk|sdl|spice-app|egl-headless|none)(,[A-Za-z0-9_=.:+-]+)*'),
}


def path_under(path, roots):
    """True when path (absolute, symlinks resolved) is inside one of roots."""
    if not isinstance(path, str) or not path.startswith('/') or '\x00' in path:
        return False
    real = os.path.realpath(path)
    for root in roots:
        real_root = os.path.realpath(root)
        if real == real_root or real.startswith(real_root + os.sep):
            return True
    return False


def pci_address_is_intel(addr):
    """Intel VF check from sysfs; a device that is not present yet cannot be judged and is allowed."""
    try:
        domain, bus, slot, func = (int(addr.get(k, ''), 16) for k in ('domain', 'bus', 'slot', 'function'))
    except ValueError:
        return False
    vendor = f'/sys/bus/pci/devices/{domain:04x}:{bus:02x}:{slot:02x}.{func:x}/vendor'
    try:
        with open(vendor, encoding='ascii') as handle:
            return handle.read().strip().lower() == '0x8086'
    except OSError:
        return True


def validate_domain_xml(xml):
    """Return None when the domain XML only uses what the UI itself generates, else a reason.

    Conservative allow-list: anything that could reach host files, host devices
    or arbitrary QEMU options is refused.
    """
    if not isinstance(xml, str) or not xml.strip():
        return 'XML content required'
    if len(xml.encode('utf-8')) > DOMAIN_XML_MAX_BYTES:
        return f'XML is larger than {DOMAIN_XML_MAX_BYTES // 1024} KiB'
    try:
        root = DefusedET.fromstring(xml)
    except Exception as e:  # defusedxml raises its own exception types for entity attacks
        return f'XML parse error: {e}'
    if root.tag != 'domain':
        return 'Root element must be <domain>'
    if root.get('type') not in ('kvm', 'qemu'):
        return "Domain type must be 'kvm' or 'qemu'"
    name = root.findtext('name')
    if not is_valid_existing_vm_name(name):
        return 'Invalid VM name in <name>'

    def local(el):
        return el.tag.split('}')[-1] if isinstance(el.tag, str) else ''

    # <metadata> carries tool-specific namespaces (for example libosinfo) and no behaviour.
    in_metadata = {id(d) for m in root.findall('metadata') for d in m.iter()}

    for el in root.iter():
        if not isinstance(el.tag, str) or id(el) in in_metadata:
            continue
        tag = el.tag
        if el.tag.startswith('{') and not tag.startswith(QEMU_NS):
            return f'Unsupported XML namespace in <{local(el)}>'
        if tag == 'filesystem':
            return '<filesystem> passthrough is not allowed'
        if tag in ('kernel', 'initrd', 'dtb', 'shim', 'script'):
            return f'<{tag}> is not allowed'
        if tag == 'emulator' and (el.text or '').strip() not in DOMAIN_EMULATORS:
            return '<emulator> must be the system QEMU binary'
        if tag in ('loader', 'nvram'):
            if not path_under((el.text or '').strip(), DOMAIN_FIRMWARE_ROOTS):
                return f'<{tag}> path is outside the allowed firmware directories'
            template = el.get('template')
            if template and not path_under(template, DOMAIN_FIRMWARE_ROOTS):
                return '<nvram> template is outside the allowed firmware directories'
        elif tag == 'disk':
            if el.get('type', 'file') != 'file':
                return "<disk> type must be 'file'"
            for sub in el.iter():
                if sub.tag == 'backingStore' and sub.get('type', 'file') not in ('file', None):
                    return "<backingStore> type must be 'file'"
                if sub.tag == 'source':
                    if any(sub.get(a) is not None for a in ('dev', 'dir', 'protocol', 'pool', 'volume')):
                        return '<disk> source must be a plain file'
                    if sub.get('file') is not None and not path_under(sub.get('file'), DOMAIN_FILE_ROOTS):
                        return '<disk> source file is outside /data/vm-images and /home/user'
        elif tag == 'hostdev':
            kind = el.get('type')
            if el.get('mode', 'subsystem') != 'subsystem' or kind not in ('pci', 'usb'):
                return '<hostdev> must be a PCI or USB subsystem device'
            addr = el.find('source/address')
            if addr is None:
                return '<hostdev> needs a <source><address>'
            if kind == 'pci' and not pci_address_is_intel(addr.attrib):
                return '<hostdev> PCI device is not an Intel device'
        elif tag in ('serial', 'console', 'parallel', 'channel', 'smartcard', 'redirdev'):
            ctype = el.get('type')
            if tag == 'smartcard' or ctype not in DOMAIN_SAFE_CHAR_TYPES:
                return f'<{tag}> type {ctype!r} is not allowed'
            src = el.find('source')
            if ctype == 'unix' and (src is None or not path_under(src.get('path'), DOMAIN_CHANNEL_ROOTS)):
                return f'<{tag}> socket path is not allowed'
        elif tag == 'tpm':
            backend = el.find('backend')
            if backend is not None and backend.get('type') not in (None, 'emulator'):
                return '<tpm> passthrough is not allowed'
        elif tag == 'rng':
            backend = el.find('backend')
            if backend is not None and (backend.text or '').strip() not in ('', '/dev/urandom', '/dev/random', '/dev/hwrng'):
                return '<rng> backend is not allowed'
        elif tag == 'audio' and el.get('type') == 'file':
            return '<audio> type file is not allowed'
        elif tag.startswith(QEMU_NS):
            kind = tag[len(QEMU_NS):]
            if kind not in ('commandline', 'arg', 'env', 'override', 'device', 'frontend', 'property'):
                return f'<qemu:{kind}> is not allowed'
            if kind == 'env' and el.get('name') not in ('DISPLAY', 'XAUTHORITY'):
                return '<qemu:env> may only set DISPLAY or XAUTHORITY'

    # qemu:arg values come in flag/value pairs from a short list the UI emits.
    for cmdline in root.findall(f'{QEMU_NS}commandline'):
        args = [a.get('value', '') for a in cmdline.findall(f'{QEMU_NS}arg')]
        if len(args) % 2:
            return '<qemu:commandline> needs flag/value pairs'
        for flag, value in zip(args[0::2], args[1::2]):
            rule = QEMU_ARG_RULES.get(flag)
            if rule is None or not rule.fullmatch(value):
                return f'<qemu:commandline> argument {flag} is not allowed'
    return None


@app.route('/api/vm/xml', methods=['POST'])
def update_vm_xml():
    """Update VM domain XML directly"""
    if request.content_length and request.content_length > 2 * DOMAIN_XML_MAX_BYTES:
        return jsonify({'success': False, 'error': 'Request body too large'}), 413
    data = request.json
    vm_name = data.get('vm_name')
    xml = data.get('xml')

    if not vm_name or not xml:
        return jsonify({'success': False, 'error': 'VM name and XML required'}), 400

    problem = validate_domain_xml(xml)
    if problem:
        return jsonify({'success': False, 'error': problem}), 400
    # `virsh define` picks the domain from the XML, so it must be the one the editor opened.
    try:
        root = DefusedET.fromstring(xml)
    except Exception as e:
        return jsonify({'success': False, 'error': f'Invalid XML: {e}'}), 400
    xml_name = (root.findtext('name') or '').strip()
    xml_uuid = (root.findtext('uuid') or '').strip().lower()
    if root.tag != 'domain' or xml_name != vm_name:
        return jsonify({'success': False,
                        'error': f'The XML defines domain "{xml_name}", not "{vm_name}"; '
                                 'renaming or replacing another domain is not allowed here.'}), 400
    current_uuid = (run_virsh(['domuuid', vm_name]) or '').strip().lower()
    if not current_uuid:
        return jsonify({'success': False, 'error': f'Domain "{vm_name}" is not defined'}), 404
    if xml_uuid and xml_uuid != current_uuid:
        return jsonify({'success': False,
                        'error': f'The XML UUID {xml_uuid} does not match domain "{vm_name}" ({current_uuid}).'}), 400

    try:
        # Write XML to temp file
        import tempfile
        with tempfile.NamedTemporaryFile(mode='w', suffix='.xml', delete=False) as f:
            f.write(xml)
            temp_xml_path = f.name

        # Redefining in place keeps NVRAM; `undefine` refuses UEFI domains without --nvram.
        result = subprocess.run(VIRSH + ['define', temp_xml_path], capture_output=True, text=True)  # nosec B603 - argv list, no shell, inputs validated
        if result.returncode == 0:
            try:
                os.unlink(temp_xml_path)
            except OSError:
                pass

        if result.returncode == 0:
            return jsonify({'success': True})
        else:
            return jsonify({'success': False, 'error': result.stderr}), 500

    except Exception as e:
        return jsonify({'success': False, 'error': str(e)}), 500


@app.route('/api/vm/xml/validate', methods=['POST'])
def validate_xml():
    """Validate domain XML"""
    data = request.json
    xml = data.get('xml')

    if not xml:
        return jsonify({'valid': False, 'error': 'XML content required'}), 400

    try:
        # Try to parse the XML
        DefusedET.fromstring(xml)

        # Additional validation: check for required elements
        root = DefusedET.fromstring(xml)
        if root.tag != 'domain':
            return jsonify({'valid': False, 'error': 'Root element must be <domain>'}), 400

        # Check for name element
        if root.find('name') is None:
            return jsonify({'valid': False, 'error': 'Missing required <name> element'}), 400

        return jsonify({'valid': True})

    except ET.ParseError as e:
        return jsonify({'valid': False, 'error': f'XML parse error: {str(e)}'}), 400
    except Exception as e:
        return jsonify({'valid': False, 'error': str(e)}), 400


@app.route('/api/vm/clone', methods=['POST'])
def clone_vm():
    """Cloning is temporarily disabled.

    Greyed out in the UI; also rejected here so nothing can reach
    clone-vm.sh in the meantime. Re-enable by restoring the
    run_command_async call on CLONE_VM_SCRIPT below.
    """
    return jsonify({
        'success': False,
        'error': 'Cloning is temporarily disabled.'
    }), 503


################################################################################
# VM Config Manager (scripts/vm-config-manager.sh) — manages entries in the
# master VM config XML: create, delete, and parameter changes.
################################################################################

@app.route('/api/config-manager/vms')
def config_manager_list_vms():
    """List all VM entries currently in the master config XML."""
    return jsonify({
        'config_file': MASTER_CONFIG_XML,
        'exists': os.path.exists(MASTER_CONFIG_XML),
        'vms': get_master_config_vms(),
    })


@app.route('/api/config-manager/init', methods=['POST'])
def config_manager_init():
    """Build (or rebuild) the master config from template + host discovery."""
    data = request.json or {}
    force = bool(data.get('force'))

    args = ['init-config'] + (['--force'] if force else [])
    rc, out, err = run_config_manager(args, timeout=60)
    if rc != 0:
        return jsonify({'success': False, 'error': err or out or 'Failed to initialize config'}), 500

    return jsonify({'success': True, 'message': out or 'Config initialized', 'vms': get_master_config_vms()})


@app.route('/api/config-manager/next-ids')
def config_manager_next_ids():
    """Return the next available VM ID, SSH port, monitor port, and a matching MAC."""
    rc1, vm_id, err1 = run_config_manager(['next-vm-id'])
    rc2, ssh_port, err2 = run_config_manager(['next-ssh-port'])
    rc3, monitor_port, err3 = run_config_manager(['next-monitor-port'])
    if rc1 != 0 or rc2 != 0 or rc3 != 0:
        return jsonify({'success': False, 'error': err1 or err2 or err3 or 'Failed to compute next values'}), 500

    mac_address = ''
    rc4, mac_out, _err4 = run_config_manager(['generate-mac', vm_id])
    if rc4 == 0:
        mac_address = mac_out

    return jsonify({
        'success': True,
        'vm_id': vm_id,
        'ssh_port': ssh_port,
        'monitor_port': monitor_port,
        'mac_address': mac_address,
    })


@app.route('/api/config-manager/generate-mac', methods=['POST'])
def config_manager_generate_mac():
    """Generate a MAC address tied to a specific VM ID."""
    data = request.json or {}
    vm_id = str(data.get('vm_id') or '').strip()
    if not vm_id.isdigit():
        return jsonify({'success': False, 'error': 'A valid numeric VM ID is required'}), 400

    rc, out, err = run_config_manager(['generate-mac', vm_id])
    if rc != 0:
        return jsonify({'success': False, 'error': err or 'Failed to generate MAC address'}), 500

    return jsonify({'success': True, 'mac_address': out})


@app.route('/api/config-manager/add', methods=['POST'])
def config_manager_add_vm():
    """Add a new VM entry to the master config XML (create)."""
    data = request.json or {}

    vm_name = str(data.get('vm_name') or '').strip()
    os_type = str(data.get('os_type') or '').strip()
    disk_path = str(data.get('disk_path') or '').strip()
    description = str(data.get('description') or '').strip()

    if not vm_name or not os_type or not disk_path:
        return jsonify({'success': False, 'error': 'VM name, OS type, and disk path are required'}), 400
    if os_type not in ('ubuntu', 'windows'):
        return jsonify({'success': False, 'error': 'OS type must be "ubuntu" or "windows"'}), 400

    vm_id = str(data.get('vm_id') or '').strip()
    memory = str(data.get('memory') or '8192').strip()
    cpu_cores = str(data.get('cpu_cores') or '4').strip()
    cpu_threads = str(data.get('cpu_threads') or '2').strip()
    ssh_port = str(data.get('ssh_port') or '').strip()
    monitor_port = str(data.get('monitor_port') or '').strip()
    mac_address = str(data.get('mac_address') or '').strip()

    for label, value in (('VM ID', vm_id), ('memory', memory), ('CPU cores', cpu_cores),
                         ('CPU threads', cpu_threads)):
        if value and not value.isdigit():
            return jsonify({'success': False, 'error': f'{label} must be a whole number'}), 400
    for label, value in (('SSH port', ssh_port), ('monitor port', monitor_port)):
        if value and not value.isdigit():
            return jsonify({'success': False, 'error': f'{label} must be a whole number'}), 400
    if mac_address and not re.match(r'^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$', mac_address):
        return jsonify({'success': False, 'error': 'MAC address must look like EE:DD:BB:42:AA:05'}), 400

    if not vm_id:
        rc, vm_id, err = run_config_manager(['next-vm-id'])
        if rc != 0:
            return jsonify({'success': False, 'error': err or 'Failed to allocate a VM ID'}), 500
    if not ssh_port:
        rc, ssh_port, err = run_config_manager(['next-ssh-port'])
        if rc != 0:
            return jsonify({'success': False, 'error': err or 'Failed to allocate an SSH port'}), 500
    if not monitor_port:
        rc, monitor_port, err = run_config_manager(['next-monitor-port'])
        if rc != 0:
            return jsonify({'success': False, 'error': err or 'Failed to allocate a monitor port'}), 500
    if not mac_address:
        rc, mac_address, err = run_config_manager(['generate-mac', vm_id])
        if rc != 0:
            return jsonify({'success': False, 'error': err or 'Failed to generate a MAC address'}), 500

    args = ['add-vm', vm_id, vm_name, os_type, memory, cpu_cores, cpu_threads,
            mac_address, disk_path, ssh_port, monitor_port]
    if description:
        args.append(description)

    rc, out, err = run_config_manager(args)
    if rc != 0:
        return jsonify({'success': False, 'error': err or out or 'Failed to add VM to config'}), 400

    return jsonify({
        'success': True,
        'message': out or f'VM added to config: {vm_name} (ID: {vm_id})',
        'vm_id': vm_id, 'ssh_port': ssh_port, 'monitor_port': monitor_port, 'mac_address': mac_address,
    })


@app.route('/api/config-manager/update', methods=['POST'])
def config_manager_update_vm():
    """Update one or more fields of an existing VM entry (parameter changes).

    Upserts: if the VM isn't tracked in the config yet (e.g. it was started
    outside the create scripts before discovery ran), create its entry instead
    of failing, so Configure-tab edits always land in the XML.
    """
    data = request.json or {}
    vm_name = str(data.get('vm_name') or '').strip()
    updates = data.get('updates') or {}

    if not vm_name:
        return jsonify({'success': False, 'error': 'VM name required'}), 400
    if not isinstance(updates, dict) or not updates:
        return jsonify({'success': False, 'error': 'No fields to update'}), 400

    pairs = []
    clean = {}
    for field, value in updates.items():
        if field not in CONFIG_MANAGER_FIELDS:
            return jsonify({'success': False, 'error': f'Unknown field: {field}'}), 400
        value = str(value).strip() if value is not None else ''
        if not value and field not in CLEARABLE_CONFIG_FIELDS:
            # Every other field is required -- a VM can't have no MAC, no ports
            # or no memory -- so an empty one means "unchanged", not "erase".
            continue
        if field in ('memory', 'cpu_cores', 'cpu_threads', 'ssh_port', 'monitor_port') and not value.isdigit():
            return jsonify({'success': False, 'error': f'{field} must be a whole number'}), 400
        if field == 'mac_address' and not re.match(r'^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$', value):
            return jsonify({'success': False, 'error': 'MAC address must look like EE:DD:BB:42:AA:05'}), 400
        clean[field] = value
        pairs.append(f"{field}={value}")

    if not pairs:
        return jsonify({'success': False, 'error': 'No non-empty fields to update'}), 400

    tracked = any(v.get('name') == vm_name for v in get_master_config_vms())
    if not tracked:
        disk_path = clean.get('disk_path') or find_vm_disk(vm_name)
        if not disk_path:
            return jsonify({'success': False,
                            'error': f'"{vm_name}" is not in the config and no disk image could be '
                                     'found for it, so a new entry cannot be created'}), 404

        rc, vm_id, err = run_config_manager(['next-vm-id'])
        if rc != 0:
            return jsonify({'success': False, 'error': err or 'Failed to allocate a VM ID'}), 500
        rc, ssh_port, err = run_config_manager(['next-ssh-port'])
        if rc != 0:
            return jsonify({'success': False, 'error': err or 'Failed to allocate an SSH port'}), 500
        rc, monitor_port, err = run_config_manager(['next-monitor-port'])
        if rc != 0:
            return jsonify({'success': False, 'error': err or 'Failed to allocate a monitor port'}), 500
        mac_address = clean.get('mac_address')
        if not mac_address:
            rc, mac_address, err = run_config_manager(['generate-mac', vm_id])
            if rc != 0:
                return jsonify({'success': False, 'error': err or 'Failed to generate a MAC address'}), 500

        add_args = ['add-vm', vm_id, vm_name,
                    clean.get('os_type', 'ubuntu'),
                    clean.get('memory', '8192'),
                    clean.get('cpu_cores', '4'),
                    clean.get('cpu_threads', '2'),
                    mac_address, disk_path, ssh_port, monitor_port,
                    clean.get('description', 'Virtual Machine')]
        rc, out, err = run_config_manager(add_args)
        if rc != 0:
            return jsonify({'success': False, 'error': err or out or 'Failed to add VM to config'}), 400
        return jsonify({'success': True, 'message': out or f'VM added to config: {vm_name} (ID: {vm_id})',
                        'created': True})

    rc, out, err = run_config_manager(['update-vm', vm_name] + pairs)
    if rc != 0:
        return jsonify({'success': False, 'error': err or out or 'Failed to update VM'}), 400

    return jsonify({'success': True, 'message': out or f'VM updated: {vm_name}'})


@app.route('/api/config-manager/remove', methods=['POST'])
def config_manager_remove_vm():
    """Remove a VM entry from the master config XML (delete)."""
    data = request.json or {}
    vm_name = str(data.get('vm_name') or '').strip()
    if not vm_name:
        return jsonify({'success': False, 'error': 'VM name required'}), 400

    rc, out, err = run_config_manager(['remove-vm', vm_name])
    if rc != 0:
        return jsonify({'success': False, 'error': err or out or 'Failed to remove VM'}), 400

    return jsonify({'success': True, 'message': out or f'VM removed from config: {vm_name}'})


def delete_vm_plan(vm_name, vm_type, vm_status, domain_xml):
    """Plan for run_command_async that removes a VM's domain, processes, disks and config entry.

    vm_name must already be validated. Steps that used to be `|| true` in the
    old shell script ignore failures; `sudo rm` of the domain XML still aborts the run on failure.
    """
    disk_roots = ['/data/vm-images', '/home/user']
    nvram_root = '/var/lib/libvirt/qemu/nvram'
    # Exact file names this UI and its create scripts produce for the VM.
    disk_names = (f'{vm_name}.img', f'{vm_name}.qcow2', f'{vm_name}_OVMF.fd',
                  f'{vm_name}_OVMF_CODE_4M.fd', f'{vm_name}_OVMF_VARS_4M.fd')
    nvram_names = (f'{vm_name}_VARS.fd',)

    def vm_files():
        """Regular files with exactly these names that really live under their root."""
        wanted = [(root, disk_names) for root in disk_roots] + [(nvram_root, nvram_names)]
        found = []
        for root, names in wanted:
            real_root = os.path.realpath(root)
            for path in find_files([root], lambda n, names=names: n in names):
                real = os.path.realpath(path)
                if real.startswith(real_root + os.sep) and os.path.isfile(real) and real not in found:
                    found.append(real)
        return found

    def plan(emit, env):
        if vm_type == 'libvirt':
            if 'running' in vm_status.lower():
                emit(f'Stopping VM {vm_name}...')
                stream_command(VIRSH + ['destroy', vm_name], emit, env, stderr_to_output=False)
                time.sleep(1)  # Give it a moment to shut down

            # Undefine domain with all associated storage (NVRAM, snapshots, etc.)
            emit(f'Undefining libvirt domain {vm_name}...')
            if stream_command(VIRSH + ['undefine', vm_name, '--nvram', '--snapshots-metadata'],
                              emit, env, stderr_to_output=False) != 0:
                stream_command(VIRSH + ['undefine', vm_name], emit, env, stderr_to_output=False)

            info_rc, _ = run_quiet(VIRSH + ['dominfo', vm_name], env)
            emit('WARNING: Failed to undefine domain' if info_rc == 0
                 else 'Domain undefined successfully')

        elif vm_type in ['qemu', 'disk-image']:
            emit(f'Stopping QEMU VM {vm_name}...')
            # Get PID from ps output matching the VM name
            _, ps_out = run_quiet(['ps', 'aux'], env)
            ps_lines = ps_out.splitlines()
            matches = [ln.split()[1] for ln in ps_lines
                       if 'qemu-system-x86_64' in ln and vm_name in ln and len(ln.split()) > 1]
            vm_pid = matches[0] if matches and parse_pid(matches[0]) else ''
            if vm_pid:
                emit(f'Found QEMU process PID: {vm_pid}')
                stream_command(['sudo', 'kill', '-TERM', vm_pid], emit, env, stderr_to_output=False)
                time.sleep(2)
                stream_command(['sudo', 'kill', '-KILL', vm_pid], emit, env, stderr_to_output=False)
                emit('QEMU process stopped')
            else:
                emit(f'No running QEMU process found for {vm_name}')

        def remove_file(path):
            if stream_command(['sudo', 'rm', '-f', path], emit, env) == 0:
                emit(f'Deleted: {path}')
            else:
                emit(f'Failed to delete: {path}')

        # Delete the exact per-VM files only; other files that merely start with the name are kept.
        emit('Searching for VM disk and firmware files...')
        for path in vm_files():
            remove_file(path)

        # Verify no processes are still running
        still_running = run_quiet(['pgrep', '-f', '--', vm_name], env)[0] == 0
        emit(f'WARNING: Processes still running for {vm_name}' if still_running else 'No processes found')

        # Remove the entry from the master config so it stays in sync with reality
        if stream_command(['bash', VM_CONFIG_MANAGER, 'remove-vm', vm_name], emit, env) != 0:
            emit('Note: no master config entry to remove')

        rc = stream_command(['sudo', 'rm', '-f', domain_xml], emit, env)
        if rc != 0:
            return rc

        # Final verification
        emit('=== Deletion Summary ===')
        emit(f'VM Name: {vm_name}')
        _, listing = run_quiet(VIRSH + ['list', '--all', '--name'], env)
        emit('Status: STILL IN LIBVIRT' if vm_name in listing.splitlines() else 'Status: Removed from libvirt')
        emit('Disk: STILL EXISTS' if vm_files() else 'Disk: Deleted')
        emit(f'VM {vm_name} deletion completed')
        return 0

    return plan


@app.route('/api/vm/delete', methods=['POST'])
def delete_vm():
    """Delete a VM (domain and disk image)"""
    data = request.json
    vm_name = data.get('vm_name')
    vm_type = data.get('vm_type', 'libvirt')
    vm_status = data.get('status', '')

    if not vm_name:
        return jsonify({'success': False, 'error': 'VM name required'}), 400
    if not is_deletable_vm_name(vm_name):
        return jsonify({'success': False, 'error': 'Invalid VM name'}), 400

    # Deletion plan, run step by step in Python (no shell). It will:
    # 1. Stop VM if running (forcefully)
    # 2. Undefine libvirt domain with NVRAM and snapshots (if libvirt)
    # 3. Find and delete disk images
    # 4. Verify deletion
    try:
        _save_launch_method(vm_name, None)
    except OSError as e:
        print(f"Could not clear launch method for {vm_name}: {e}")

    domain_xml = os.path.join(LIBVIRT_INT_PATH, 'config', 'vm-config', f'libvirt-domain-{vm_name}.xml')
    cmd = delete_vm_plan(vm_name, vm_type, vm_status, domain_xml)
    description = f"Deleting VM: {vm_name}"

    # Use async operation tracking
    operation_id = run_command_async(
        get_next_operation_id(),
        cmd,
        description
    )

    return jsonify({
        'success': True,
        'operation_id': operation_id
    })


@app.route('/api/terminal', methods=['POST'])
def open_terminal():
    """Open a host terminal emulator on the local X display, starting in $HOME.

    Detects the first available terminal emulator and launches it detached so
    it keeps running independently of this request. Requires an X session
    (the Flask host must have access to DISPLAY).
    """
    import shutil

    home = os.path.expanduser('~')

    # Preserve X11 environment so the terminal opens on the host display.
    env = os.environ.copy()
    if 'DISPLAY' not in env:
        env['DISPLAY'] = ':0'
    if 'XAUTHORITY' not in env and os.path.exists(os.path.join(home, '.Xauthority')):
        env['XAUTHORITY'] = os.path.join(home, '.Xauthority')

    # Candidate terminal emulators and the argv used to force $HOME as the
    # working directory. Tried in order; the first one installed is used.
    candidates = [
        ('gnome-terminal',  ['gnome-terminal', f'--working-directory={home}']),
        ('konsole',         ['konsole', '--workdir', home]),
        ('xfce4-terminal',  ['xfce4-terminal', f'--working-directory={home}']),
        ('mate-terminal',   ['mate-terminal', f'--working-directory={home}']),
        ('tilix',           ['tilix', '-w', home]),
        ('terminator',      ['terminator', '--working-directory', home]),
        ('xterm',           ['xterm']),
        ('x-terminal-emulator', ['x-terminal-emulator']),
    ]

    for binary, argv in candidates:
        if shutil.which(binary):
            try:
                subprocess.Popen(  # nosec B603 - argv list, no shell, inputs validated
                    argv,
                    cwd=home,
                    env=env,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                )
                return jsonify({'success': True, 'terminal': binary})
            except Exception as e:
                return jsonify({'success': False,
                                'error': f'Failed to launch {binary}: {e}'}), 500

    return jsonify({'success': False,
                    'error': 'No terminal emulator found on host '
                             '(tried gnome-terminal, konsole, xfce4-terminal, '
                             'xterm, and others).'}), 404


_displays_cache = {'ts': 0.0, 'monitors': []}
DISPLAYS_CACHE_TTL = 30


@app.route('/api/displays')
def get_displays():
    """Return connected displays from xrandr --listmonitors (cached; ?refresh=1 forces a re-scan)"""
    now = time.monotonic()
    if (request.args.get('refresh') != '1' and _displays_cache['monitors']
            and now - _displays_cache['ts'] < DISPLAYS_CACHE_TTL):
        return jsonify({'monitors': _displays_cache['monitors'], 'cached': True})

    monitors = []
    try:
        env = os.environ.copy()
        if 'DISPLAY' not in env:
            env['DISPLAY'] = ':0'
        xr = subprocess.run(  # nosec B603 - argv list, no shell, inputs validated
            [resolve_tool('xrandr'), '--listmonitors'],
            capture_output=True, text=True, timeout=2, env=env
        )
        for line in xr.stdout.splitlines():
            line = line.strip()
            if not line or line.lower().startswith('monitors:'):
                continue
            parts = line.split()
            if len(parts) < 2:
                continue
            display_name = parts[-1]
            res = ''
            for p in parts:
                if 'x' in p and '/' in p:
                    try:
                        pw = p.split('x')[0].split('+')[0].split('/')[0]
                        ph = p.split('x')[1].split('+')[0].split('/')[0]
                        res = f"{pw}x{ph}"
                    except Exception:
                        log.debug('Could not parse display resolution', exc_info=True)
                    break
            monitors.append({'name': display_name, 'resolution': res, 'primary': '*' in line})
    except Exception:
        log.debug('Display probe failed', exc_info=True)
    _displays_cache.update(ts=time.monotonic(), monitors=monitors)
    return jsonify({'monitors': monitors})


@app.route('/api/sriov/scheduling')
def get_sriov_scheduling():
    """Read EXEC_QUANTUM and PREEMPT_TIMEOUT for PF and VFs from sysfs"""
    import glob as _glob

    def _read(path, default='N/A'):
        try:
            with open(path) as f:
                return f.read().strip() or default
        except Exception:
            return default

    card_path = None
    for _p in _glob.glob('/sys/class/drm/card*/prelim_iov'):
        card_path = os.path.dirname(_p)
        break

    if not card_path:
        return jsonify({'error': 'Intel SR-IOV sysfs (prelim_iov) not found', 'pf': {}, 'vfs': []})

    iov_path = os.path.join(card_path, 'prelim_iov')
    pf_gt    = os.path.join(iov_path, 'pf', 'gt')
    result   = {
        'card': os.path.basename(card_path),
        'pf': {
            'exec_quantum':    _read(os.path.join(pf_gt, 'exec_quantum_ms')),
            'preempt_timeout': _read(os.path.join(pf_gt, 'preempt_timeout_us')),
        },
        'vfs': []
    }
    for vf_idx in range(1, 8):
        if not os.path.isdir(os.path.join(iov_path, f'vf{vf_idx}')):
            break
        vf_gt = os.path.join(iov_path, f'vf{vf_idx}', 'gt')
        result['vfs'].append({
            'id':              vf_idx,
            'exec_quantum':    _read(os.path.join(vf_gt, 'exec_quantum_ms')),
            'preempt_timeout': _read(os.path.join(vf_gt, 'preempt_timeout_us')),
        })
    return jsonify(result)


@app.route('/api/sriov/scheduling', methods=['POST'])
def set_sriov_scheduling():
    """Write PF/VF scheduling values into the selected vGPU profile XML, then re-provision SR-IOV."""

    data = request.json or {}
    profile   = data.get('profile', '')
    scheduler = data.get('scheduler', '')
    num_vfs   = data.get('num_vfs', 2)
    ecc_mode  = data.get('ecc_mode', 'off')
    pf_data   = data.get('pf', {})
    vf_data   = data.get('vf', {})

    if not profile or not os.path.exists(profile):
        return jsonify({'success': False, 'error': 'Valid vGPU profile not selected'})

    # Validate everything that reaches the provision command before the profile
    # XML is written, so a rejected request leaves the persisted profile unchanged.
    if scheduler and not is_valid_token(scheduler, SCHEDULER_RE):
        return jsonify({'success': False, 'error': 'Invalid scheduler name'}), 400
    if ecc_mode and not is_valid_token(ecc_mode, ECC_MODE_RE):
        return jsonify({'success': False, 'error': 'Invalid ECC mode'}), 400
    if not is_valid_path_arg(profile):
        return jsonify({'success': False, 'error': 'Invalid profile path'}), 400

    num_vfs, err = validate_num_vfs(num_vfs)
    if err:
        return jsonify({'success': False, 'error': err}), 400

    # Same tier resolution as provisioning: the VF scheduling block is keyed by
    # the tier's VFCount, not by the value the user typed.
    tier, err = resolve_profile_tier(profile, num_vfs)
    if err:
        return jsonify({'success': False, 'error': err, 'undefined_tier': True}), 400
    num_vfs = tier['vf_count']

    try:
        tree = DefusedET.parse(profile)
        root = tree.getroot()
        sched_profiles = root.find('.//vGPUScheduler/Profile')
        if sched_profiles is None:
            return jsonify({'success': False, 'error': 'No vGPUScheduler profile in XML'})

        # Default scheduler from XML if none chosen
        if not scheduler:
            scheduler = (root.findtext('.//vGPUScheduler/Default') or '').strip()
            if scheduler and not is_valid_token(scheduler, SCHEDULER_RE):
                return jsonify({'success': False, 'error': 'Invalid scheduler name'}), 400

        sched_el = sched_profiles.find(scheduler) if scheduler else None
        if sched_el is None:
            sched_el = next(iter(sched_profiles), None)
        if sched_el is None:
            return jsonify({'success': False, 'error': 'Scheduler profile not found in XML'})

        ts = sched_el.find('GPUTimeSlicing')
        if ts is None:
            return jsonify({'success': False, 'error': 'GPUTimeSlicing block not found'})

        def set_text(parent, tag, val):
            if val in (None, ''):
                return
            el = parent.find(tag)
            if el is None:
                el = ET.SubElement(parent, tag)
            el.text = str(val)

        set_text(ts, 'PFExecutionQuantum',  pf_data.get('exec_quantum'))
        set_text(ts, 'PFPreemptionTimeout', pf_data.get('preempt_timeout'))

        # Write VF values into the block matching the selected VF count
        for vf in ts.findall('VFAttributes/VF'):
            if vf.get('VFCount') == str(num_vfs):
                set_text(vf, 'ExecutionQuantum',  vf_data.get('exec_quantum'))
                set_text(vf, 'PreemptionTimeout', vf_data.get('preempt_timeout'))

        tree.write(profile, encoding='utf-8', xml_declaration=True)
    except Exception as e:
        return jsonify({'success': False, 'error': f'Failed to update profile XML: {e}'})

    # Re-provision SR-IOV with the updated profile
    cmd = ['sudo', PROVISION_SCRIPT, '-n', str(int(num_vfs)), '-c', profile]
    if scheduler:
        cmd += ['-s', scheduler]
    if ecc_mode:
        cmd += ['-e', ecc_mode]

    operation_id = run_command_async(
        get_next_operation_id(),
        cmd,
        'Updating scheduling config and re-provisioning SR-IOV'
    )
    return jsonify({'success': True, 'operation_id': operation_id})


if __name__ == '__main__':
    # Create templates directory if it doesn't exist
    os.makedirs('templates', exist_ok=True)
    os.makedirs('static', exist_ok=True)

    # Ensure DISPLAY is set for X11 GUI applications
    if 'DISPLAY' not in os.environ:
        os.environ['DISPLAY'] = ':0'

    # Allow root to access X display for QEMU windows
    allow_root_x_access()

    print(f"SR-IOV VM Manager GUI starting with DISPLAY={os.environ.get('DISPLAY')}")
    print(f"X authorization: Allowed root access via xhost")

    # init-config is idempotent (no-op once the file exists), so it's safe to
    # call unconditionally even if the debug reloader re-execs this block.
    ensure_master_config_ready()

    # Warm caches so the first Configure -> Advanced open doesn't pay for subprocess probes.
    threading.Thread(target=get_qemu_major_version, daemon=True).start()

    # Loopback and no Werkzeug debugger by default: the API runs sudo commands
    # and has no authentication.
    host = os.environ.get('SRIOV_UI_HOST', '127.0.0.1')
    debug = os.environ.get('SRIOV_UI_DEBUG') == '1'
    if not is_loopback_host(host):
        if debug:
            sys.exit('Refusing to expose the Werkzeug debugger on a non-loopback address.')
        if os.environ.get('SRIOV_UI_ALLOW_UNAUTHENTICATED_REMOTE') != '1':
            sys.exit(f'Refusing to listen on {host}: the UI has no authentication. Keep the default '
                     '127.0.0.1 and use an SSH tunnel (ssh -L 5000:127.0.0.1:5000 <host>), or set '
                     'SRIOV_UI_ALLOW_UNAUTHENTICATED_REMOTE=1 behind an access-controlled proxy.')
        print(f'WARNING: listening on {host} without authentication; anyone who can reach it can run '
              'privileged host operations.')
    app.run(host=host, port=UI_PORT, debug=debug, threaded=True)
