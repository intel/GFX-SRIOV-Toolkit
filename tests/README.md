# Unit tests

Tests for the toolkit's safety checks that run without a GPU, libvirt,
root or sudo. They complement, not replace, testing on SR-IOV hardware.

```bash
# UI (Flask app): request boundary, XML editor guards, secret redaction
python3 -m venv /tmp/venv && /tmp/venv/bin/pip install -r ui/requirements.txt pytest
/tmp/venv/bin/python -m pytest -q tests/ui
```
