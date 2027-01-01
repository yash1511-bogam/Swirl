// Starts FFmpeg inside Android's isolated process, for ToolService.kt: with exactly the descriptors it's handed, at the
// numbers it expects them, and nothing else of the process. Java can only pass on three, so this is native.
// Built as libtoolsandbox.so by pack-android.sh.
#include <errno.h>
#include <fcntl.h>
#include <jni.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

static void release(char **list) {
  for (char **item = list; item && *item; item++) free(*item);
  free(list);
}

// A copy that ends with NULL, as execve wants it. The texts come as bytes: Java's own conversion would change characters
// outside its first plane, such as those in many titles.
static char **strings(JNIEnv *env, jobjectArray array) {
  jsize count = array ? (*env)->GetArrayLength(env, array) : 0;
  char **list = calloc((size_t)count + 1, sizeof *list);
  for (jsize i = 0; list && i < count; i++) {
    jbyteArray item = (*env)->GetObjectArrayElement(env, array, i);
    jsize length = item ? (*env)->GetArrayLength(env, item) : 0;
    char *text = item ? malloc((size_t)length + 1) : NULL;
    if (text) {
      (*env)->GetByteArrayRegion(env, item, 0, length, (jbyte *)text);
      text[length] = 0;
      if (memchr(text, 0, (size_t)length)) {
        free(text);
        text = NULL;
      }
    }
    if (item) (*env)->DeleteLocalRef(env, item);
    list[i] = text;
    if (!text) {
      release(list);
      return NULL;
    }
  }
  return list;
}

// Returns the new process's number, or a negative error number.
JNIEXPORT jint JNICALL Java_app_swirl_bridge_ToolNative_spawn(
  JNIEnv *env, jobject self, jstring jpath, jobjectArray jarguments, jobjectArray jenvironment, jintArray jtargets, jintArray jdescriptors) {
  jsize count = (*env)->GetArrayLength(env, jtargets);
  if (count != (*env)->GetArrayLength(env, jdescriptors) || count > 64) return -EINVAL;
  const char *path = (*env)->GetStringUTFChars(env, jpath, NULL);
  char **arguments = strings(env, jarguments), **environment = strings(env, jenvironment);
  jint targets[64], descriptors[64];
  (*env)->GetIntArrayRegion(env, jtargets, 0, count, targets);
  (*env)->GetIntArrayRegion(env, jdescriptors, 0, count, descriptors);

  // Everything the child does after fork has to be safe there, so whatever needs memory or the limits is done before.
  struct rlimit limit;
  int highest = getrlimit(RLIMIT_NOFILE, &limit) == 0 && limit.rlim_cur < 65536 ? (int)limit.rlim_cur : 65536;
  int top = 0, problem = 0;
  for (jsize i = 0; i < count; i++) {
    if (targets[i] < 0 || targets[i] > 1023 || descriptors[i] < 0) problem = EINVAL;
    if (targets[i] >= top) top = targets[i] + 1;
    if (descriptors[i] >= top) top = descriptors[i] + 1;
  }
  char *isKept = calloc((size_t)highest, 1);
  if (!path || !arguments || !environment || !isKept || top + count >= highest) problem = problem ? problem : ENOMEM;
  for (jsize i = 0; !problem && i < count; i++) isKept[targets[i]] = 1;

  pid_t parent = getpid(), child = problem ? -1 : fork();
  if (child == 0) {
    // It ends with this process, also when this one is killed.
    prctl(PR_SET_PDEATHSIG, SIGKILL);
    if (getppid() != parent) _exit(127);
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    struct sigaction standard = {.sa_handler = SIG_DFL};
    for (int number = 1; number < 65; number++) {
      if (number != SIGKILL && number != SIGSTOP) sigaction(number, &standard, NULL);
    }
    // Out of the way first, since one may sit where another goes.
    int moved[64];
    for (jsize i = 0; i < count; i++) {
      moved[i] = fcntl(descriptors[i], F_DUPFD, top + (int)i);
      if (moved[i] < 0) _exit(127);
    }
    for (jsize i = 0; i < count; i++) {
      if (dup2(moved[i], targets[i]) < 0) _exit(127);
    }
    for (int fd = 0; fd < highest; fd++) {
      if (!isKept[fd]) close(fd);
    }
    execve(path, arguments, environment);
    _exit(127);
  }
  if (child < 0 && !problem) problem = errno;
  free(isKept);
  release(arguments);
  release(environment);
  if (path) (*env)->ReleaseStringUTFChars(env, jpath, path);
  return problem ? -problem : child;
}

// How the process ended, as waitpid says it, or a negative error number.
JNIEXPORT jint JNICALL Java_app_swirl_bridge_ToolNative_await(JNIEnv *env, jobject self, jint pid) {
  int status = 0;
  while (waitpid(pid, &status, 0) < 0) {
    if (errno != EINTR) return -errno;
  }
  return status;
}

JNIEXPORT jint JNICALL Java_app_swirl_bridge_ToolNative_signal(JNIEnv *env, jobject self, jint pid, jint number) {
  return pid > 0 && kill(pid, number) == 0 ? 0 : -errno;
}
