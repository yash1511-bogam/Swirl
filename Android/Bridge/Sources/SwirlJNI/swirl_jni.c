// The part of the bridge that speaks JNI. See app.swirl.bridge.SwirlNative.
#include "swirl_jni.h"
#include <jni.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static JavaVM *vm;
static pthread_key_t attached;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static jobject listener;
static jmethodID on_event, wrap, unwrap_key;

static void detach(void *unused) { (*vm)->DetachCurrentThread(vm); }

JNIEXPORT jint JNI_OnLoad(JavaVM *java, void *reserved) {
  vm = java;
  pthread_key_create(&attached, detach);
  return JNI_VERSION_1_6;
}

// Swift's threads aren't known to Java until they attach. They stay attached until they end.
static JNIEnv *environment(void) {
  JNIEnv *env = NULL;
  if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) == JNI_OK) return env;
  if ((*vm)->AttachCurrentThreadAsDaemon(vm, &env, NULL) != JNI_OK) return NULL;
  pthread_setspecific(attached, env);
  return env;
}

static jobject current(JNIEnv *env) {
  pthread_mutex_lock(&lock);
  jobject object = listener ? (*env)->NewLocalRef(env, listener) : NULL;
  pthread_mutex_unlock(&lock);
  return object;
}

static jbyteArray array(JNIEnv *env, const uint8_t *bytes, size_t count) {
  jbyteArray result = (*env)->NewByteArray(env, (jsize)count);
  if (result) (*env)->SetByteArrayRegion(env, result, 0, (jsize)count, (const jbyte *)bytes);
  return result;
}

static uint8_t *copy(JNIEnv *env, jbyteArray array, size_t *count) {
  *count = (*env)->GetArrayLength(env, array);
  uint8_t *bytes = malloc(*count + 1);
  (*env)->GetByteArrayRegion(env, array, 0, (jsize)*count, (jbyte *)bytes);
  bytes[*count] = 0;
  return bytes;
}

void swirl_emit(const char *name, const uint8_t *json, size_t count) {
  JNIEnv *env = environment();
  if (!env) return;
  // Made for each event, because a thread of Swift's never returns to Java, which is when they'd be freed.
  (*env)->PushLocalFrame(env, 8);
  jobject target = current(env);
  if (target) (*env)->CallVoidMethod(env, target, on_event, (*env)->NewStringUTF(env, name), array(env, json, count));
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionDescribe(env);
    (*env)->ExceptionClear(env);
  }
  (*env)->PopLocalFrame(env, NULL);
}

uint8_t *swirl_protect(int unwrap, const uint8_t *key, size_t count, size_t *length) {
  JNIEnv *env = environment();
  if (!env) return NULL;
  uint8_t *result = NULL;
  (*env)->PushLocalFrame(env, 8);
  jobject target = current(env);
  if (target) {
    jbyteArray answer = (*env)->CallObjectMethod(env, target, unwrap ? unwrap_key : wrap, array(env, key, count));
    if ((*env)->ExceptionCheck(env)) {
      (*env)->ExceptionClear(env);
    } else if (answer) {
      result = copy(env, answer, length);
    }
  }
  (*env)->PopLocalFrame(env, NULL);
  return result;
}

JNIEXPORT void JNICALL Java_app_swirl_bridge_SwirlNative_nativeStart(JNIEnv *env, jobject self, jbyteArray options, jobject new_listener) {
  jclass type = (*env)->GetObjectClass(env, new_listener);
  pthread_mutex_lock(&lock);
  on_event = (*env)->GetMethodID(env, type, "event", "(Ljava/lang/String;[B)V");
  wrap = (*env)->GetMethodID(env, type, "wrap", "([B)[B");
  unwrap_key = (*env)->GetMethodID(env, type, "unwrap", "([B)[B");
  if (listener) (*env)->DeleteGlobalRef(env, listener);
  listener = (*env)->NewGlobalRef(env, new_listener);
  pthread_mutex_unlock(&lock);
  if ((*env)->ExceptionCheck(env)) return;
  size_t count;
  uint8_t *bytes = copy(env, options, &count);
  swirl_start(bytes, count);
  free(bytes);
}

JNIEXPORT jbyteArray JNICALL Java_app_swirl_bridge_SwirlNative_nativeCall(JNIEnv *env, jobject self, jstring method, jbyteArray arguments) {
  size_t count, length;
  uint8_t *bytes = copy(env, arguments, &count);
  const char *name = (*env)->GetStringUTFChars(env, method, NULL);
  uint8_t *answer = swirl_call(name, bytes, count, &length);
  (*env)->ReleaseStringUTFChars(env, method, name);
  // It may have held a password.
  memset(bytes, 0, count);
  __asm__ __volatile__("" : : "r"(bytes) : "memory");
  free(bytes);
  jbyteArray result = array(env, answer, length);
  free(answer);
  return result;
}

JNIEXPORT void JNICALL Java_app_swirl_bridge_SwirlNative_nativeStop(JNIEnv *env, jobject self) { swirl_stop(); }

// Dispatch's main queue, where Swift's main actor runs, belongs to the thread that loaded this library. Android's own
// main thread is busy with the interface, so the app gives it another, which stays here for good.
extern int _dispatch_get_main_queue_handle_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *message);

JNIEXPORT void JNICALL Java_app_swirl_bridge_SwirlNative_nativeRun(JNIEnv *env, jobject self) {
  int handle = _dispatch_get_main_queue_handle_4CF();
  while (1) {
    struct pollfd wait = {handle, POLLIN, 0};
    if (poll(&wait, 1, -1) <= 0) continue;
    uint64_t count;
    if (read(handle, &count, sizeof count) < 0) continue;
    _dispatch_main_queue_callback_4CF(NULL);
  }
}
