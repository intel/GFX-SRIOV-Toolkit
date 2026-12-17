# Test Suite

Validation and diagnostic scripts for a provisioned Intel SR-IOV GPU host. Unlike unit tests, these run against real hardware and are meant to be triggered manually as needed, not wired into CI.

## Layout

| Script | Purpose | Mutates state? | Root required? |
| --- | --- | --- | --- |
| `validate-environment.sh` | Health check: GPU driver, SR-IOV capability/kernel params, KVM/IOMMU, firmware, Mesa/VA-API | No | Recommended (some checks degrade without it) |
| `read-sriov-resources.sh` | Displays current SR-IOV resource allocations (GGTT, contexts, doorbells, scheduler) from debugfs for PF/VFs | No | Yes |
| `gpu-workload-test.sh` | Renders a real OpenGL/glxgears frame and queries VA-API/OpenCL, confirming they ran on the Intel GPU rather than a software fallback | No | No |
| `provision-unprovision-test.sh` | Drives `scripts/provision-sriov.sh` end to end: enables VFs, verifies sysfs/debugfs, disables, verifies cleanup, restores prior VF count | Yes | Yes |
| `qemu-launch-test.sh` | Drives `scripts/launch-vm.sh` to launch a real throwaway QEMU VM with a VF passed through, confirms it starts and responds, then shuts it down | Yes | Yes |
| `security-test.sh` | Security/input-validation checks for `scripts/provision-sriov.sh`: rejects malicious/invalid arguments (injection, XXE, overflow), runs only as root, refuses to run while a VM is active | No (all crafted inputs are expected to be rejected before any sysfs/debugfs write) | Yes |

## Running

```bash
# Read-only checks
sudo ./test-suite/validate-environment.sh
sudo ./test-suite/read-sriov-resources.sh
./test-suite/gpu-workload-test.sh

# Hardware-mutating smoke tests (only run against a GPU safe to reconfigure right now)
sudo ./test-suite/provision-unprovision-test.sh
sudo ./test-suite/qemu-launch-test.sh

# Security / input-validation checks against provision-sriov.sh
sudo ./test-suite/security-test.sh
```

`provision-unprovision-test.sh`, `qemu-launch-test.sh`, and `security-test.sh` all accept `--pci-device DEVICE` (auto-detected otherwise) and `--debug` (shows the driven script's own verbose output live instead of just the itemized checklist). `provision-unprovision-test.sh` also accepts `--vfs NUM` and `--force` (proceed even if a `qemu-system-x86_64` process is currently running). Pass `-h`/`--help` to any of them for the full option list.

## Output format

All six scripts print itemized `[PASS]`/`[FAIL]`/`[SKIP]` lines followed by a `Summary: N Passed, N Failed[, N Skipped]` banner, and exit non-zero if any check failed.

## Scope and limitations

These scripts require a provisioned Intel SR-IOV GPU and are not runnable in hosted CI.
