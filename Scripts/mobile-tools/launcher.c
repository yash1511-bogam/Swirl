// yt-dlp as a program for Android, where Python comes as a library. The app's native library folder is the only place
// Android runs programs from, so everything lies side by side there, named like libraries:
//   libytdlp.so      this
//   libmodules.so    a zip with Python's own modules and yt-dlp, compiled
//   libpy.<name>.so  Python's modules that are written in C
// Usage: libytdlp.so [--modules <newer yt-dlp>] <yt-dlp's arguments>
// In the process that Android isolates for it (ytdlp-sandbox.c), SWIRL_BROKER names its channel to the app, and
// swirl_isolated.py, from libmodules.so, takes the place of what Python can't do there before yt-dlp starts.
#include <Python.h>
#include <libgen.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static const char *start =
  "import sys\n"
  "from importlib.machinery import ExtensionFileLoader, ModuleSpec\n"
  "class Native:\n"
  "  def find_spec(name, path=None, target=None):\n"
  "    file = f'{sys.exec_prefix}/libpy.{name}.so'\n"
  "    try: open(file, 'rb').close()\n"
  "    except OSError: return None\n"
  "    return ModuleSpec(name, ExtensionFileLoader(name, file), origin=file)\n"
  "sys.meta_path.insert(0, Native)\n"
  "import os\n"
  "if 'SWIRL_BROKER' in os.environ: import swirl_isolated\n"
  "import yt_dlp\n"
  "yt_dlp.main(sys.argv[1:])\n";

int main(int argc, char **argv) {
  char path[PATH_MAX], modules[PATH_MAX + 32];
  ssize_t length = readlink("/proc/self/exe", path, sizeof path - 1);
  if (length < 0) return 1;
  path[length] = 0;
  char *folder = dirname(path);
  snprintf(modules, sizeof modules, "%s/libmodules.so", folder);
  const char *newer = argc > 2 && !strcmp(argv[1], "--modules") ? argv[2] : NULL;
  if (newer) {
    argv[2] = argv[0];
    argv += 2;
    argc -= 2;
  }

  PyConfig config;
  PyConfig_InitIsolatedConfig(&config);
  config.site_import = 0;
  config.write_bytecode = 0;
  // An interrupt lets yt-dlp stop FFmpeg and keep what it has.
  config.install_signal_handlers = 1;
  config.module_search_paths_set = 1;
  PyStatus status = PyConfig_SetBytesArgv(&config, argc, argv);
#define TRY(step) if (!PyStatus_Exception(status)) status = step
  TRY(PyConfig_SetBytesString(&config, &config.prefix, folder));
  TRY(PyConfig_SetBytesString(&config, &config.exec_prefix, folder));
  TRY(PyConfig_SetBytesString(&config, &config.base_prefix, folder));
  TRY(PyConfig_SetBytesString(&config, &config.base_exec_prefix, folder));
  TRY(PyConfig_SetBytesString(&config, &config.executable, path));
  for (int i = 0; i < 2 && !PyStatus_Exception(status); i++) {
    const char *text = i ? modules : newer;
    if (!text) continue;
    wchar_t *wide = Py_DecodeLocale(text, NULL);
    status = wide ? PyWideStringList_Append(&config.module_search_paths, wide) : PyStatus_NoMemory();
    PyMem_RawFree(wide);
  }
  TRY(Py_InitializeFromConfig(&config));
  PyConfig_Clear(&config);
  if (PyStatus_Exception(status)) Py_ExitStatusException(status);
  int result = PyRun_SimpleString(start);
  if (Py_FinalizeEx() < 0) result = 120;
  return result ? 1 : 0;
}
