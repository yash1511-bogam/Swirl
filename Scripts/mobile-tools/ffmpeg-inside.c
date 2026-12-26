// Runs ffmpeg's command line inside the app. A program counts on a fresh start: every variable has its first value.
// So before the first run this keeps a copy of all variables in this library, and puts it back before every other.
#include "libavutil/log.h"
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int swirl_ffmpeg_main(int argc, char **argv);
void swirl_ffmpeg_stop(void);
FILE *swirl_out, *swirl_err;
extern const struct mach_header_64 __dso_handle;

// These have a section of their own, which isn't put back.
#define KEPT __attribute__((section("__DATA,__swirl")))
struct part { uint8_t *start, *copy; size_t size; };
static KEPT struct part parts[32] = {{0}};
static KEPT int count = 0;
static KEPT pthread_mutex_t one_at_a_time = PTHREAD_MUTEX_INITIALIZER, state = PTHREAD_MUTEX_INITIALIZER;
static KEPT pthread_t runner = 0;
static KEPT jmp_buf way_out = {0};
static KEPT int result = 0;
// Who's running, so that only they are stopped.
static KEPT const void *current = 0;

static void prepare(void) {
  if (count) {
    for (int i = 0; i < count; i++) memcpy(parts[i].start, parts[i].copy, parts[i].size);
    return;
  }
  const struct mach_header_64 *header = &__dso_handle;
  intptr_t slide = 0;
  const struct load_command *command = (const void *)(header + 1);
  for (uint32_t i = 0; i < header->ncmds; i++, command = (const void *)((const char *)command + command->cmdsize)) {
    if (command->cmd != LC_SEGMENT_64) continue;
    const struct segment_command_64 *segment = (const void *)command;
    if (!strcmp(segment->segname, SEG_TEXT)) slide = (intptr_t)header - (intptr_t)segment->vmaddr;
    if (strcmp(segment->segname, SEG_DATA)) continue;
    const struct section_64 *section = (const void *)(segment + 1);
    for (uint32_t s = 0; s < segment->nsects; s++, section++) {
      uint32_t type = section->flags & SECTION_TYPE;
      // Pointers that the system fills in stay as they are.
      if ((type != S_REGULAR && type != S_ZEROFILL && type != S_GB_ZEROFILL) || !section->size || count == 32) continue;
      if (!strncmp(section->sectname, "__swirl", 16) || !strncmp(section->sectname, "__objc", 6)) continue;
      struct part part = {(uint8_t *)(section->addr + slide), malloc(section->size), section->size};
      memcpy(part.copy, part.start, part.size);
      parts[count++] = part;
    }
  }
}

_Noreturn void swirl_exit(int code) {
  if (!pthread_equal(pthread_self(), runner)) pthread_exit(NULL);
  result = code ? code : -1;
  longjmp(way_out, 1);
}

static void print(void *context, int level, const char *format, va_list values) {
  static int prefix = 1;
  char line[1024];
  if (level > av_log_get_level()) return;
  av_log_format_line(context, level, format, values, line, sizeof line, &prefix);
  fputs(line, swirl_err);
}

// `stopped` is asked again and again while this waits for its turn.
__attribute__((visibility("default"))) int swirl_ffmpeg_run(
  const void *who, int argc, char **argv, int out, int err, int (*stopped)(const void *who)) {
  while (pthread_mutex_trylock(&one_at_a_time)) {
    if (stopped(who)) return 255;
    usleep(50000);
  }
  prepare();
  swirl_out = fdopen(dup(out), "w");
  swirl_err = fdopen(dup(err), "w");
  setvbuf(swirl_err, NULL, _IOLBF, 0);
  av_log_set_callback(print);
  runner = pthread_self();
  pthread_mutex_lock(&state);
  current = who;
  pthread_mutex_unlock(&state);

  // It would look for keys to be pressed.
  char **all = calloc(argc + 2, sizeof(char *));
  all[0] = argv[0];
  all[1] = "-nostdin";
  memcpy(all + 2, argv + 1, (argc - 1) * sizeof(char *));
  if (setjmp(way_out)) result = result == -1 ? 0 : result;
  else result = stopped(who) ? 255 : swirl_ffmpeg_main(argc + 1, all);
  int code = result;

  pthread_mutex_lock(&state);
  current = NULL;
  pthread_mutex_unlock(&state);
  free(all);
  fclose(swirl_out);
  fclose(swirl_err);
  pthread_mutex_unlock(&one_at_a_time);
  return code;
}

__attribute__((visibility("default"))) void swirl_ffmpeg_cancel(const void *who) {
  pthread_mutex_lock(&state);
  if (current == who) swirl_ffmpeg_stop();
  pthread_mutex_unlock(&state);
}
