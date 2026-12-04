#!/usr/bin/env python3
"""Prepare an external Windows disk for one-time local account creation."""

import hashlib
import base64
import getpass
import json
import os
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import time
import uuid
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent
UTM = Path('/Applications/UTM.app/Contents/MacOS/utmctl')
VM = 'Windows Account Helper'
ISO_NAME = 'systemrescue-13.03-amd64.iso'
ISO = ROOT / 'assets' / ISO_NAME
ISO_SHA256 = 'b71b98ba6b92145524cb1a72206b9888a59861ad6fb05d127faf618ca0136891'
ISO_URL = 'https://fastly-cdn.system-rescue.org/releases/13.03/' + ISO_NAME
VM_PACKAGE = Path.home() / 'Library/Containers/com.utmapp.UTM/Data/Documents' / (VM + '.utm')
GUEST_HELPER = Path('/tmp/mac_account_helper.sh')


class ToolError(Exception):
    pass


def run(args, *, input_bytes=None, timeout=90, check=True, env=None):
    result = subprocess.run([str(a) for a in args], input=input_bytes,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=timeout, env=env)
    if check and result.returncode:
        raise ToolError(f"{' '.join(map(str, args[:4]))}: {result.stderr.decode(errors='replace').strip() or result.stdout.decode(errors='replace').strip()}")
    return result.stdout.decode(errors='replace')


def utm_environment():
    # A child of our GUI app can inherit its LaunchServices/XPC identity.
    # utmctl must resolve UTM's VM registry under its own identity.
    env = os.environ.copy()
    env.pop('__CFBundleIdentifier', None)
    env.pop('XPC_SERVICE_NAME', None)
    return env


def utm(*args, input_bytes=None, timeout=90):
    output = run([UTM, *args], input_bytes=input_bytes, timeout=timeout, env=utm_environment())
    if output.startswith('Error from event:') or output.startswith('QEMU error:'):
        raise ToolError(output.strip())
    return output


def guest(*args, timeout=90):
    command = shlex.join([str(arg) for arg in args])
    nonce = uuid.uuid4().hex
    output_path = '/tmp/mac-account-' + nonce + '.output'
    status_path = '/tmp/mac-account-' + nonce + '.status'
    wrapped = f'{command} > {output_path} 2>&1; printf "%s" "$?" > {status_path}'
    utm('exec', VM, '--cmd', '/bin/bash', '-lc', wrapped, timeout=timeout)
    deadline = time.monotonic() + timeout
    while True:
        try:
            status = pull_bytes(status_path).decode('ascii', errors='replace').strip()
            if re.fullmatch(r'\d+', status):
                break
            if time.monotonic() > deadline:
                raise ToolError('Guest command status was not written in time.')
        except ToolError as exc:
            if 'No such file or directory' not in str(exc) or time.monotonic() > deadline:
                raise
        time.sleep(0.2)
    output = pull_bytes(output_path).decode('utf-8', errors='replace')
    if status != '0':
        raise ToolError(f'Guest command failed ({status}): {output.strip()}')
    return output


def plist_command(args):
    return plistlib.loads(subprocess.check_output([str(a) for a in args]))


def external_disks():
    listing = plist_command(['diskutil', 'list', '-plist', 'external'])
    disks = []
    for identifier in listing.get('WholeDisks', []):
        info = plist_command(['diskutil', 'info', '-plist', identifier])
        if info.get('Internal') or not info.get('WholeDisk'):
            continue
        disks.append((identifier, info))
    return disks


def choose_drive():
    disks = external_disks()
    if len(disks) != 1:
        raise ToolError(f'Connect exactly one external physical Windows drive; found {len(disks)}.')
    identifier, info = disks[0]
    size = info.get('TotalSize')
    if not isinstance(size, int) or size < 16_000_000_000:
        raise ToolError('External drive is missing or unusually small.')
    name = info.get('MediaName') or info.get('DeviceName') or 'Unknown'
    print(f'External target: {identifier} — {name} — {size / 1e9:.2f} GB')
    if name == 'SSK Storage' and size == 128_035_676_160:
        raise ToolError('This SSK adapter failed UTM USB attachment twice during testing. Use another USB enclosure or adapter.')
    print('All files on the drive will remain. Windows registry setup values will be staged for one boot.')
    return identifier, name, size


def choose_mode():
    print('\nChoose an action:')
    print('  1. admin (local administrator, blank password)')
    print('  2. Test User (local standard user, blank password)')
    print('  3. Both accounts')
    print('  4. Undo accounts this tool created (or cancel pending setup)')
    choice = input('Enter 1, 2, 3, or 4: ').strip()
    if choice not in ('1', '2', '3', '4'):
        raise ToolError('No valid action was chosen.')
    return choice


def choose_admin_password(mode):
    if mode not in ('1', '3'):
        return None
    password = getpass.getpass('admin password (press Return for no password): ')
    if not password:
        return None
    if len(password.encode('utf-16le')) // 2 > 127:
        raise ToolError('The admin password is too long for a local Windows account.')
    again = getpass.getpass('Confirm admin password: ')
    if password != again:
        raise ToolError('The admin passwords did not match.')
    print('The password will be held in a setup file on the drive until Windows boots.')
    return password


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(8 * 1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def prepare_iso():
    ISO.parent.mkdir(exist_ok=True)
    if not ISO.exists() or sha256(ISO) != ISO_SHA256:
        print('Downloading the SystemRescue helper ISO (about 1.4 GB)...')
        run(['/usr/bin/curl', '--http1.1', '-L', '--fail', '--retry', '5', '--retry-all-errors',
             '--continue-at', '-', '-o', ISO, ISO_URL], timeout=3600)
    if sha256(ISO) != ISO_SHA256:
        raise ToolError('Helper ISO checksum failed. No disk was changed.')


def prepare_vm():
    if not UTM.exists():
        raise ToolError('UTM is not installed in /Applications.')
    config_path = VM_PACKAGE / 'config.plist'
    if not config_path.exists():
        listing = utm('list')
        if 'Virtual Machine' not in listing:
            raise ToolError('UTM helper VM package was not found, and no blank template VM is available.')
        utm('clone', 'Virtual Machine', '--name', VM)
    if not config_path.exists():
        raise ToolError('UTM helper VM package was not found after cloning.')
    data = VM_PACKAGE / 'Data'
    data.mkdir(exist_ok=True)
    linked_iso = data / ISO_NAME
    if not linked_iso.exists():
        try:
            os.link(ISO, linked_iso)
        except OSError:
            shutil.copy2(ISO, linked_iso)
    try:
        config = plistlib.loads(config_path.read_bytes())
    except PermissionError:
        # macOS may deny this app direct access to UTM's container even while
        # utmctl can control the already configured helper. Do not require an
        # edit to a protected file on every run.
        if utm('status', VM).strip().lower() != 'stopped':
            raise ToolError('The helper VM is already running; stop it before continuing.')
        print('Using the existing UTM helper configuration.')
        return
    if config['Information']['Name'] != VM:
        raise ToolError('UTM helper VM has an unexpected name.')
    if utm('status', VM).strip().lower() != 'stopped':
        raise ToolError('The helper VM is already running; stop it before reconfiguring.')
    cd = next((d for d in config['Drive'] if d.get('ImageType') == 'CD'), None)
    if not cd:
        raise ToolError('The helper VM has no CD drive.')
    cd['ImageName'] = ISO_NAME
    cd['ReadOnly'] = True
    config['Drive'] = [cd]
    config['Input']['UsbSharing'] = True
    config['QEMU']['TPMDevice'] = False
    config['System']['MemorySize'] = 4096
    config['System']['CPUCount'] = 2
    config['Network'] = []
    config_path.write_bytes(plistlib.dumps(config))


def wait_for_guest():
    utm('start', VM, timeout=90)
    print('Starting the helper VM. This can take a few minutes...')
    deadline = time.monotonic() + 300
    while time.monotonic() < deadline:
        try:
            guest('/bin/true', timeout=12)
            return
        except (ToolError, subprocess.TimeoutExpired):
            time.sleep(5)
    raise ToolError('Helper VM did not become ready within five minutes.')


def guest_disks():
    output = guest('/usr/bin/lsblk', '-b', '-dn', '-P', '-o', 'NAME,PATH,TRAN,SIZE,TYPE')
    disks = {}
    for line in output.splitlines():
        fields = dict(re.findall(r'(\w+)="([^"]*)"', line))
        if fields.get('TYPE') == 'disk':
            disks[fields['PATH']] = fields
    return disks


def choose_usb_device():
    output = utm('usb', 'list')
    print('\nUSB devices visible to UTM:\n' + output)
    token = input('Enter the drive USB location or VID:PID shown above: ').strip()
    if not re.fullmatch(r'(?:[0-9A-Fa-f]{4}:[0-9A-Fa-f]{4}|[0-9]+)', token):
        raise ToolError('Invalid USB identifier.')
    matching_lines = []
    for line in output.splitlines()[1:]:
        parts = line.split()
        if len(parts) >= 3 and token.lower() in (parts[-1].lower(), parts[-2].lower()):
            matching_lines.append(line)
    if not matching_lines:
        raise ToolError('That USB identifier is not in the UTM list.')
    if any('0BDA:9210' in line.upper() for line in matching_lines):
        raise ToolError('This SSK USB adapter failed UTM attachment twice during testing. Use a different USB enclosure or adapter.')
    return token


def push(path, data):
    utm('file', 'push', VM, path, input_bytes=data, timeout=90)


def pull(path, output):
    with output.open('xb') as stream:
        result = subprocess.run([str(UTM), 'file', 'pull', VM, path], stdout=stream,
                                stderr=subprocess.PIPE, timeout=90, env=utm_environment())
    with output.open('rb') as stream:
        signature = stream.read(4)
    if result.returncode or output.stat().st_size < 4096 or signature != b'regf':
        output.unlink(missing_ok=True)
        raise ToolError(f'Could not back up {path}: {result.stderr.decode(errors="replace")}')


def pull_bytes(path):
    result = subprocess.run([str(UTM), 'file', 'pull', VM, path],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=90, env=utm_environment())
    if result.returncode or result.stdout.startswith(b'Error from event:'):
        detail = (result.stderr or result.stdout).decode(errors='replace')
        raise ToolError(f'Could not read {path}: {detail}')
    return result.stdout


def inspect_setup(reg_text):
    values = {}
    for name in ('CmdLine', 'SetupType', 'SystemSetupInProgress'):
        match = re.search(r'^"' + name + r'"=(.*)$', reg_text, re.MULTILINE | re.IGNORECASE)
        if not match:
            raise ToolError(f'Cannot read Windows Setup value {name}; refusing to write.')
        values[name] = match.group(1).strip()
    if values['CmdLine'] != '""' or values['SetupType'].lower() != 'dword:00000000' or values['SystemSetupInProgress'].lower() != 'dword:00000000':
        raise ToolError('Windows is already in setup mode; refusing to overwrite its setup settings.')


def inspect_staged_setup(reg_text, command='MacAccountSetup.cmd'):
    expected = {
        'CmdLine': '"cmd.exe /c %SystemDrive%\\\\' + command + '"',
        'SetupType': 'dword:00000001',
        'SystemSetupInProgress': 'dword:00000001',
    }
    for name, value in expected.items():
        match = re.search(r'^"' + name + r'"=(.*)$', reg_text, re.MULTILINE | re.IGNORECASE)
        if not match or match.group(1).strip().lower() != value.lower():
            raise ToolError(f'Cannot verify staged Windows Setup value {name}. Check the backup before booting.')


def registry_restore():
    return (
        'Windows Registry Editor Version 5.00\r\n\r\n'
        '[HKEY_LOCAL_MACHINE\\SYSTEM\\Setup]\r\n'
        '"CmdLine"=""\r\n'
        '"SetupType"=dword:00000000\r\n'
        '"SystemSetupInProgress"=dword:00000000\r\n'
    )


def registry_edit(command):
    return (
        'Windows Registry Editor Version 5.00\r\n\r\n'
        '[HKEY_LOCAL_MACHINE\\SYSTEM\\Setup]\r\n'
        '"CmdLine"="cmd.exe /c %SystemDrive%\\\\' + command + '"\r\n'
        '"SetupType"=dword:00000001\r\n'
        '"SystemSetupInProgress"=dword:00000001\r\n'
    )


def creation_files(mode, admin_password=None):
    names = []
    if mode in ('1', '3'):
        names.append(('admin', True))
    if mode in ('2', '3'):
        names.append(('Test User', False))
    ps = [
        "$ErrorActionPreference = 'Stop'",
        "$marker = \"$env:SystemDrive\\MacAccountSetup-created.json\"",
        "if (Test-Path -LiteralPath $marker) { throw 'An account-tool record already exists.' }",
        "$record = @{ Tool = 'Windows Account Drive Tool v1'; Accounts = @() }",
        "$names = @(" + ','.join("'" + n + "'" for n, _ in names) + ")",
        "foreach ($name in $names) { if (Get-LocalUser -Name $name -ErrorAction SilentlyContinue) { throw \"Local account $name already exists; no account was changed.\" } }",
    ]
    for name, is_admin in names:
        if is_admin and admin_password is not None:
            encoded = base64.b64encode(admin_password.encode('utf-16le')).decode('ascii')
            ps.append("$passwordText = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('" + encoded + "'))")
            ps.append("$securePassword = ConvertTo-SecureString $passwordText -AsPlainText -Force")
            ps.append("$passwordText = $null")
            ps.append("$user = New-LocalUser -Name 'admin' -Password $securePassword")
            ps.append("$securePassword = $null")
        else:
            ps.append("$user = New-LocalUser -Name '" + name + "' -NoPassword")
        ps.append("$record.Accounts += @{ Name = '" + name + "'; SID = $user.SID.Value }")
        ps.append("$record | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $marker -Encoding UTF8")
        if is_admin:
            ps.append("Add-LocalGroupMember -SID 'S-1-5-32-544' -Member (\"$env:COMPUTERNAME\\admin\")")
    ps.append("Write-Output 'Account setup completed.'")
    cmd = (
        '@echo off\r\n'
        'reg import %SystemDrive%\\MacAccountSetup-restore.reg >> %SystemDrive%\\MacAccountSetup.log 2>&1\r\n'
        'if errorlevel 1 exit /b 1\r\n'
        'del %SystemDrive%\\MacAccountSetup-pending.txt >> %SystemDrive%\\MacAccountSetup.log 2>&1\r\n'
        '"%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File %SystemDrive%\\MacAccountSetup.ps1 >> %SystemDrive%\\MacAccountSetup.log 2>&1\r\n'
        'set setup_result=%errorlevel%\r\n'
        'del /f /q %SystemDrive%\\MacAccountSetup.ps1 >> %SystemDrive%\\MacAccountSetup.log 2>&1\r\n'
        'if not "%setup_result%"=="0" exit /b %setup_result%\r\n'
        'shutdown /r /t 5\r\n'
    )
    return {
        '/tmp/MacAccountSetup.cmd': cmd.encode('ascii'),
        '/tmp/MacAccountSetup.ps1': ('\r\n'.join(ps) + '\r\n').encode('utf-8-sig'),
        '/tmp/MacAccountSetup-restore.reg': b'\xff\xfe' + registry_restore().encode('utf-16le'),
        '/tmp/MacAccountSetup-pending.txt': b'Windows Account Drive Tool v1\r\n',
        '/tmp/mac-account-setup-edit.reg': registry_edit('MacAccountSetup.cmd').encode('ascii'),
    }


def undo_files():
    ps = (
        "$ErrorActionPreference = 'Stop'\r\n"
        "$marker = \"$env:SystemDrive\\MacAccountSetup-created.json\"\r\n"
        "$record = Get-Content -LiteralPath $marker -Raw -Encoding UTF8 | ConvertFrom-Json\r\n"
        "if ($record.Tool -ne 'Windows Account Drive Tool v1' -or @($record.Accounts).Count -lt 1) { throw 'Invalid account-tool record.' }\r\n"
        "foreach ($entry in @($record.Accounts)) {\r\n"
        "  if ($entry.Name -notin @('admin', 'Test User')) { throw 'Unexpected account name in record.' }\r\n"
        "  $user = Get-LocalUser -Name $entry.Name -ErrorAction SilentlyContinue\r\n"
        "  if ($null -eq $user) { continue }\r\n"
        "  if ($user.SID.Value -ne $entry.SID) { throw \"SID changed for $($entry.Name); refusing to remove it.\" }\r\n"
        "}\r\n"
        "foreach ($entry in @($record.Accounts)) {\r\n"
        "  $user = Get-LocalUser -Name $entry.Name -ErrorAction SilentlyContinue\r\n"
        "  if ($null -eq $user) { continue }\r\n"
        "  Remove-LocalUser -Name $entry.Name\r\n"
        "}\r\n"
        "Move-Item -LiteralPath $marker -Destination \"$env:SystemDrive\\MacAccountSetup-undone.json\"\r\n"
        "Write-Output 'Recorded accounts removed; profile files kept.'\r\n"
    )
    cmd = (
        '@echo off\r\n'
        'reg import %SystemDrive%\\MacAccountUndo-restore.reg >> %SystemDrive%\\MacAccountUndo.log 2>&1\r\n'
        'if errorlevel 1 exit /b 1\r\n'
        '"%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File %SystemDrive%\\MacAccountUndo.ps1 >> %SystemDrive%\\MacAccountUndo.log 2>&1\r\n'
        'if errorlevel 1 exit /b 1\r\n'
        'shutdown /r /t 5\r\n'
    )
    return {
        '/tmp/MacAccountUndo.cmd': cmd.encode('ascii'),
        '/tmp/MacAccountUndo.ps1': ps.encode('utf-8-sig'),
        '/tmp/MacAccountUndo-restore.reg': b'\xff\xfe' + registry_restore().encode('utf-16le'),
        '/tmp/mac-account-setup-edit.reg': registry_edit('MacAccountUndo.cmd').encode('ascii'),
    }


def replace_pending_undo_with_password(password):
    encoded = base64.b64encode(password.encode('utf-16le')).decode('ascii')
    ps = (
        "$ErrorActionPreference = 'Stop'\r\n"
        "$record = Get-Content -LiteralPath \"$env:SystemDrive\\MacAccountSetup-created.json\" -Raw -Encoding UTF8 | ConvertFrom-Json\r\n"
        "$entry = @($record.Accounts) | Where-Object { $_.Name -eq 'admin' } | Select-Object -First 1\r\n"
        "if ($record.Tool -ne 'Windows Account Drive Tool v1' -or $null -eq $entry) { throw 'Admin account record missing.' }\r\n"
        "$user = Get-LocalUser -Name 'admin' -ErrorAction Stop\r\n"
        "if ($user.SID.Value -ne $entry.SID) { throw 'Admin SID changed; refusing password change.' }\r\n"
        "$text = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('" + encoded + "'))\r\n"
        "$secure = ConvertTo-SecureString $text -AsPlainText -Force\r\n"
        "$text = $null\r\n"
        "Set-LocalUser -Name 'admin' -Password $secure\r\n"
        "$secure = $null\r\n"
        "Write-Output 'Admin password changed.'\r\n"
    )
    cmd = (
        '@echo off\r\n'
        'reg import %SystemDrive%\\MacAccountUndo-restore.reg >> %SystemDrive%\\MacAccountUndo.log 2>&1\r\n'
        'if errorlevel 1 exit /b 1\r\n'
        '"%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File %SystemDrive%\\MacAccountUndo.ps1 >> %SystemDrive%\\MacAccountUndo.log 2>&1\r\n'
        'set setup_result=%errorlevel%\r\n'
        'del /f /q %SystemDrive%\\MacAccountUndo.ps1 >> %SystemDrive%\\MacAccountUndo.log 2>&1\r\n'
        'if not "%setup_result%"=="0" exit /b %setup_result%\r\n'
        'shutdown /r /t 5\r\n'
    )
    return {
        '/tmp/MacAccountUndo.cmd': cmd.encode('ascii'),
        '/tmp/MacAccountUndo.ps1': ps.encode('utf-8-sig'),
        '/tmp/MacAccountUndo-restore.reg': b'\xff\xfe' + registry_restore().encode('utf-16le'),
    }


def decode_reg(data):
    return data.decode('utf-16') if data.startswith((b'\xff\xfe', b'\xfe\xff')) else data.decode('utf-8')


def recorded_accounts(data):
    try:
        record = json.loads(data.decode('utf-8-sig'))
    except (UnicodeError, ValueError) as exc:
        raise ToolError(f'Cannot read the account-tool record: {exc}') from exc
    accounts = record.get('Accounts') if isinstance(record, dict) else None
    if not isinstance(record, dict) or record.get('Tool') != 'Windows Account Drive Tool v1' or not isinstance(accounts, list) or not accounts:
        raise ToolError('The account-tool record is missing or invalid.')
    names = set()
    for account in accounts:
        if not isinstance(account, dict) or account.get('Name') not in ('admin', 'Test User') or not re.fullmatch(r'S-1-5-21-(?:\d+-){3}\d+', str(account.get('SID', ''))):
            raise ToolError('The account-tool record has an unexpected name or SID.')
        if account['Name'] in names:
            raise ToolError('The account-tool record contains a duplicate account.')
        names.add(account['Name'])
    return accounts


