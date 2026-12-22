# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
"""Unit tests for the web UI's safety checks. No GPU, libvirt or sudo needed."""
import os
import re
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', '..', 'ui'))
import app  # noqa: E402

UUID = '11111111-2222-3333-4444-555555555555'
OTHER_UUID = '99999999-2222-3333-4444-555555555555'
HOST = '127.0.0.1:5000'


def domain_xml(name, uuid=''):
    uuid_el = f'<uuid>{uuid}</uuid>' if uuid else ''
    return (f"<domain type='kvm'><name>{name}</name>{uuid_el}<memory>1</memory>"
            "<devices><emulator>/usr/bin/qemu-system-x86_64</emulator></devices></domain>")


@pytest.fixture
def client(monkeypatch):
    # Serving / would otherwise create config/vm-config/vm-master-config.xml.
    monkeypatch.setattr(app, 'ensure_master_config_ready', lambda: None)
    return app.app.test_client()


@pytest.fixture
def csrf_headers(client):
    page = client.get('/', headers={'Host': HOST}).get_data(as_text=True)
    token = re.search(r'name="csrf-token" content="([^"]+)"', page).group(1)
    return {'Host': HOST, 'Origin': f'http://{HOST}', 'X-CSRF-Token': token}


# --- Request boundary -------------------------------------------------------

def test_foreign_host_is_rejected(client):
    assert client.get('/', headers={'Host': 'evil.example:5000'}).status_code == 403


def test_post_without_token_is_rejected(client):
    r = client.post('/api/vm/xml', json={}, headers={'Host': HOST, 'Origin': f'http://{HOST}'})
    assert r.status_code == 403


def test_cross_origin_post_is_rejected(client, csrf_headers):
    headers = dict(csrf_headers, Origin='http://evil.example')
    assert client.post('/api/vm/xml', json={}, headers=headers).status_code == 403


@pytest.mark.parametrize('host,expected', [
    ('127.0.0.1', True), ('127.1.2.3', True), ('::1', True), ('localhost', True),
    ('0.0.0.0', False), ('10.0.0.1', False), ('myhost', False),  # nosec B104 - test input, nothing binds
])
def test_is_loopback_host(host, expected):
    assert app.is_loopback_host(host) is expected


def test_default_https_port_matches_unported_authority(monkeypatch):
    monkeypatch.setenv('SRIOV_UI_ALLOWED_HOSTS', 'manager.example:443,other.example')
    allowed = app.build_allowed_hosts()
    assert {'manager.example:443', 'manager.example', 'other.example:5000'} <= allowed
    assert 'other.example' not in allowed


# --- Untrusted data -----------------------------------------------------------

@pytest.fixture
def libvirt(monkeypatch):
    monkeypatch.setattr(app, 'run_virsh',
                        lambda args, timeout=5: UUID + '\n' if args[:2] == ['domuuid', 'win11'] else None)

    class Done:
        returncode, stdout, stderr = 0, '', ''
    monkeypatch.setattr(app.subprocess, 'run', lambda *a, **k: Done())


@pytest.mark.parametrize('name,xml,status', [
    ('win11', domain_xml('win11', UUID), 200),
    ('win11', domain_xml('win11'), 200),
    ('win11', domain_xml('other'), 400),
    ('win11', domain_xml('win11', OTHER_UUID), 400),
    ('ghost', domain_xml('ghost'), 404),
    ('win11', domain_xml('win11').replace('/usr/bin/qemu-system-x86_64', '/opt/other/qemu'), 400),
    ('win11', "<domain type='kvm'><name>win11</name><devices>"
              "<filesystem><source dir='/'/></filesystem></devices></domain>", 400),
    ('win11', '<domain><name>win11', 400),
])
def test_xml_editor_guards(client, csrf_headers, libvirt, name, xml, status):
    r = client.post('/api/vm/xml', json={'vm_name': name, 'xml': xml}, headers=csrf_headers)
    assert r.status_code == status, r.get_json()


def test_secrets_are_redacted():
    text = app.redact_secrets('run --password hunter2 VM_PASSWORD=s3cret http://u:pw@host/x')
    assert 'hunter2' not in text and 's3cret' not in text and 'pw@' not in text
