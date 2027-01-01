// Stands in for FFmpeg on Android, for yt-dlp and the app, and runs the real one (libffmpeg.so) in an isolated process: one
// that Android gives a user of its own, without the app's files, without permissions and without a way to make network
// connections. A manipulated video that takes FFmpeg over finds nothing there to read and nowhere to send it.
//
// This program runs with the app's rights. It opens the files named on the command line and hands them to the app as
// descriptors, together with its standard input, output and errors and the pipes it was given (pipe:3, …). The app starts
// FFmpeg in the isolated process with them (Android/Bridge/kotlin/app/swirl/bridge/ToolSandbox.kt), where FFmpeg finds each
// file by its name (ffmpeg-sandbox.patch.py). When FFmpeg fetches from the web itself, as yt-dlp has it do for some streams,
// it gets connections from here: to Swirl's relay on this device, which goes the person's route, and to nothing else.
// Usage: libffmpegsandbox.so <FFmpeg's arguments>, with the app's socket named in SWIRL_SANDBOX. Inside yt-dlp's own isolated
// process, where SWIRL_BROKER names its channel, it hands the job to ytdlp-sandbox.c instead (brokered.h).
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include "brokered.h"

// The same limits as the app's (ToolSandbox.kt).
#define MAX_DESCRIPTORS 64
#define MAX_TARGET 1023
#define MAX_REQUEST (256 << 10)

struct buffer {
  unsigned char *bytes;
  size_t count, size;
};

struct created {
  const char *path;
  struct created *next;
};

static int signals[2] = {-1, -1};
// What goes to FFmpeg, the number each gets there, and whether this program opened it and closes it again.
static int passed[MAX_DESCRIPTORS], targets[MAX_DESCRIPTORS], owned[MAX_DESCRIPTORS], passing = 0;
static char *variables[MAX_DESCRIPTORS + 32];
static int variableCount = 0;
static struct created *made = NULL;

static void caught(int number) {
  int saved = errno;
  unsigned char byte = (unsigned char)number;
  (void)!write(signals[1], &byte, 1);
  errno = saved;
}

static int all(int fd, const void *bytes, size_t count, int writing) {
  for (size_t done = 0; done < count;) {
    ssize_t part = writing ? write(fd, (const char *)bytes + done, count - done) : read(fd, (char *)bytes + done, count - done);
    if (part < 0 && errno == EINTR) continue;
    if (part <= 0) return 0;
    done += (size_t)part;
  }
  return 1;
}

static int put(struct buffer *buffer, const void *bytes, size_t count) {
  if (buffer->count + count > MAX_REQUEST) return 0;
  if (buffer->count + count > buffer->size) {
    size_t size = buffer->size ? buffer->size : 4096;
    while (size < buffer->count + count) size *= 2;
    unsigned char *grown = realloc(buffer->bytes, size);
    if (!grown) return 0;
    buffer->bytes = grown;
    buffer->size = size;
  }
  memcpy(buffer->bytes + buffer->count, bytes, count);
  buffer->count += count;
  return 1;
}

static int put32(struct buffer *buffer, uint32_t value) {
  unsigned char bytes[4] = {(unsigned char)(value >> 24), (unsigned char)(value >> 16), (unsigned char)(value >> 8), (unsigned char)value};
  return put(buffer, bytes, 4);
}

static int putText(struct buffer *buffer, const char *text) {
  size_t length = strlen(text);
  return put32(buffer, (uint32_t)length) && put(buffer, text, length);
}

static int fail(const char *message) {
  fprintf(stderr, "ffmpeg: %s\n", message);
  return 1;
}

static int pass(int fd, int target, int isOwned) {
  if (passing == MAX_DESCRIPTORS || target < 0 || target > MAX_TARGET) return 0;
  passed[passing] = fd;
  owned[passing] = isOwned;
  targets[passing++] = target;
  return 1;
}

static int variable(const char *format, ...) __attribute__((format(printf, 1, 2)));
static int variable(const char *format, ...) {
  if (variableCount == (int)(sizeof variables / sizeof *variables)) return 0;
  va_list list;
  va_start(list, format);
  int ok = vasprintf(&variables[variableCount], format, list) >= 0;
  va_end(list);
  if (ok) variableCount++;
  return ok;
}

// One descriptor for one way of opening a name, or why there's none. FFmpeg takes each once.
static int file(char kind, const char *path, int fd, int *next) {
  static int count = 0;
  if (fd < 0) return variable("SWIRL_FILE_%d=e:%d:%s", count++, errno, path);
  int target = (*next)++;
  if (!pass(fd, target, 1)) {
    close(fd);
    return 0;
  }
  return variable("SWIRL_FILE_%d=%c:%d:%s", count++, kind, target, path);
}

// Swirl's relay on this device, from the variables yt-dlp passes on: http://name:password@127.0.0.1:port. 0 without.
static int relayPort(void) {
  const char *proxy = getenv("http_proxy");
  if (!proxy) proxy = getenv("HTTP_PROXY");
  if (!proxy || strncmp(proxy, "http://", 7)) return 0;
  const char *host = strrchr(proxy, '@');
  host = host ? host + 1 : proxy + 7;
  if (strncmp(host, "127.0.0.1:", 10)) return 0;
  char *end;
  long port = strtol(host + 10, &end, 10);
  if (end == host + 10 || (*end && *end != '/') || port < 1 || port > 65535) return 0;
  return (int)port;
}

static int sendDescriptor(int socket, int fd, unsigned char tag) {
  char control[CMSG_SPACE(sizeof(int))];
  memset(control, 0, sizeof control);
  struct iovec part = {&tag, 1};
  struct msghdr message = {.msg_iov = &part, .msg_iovlen = 1, .msg_control = fd >= 0 ? control : NULL, .msg_controllen = fd >= 0 ? sizeof control : 0};
  if (fd >= 0) {
    struct cmsghdr *header = CMSG_FIRSTHDR(&message);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header), &fd, sizeof(int));
  }
  ssize_t sent;
  do sent = sendmsg(socket, &message, MSG_NOSIGNAL);
  while (sent < 0 && errno == EINTR);
  return sent == 1;
}

// One connection that FFmpeg asks for: a port, the length of a name and the name. Only the relay is connected to.
// Returns 0 once FFmpeg is done asking.
static int connectFor(int broker, int relay) {
  unsigned char head[3];
  char host[256];
  if (!all(broker, head, 3, 0) || !all(broker, host, head[2], 0)) return 0;
  host[head[2]] = 0;
  int port = head[0] << 8 | head[1];
  int isRelay = port == relay && (!strcmp(host, "127.0.0.1") || !strcmp(host, "localhost"));
  int fd = isRelay ? socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0) : -1;
  struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr = {htonl(INADDR_LOOPBACK)}};
  if (fd >= 0 && connect(fd, (struct sockaddr *)&address, sizeof address)) {
    close(fd);
    fd = -1;
  }
  int ok = sendDescriptor(broker, fd, fd >= 0 ? 0 : 1);
  if (fd >= 0) close(fd);
  return ok;
}

// What a failed run made and left empty is taken away again: yt-dlp would take it for a finished file.
static void tidy(int failed) {
  for (struct created *item = made; failed && item; item = item->next) {
    struct stat status;
    if (!stat(item->path, &status) && S_ISREG(status.st_mode) && status.st_size == 0) unlink(item->path);
  }
}

int main(int argc, char **argv) {
  if (getenv("SWIRL_BROKER")) return brokered_run('f', argc, argv);
  const char *name = getenv("SWIRL_SANDBOX");
  if (!name || !*name || strlen(name) > 100) return fail("Swirl's sandbox for FFmpeg isn't set up.");
  signal(SIGPIPE, SIG_IGN);

  // Its standard input, output and errors, so that what FFmpeg prints reaches whoever started this, and yt-dlp can still
  // ask it to stop by writing "q".
  for (int fd = 0; fd < 3; fd++) {
    if (fcntl(fd, F_GETFD) == -1 && open("/dev/null", fd ? O_WRONLY : O_RDONLY) != fd) return fail("No standard descriptors.");
    pass(fd, fd, 0);
  }
  // Pipes the app hands over, such as the parts that FFmpeg joins, keep their numbers.
  int next = 3;
  for (int i = 1; i < argc; i++) {
    if (strncmp(argv[i], "pipe:", 5)) continue;
    char *end;
    long number = strtol(argv[i] + 5, &end, 10);
    if (end == argv[i] + 5 || *end || number < 3 || number > MAX_TARGET / 2 || fcntl((int)number, F_GETFD) == -1) continue;
    int known = 0;
    for (int j = 0; j < passing; j++) known |= targets[j] == number;
    if (!known && !pass((int)number, (int)number, 0)) return fail("Too many pipes.");
    if (number >= next) next = (int)number + 1;
  }
  // Signals for FFmpeg go to it through the app. Only now, so that this pipe isn't taken for one of the app's.
  if (pipe2(signals, O_CLOEXEC)) return fail(strerror(errno));
  struct sigaction handler = {.sa_handler = caught, .sa_flags = SA_RESTART};
  sigemptyset(&handler.sa_mask);
  int forwarded[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT};
  for (size_t i = 0; i < sizeof forwarded / sizeof *forwarded; i++) sigaction(forwarded[i], &handler, NULL);

  // Each name on the command line, opened once for each time it's there, so that no two readers share a position. What
  // follows -i or -attach is only read. Anything else may be written, and also gets a way to read it back, as FFmpeg does
  // to move an MP4's index to its front. Nothing is emptied here: FFmpeg does that when it opens a name for writing.
  int needsNetwork = 0;
  for (int i = 1; i < argc; i++) {
    const char *argument = argv[i], *before = i > 1 ? argv[i - 1] : "";
    int isInput = !strcmp(before, "-i") || !strcmp(before, "-attach");
    const char *path = !strncmp(argument, "file:", 5) ? argument + 5 : isInput && argument[0] == '/' ? argument : NULL;
    if (isInput && !path && strstr(argument, "://") && strncmp(argument, "pipe:", 5) && strncmp(argument, "data:", 5)) needsNetwork = 1;
    if (!path || !*path) continue;
    if (!isInput) {
      int fd = open(path, O_RDWR | O_CLOEXEC);
      if (fd < 0 && errno == ENOENT && (fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0666)) >= 0) {
        struct created *item = malloc(sizeof *item);
        if (item) *item = (struct created){path, made};
        if (item) made = item;
      }
      if (!file('w', path, fd, &next)) return fail("Too many files.");
    }
    if (!file('r', path, open(path, O_RDONLY | O_CLOEXEC), &next)) return fail("Too many files.");
  }

  // Only what FFmpeg needs: the way to the relay, and the language.
  const char *kept[] = {"http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "no_proxy", "NO_PROXY", "LANG", "TZ"};
  for (size_t i = 0; i < sizeof kept / sizeof *kept; i++) {
    const char *value = getenv(kept[i]);
    if (value && !variable("%s=%s", kept[i], value)) return fail("Too many variables.");
  }
  if (!variable("SWIRL_SANDBOXED=1")) return fail("Too many variables.");
  int broker[2] = {-1, -1}, relay = needsNetwork ? relayPort() : 0;
  if (relay) {
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, broker)) return fail(strerror(errno));
    int target = next++;
    if (!pass(broker[1], target, 1) || !variable("SWIRL_CONNECT=%d", target)) return fail("Too many files.");
  }

  struct sockaddr_un address = {.sun_family = AF_UNIX};
  // An abstract name, which starts with a zero.
  strncpy(address.sun_path + 1, name, sizeof address.sun_path - 2);
  socklen_t length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + strlen(name));
  int app = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (app < 0 || connect(app, (struct sockaddr *)&address, length)) return fail("Swirl's sandbox for FFmpeg isn't running.");

  // The request: a mark, the arguments, the variables and the numbers the descriptors get, then each descriptor on its own.
  struct buffer request = {0};
  int ok = put(&request, "SWF1", 4) && put32(&request, (uint32_t)(argc - 1));
  for (int i = 1; ok && i < argc; i++) ok = putText(&request, argv[i]);
  ok = ok && put32(&request, (uint32_t)variableCount);
  for (int i = 0; ok && i < variableCount; i++) ok = putText(&request, variables[i]);
  ok = ok && put32(&request, (uint32_t)passing);
  for (int i = 0; ok && i < passing; i++) ok = put32(&request, (uint32_t)targets[i]);
  if (!ok || !all(app, request.bytes, request.count, 1)) return fail("Couldn't hand the job to the sandbox.");
  for (int i = 0; i < passing; i++) {
    if (!sendDescriptor(app, passed[i], (unsigned char)i)) return fail("Couldn't hand the files to the sandbox.");
  }
  // The app has its own copies now. The standard ones and the pipes stay open for whoever started this.
  for (int i = 0; i < passing; i++) {
    if (owned[i]) close(passed[i]);
  }

  for (;;) {
    struct pollfd watched[3] = {{app, POLLIN, 0}, {signals[0], POLLIN, 0}, {broker[0], POLLIN, 0}};
    if (poll(watched, broker[0] >= 0 ? 3 : 2, -1) < 0) {
      if (errno == EINTR) continue;
      return fail(strerror(errno));
    }
    if (watched[1].revents & POLLIN) {
      unsigned char number;
      if (read(signals[0], &number, 1) == 1) {
        unsigned char record[5] = {'k', 0, 0, 0, number};
        all(app, record, 5, 1);
      }
    }
    if (broker[0] >= 0 && watched[2].revents && !connectFor(broker[0], relay)) {
      close(broker[0]);
      broker[0] = -1;
    }
    if (!watched[0].revents) continue;
    // The answer: a kind and a number. 'x' is how FFmpeg exited, 's' the signal that ended it, and 'e' the length of why it
    // couldn't start, which follows.
    unsigned char answer[5];
    if (!all(app, answer, 5, 0)) {
      tidy(1);
      return fail("The sandbox for FFmpeg stopped.");
    }
    uint32_t value = (uint32_t)answer[1] << 24 | (uint32_t)answer[2] << 16 | (uint32_t)answer[3] << 8 | answer[4];
    if (answer[0] == 'x') {
      tidy(value != 0);
      return (int)(value & 0xff);
    }
    if (answer[0] == 's' && value > 0 && value < 65) {
      tidy(1);
      signal((int)value, SIG_DFL);
      raise((int)value);
      return 128 + (int)value;
    }
    char why[1024] = "The sandbox couldn't start FFmpeg.";
    if (answer[0] == 'e' && value < sizeof why && all(app, why, value, 0)) why[value] = 0;
    tidy(1);
    return fail(why);
  }
}
