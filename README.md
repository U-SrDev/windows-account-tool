# Windows account drive tool

> Source distribution: this repository excludes local Windows registry backups,
> run logs, downloaded ISO images, and third-party native binaries. It is not
> a self-contained application download. The native workflow needs the
> NTFS-3G utilities under `assets/ntfsprogs/bin/` and the `hive_setup` helper
> with its libraries under `assets/`. The helper sources are included;
> dependency build/install instructions are not yet provided.
> Use only on drives you own or have permission to administer.

Double-click **Windows Drive Accounts.app** on the Desktop for the guided Mac
interface. Keep the app and the `windows-account-tool` folder together on the
Desktop. The app walks through drive detection, the account choice, an exact
target review, the Mac password prompt, and a live activity log. It offers the
same test-and-undo and undo choices as the command-line launcher.

Double-click `run.command` with **one** physical Windows drive plugged into the
Mac. The launcher offers:

1. Add `admin` only (local administrator; optional password)
2. Add `Test User` only (local standard user; blank password)
3. Add both
4. Undo an earlier account-tool run
5. Test staging and then cancel before Windows boots

The tool identifies a mounted NTFS Windows partition and backs up its SYSTEM,
SAM, and SECURITY registry files to `backups/` on the Mac. It uses a bundled
native registry tool to edit **a copy** of SYSTEM. The physical drive stays connected to
macOS; no VM or USB passthrough is used. A bundled NTFS-3G utility writes the verified
setup files and SYSTEM hive to the unmounted Windows partition. This requires
your **Mac administrator password in Terminal**. Do not send that password to
anyone. The tool does not format the drive or erase other files.

The account setup runs only on the **next Windows boot on a PC**. Let Windows
finish and restart once. Then try the selected local account. The tool does not
change BitLocker, domain restrictions, or the PC's BIOS password. It refuses a
dirty or hibernated NTFS volume.

If Windows left an unclean NTFS journal, the app runs `ntfsfix` and verifies
write access before proceeding. If Windows only scheduled a disk check, the
app retries its own file writes with NTFS-3G's force option. It does not
format the drive. Keep a separate recovery image available because NTFS
repair can discard changes Windows had not fully written.

If it reports that Windows did not leave the partition ready for writing,
boot the drive in Windows and perform a full shutdown. From Command Prompt,
`shutdown /s /f /t 0` shuts Windows down fully; save open work
first. Then reconnect the drive to the Mac and run the tool again.

## Undo

Before Windows boots, Undo restores the three original setup values and removes
the tool's pending files. After Windows creates the accounts, Undo checks the
recorded names and Windows SIDs, then stages their removal at the next boot.
It keeps user profile files and logs. Other Windows changes made after creation
are not rolled back. If its account record is missing or a SID changed, it
refuses to remove the account.

## Admin password

Press Return at the password prompt for a blank `admin` password, or enter a
password twice. A password set this way is recoverably encoded in a one-time
setup file on the Windows drive until the first boot. The setup script tries to
delete that file afterward, but deleted data may remain recoverable. For a
sensitive password, create `admin` with a blank password and set a new one
after signing in to Windows.

## Test status

On November 10, 2026, the Desktop app staged Admin-only setup on the 128 GB
SSK and verified the setup files and SYSTEM hive by reading them back. Windows
has not yet booted this physical drive, so account creation and sign-in have
not yet been confirmed. The native registry tool also edited and restored a
copy of this drive's SYSTEM hive. The undo action remains available in the app.

The NTFS-3G utility was built from the official 2026.9.28 source. Its source
and license are available at https://github.com/tuxera/ntfs-3g. The bundled
`ntfs_remove` source is `ntfs_remove.c` in this folder.

The early NTFS check uses NTFS-3G's read/write mountability probe. The native
registry tool's source is `hive_setup.c`; it uses libhivex from libguestfs.
