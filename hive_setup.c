#include <hivex.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void fail(const char *message) { fprintf(stderr, "%s\n", message); exit(1); }

static hive_value_h get_value(hive_h *h, hive_node_h node, const char *name) {
  hive_value_h value = hivex_node_get_value(h, node, name);
  if (!value) fail("Missing Windows Setup registry value.");
  return value;
}

static void inspect(hive_h *h, hive_node_h node) {
  hive_value_h cmd = get_value(h, node, "CmdLine");
  char *text = hivex_value_string(h, cmd);
  if (!text) fail("Cannot read CmdLine.");
  printf("\"CmdLine\"=\"");
  for (const char *p = text; *p; ++p) {
    if (*p == '\\' || *p == '"') putchar('\\');
    putchar(*p);
  }
  printf("\"\n");
  free(text);
  const char *names[] = {"SetupType", "SystemSetupInProgress"};
  for (int i = 0; i < 2; ++i) {
    hive_value_h value = get_value(h, node, names[i]);
    int32_t number = hivex_value_dword(h, value);
    if (number < 0) fail("Cannot read Windows Setup DWORD.");
    printf("\"%s\"=dword:%08x\n", names[i], (unsigned)number);
  }
}

static void set_string(hive_h *h, hive_node_h node, const char *name, const char *text) {
  size_t n = strlen(text), bytes = (n + 1) * 2;
  char *utf16 = calloc(1, bytes);
  if (!utf16) fail("Out of memory.");
  for (size_t i = 0; i < n; ++i) utf16[i * 2] = text[i];
  hive_set_value value = {(char *)name, hive_t_REG_SZ, bytes, utf16};
  if (hivex_node_set_value(h, node, &value, 0) < 0) fail("Cannot set CmdLine.");
  free(utf16);
}

static void set_dword(hive_h *h, hive_node_h node, const char *name, uint32_t number) {
  char data[4];
  for (int i = 0; i < 4; ++i) data[i] = (number >> (i * 8)) & 0xff;
  hive_set_value value = {(char *)name, hive_t_REG_DWORD, 4, data};
  if (hivex_node_set_value(h, node, &value, 0) < 0) fail("Cannot set Windows Setup DWORD.");
}

int main(int argc, char **argv) {
  if (argc != 3 && argc != 5) fail("Usage: hive_setup inspect SOURCE | edit SOURCE DEST COMMAND|restore");
  int editing = strcmp(argv[1], "edit") == 0;
  if ((!editing && (argc != 3 || strcmp(argv[1], "inspect") != 0)) ||
      (editing && argc != 5)) fail("Invalid hive_setup arguments.");
  hive_h *h = hivex_open(argv[2], editing ? HIVEX_OPEN_WRITE : 0);
  if (!h) fail("Cannot open Windows SYSTEM hive.");
  hive_node_h root = hivex_root(h);
  hive_node_h setup = root ? hivex_node_get_child(h, root, "Setup") : 0;
  if (!setup) fail("Cannot find Windows Setup registry key.");
  if (!editing) {
    inspect(h, setup);
  } else {
    const char *command = argv[4];
    char cmdline[256];
    if (strcmp(command, "restore") == 0) {
      cmdline[0] = '\0';
    } else {
      if (strcmp(command, "MacAccountSetup.cmd") != 0 && strcmp(command, "MacAccountUndo.cmd") != 0)
        fail("Unexpected setup command.");
      snprintf(cmdline, sizeof(cmdline), "cmd.exe /c %%SystemDrive%%\\%s", command);
    }
    set_string(h, setup, "CmdLine", cmdline);
    uint32_t state = strcmp(command, "restore") == 0 ? 0 : 1;
    set_dword(h, setup, "SetupType", state);
    set_dword(h, setup, "SystemSetupInProgress", state);
    if (hivex_commit(h, argv[3], 0) < 0) fail("Cannot save modified SYSTEM hive.");
  }
  if (hivex_close(h) < 0) fail("Cannot close SYSTEM hive.");
  return 0;
}
