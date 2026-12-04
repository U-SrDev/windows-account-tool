#!/usr/bin/env python3
"""Prepare a plugged-in Windows drive using native Mac tools."""

import argparse
import gzip
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import uuid
from datetime import datetime
from pathlib import Path

import account_common as base

ROOT = Path(__file__).resolve().parent
NATIVE = ROOT / 'assets' / 'ntfsprogs' / 'bin'
NTFSCP = NATIVE / 'ntfscp'
NTFSRM = NATIVE / 'ntfs_remove'
NTFSPROBE = NATIVE / 'ntfs-3g.probe'
NTFSFIX = NATIVE / 'ntfsfix'
HIVE_SETUP = ROOT / 'assets' / 'hive_setup'


def command(args, timeout=180):
    result = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=timeout)
    if result.returncode:
        raise base.ToolError(f"{' '.join(str(a) for a in args[:3])}: {result.stderr.strip() or result.stdout.strip()}")
    return result.stdout


def sha256(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for block in iter(lambda: stream.read(8 * 1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def selected_drive(expected_disk=None):
    disks = base.external_disks()
    if expected_disk:
        matches = [(disk, info) for disk, info in disks if disk == expected_disk]
        if len(matches) != 1:
            raise base.ToolError(f'Selected drive {expected_disk} is no longer connected.')
        disk, info = matches[0]
    else:
        if len(disks) != 1:
            raise base.ToolError(f'Connect exactly one external physical Windows drive; found {len(disks)}.')
        disk, info = disks[0]
    name, size = info.get('MediaName', 'Unknown'), info.get('TotalSize')
    if not isinstance(size, int) or size < 16_000_000_000:
        raise base.ToolError('The external drive is missing or too small.')
    partitions = plistlib.loads(subprocess.check_output(['diskutil', 'list', '-plist', disk]))['AllDisksAndPartitions']
    matching = []
    for whole in partitions:
        for part in whole.get('Partitions', []):
            identifier = part.get('DeviceIdentifier')
            if not identifier:
                continue
            try:
                details = base.plist_command(['diskutil', 'info', '-plist', identifier])
            except subprocess.CalledProcessError as exc:
                raise base.ToolError(
                    f'The selected drive disconnected while reading {identifier}. Reconnect it and refresh the app.'
                ) from exc
            mount = details.get('MountPoint')
            if details.get('FilesystemType') == 'ntfs' and mount and (Path(mount) / 'Windows/System32/config/SYSTEM').is_file():
                matching.append((identifier, Path(mount)))
    if len(matching) != 1:
        raise base.ToolError(f'Expected one mounted NTFS Windows partition; found {len(matching)}.')
    partition, root = matching[0]
    print(f'Windows drive: {disk} — {name} — {size / 1e9:.2f} GB; Windows partition: {partition}')
    return disk, partition, root


def choose_action():
    print('\n1. Add admin only\n2. Add Test User only\n3. Add both\n4. Undo a previous account-tool run\n5. Test staging, then cancel before Windows boots')
    mode = input('Choose 1, 2, 3, 4, or 5: ').strip()
    if mode not in ('1', '2', '3', '4', '5'):
        raise base.ToolError('Invalid action.')
    return mode


def backup_hives(root, disk):
    source = root / 'Windows/System32/config'
    backup = ROOT / 'backups' / (datetime.now().strftime('%Y%m%d-%H%M%S') + '-' + disk)
    backup.mkdir(parents=True, mode=0o700, exist_ok=False)
    os.chmod(backup, 0o700)
    for name in ('SYSTEM', 'SAM', 'SECURITY'):
        path = source / name
        if not path.is_file():
            raise base.ToolError(f'Missing Windows registry hive {name}.')
        shutil.copy2(path, backup / name)
        os.chmod(backup / name, 0o600)
        if sha256(path) != sha256(backup / name):
            raise base.ToolError(f'Registry backup of {name} did not verify.')
    return backup


def vm_system_edit(source, reg_patch, expected_command, destination):
    before = command([HIVE_SETUP, 'inspect', source])
    command([HIVE_SETUP, 'edit', source, destination, expected_command or 'restore'])
    after = command([HIVE_SETUP, 'inspect', destination])
    if expected_command:
        base.inspect_staged_setup(after, expected_command)
    else:
        base.inspect_setup(after)
    if Path(destination).read_bytes()[:4] != b'regf':
        raise base.ToolError('Modified SYSTEM hive failed its signature check.')
    return before, after


def sudo_ready():
    command(sudo_args('-v'), timeout=180)


def sudo_args(*args):
    return ['sudo', '-A', *args] if os.environ.get('SUDO_ASKPASS') else ['sudo', *args]


def ntfs_write(partition, source, destination):
    ntfscp_checked(partition, source, '/' + destination, timeout=300)


def ntfscp_checked(partition, source, destination, *, no_action=False, timeout=120):
    options = ['--no-action'] if no_action else []
    try:
        command(sudo_args(NTFSCP, *options, '/dev/' + partition, source, destination), timeout=timeout)
    except base.ToolError as exc:
        if 'Volume is scheduled for check' not in str(exc):
            raise
        print('Windows scheduled an NTFS check. Retrying this account-tool file operation with the NTFS force flag.')
        command(sudo_args(NTFSCP, '--force', *options, '/dev/' + partition, source, destination), timeout=timeout)


def ntfs_remove(partition, destination):
    command(sudo_args(NTFSRM, '/dev/' + partition, '/' + destination), timeout=120)


def write_files(disk, partition, files, changed_system, remove=()):
    command(['diskutil', 'unmountDisk', '/dev/' + disk])
    written = []
    system_written = False
    try:
        ntfscp_checked(partition, changed_system, '/Windows/System32/config/SYSTEM', no_action=True)
        for destination, source in files.items():
            ntfs_write(partition, source, destination)
            written.append(destination)
        ntfs_write(partition, changed_system, 'Windows/System32/config/SYSTEM')
        system_written = True
        for destination in remove:
            ntfs_remove(partition, destination)
    except Exception:
        if not system_written:
            for destination in reversed(written):
                try:
                    ntfs_remove(partition, destination)
                except Exception:
                    print(f'Could not remove incomplete setup file {destination}; inspect it before Windows boots.', file=sys.stderr)
        raise
    finally:
        command(['diskutil', 'mount', partition])


def validate_root(root, expected_files, absent_files, changed_system, original_backup):
    for name, data in expected_files.items():
        path = root / name
        if not path.is_file() or path.read_bytes() != data:
            raise base.ToolError(f'Could not verify {name} on the Windows drive.')
    for name in absent_files:
        if (root / name).exists():
            raise base.ToolError(f'{name} remains on the Windows drive.')
    if sha256(root / 'Windows/System32/config/SYSTEM') != sha256(changed_system):
        raise base.ToolError('The SYSTEM hive readback does not match the staged file.')
    for name in ('SAM', 'SECURITY'):
        if sha256(root / 'Windows/System32/config' / name) != sha256(Path(original_backup) / name):
            raise base.ToolError(f'{name} changed unexpectedly.')


def main():
    parser = argparse.ArgumentParser(description='Prepare a selected external Windows drive.')
    parser.add_argument('--mode', choices=('1', '2', '3', '4', '5', '6'))
    parser.add_argument('--disk')
    parser.add_argument('--confirm-disk')
    parser.add_argument('--gui', action='store_true')
    args = parser.parse_args()
    os.umask(0o077)
    if not all(path.is_file() for path in (NTFSCP, NTFSRM, NTFSPROBE, NTFSFIX, HIVE_SETUP)):
        raise base.ToolError('Native NTFS or registry tools are missing from the Desktop folder.')
    disk, partition, root = selected_drive(args.disk)
    mode = args.mode or choose_action()
    if args.gui and mode in ('1', '3', '6'):
        password = sys.stdin.readline().rstrip('\n') or None
        if password and len(password.encode('utf-16le')) // 2 > 127:
            raise base.ToolError('The admin password is too long for a local Windows account.')
    else:
        password = base.choose_admin_password(mode) if mode in ('1', '3') else None
    pending = (root / 'MacAccountSetup-pending.txt').is_file()
    created = (root / 'MacAccountSetup-created.json').is_file()
    undone = (root / 'MacAccountSetup-undone.json').is_file()
    if mode in ('1', '2', '3', '5') and (pending or created or undone):
        raise base.ToolError('An account-tool record already exists on this drive.')
    if mode == '4' and not (pending or created):
        raise base.ToolError('No account-tool change is recorded on this drive.')
    if mode == '6':
        if not password:
            raise base.ToolError('Enter a new admin password in the app.')
        if not created or pending or not (root / 'MacAccountUndo.ps1').is_file():
            raise base.ToolError('Password change requires a created admin with removal already staged.')
        record = base.recorded_accounts((root / 'MacAccountSetup-created.json').read_bytes())
        if not any(entry['Name'] == 'admin' for entry in record):
            raise base.ToolError('This drive has no admin account created by the tool.')
    if pending and created:
        raise base.ToolError('Both pending and created markers exist; refusing an ambiguous undo.')
    backup = backup_hives(root, disk)
    print(f'Registry backups saved: {backup}')
    print('Checking direct NTFS access before preparing account setup...')
    sudo_ready()
    command(['diskutil', 'unmountDisk', '/dev/' + disk])
    try:
        try:
            command(sudo_args(NTFSPROBE, '--readwrite', '/dev/' + partition), timeout=120)
        except base.ToolError as exc:
            detail = str(exc)
            if 'Metadata kept in Windows cache' in detail or 'unclean file system' in detail:
                print('Windows left an unclean NTFS journal. Resetting the journal on the selected drive; this can discard changes Windows had not fully written.')
                print(command(sudo_args(NTFSFIX, '/dev/' + partition), timeout=300), end='')
                try:
                    command(sudo_args(NTFSPROBE, '--readwrite', '/dev/' + partition), timeout=120)
                except base.ToolError as retry_exc:
                    raise base.ToolError(
                        'The NTFS journal repair finished, but the drive still is not ready for writing. '
                        f'No account setup files were written. NTFS detail: {retry_exc}'
                    ) from retry_exc
                print('NTFS journal repair verified. Continuing with the requested action.')
            else:
                raise base.ToolError(
                    'Windows did not leave this NTFS partition ready for writing. '
                    'Boot it in Windows and perform a full shutdown before retrying. '
                    f'NTFS detail: {detail}'
                ) from exc
    finally:
        command(['diskutil', 'mount', partition])
    print('Preparing the registry change on a copy using the Mac registry tool...')
    with tempfile.TemporaryDirectory(prefix='mac-account-') as tmp:
            work = Path(tmp)
            original = backup / 'SYSTEM'
            if mode == '6':
                stage = base.replace_pending_undo_with_password(password)
                command_name = 'MacAccountUndo.cmd'
                patch = base.registry_edit(command_name)
                expected_before = 'staged_undo'
            elif mode == '4' and created:
                record = base.recorded_accounts((root / 'MacAccountSetup-created.json').read_bytes())
                print('Recorded accounts to remove: ' + ', '.join(a['Name'] for a in record))
                stage = base.undo_files()
                command_name = 'MacAccountUndo.cmd'
                patch = base.registry_edit(command_name)
                expected_before = 'default'
            elif mode == '4' and pending:
                stage = {}
                command_name = None
                patch = base.registry_restore()
                expected_before = 'staged'
            else:
                stage = base.creation_files('1' if mode == '5' else mode, password)
                command_name = 'MacAccountSetup.cmd'
                patch = base.registry_edit(command_name)
                expected_before = 'default'
            changed = work / 'SYSTEM'
            before, _ = vm_system_edit(original, patch, command_name, changed)
            if expected_before == 'default':
                base.inspect_setup(before)
            elif expected_before == 'staged_undo':
                base.inspect_staged_setup(before, 'MacAccountUndo.cmd')
            else:
                base.inspect_staged_setup(before)
            files = {}
            for guest_path, data in stage.items():
                if guest_path.startswith('/tmp/MacAccount'):
                    local = work / Path(guest_path).name
                    local.write_bytes(data)
                    files[local.name] = local
            print(f'Prepared {len(files)} setup files and verified the SYSTEM hive edit on a copy.')
            print('Next step writes only these setup files and the SYSTEM hive to the selected Windows partition.')
            confirmation = args.confirm_disk if args.gui else input(f'Type {disk} to continue: ').strip()
            if confirmation != disk:
                raise base.ToolError('Drive confirmation did not match; no Windows files were changed.')
            sudo_ready()
            if mode == '4' and pending:
                removals = ('MacAccountSetup.cmd', 'MacAccountSetup.ps1', 'MacAccountSetup-restore.reg', 'MacAccountSetup-pending.txt')
            else:
                removals = ()
            write_files(disk, partition, files, changed, removals)
            validate_root(root, {name: path.read_bytes() for name, path in files.items()}, removals, changed, backup)
            if mode == '5':
                print('Staging verified. Cancelling the pending setup now...')
                cancelled = work / 'SYSTEM-cancelled'
                before, _ = vm_system_edit(changed, base.registry_restore(), None, cancelled)
                base.inspect_staged_setup(before)
                write_files(disk, partition, {}, cancelled, ('MacAccountSetup.cmd', 'MacAccountSetup.ps1', 'MacAccountSetup-restore.reg', 'MacAccountSetup-pending.txt'))
                validate_root(root, {}, ('MacAccountSetup.cmd', 'MacAccountSetup.ps1', 'MacAccountSetup-restore.reg', 'MacAccountSetup-pending.txt'), cancelled, backup)
                print('TEST COMPLETE: setup staged and cancelled; no account will be created by this test.')
            elif mode == '6':
                print('Admin password change staged. Windows will set it at the next boot; removal was cancelled.')
            elif mode == '4' and pending:
                print('Pending setup cancelled; no account was created by this tool.')
            elif mode == '4':
                print('Undo staged. Windows will remove the recorded accounts at the next boot.')
            else:
                print('Account creation staged. Windows will create the selected accounts at the next boot.')


if __name__ == '__main__':
    try:
        main()
    except (base.ToolError, subprocess.TimeoutExpired, PermissionError, KeyboardInterrupt) as exc:
        print(f'\nStopped: {exc}', file=sys.stderr)
        sys.exit(1)
