// yt-dlp inside the iOS app: starts Python once, and runs inside.py's main for every use. SwirlTools.framework holds
// this, next to Python.framework and FFmpeg.framework. The app loads it when it's first needed.
#include <JavaScriptCore/JavaScriptCore.h>
#include <Python.h>
#include <dlfcn.h>
#include <libgen.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define EXPORT __attribute__((visibility("default")))
extern int swirl_ffmpeg_run(const void *who, int argc, char **argv, int out, int err, int (*stopped)(const void *who));
extern void swirl_ffmpeg_cancel(const void *who);

// MARK: What inside.py can use

typedef struct { atomic_int is_stopped; } job;

static void job_free(PyObject *capsule) { free(PyCapsule_GetPointer(capsule, "job")); }
static job *job_from(PyObject *capsule) { return PyCapsule_GetPointer(capsule, "job"); }
static int job_stopped(const void *who) { return atomic_load(&((job *)who)->is_stopped); }

static PyObject *new_job(PyObject *self, PyObject *unused) { return PyCapsule_New(calloc(1, sizeof(job)), "job", job_free); }

static PyObject *cancel(PyObject *self, PyObject *capsule) {
  job *job = job_from(capsule);
  if (!job) return NULL;
  atomic_store(&job->is_stopped, 1);
  swirl_ffmpeg_cancel(job);
  Py_RETURN_NONE;
}

// The arguments as C strings, which live as long as `list` does.
static char **strings(PyObject *list, int *count) {
  *count = (int)PyList_Size(list);
  char **result = *count < 1 ? NULL : calloc(*count + 1, sizeof(char *));
  for (int i = 0; result && i < *count; i++) {
    result[i] = PyBytes_AsString(PyList_GetItem(list, i));
    if (!result[i]) {
      free(result);
      return NULL;
    }
  }
  return result;
}

static PyObject *ffmpeg(PyObject *self, PyObject *arguments) {
  PyObject *capsule, *list;
  int out, err, count, code;
  if (!PyArg_ParseTuple(arguments, "OO!ii", &capsule, &PyList_Type, &list, &out, &err)) return NULL;
  job *job = job_from(capsule);
  char **values = job ? strings(list, &count) : NULL;
  if (!values) return PyErr_Occurred() ? NULL : PyErr_NoMemory();
  Py_BEGIN_ALLOW_THREADS
  code = swirl_ffmpeg_run(job, count, values, out, err, job_stopped);
  Py_END_ALLOW_THREADS
  free(values);
  return PyLong_FromLong(code);
}

static void print_to(int fd, JSContextRef context, JSValueRef value) {
  JSStringRef text = JSValueToStringCopy(context, value, NULL);
  if (!text) return;
  size_t size = JSStringGetMaximumUTF8CStringSize(text);
  char *bytes = malloc(size);
  if (bytes) {
    size = JSStringGetUTF8CString(text, bytes, size);
    for (size_t done = 0; done + 1 < size;) {
      ssize_t part = write(fd, bytes + done, size - 1 - done);
      if (part <= 0) break;
      done += part;
    }
  }
  free(bytes);
  JSStringRelease(text);
}

static JSValueRef print(JSContextRef context, JSObjectRef function, JSObjectRef self, size_t count, const JSValueRef values[], JSValueRef *error) {
  int fd = (int)(intptr_t)JSObjectGetPrivate(JSContextGetGlobalObject(context));
  for (size_t i = 0; i < count; i++) {
    if (i) write(fd, " ", 1);
    print_to(fd, context, values[i]);
  }
  write(fd, "\n", 1);
  return JSValueMakeUndefined(context);
}

// Runs a script from a site in the system's JavaScript engine, which gives it nothing but `print`: no network, no files.
static PyObject *script(PyObject *self, PyObject *arguments) {
  PyObject *capsule, *list;
  int out, err, count, code = 1;
  if (!PyArg_ParseTuple(arguments, "OO!ii", &capsule, &PyList_Type, &list, &out, &err)) return NULL;
  char **values = strings(list, &count);
  if (!values) return PyErr_Occurred() ? NULL : PyErr_NoMemory();
  Py_BEGIN_ALLOW_THREADS
  FILE *file = count == 3 && !strcmp(values[1], "--script") ? fopen(values[2], "rb") : NULL;
  if (file) {
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    rewind(file);
    char *source = malloc(size + 1);
    source[fread(source, 1, size, file)] = 0;
    fclose(file);
    JSClassDefinition definition = kJSClassDefinitionEmpty;
    JSClassRef type = JSClassCreate(&definition);
    JSGlobalContextRef context = JSGlobalContextCreate(type);
    JSObjectRef global = JSContextGetGlobalObject(context);
    JSObjectSetPrivate(global, (void *)(intptr_t)out);
    JSStringRef name = JSStringCreateWithUTF8CString("print");
    JSObjectSetProperty(context, global, name, JSObjectMakeFunctionWithCallback(context, name, print), kJSPropertyAttributeNone, NULL);
    JSStringRelease(name);
    JSStringRef quiet = JSStringCreateWithUTF8CString("globalThis.console={log:print,error(){},warn(){},info(){},debug(){}};");
    JSStringRef text = JSStringCreateWithUTF8CString(source);
    JSValueRef problem = NULL;
    JSEvaluateScript(context, quiet, NULL, NULL, 1, NULL);
    JSEvaluateScript(context, text, NULL, NULL, 1, &problem);
    if (problem) print_to(err, context, problem);
    code = problem ? 1 : 0;
    JSStringRelease(quiet);
    JSStringRelease(text);
    JSGlobalContextRelease(context);
    JSClassRelease(type);
    free(source);
  } else {
    // What yt-dlp looks at to see what it's dealing with.
    dprintf(out, "QuickJS-ng version 0.19.0\n");
  }
  Py_END_ALLOW_THREADS
  free(values);
  return PyLong_FromLong(code);
}

static PyMethodDef methods[] = {
  {"job", new_job, METH_NOARGS, NULL}, {"cancel", cancel, METH_O, NULL}, {"ffmpeg", ffmpeg, METH_VARARGS, NULL}, {"script", script, METH_VARARGS, NULL}, {0}};
static struct PyModuleDef module = {PyModuleDef_HEAD_INIT, "_swirl", NULL, -1, methods};
static PyObject *make_module(void) { return PyModule_Create(&module); }

// MARK: Starting

static pthread_once_t once = PTHREAD_ONCE_INIT;
static char modules[PATH_MAX], folder[PATH_MAX];
static PyObject *entry;
static char problem[512];

static const char *finder =
  "import sys\n"
  "from importlib.machinery import ExtensionFileLoader, ModuleSpec\n"
  "class Native:\n"
  "  def find_spec(name, path=None, target=None):\n"
  "    file = f'{sys.exec_prefix}/py-{name.strip(\"_\")}.framework/py-{name.strip(\"_\")}'\n"
  "    try: open(file, 'rb').close()\n"
  "    except OSError: return None\n"
  "    return ModuleSpec(name, ExtensionFileLoader(name, file), origin=file)\n"
  "sys.meta_path.insert(0, Native)\n";

static void start(void) {
  Dl_info info;
  char path[PATH_MAX];
  if (!dladdr((void *)start, &info)) return;
  strlcpy(path, info.dli_fname, sizeof path);
  // …/Frameworks/SwirlTools.framework/SwirlTools
  strlcpy(folder, dirname(dirname(path)), sizeof folder);
  PyImport_AppendInittab("_swirl", make_module);
  PyConfig config;
  PyConfig_InitIsolatedConfig(&config);
  config.site_import = 0;
  config.write_bytecode = 0;
  config.install_signal_handlers = 0;
  config.module_search_paths_set = 1;
  PyStatus status = PyConfig_SetBytesString(&config, &config.prefix, folder);
#define TRY(step) if (!PyStatus_Exception(status)) status = step
  TRY(PyConfig_SetBytesString(&config, &config.exec_prefix, folder));
  TRY(PyConfig_SetBytesString(&config, &config.base_prefix, folder));
  TRY(PyConfig_SetBytesString(&config, &config.base_exec_prefix, folder));
  // Threads belong to the run that started them.
  TRY(PyWideStringList_Append(&config.xoptions, L"thread_inherit_context=1"));
  wchar_t *wide = Py_DecodeLocale(modules, NULL);
  TRY(PyWideStringList_Append(&config.module_search_paths, wide));
  PyMem_RawFree(wide);
  TRY(Py_InitializeFromConfig(&config));
  PyConfig_Clear(&config);
  if (PyStatus_Exception(status)) {
    snprintf(problem, sizeof problem, "ERROR: Python didn't start: %s", status.err_msg ? status.err_msg : "");
    return;
  }
  if (PyRun_SimpleString(finder) == 0) {
    PyObject *inside = PyImport_ImportModule("inside");
    if (inside) entry = PyObject_GetAttrString(inside, "main");
  }
  if (!entry) {
    PyErr_Print();
    snprintf(problem, sizeof problem, "ERROR: yt-dlp didn't load.");
  }
  PyEval_SaveThread();
}

typedef struct {
  int (*stopped)(void *context);
  void *context;
  unsigned long thread;
  atomic_int is_over;
} watch;

// Asks whether to stop, and then interrupts the run the way Control-C would.
static void *keep_watch(void *data) {
  watch *w = data;
  while (!atomic_load(&w->is_over)) {
    usleep(200000);
    if (atomic_load(&w->is_over) || !w->stopped(w->context)) continue;
    PyGILState_STATE state = PyGILState_Ensure();
    if (!atomic_load(&w->is_over)) PyThreadState_SetAsyncExc(w->thread, PyExc_KeyboardInterrupt);
    PyGILState_Release(state);
    // Once more if it's still going in a while, in case something swallowed it.
    for (int i = 0; i < 25 && !atomic_load(&w->is_over); i++) usleep(200000);
  }
  return NULL;
}

/// Runs yt-dlp with these arguments. `resources` has modules.zip and cacert.pem.
EXPORT int swirl_ytdlp(
  const char *resources, int argc, const char *const *argv, int out, int err, int (*stopped)(void *context), void *context) {
  if (!modules[0]) {
    char certificates[PATH_MAX];
    snprintf(certificates, sizeof certificates, "%s/cacert.pem", resources);
    setenv("SSL_CERT_FILE", certificates, 1);
    snprintf(modules, sizeof modules, "%s/modules.zip", resources);
  }
  pthread_once(&once, start);
  if (!entry) {
    dprintf(err, "%s\n", problem);
    return 1;
  }
  PyGILState_STATE state = PyGILState_Ensure();
  PyObject *list = PyList_New(0);
  for (int i = 0; i < argc; i++) {
    PyObject *text = PyUnicode_DecodeFSDefault(argv[i]);
    PyList_Append(list, text);
    Py_XDECREF(text);
  }
  watch w = {stopped, context, PyThread_get_thread_ident(), 0};
  pthread_t watcher;
  pthread_create(&watcher, NULL, keep_watch, &w);
  PyObject *answer = PyObject_CallFunction(entry, "Oii", list, out, err);
  atomic_store(&w.is_over, 1);
  // One that came just now has nothing left to interrupt.
  PyThreadState_SetAsyncExc(w.thread, NULL);
  int code = answer ? (int)PyLong_AsLong(answer) : 1;
  if (PyErr_Occurred()) PyErr_Clear();
  Py_XDECREF(answer);
  Py_XDECREF(list);
  Py_BEGIN_ALLOW_THREADS
  pthread_join(watcher, NULL);
  Py_END_ALLOW_THREADS
  PyGILState_Release(state);
  return code;
}

// FFmpeg on its own, for joining picture and sound on their way to the cloud.
typedef struct { int (*stopped)(void *context); void *context; atomic_int is_over; } ffmpeg_watch;
static int ffmpeg_stopped(const void *who) { ffmpeg_watch *w = (void *)who; return w->stopped(w->context); }
static void *watch_ffmpeg(void *data) {
  ffmpeg_watch *w = data;
  while (!atomic_load(&w->is_over)) {
    usleep(200000);
    if (!atomic_load(&w->is_over) && w->stopped(w->context)) swirl_ffmpeg_cancel(w);
  }
  return NULL;
}

EXPORT int swirl_ffmpeg(int argc, const char *const *argv, int err, int (*stopped)(void *context), void *context) {
  ffmpeg_watch w = {stopped, context, 0};
  pthread_t watcher;
  pthread_create(&watcher, NULL, watch_ffmpeg, &w);
  char **all = calloc(argc + 2, sizeof(char *));
  all[0] = "ffmpeg";
  memcpy(all + 1, argv, argc * sizeof(char *));
  int code = swirl_ffmpeg_run(&w, argc + 1, all, err, err, ffmpeg_stopped);
  free(all);
  atomic_store(&w.is_over, 1);
  pthread_join(watcher, NULL);
  return code;
}
