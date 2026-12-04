#!/bin/bash
set -euo pipefail

mountpoint=/mnt/mac-account-target
state=/tmp/mac-account-target-partition
mkdir -p "$mountpoint"

import_system_reg() {
  local hive="$1" patch="$2" status
  set +e
  reged -I -C "$hive" 'HKEY_LOCAL_MACHINE\SYSTEM' "$patch" > /tmp/mac-account-reged-import.log 2>&1
  status=$?
  set -e
  cat /tmp/mac-account-reged-import.log
  [[ "$status" == 0 || "$status" == 2 ]] || return "$status"
  grep -q 'operation SUCCEEDED!' /tmp/mac-account-reged-import.log
  grep -q '3 values total' /tmp/mac-account-reged-import.log
}

case "${1:-}" in
  inspect)
    disk="${2:?missing disk}"
    [[ "$disk" =~ ^/dev/(sd[a-z]+|nvme[0-9]+n[0-9]+)$ ]] || exit 10
    [[ "$(lsblk -dnro TYPE "$disk")" == disk ]] || exit 11
    candidates=()
    while read -r partition type fstype; do
      [[ "$type" == part ]] || continue
      if [[ "${fstype,,}" == *bitlocker* ]]; then
        echo "BitLocker partition found; refusing to continue" >&2
        exit 12
      fi
      [[ "${fstype,,}" == ntfs ]] || continue
      if ! ntfs-3g -o ro "$partition" "$mountpoint" 2>/tmp/mac-account-mount-error; then
        cat /tmp/mac-account-mount-error >&2
        exit 13
      fi
      if [[ -f "$mountpoint/Windows/System32/config/SYSTEM" && \
            -f "$mountpoint/Windows/System32/config/SAM" && \
            -f "$mountpoint/Windows/System32/config/SECURITY" ]]; then
        candidates+=("$partition")
      fi
      umount "$mountpoint"
    done < <(lsblk -rno PATH,TYPE,FSTYPE "$disk")
    [[ ${#candidates[@]} -eq 1 ]] || { echo "Expected one Windows partition; found ${#candidates[@]}" >&2; exit 14; }
    partition="${candidates[0]}"
    ntfs-3g -o ro "$partition" "$mountpoint"
    printf '%s\n' "$partition" > "$state"
    reged -x "$mountpoint/Windows/System32/config/SYSTEM" 'HKEY_LOCAL_MACHINE\SYSTEM' Setup /tmp/mac-account-setup-before.reg >/dev/null
    echo "WINDOWS_PARTITION=$partition"
    [[ -f "$mountpoint/MacAccountSetup-pending.txt" ]] && echo 'PENDING=1' || echo 'PENDING=0'
    [[ -f "$mountpoint/MacAccountSetup-created.json" ]] && echo 'CREATED=1' || echo 'CREATED=0'
    [[ -f "$mountpoint/MacAccountSetup-undone.json" ]] && echo 'UNDONE=1' || echo 'UNDONE=0'
    ;;
  create)
    partition="$(cat "$state")"
    [[ "$partition" == "${2:?missing partition}" ]] || exit 20
    [[ -f /tmp/MacAccountSetup.cmd && -f /tmp/MacAccountSetup.ps1 && -f /tmp/MacAccountSetup-restore.reg && -f /tmp/MacAccountSetup-pending.txt && -f /tmp/mac-account-setup-edit.reg ]] || exit 21
    umount "$mountpoint"
    ntfs-3g -o rw "$partition" "$mountpoint"
    [[ ! -e "$mountpoint/MacAccountSetup.cmd" && ! -e "$mountpoint/MacAccountSetup.ps1" && ! -e "$mountpoint/MacAccountSetup-restore.reg" && ! -e "$mountpoint/MacAccountSetup-pending.txt" && ! -e "$mountpoint/MacAccountSetup-created.json" && ! -e "$mountpoint/MacAccountSetup-undone.json" ]] || { echo "Old account-tool files already exist" >&2; exit 22; }
    cp /tmp/MacAccountSetup.cmd "$mountpoint/MacAccountSetup.cmd"
    cp /tmp/MacAccountSetup.ps1 "$mountpoint/MacAccountSetup.ps1"
    cp /tmp/MacAccountSetup-restore.reg "$mountpoint/MacAccountSetup-restore.reg"
    cp /tmp/MacAccountSetup-pending.txt "$mountpoint/MacAccountSetup-pending.txt"
    chmod 0644 "$mountpoint/MacAccountSetup.cmd" "$mountpoint/MacAccountSetup.ps1" "$mountpoint/MacAccountSetup-restore.reg" "$mountpoint/MacAccountSetup-pending.txt"
    sync
    import_system_reg "$mountpoint/Windows/System32/config/SYSTEM" /tmp/mac-account-setup-edit.reg
    reged -x "$mountpoint/Windows/System32/config/SYSTEM" 'HKEY_LOCAL_MACHINE\SYSTEM' Setup /tmp/mac-account-setup-after.reg >/dev/null
    sync
    umount "$mountpoint"
    echo 'STAGED_OK'
    ;;
  cancel)
    partition="$(cat "$state")"
    [[ "$partition" == "${2:?missing partition}" ]] || exit 30
    [[ -f "$mountpoint/MacAccountSetup-pending.txt" && ! -e "$mountpoint/MacAccountSetup-created.json" ]] || { echo 'Pending marker is absent or accounts were already created' >&2; exit 31; }
    grep -qx 'Windows Account Drive Tool v1' "$mountpoint/MacAccountSetup-pending.txt" || exit 32
    umount "$mountpoint"
    ntfs-3g -o rw "$partition" "$mountpoint"
    import_system_reg "$mountpoint/Windows/System32/config/SYSTEM" /tmp/mac-account-setup-restore-offline.reg
    reged -x "$mountpoint/Windows/System32/config/SYSTEM" 'HKEY_LOCAL_MACHINE\SYSTEM' Setup /tmp/mac-account-setup-after.reg >/dev/null
    grep -qi '^"CmdLine"=""' /tmp/mac-account-setup-after.reg
    grep -qi '^"SetupType"=dword:00000000' /tmp/mac-account-setup-after.reg
    grep -qi '^"SystemSetupInProgress"=dword:00000000' /tmp/mac-account-setup-after.reg
    rm "$mountpoint/MacAccountSetup.cmd" "$mountpoint/MacAccountSetup.ps1" "$mountpoint/MacAccountSetup-restore.reg" "$mountpoint/MacAccountSetup-pending.txt"
    sync
    umount "$mountpoint"
    echo 'CANCELLED_OK'
    ;;
  undo)
    partition="$(cat "$state")"
    [[ "$partition" == "${2:?missing partition}" ]] || exit 40
    [[ -f "$mountpoint/MacAccountSetup-created.json" && ! -e "$mountpoint/MacAccountSetup-pending.txt" ]] || { echo 'Created-account marker is absent or setup is still pending' >&2; exit 41; }
    [[ ! -e "$mountpoint/MacAccountUndo.cmd" && ! -e "$mountpoint/MacAccountUndo.ps1" && ! -e "$mountpoint/MacAccountUndo-restore.reg" ]] || exit 42
    umount "$mountpoint"
    ntfs-3g -o rw "$partition" "$mountpoint"
    cp /tmp/MacAccountUndo.cmd "$mountpoint/MacAccountUndo.cmd"
    cp /tmp/MacAccountUndo.ps1 "$mountpoint/MacAccountUndo.ps1"
    cp /tmp/MacAccountUndo-restore.reg "$mountpoint/MacAccountUndo-restore.reg"
    sync
    import_system_reg "$mountpoint/Windows/System32/config/SYSTEM" /tmp/mac-account-setup-edit.reg
    reged -x "$mountpoint/Windows/System32/config/SYSTEM" 'HKEY_LOCAL_MACHINE\SYSTEM' Setup /tmp/mac-account-setup-after.reg >/dev/null
    sync
    umount "$mountpoint"
    echo 'UNDO_STAGED_OK'
    ;;
  cleanup)
    mountpoint -q "$mountpoint" && umount "$mountpoint" || true
    ;;
  *) echo 'Usage: guest_helper.sh inspect DISK | create PARTITION | cancel PARTITION | undo PARTITION | cleanup' >&2; exit 2;;
esac
