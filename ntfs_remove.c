/* Remove one ordinary file from an unmounted NTFS volume using libntfs-3g.
 * This is used only for files created by the Windows account tool.
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <ntfs-3g/volume.h>
#include <ntfs-3g/dir.h>
#include <ntfs-3g/inode.h>
#include <ntfs-3g/unistr.h>

int main(int argc, char **argv) {
    ntfs_volume *vol = NULL;
    ntfs_inode *file = NULL, *parent = NULL;
    ntfschar *unicode_name = NULL;
    char *copy = NULL, *slash, *name;
    int name_len, result = 1;

    static const char *allowed[] = {
        "/MacAccountSetup.cmd", "/MacAccountSetup.ps1",
        "/MacAccountSetup-restore.reg", "/MacAccountSetup-pending.txt",
        "/MacAccountUndo.cmd", "/MacAccountUndo.ps1",
        "/MacAccountUndo-restore.reg"
    };
    int permitted = 0;
    if (argc != 3) {
        fprintf(stderr, "Usage: ntfs_remove DEVICE /MacAccount...\n");
        return 2;
    }
    for (size_t i = 0; i < sizeof(allowed) / sizeof(allowed[0]); ++i)
        if (!strcmp(argv[2], allowed[i])) permitted = 1;
    if (!permitted) {
        fprintf(stderr, "Refusing to remove a file outside the account tool's list\n");
        return 2;
    }
    /* The app probes write access first. ntfsfix may leave a scheduled-check
     * flag that requires FORCE even though the NTFS journal is clean. */
    vol = ntfs_mount(argv[1], NTFS_MNT_EXCLUSIVE | NTFS_MNT_RECOVER);
    if (!vol) { perror("ntfs_mount"); return 1; }
    copy = strdup(argv[2]);
    if (!copy) goto done;
    slash = strrchr(copy, '/');
    name = slash + 1;
    if (!*name) goto done;
    name_len = ntfs_mbstoucs(name, &unicode_name);
    if (name_len < 1 || name_len > 255) goto done;
    file = ntfs_pathname_to_inode(vol, NULL, argv[2]);
    if (!file) { perror("file lookup"); goto done; }
    if (file->mft_no < FILE_first_user) {
        fprintf(stderr, "Refusing to remove an NTFS metadata file\n");
        goto done;
    }
    *slash = '\0';
    parent = ntfs_pathname_to_inode(vol, NULL, copy[0] ? copy : "/");
    if (!parent) { perror("parent lookup"); goto done; }
    if (ntfs_delete(vol, argv[2], file, parent, unicode_name, (u8)name_len)) {
        perror("ntfs_delete");
        file = parent = NULL; /* ntfs_delete closes both. */
        goto done;
    }
    file = parent = NULL; /* ntfs_delete closes both. */
    result = 0;
done:
    if (file) ntfs_inode_close(file);
    if (parent) ntfs_inode_close(parent);
    free(unicode_name);
    free(copy);
    if (ntfs_umount(vol, FALSE)) { perror("ntfs_umount"); return 1; }
    return result;
}
