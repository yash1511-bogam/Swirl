// Stands in for yt-dlp on Android, and runs the real one (libytdlp.so) in an isolated process: one that Android gives a user of
// its own, without the app's files, without permissions and without a way to make network connections (ToolSandbox.kt). A site
// that takes yt-dlp over finds there neither the library nor the saved passwords, and can't send anything anywhere but the relay.
//
// This program runs with the app's rights, and does for yt-dlp only what its run may do, checked here again, whatever it asks
// (Scripts/mobile-tools/swirl_isolated.py asks):
// - files: only in a folder of the run's own (SWIRL_SCRATCH), the download's folder (SWIRL_FOLDER) and yt-dlp's cache
//   (SWIRL_CACHE), and reading the one lookup it's given (SWIRL_READ). A path is followed one part at a time from there, never
//   through a link or "..", and nothing here makes links;
// - connections: only to Swirl's relay on this device, from the proxy variables, which goes the person's route;
// - programs: FFmpeg and QuickJS, through their own stand-ins (sandbox.c and javascript.c), which isolate them in turn, and only
//   with files in those folders. What they print reaches yt-dlp through pipes that are handed over.
// The device's certificates and a newer yt-dlp are handed over open, only for reading.
// Usage: libytdlpsandbox.so [--modules <newer yt-dlp>] <yt-dlp's arguments>, with the app's socket in SWIRL_SANDBOX, as MediaRunner
// starts it.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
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
#include <sys/wait.h>
#include <unistd.h>

// What the app takes in one request (ToolSandbox.kt), and what yt-dlp may ask in one.
#define MAX_JOB (256 << 10)
#define MAX_REQUEST (64 << 10)
#define MAX_LISTING (256 << 10)
#define MAX_CHANNELS 32
#define MAX_TOOLS 8
#define MAX_ARGUMENTS 4096

struct buffer {
  unsigned char *bytes;
  size_t count, size;
};

// The folders yt-dlp may use, as MediaRunner named them, each opened once, and the lookup it may read.
enum { SCRATCH, FOLDER, CACHE, LOOKUP, ROOTS };
static struct {
  const char *path;
  size_t length;
  int fd;
} roots[ROOTS];

// A channel to yt-dlp, or to one of the stand-ins it started there, with the tool that runs for that one.
static struct {
  int fd;
  pid_t tool;
} channels[MAX_CHANNELS];
static int channelCount = 0, toolCount = 0, relay = 0, signals[2] = {-1, -1}, ended[2] = {-1, -1};
static char tools[PATH_MAX];

static int fail(const char *message) {
  fprintf(stderr, "yt-dlp: %s\n", message);
  return 1;
}

static void caught(int number) {
  int saved = errno;
  unsigned char byte = (unsigned char)number;
  (void)!write(number == SIGCHLD ? ended[1] : signals[1], &byte, 1);
  errno = saved;
}

static int all(int fd, const void *bytes, size_t count, int writing) {
  for (size_t done = 0; done < count;) {
    ssize_t part = writing ? send(fd, (const char *)bytes + done, count - done, MSG_NOSIGNAL) : read(fd, (char *)bytes + done, count - done);
    if (part < 0 && writing && errno == ENOTSOCK) part = write(fd, (const char *)bytes + done, count - done);
    if (part < 0 && errno == EINTR) continue;
    if (part <= 0) return 0;
    done += (size_t)part;
  }
  return 1;
}

static int put(struct buffer *buffer, const void *bytes, size_t count, size_t limit) {
  if (buffer->count + count > limit) return 0;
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

static int put32(struct buffer *buffer, uint32_t value, size_t limit) {
  unsigned char bytes[4] = {(unsigned char)(value >> 24), (unsigned char)(value >> 16), (unsigned char)(value >> 8), (unsigned char)value};
  return put(buffer, bytes, 4, limit);
}

static uint32_t get32(const unsigned char *bytes) { return (uint32_t)bytes[0] << 24 | (uint32_t)bytes[1] << 16 | (uint32_t)bytes[2] << 8 | bytes[3]; }

static int putText(struct buffer *buffer, const char *text) {
  size_t length = strlen(text);
  return put32(buffer, (uint32_t)length, MAX_JOB) && put(buffer, text, length, MAX_JOB);
}

static int sendDescriptor(int socket, int fd, unsigned char tag) {
  char control[CMSG_SPACE(sizeof(int))];
  memset(control, 0, sizeof control);
  struct iovec part = {&tag, 1};
  struct msghdr message = {.msg_iov = &part, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control};
  struct cmsghdr *header = CMSG_FIRSTHDR(&message);
  header->cmsg_level = SOL_SOCKET;
  header->cmsg_type = SCM_RIGHTS;
  header->cmsg_len = CMSG_LEN(sizeof(int));
  memcpy(CMSG_DATA(header), &fd, sizeof(int));
  ssize_t sent;
  do sent = sendmsg(socket, &message, MSG_NOSIGNAL);
  while (sent < 0 && errno == EINTR);
  return sent == 1;
}

// An answer to yt-dlp: an error number, a length and what follows, with up to three descriptors on its first byte.
static int answer(int fd, int code, const void *body, uint32_t length, const int *handed, int count) {
  unsigned char head[5] = {(unsigned char)code, (unsigned char)(length >> 24), (unsigned char)(length >> 16), (unsigned char)(length >> 8), (unsigned char)length};
  char control[CMSG_SPACE(3 * sizeof(int))];
  memset(control, 0, sizeof control);
  struct iovec part = {head, 1};
  struct msghdr message = {.msg_iov = &part, .msg_iovlen = 1};
  if (count > 0) {
    message.msg_control = control;
    message.msg_controllen = CMSG_SPACE((size_t)count * sizeof(int));
    struct cmsghdr *header = CMSG_FIRSTHDR(&message);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN((size_t)count * sizeof(int));
    memcpy(CMSG_DATA(header), handed, (size_t)count * sizeof(int));
  }
  ssize_t sent;
  do sent = sendmsg(fd, &message, MSG_NOSIGNAL);
  while (sent < 0 && errno == EINTR);
  return sent == 1 && all(fd, head + 1, 4, 1) && (!length || all(fd, body, length, 1));
}

static int refuse(int fd, int code) { return answer(fd, code ? code : EIO, NULL, 0, NULL, 0); }

// Which of the run's folders a path is in, the folder it's in opened without following links, and its last part, which is
// empty for one of the folders themselves. -1 with errno when it's in none of them, or leads out through a link or "..".
static int place(const char *path, int isWriting, int *folder, char *leaf) {
  int root = -1;
  for (int index = 0; index < ROOTS; index++) {
    size_t length = roots[index].length;
    if (!roots[index].path || strncmp(path, roots[index].path, length) || (path[length] && path[length] != '/')) continue;
    if (root < 0 || length > roots[root].length) root = index;
  }
  if (root < 0) return errno = EACCES, -1;
  if (root == LOOKUP) {
    // Only the lookup itself, and only to read.
    if (path[roots[root].length] || isWriting) return errno = EACCES, -1;
    *folder = -1;
    leaf[0] = 0;
    return root;
  }
  int current = fcntl(roots[root].fd, F_DUPFD_CLOEXEC, 3);
  if (current < 0) return -1;
  leaf[0] = 0;
  const char *cursor = path + roots[root].length;
  while (*cursor) {
    while (*cursor == '/') cursor++;
    size_t length = strcspn(cursor, "/");
    if (!length) break;
    if (length >= NAME_MAX + 1) {
      close(current);
      return errno = ENAMETOOLONG, -1;
    }
    char part[NAME_MAX + 1];
    memcpy(part, cursor, length);
    part[length] = 0;
    cursor += length;
    if (!strcmp(part, ".")) continue;
    if (!strcmp(part, "..")) {
      close(current);
      return errno = EACCES, -1;
    }
    // A part before the last is a folder that has to be there.
    if (leaf[0]) {
      int next = openat(current, leaf, O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
      int code = errno;
      close(current);
      if (next < 0) return errno = code == ELOOP ? EACCES : code, -1;
      current = next;
    }
    memcpy(leaf, part, length + 1);
  }
  *folder = current;
  return root;
}

static void packStat(unsigned char *out, const struct stat *status) {
  uint64_t values[10] = {
    (uint64_t)status->st_mode, (uint64_t)status->st_ino, (uint64_t)status->st_dev, (uint64_t)status->st_nlink, (uint64_t)status->st_uid,
    (uint64_t)status->st_gid, (uint64_t)status->st_size,
    (uint64_t)((int64_t)status->st_atim.tv_sec * 1000000000 + status->st_atim.tv_nsec),
    (uint64_t)((int64_t)status->st_mtim.tv_sec * 1000000000 + status->st_mtim.tv_nsec),
    (uint64_t)((int64_t)status->st_ctim.tv_sec * 1000000000 + status->st_ctim.tv_nsec),
  };
  for (int index = 0; index < 10; index++) {
    for (int byte = 0; byte < 8; byte++) out[index * 8 + byte] = (unsigned char)(values[index] >> (56 - 8 * byte));
  }
}

static int addChannel(int fd) {
  if (channelCount == MAX_CHANNELS) return 0;
  channels[channelCount].fd = fd;
  channels[channelCount++].tool = 0;
  return 1;
}

static void dropChannel(int index) {
  close(channels[index].fd);
  channels[index] = channels[--channelCount];
}

// Whether a file a tool is to open is in one of the folders yt-dlp may write, without "..". Its stand-in opens it there.
static int isInFolders(const char *path) {
  if (path[0] != '/' || strstr(path, "/../") || (strlen(path) >= 3 && !strcmp(path + strlen(path) - 3, "/.."))) return 0;
  for (int index = 0; index < LOOKUP; index++) {
    size_t length = roots[index].length;
    if (roots[index].path && !strncmp(path, roots[index].path, length) && path[length] == '/') return 1;
  }
  return 0;
}

// FFmpeg's names of files are what its stand-in opens: those with "file:", and full paths after -i and -attach. QuickJS's is
// the script after --script. `arguments` starts with the program.
static int toolMayRun(char kind, int count, char **arguments) {
  if (kind == 'j') return count < 3 || strcmp(arguments[1], "--script") || isInFolders(arguments[2]);
  for (int index = 1; index < count; index++) {
    const char *argument = arguments[index], *before = arguments[index - 1];
    int isInput = !strcmp(before, "-i") || !strcmp(before, "-attach");
    const char *path = !strncmp(argument, "file:", 5) ? argument + 5 : isInput && argument[0] == '/' ? argument : NULL;
    if (path && !isInFolders(path)) return 0;
  }
  return 1;
}

// Starts FFmpeg's or QuickJS's stand-in here, with pipes for what it reads and prints, whose other ends go to yt-dlp's.
static void runTool(int channel, const unsigned char *body, uint32_t length) {
  int fd = channels[channel].fd;
  if (length < 5 || channels[channel].tool || toolCount == MAX_TOOLS) return (void)refuse(fd, length < 5 ? EINVAL : EBUSY);
  char kind = (char)body[0];
  uint32_t count = get32(body + 1), at = 5;
  if ((kind != 'f' && kind != 'j') || count > MAX_ARGUMENTS) return (void)refuse(fd, EINVAL);
  char **arguments = calloc(count + 2, sizeof *arguments);
  if (!arguments) return (void)refuse(fd, ENOMEM);
  char program[PATH_MAX + 32];
  snprintf(program, sizeof program, "%s/%s", tools, kind == 'f' ? "libffmpegsandbox.so" : "libqjs.so");
  arguments[0] = program;
  int isFine = 1;
  for (uint32_t index = 0; index < count && isFine; index++) {
    uint32_t size = at + 4 <= length ? get32(body + at) : 0;
    isFine = at + 4 <= length && size <= length - at - 4 && !memchr(body + at + 4, 0, size);
    if (isFine) arguments[index + 1] = strndup((const char *)body + at + 4, size);
    isFine = isFine && arguments[index + 1];
    if (isFine) at += 4 + size;
  }
  if (!isFine || !toolMayRun(kind, (int)count + 1, arguments)) {
    for (uint32_t index = 1; index <= count; index++) free(arguments[index]);
    free(arguments);
    return (void)refuse(fd, isFine ? EACCES : EINVAL);
  }
  // Its input, output and errors: this end for the tool, the other for yt-dlp.
  int pipes[3][2] = {{-1, -1}, {-1, -1}, {-1, -1}};
  int made = 1;
  for (int index = 0; index < 3 && made; index++) made = !pipe2(pipes[index], O_CLOEXEC);
  pid_t pid = made ? fork() : -1;
  if (pid == 0) {
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    signal(SIGPIPE, SIG_DFL);
    signal(SIGCHLD, SIG_DFL);
    if (dup2(pipes[0][0], 0) < 0 || dup2(pipes[1][1], 1) < 0 || dup2(pipes[2][1], 2) < 0) _exit(127);
    execv(program, arguments);
    _exit(127);
  }
  int code = errno;
  for (uint32_t index = 1; index <= count; index++) free(arguments[index]);
  free(arguments);
  int theirs[3] = {pipes[0][1], pipes[1][0], pipes[2][0]};
  if (pid > 0) {
    channels[channel].tool = pid;
    toolCount++;
    answer(fd, 0, NULL, 0, theirs, 3);
  } else {
    refuse(fd, code);
  }
  for (int index = 0; index < 3; index++) {
    if (pipes[index][0] >= 0) close(pipes[index][0]);
    if (pipes[index][1] >= 0) close(pipes[index][1]);
  }
}

// One request on a channel. Returns 0 once that channel is done.
static int serve(int channel) {
  int fd = channels[channel].fd;
  unsigned char head[5];
  if (!all(fd, head, 5, 0)) return 0;
  uint32_t length = get32(head + 1);
  if (length > MAX_REQUEST) return 0;
  static unsigned char body[MAX_REQUEST + 1];
  if (length && !all(fd, body, length, 0)) return 0;
  body[length] = 0;
  char letter = (char)head[0];
  // A stand-in whose tool runs only asks to pass a signal on.
  if (channels[channel].tool) {
    int number = length == 4 ? (int)get32(body) : 0;
    int isAllowed = number == SIGINT || number == SIGTERM || number == SIGHUP || number == SIGQUIT || number == SIGKILL;
    if (letter == 'k' && isAllowed && channels[channel].tool > 0) kill(channels[channel].tool, number);
    return 1;
  }
  if (letter == 'x') {
    runTool(channel, body, length);
    return 1;
  }
  if (letter == 'h') {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair)) return refuse(fd, errno);
    if (!addChannel(pair[0])) {
      close(pair[0]);
      close(pair[1]);
      return refuse(fd, EMFILE);
    }
    answer(fd, 0, NULL, 0, &pair[1], 1);
    close(pair[1]);
    return 1;
  }
  if (letter == 'c') {
    if (length < 3 || length > 258) return refuse(fd, EINVAL);
    int port = body[0] << 8 | body[1];
    const char *host = (const char *)body + 2;
    if (!relay || port != relay || (strcmp(host, "127.0.0.1") && strcmp(host, "localhost"))) return refuse(fd, ECONNREFUSED);
    int connection = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr = {htonl(INADDR_LOOPBACK)}};
    if (connection < 0 || connect(connection, (struct sockaddr *)&address, sizeof address)) {
      int code = errno;
      if (connection >= 0) close(connection);
      return refuse(fd, code);
    }
    answer(fd, 0, NULL, 0, &connection, 1);
    close(connection);
    return 1;
  }
  // Files, each by a full path at the end of the request, which has no zero in it.
  size_t skip = letter == 'o' ? 8 : letter == 'm' ? 4 : letter == 't' ? 16 : letter == 'n' ? 4 : 0;
  if (!letter || !strchr("osmurndt", letter) || length <= skip || memchr(body + skip, 0, length - skip)) return refuse(fd, EINVAL);
  const char *path = (const char *)body + skip;
  char *second = NULL;
  if (letter == 'n') {
    uint32_t first = get32(body);
    if (first == 0 || first >= length - 4) return refuse(fd, EINVAL);
    static char from[MAX_REQUEST + 1];
    memcpy(from, body + 4, first);
    from[first] = 0;
    second = (char *)body + 4 + first;
    path = from;
  }
  if (path[0] != '/' || strlen(path) >= PATH_MAX || (second && (second[0] != '/' || strlen(second) >= PATH_MAX))) return refuse(fd, EINVAL);
  int isWriting = letter != 's' && letter != 'd' && !(letter == 'o' && (get32(body) & O_ACCMODE) == O_RDONLY && !(get32(body) & (O_CREAT | O_TRUNC)));
  int folder = -1;
  char leaf[NAME_MAX + 1];
  int root = place(path, isWriting, &folder, leaf);
  if (root < 0) return refuse(fd, errno);
  int code = 0;
  if (root == LOOKUP) {
    struct stat status;
    if (letter == 's') {
      if (stat(roots[LOOKUP].path, &status)) return refuse(fd, errno);
      unsigned char out[80];
      packStat(out, &status);
      return answer(fd, 0, out, sizeof out, NULL, 0);
    }
    if (letter != 'o') return refuse(fd, EACCES);
    int file = open(roots[LOOKUP].path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (file < 0) return refuse(fd, errno);
    answer(fd, 0, NULL, 0, &file, 1);
    close(file);
    return 1;
  }
  switch (letter) {
  case 'o': {
    uint32_t flags = get32(body), mode = get32(body + 4);
    int allowed = O_ACCMODE | O_CREAT | O_EXCL | O_TRUNC | O_APPEND;
    int file = leaf[0] ? openat(folder, leaf, ((int)flags & allowed) | O_NOFOLLOW | O_NOCTTY | O_CLOEXEC, (mode_t)(mode & 0666)) : (errno = EISDIR, -1);
    struct stat status;
    if (file >= 0 && (fstat(file, &status) || !S_ISREG(status.st_mode))) {
      close(file);
      file = -1;
      errno = EISDIR;
    }
    code = file < 0 ? errno : 0;
    if (file >= 0) {
      answer(fd, 0, NULL, 0, &file, 1);
      close(file);
    }
    break;
  }
  case 's': {
    struct stat status;
    if (fstatat(folder, leaf, &status, leaf[0] ? AT_SYMLINK_NOFOLLOW : AT_EMPTY_PATH)) {
      code = errno;
      break;
    }
    unsigned char out[80];
    packStat(out, &status);
    answer(fd, 0, out, sizeof out, NULL, 0);
    break;
  }
  case 'm': code = !leaf[0] ? EEXIST : mkdirat(folder, leaf, 0700) ? errno : 0; break;
  case 'u': code = !leaf[0] ? EPERM : unlinkat(folder, leaf, 0) ? errno : 0; break;
  case 'r': code = !leaf[0] ? EBUSY : unlinkat(folder, leaf, AT_REMOVEDIR) ? errno : 0; break;
  case 't': {
    struct timespec times[2];
    for (int index = 0; index < 2; index++) {
      uint64_t value = (uint64_t)get32(body + index * 8) << 32 | get32(body + index * 8 + 4);
      int64_t nanoseconds = (int64_t)value;
      times[index].tv_sec = nanoseconds < 0 ? 0 : nanoseconds / 1000000000;
      times[index].tv_nsec = nanoseconds < 0 ? UTIME_NOW : nanoseconds % 1000000000;
    }
    code = !leaf[0] ? EPERM : utimensat(folder, leaf, times, AT_SYMLINK_NOFOLLOW) ? errno : 0;
    break;
  }
  case 'n': {
    int other = -1;
    char otherLeaf[NAME_MAX + 1];
    if (place(second, 1, &other, otherLeaf) < 0 || other < 0) {
      code = errno ? errno : EACCES;
      break;
    }
    code = !leaf[0] || !otherLeaf[0] ? EBUSY : renameat(folder, leaf, other, otherLeaf) ? errno : 0;
    close(other);
    break;
  }
  case 'd': {
    int opened = openat(folder, leaf[0] ? leaf : ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    DIR *listing = opened >= 0 ? fdopendir(opened) : NULL;
    if (!listing) {
      code = errno;
      if (opened >= 0) close(opened);
      break;
    }
    struct buffer names = {0};
    struct dirent *entry;
    int isFull = 0;
    while (!isFull && (entry = readdir(listing))) {
      if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
      size_t size = strlen(entry->d_name);
      unsigned char kind = entry->d_type;
      if (kind == DT_UNKNOWN) {
        struct stat status;
        kind = fstatat(dirfd(listing), entry->d_name, &status, AT_SYMLINK_NOFOLLOW) ? DT_UNKNOWN : S_ISDIR(status.st_mode) ? DT_DIR : S_ISREG(status.st_mode) ? DT_REG : S_ISLNK(status.st_mode) ? DT_LNK : DT_UNKNOWN;
      }
      unsigned char record[3] = {kind, (unsigned char)(size >> 8), (unsigned char)size};
      isFull = !put(&names, record, 3, MAX_LISTING) || !put(&names, entry->d_name, size, MAX_LISTING);
    }
    closedir(listing);
    if (isFull) code = EOVERFLOW;
    else answer(fd, 0, names.bytes, (uint32_t)names.count, NULL, 0);
    free(names.bytes);
    break;
  }
  }
  if (folder >= 0) close(folder);
  if (code) refuse(fd, code);
  else if (letter == 'm' || letter == 'u' || letter == 'r' || letter == 't' || letter == 'n') answer(fd, 0, NULL, 0, NULL, 0);
  return 1;
}

// A tool that ended: its stand-in in the isolated process learns how, and then goes too.
static void reap(void) {
  int status;
  pid_t pid;
  while ((pid = waitpid(-1, &status, WNOHANG)) > 0) {
    for (int index = 0; index < channelCount; index++) {
      if (channels[index].tool != pid) continue;
      unsigned char value[4] = {(unsigned char)(status >> 24), (unsigned char)(status >> 16), (unsigned char)(status >> 8), (unsigned char)status};
      answer(channels[index].fd, 0, value, 4, NULL, 0);
      toolCount--;
      dropChannel(index);
      break;
    }
  }
}

// The relay's port on this device, from the variables MediaRunner sets: http://name:password@127.0.0.1:port. 0 without.
static int relayPort(void) {
  const char *proxy = getenv("http_proxy");
  if (!proxy || strncmp(proxy, "http://", 7)) return 0;
  const char *host = strrchr(proxy, '@');
  host = host ? host + 1 : proxy + 7;
  if (strncmp(host, "127.0.0.1:", 10)) return 0;
  char *end;
  long port = strtol(host + 10, &end, 10);
  if (end == host + 10 || (*end && *end != '/') || port < 1 || port > 65535) return 0;
  return (int)port;
}

int main(int argc, char **argv) {
  const char *name = getenv("SWIRL_SANDBOX");
  if (!name || !*name || strlen(name) > 100) return fail("Swirl's sandbox for yt-dlp isn't set up.");
  signal(SIGPIPE, SIG_IGN);
  // Before anything is opened, so that no folder of the app's takes the place of one and reaches yt-dlp as its input or output.
  for (int fd = 0; fd < 3; fd++) {
    if (fcntl(fd, F_GETFD) == -1 && open("/dev/null", fd ? O_WRONLY : O_RDONLY) != fd) return fail("No standard descriptors.");
  }
  relay = relayPort();
  if (!relay) return fail("yt-dlp only goes out through Swirl's relay.");
  // Where the stand-ins for FFmpeg and QuickJS are: beside this, among the app's native libraries.
  ssize_t length = readlink("/proc/self/exe", tools, sizeof tools - 1);
  if (length <= 0) return fail("Swirl's sandbox for yt-dlp can't find itself.");
  tools[length] = 0;
  *strrchr(tools, '/') = 0;

  const char *variables[ROOTS] = {"SWIRL_SCRATCH", "SWIRL_FOLDER", "SWIRL_CACHE", "SWIRL_READ"};
  for (int index = 0; index < ROOTS; index++) {
    const char *path = getenv(variables[index]);
    roots[index].fd = -1;
    if (!path || !*path) continue;
    size_t size = strlen(path);
    while (size > 1 && path[size - 1] == '/') size--;
    if (path[0] != '/' || size < 2 || size >= PATH_MAX || strstr(path, "/../") || strstr(path, "/./")) return fail("A folder for yt-dlp isn't a full path.");
    // Nor end in "/." or "/..", which would make it the folder above, or one that the paths asked for don't start with.
    if (!strncmp(path + size - 2, "/.", 2) || (size >= 3 && !strncmp(path + size - 3, "/..", 3))) return fail("A folder for yt-dlp isn't a full path.");
    roots[index].path = strndup(path, size);
    roots[index].length = size;
    if (!roots[index].path) return fail(strerror(errno));
    if (index == LOOKUP) continue;
    roots[index].fd = open(roots[index].path, O_PATH | O_DIRECTORY | O_CLOEXEC);
    if (roots[index].fd < 0) return fail("A folder for yt-dlp isn't there.");
  }
  if (!roots[SCRATCH].path) return fail("yt-dlp has no folder of its own.");

  // A newer yt-dlp, and the device's certificates, open only for reading.
  int modules = -1, certificates = -1;
  if (argc > 2 && !strcmp(argv[1], "--modules")) {
    modules = open(argv[2], O_RDONLY | O_CLOEXEC);
    if (modules < 0) return fail("The newer yt-dlp can't be read.");
    argv[2] = argv[0];
    argv += 2;
    argc -= 2;
  }
  const char *authorities = getenv("SSL_CERT_FILE");
  if (authorities && *authorities) certificates = open(authorities, O_RDONLY | O_CLOEXEC);

  int broker[2];
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, broker) || !addChannel(broker[0])) return fail(strerror(errno));
  if (pipe2(signals, O_CLOEXEC) || pipe2(ended, O_CLOEXEC | O_NONBLOCK)) return fail(strerror(errno));
  struct sigaction handler = {.sa_handler = caught, .sa_flags = SA_RESTART};
  sigemptyset(&handler.sa_mask);
  int forwarded[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGCHLD};
  for (size_t index = 0; index < sizeof forwarded / sizeof *forwarded; index++) sigaction(forwarded[index], &handler, NULL);

  // What yt-dlp gets: its standard descriptors, its channel, and what's open for reading, at these numbers.
  int passed[6] = {0, 1, 2, broker[1], certificates, modules}, targets[6] = {0, 1, 2, 3, 4, 5}, passing = 0;
  int kept[6], keptTargets[6];
  for (int index = 0; index < 6; index++) {
    if (passed[index] < 0) continue;
    kept[passing] = passed[index];
    keptTargets[passing++] = targets[index];
  }
  // Only what it needs, which names nothing of the app's but its own folders: the way to the relay, its folders, the language.
  struct buffer request = {0};
  int ok = put(&request, "SWY1", 4, MAX_JOB) && put32(&request, (uint32_t)(argc - 1), MAX_JOB);
  for (int index = 1; ok && index < argc; index++) ok = putText(&request, argv[index]);
  const char *copied[] = {"http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "no_proxy", "NO_PROXY", "LANG", "TZ",
                          "SWIRL_SCRATCH", "SWIRL_FOLDER", "SWIRL_CACHE", "SWIRL_READ"};
  char *environment[32];
  int count = 0;
  for (size_t index = 0; index < sizeof copied / sizeof *copied; index++) {
    const char *value = getenv(copied[index]);
    if (value && *value && strlen(value) < 4096 && asprintf(&environment[count], "%s=%s", copied[index], value) >= 0) count++;
  }
  if (asprintf(&environment[count], "HOME=%s", roots[SCRATCH].path) >= 0) count++;
  if (asprintf(&environment[count], "TMPDIR=%s", roots[SCRATCH].path) >= 0) count++;
  if (asprintf(&environment[count], "LD_LIBRARY_PATH=%s", tools) >= 0) count++;
  const char *fixed[] = {"PATH=/system/bin", "ANDROID_ROOT=/system", "ANDROID_DATA=/data", "PYTHONUTF8=1", "SWIRL_SANDBOXED=1", "SWIRL_BROKER=3"};
  for (size_t index = 0; index < sizeof fixed / sizeof *fixed; index++) environment[count++] = strdup(fixed[index]);
  if (certificates >= 0) environment[count++] = strdup("SWIRL_CA=4");
  if (modules >= 0) environment[count++] = strdup("SWIRL_MODULES=5");
  ok = ok && put32(&request, (uint32_t)count, MAX_JOB);
  for (int index = 0; ok && index < count; index++) ok = environment[index] && putText(&request, environment[index]);
  ok = ok && put32(&request, (uint32_t)passing, MAX_JOB);
  for (int index = 0; ok && index < passing; index++) ok = put32(&request, (uint32_t)keptTargets[index], MAX_JOB);

  struct sockaddr_un address = {.sun_family = AF_UNIX};
  // An abstract name, which starts with a zero.
  strncpy(address.sun_path + 1, name, sizeof address.sun_path - 2);
  socklen_t size = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + strlen(name));
  int app = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (app < 0 || connect(app, (struct sockaddr *)&address, size)) return fail("Swirl's sandbox for yt-dlp isn't running.");
  if (!ok || !all(app, request.bytes, request.count, 1)) return fail("Couldn't hand yt-dlp to its sandbox.");
  for (int index = 0; index < passing; index++) {
    if (!sendDescriptor(app, kept[index], (unsigned char)index)) return fail("Couldn't hand yt-dlp its files.");
  }
  // The app has its own copies now.
  close(broker[1]);
  if (certificates >= 0) close(certificates);
  if (modules >= 0) close(modules);

  for (;;) {
    struct pollfd watched[3 + MAX_CHANNELS];
    watched[0] = (struct pollfd){app, POLLIN, 0};
    watched[1] = (struct pollfd){signals[0], POLLIN, 0};
    watched[2] = (struct pollfd){ended[0], POLLIN, 0};
    int listening = channelCount;
    for (int index = 0; index < listening; index++) watched[3 + index] = (struct pollfd){channels[index].fd, POLLIN, 0};
    if (poll(watched, (nfds_t)(3 + listening), -1) < 0) {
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
    // From the last, since a channel that's done takes the last one's place, and new ones come after those that were watched.
    for (int index = listening - 1; index >= 0; index--) {
      if (index < channelCount && watched[3 + index].fd == channels[index].fd && watched[3 + index].revents && !serve(index)) {
        // A stand-in that went without waiting for its tool takes the tool with it.
        if (channels[index].tool > 0) {
          kill(channels[index].tool, SIGKILL);
          toolCount--;
        }
        dropChannel(index);
      }
    }
    if (watched[2].revents & POLLIN) {
      unsigned char drained[64];
      while (read(ended[0], drained, sizeof drained) > 0) {}
      reap();
    }
    if (!watched[0].revents) continue;
    // The answer: 'x' is how yt-dlp exited, 's' the signal that ended it, and 'e' the length of why it couldn't start.
    for (int index = 0; index < channelCount; index++) {
      if (channels[index].tool > 0) kill(channels[index].tool, SIGKILL);
    }
    unsigned char result[5];
    if (!all(app, result, 5, 0)) return fail("The sandbox for yt-dlp stopped.");
    uint32_t value = get32(result + 1);
    if (result[0] == 'x') return (int)(value & 0xff);
    if (result[0] == 's' && value > 0 && value < 65) {
      signal((int)value, SIG_DFL);
      raise((int)value);
      return 128 + (int)value;
    }
    char why[1024] = "The sandbox couldn't start yt-dlp.";
    if (result[0] == 'e' && value < sizeof why && all(app, why, value, 0)) why[value] = 0;
    return fail(why);
  }
}
