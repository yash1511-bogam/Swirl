// What the stand-ins for FFmpeg (sandbox.c) and QuickJS (javascript.c) do inside yt-dlp's isolated process, where they can open
// none of the app's files and can't reach the app: they hand the whole job to the program that started yt-dlp (ytdlp-sandbox.c)
// over the channel in SWIRL_BROKER, which checks it and starts the real stand-in with the app's rights. What the tool reads and
// prints goes through the pipes it hands back, and signals for the tool go the other way.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#define BROKERED_MAX_REQUEST (64 << 10)

static int brokered_signals[2] = {-1, -1};

static void brokered_caught(int number) {
  int saved = errno;
  unsigned char byte = (unsigned char)number;
  (void)!write(brokered_signals[1], &byte, 1);
  errno = saved;
}

static int brokered_all(int fd, const void *bytes, size_t count, int writing) {
  for (size_t done = 0; done < count;) {
    ssize_t part = writing ? write(fd, (const char *)bytes + done, count - done) : read(fd, (char *)bytes + done, count - done);
    if (part < 0 && errno == EINTR) continue;
    if (part <= 0) return 0;
    done += (size_t)part;
  }
  return 1;
}

static void brokered_put32(unsigned char *at, uint32_t value) {
  at[0] = (unsigned char)(value >> 24);
  at[1] = (unsigned char)(value >> 16);
  at[2] = (unsigned char)(value >> 8);
  at[3] = (unsigned char)value;
}

// Copies what's there from one descriptor to another. 0 once the first has ended, or the second can't take more.
static int brokered_pass(int from, int to) {
  char bytes[1 << 16];
  ssize_t count;
  do count = read(from, bytes, sizeof bytes);
  while (count < 0 && errno == EINTR);
  return count > 0 && brokered_all(to, bytes, (size_t)count, 1);
}

// Runs the tool of `kind` ('f' for FFmpeg, 'j' for QuickJS) with these arguments through the channel, and ends as it did.
static int brokered_run(char kind, int argc, char **argv) {
  const char *tool = kind == 'f' ? "ffmpeg" : "qjs";
  char *end;
  long channel = strtol(getenv("SWIRL_BROKER"), &end, 10);
  if (*end || channel < 3 || channel > 1023) return fprintf(stderr, "%s: Swirl's sandbox isn't set up.\n", tool), 1;
  signal(SIGPIPE, SIG_IGN);

  // The request: 'x', its length, the kind, and the arguments after the program's name.
  static unsigned char request[BROKERED_MAX_REQUEST + 5];
  request[5] = (unsigned char)kind;
  brokered_put32(request + 6, (uint32_t)(argc - 1));
  size_t length = 10;
  for (int index = 1; index < argc; index++) {
    size_t size = strlen(argv[index]);
    if (length + 4 + size > sizeof request) return fprintf(stderr, "%s: Its command line is too long.\n", tool), 1;
    brokered_put32(request + length, (uint32_t)size);
    memcpy(request + length + 4, argv[index], size);
    length += 4 + size;
  }
  request[0] = 'x';
  brokered_put32(request + 1, (uint32_t)(length - 5));
  if (!brokered_all((int)channel, request, length, 1)) return fprintf(stderr, "%s: Swirl's sandbox isn't answering.\n", tool), 1;

  // The answer: an error number and a length, with the tool's input, output and errors on its first byte.
  unsigned char head[5];
  char control[CMSG_SPACE(3 * sizeof(int))];
  struct iovec part = {head, 1};
  struct msghdr message = {.msg_iov = &part, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control};
  ssize_t received;
  do received = recvmsg((int)channel, &message, MSG_CMSG_CLOEXEC);
  while (received < 0 && errno == EINTR);
  int ends[3] = {-1, -1, -1};
  struct cmsghdr *header = received == 1 ? CMSG_FIRSTHDR(&message) : NULL;
  if (header && header->cmsg_level == SOL_SOCKET && header->cmsg_type == SCM_RIGHTS && header->cmsg_len == CMSG_LEN(3 * sizeof(int))) {
    memcpy(ends, CMSG_DATA(header), sizeof ends);
  }
  if (received != 1 || !brokered_all((int)channel, head + 1, 4, 0) || head[0] || ends[2] < 0) {
    for (int index = 0; index < 3; index++) {
      if (ends[index] >= 0) close(ends[index]);
    }
    if (received == 1 && head[0]) return fprintf(stderr, "%s: Swirl's sandbox refused it (%s).\n", tool, strerror(head[0])), 1;
    return fprintf(stderr, "%s: Swirl's sandbox didn't start it.\n", tool), 1;
  }
  // Signals for the tool go to it through the sandbox.
  if (pipe(brokered_signals)) return fprintf(stderr, "%s: %s\n", tool, strerror(errno)), 1;
  struct sigaction handler = {.sa_handler = brokered_caught, .sa_flags = SA_RESTART};
  sigemptyset(&handler.sa_mask);
  int forwarded[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT};
  for (size_t index = 0; index < sizeof forwarded / sizeof *forwarded; index++) sigaction(forwarded[index], &handler, NULL);

  // What the tool is to read waits here while its pipe is full, so that what it prints is still taken meanwhile: a tool that
  // can't print stops reading, and both would wait for ever.
  static char waiting[1 << 16];
  size_t waitingAt = 0, waitingCount = 0;
  int flags = fcntl(ends[0], F_GETFL);
  if (flags < 0 || fcntl(ends[0], F_SETFL, flags | O_NONBLOCK) < 0) return fprintf(stderr, "%s: %s\n", tool, strerror(errno)), 1;
  int input = 0, isOver = 0;
  uint32_t status = 0;
  while (!isOver || ends[1] >= 0 || ends[2] >= 0) {
    int isReading = input >= 0 && ends[0] >= 0 && !waitingCount;
    struct pollfd watched[6] = {
      {isReading ? input : -1, POLLIN, 0}, {ends[1], POLLIN, 0}, {ends[2], POLLIN, 0},
      {isOver ? -1 : (int)channel, POLLIN, 0}, {brokered_signals[0], POLLIN, 0}, {waitingCount ? ends[0] : -1, POLLOUT, 0},
    };
    if (poll(watched, 6, -1) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (watched[0].revents) {
      ssize_t count;
      do count = read(input, waiting, sizeof waiting);
      while (count < 0 && errno == EINTR);
      if (count > 0) {
        waitingAt = 0;
        waitingCount = (size_t)count;
        watched[5].revents = POLLOUT;
      } else if (count == 0 || errno != EAGAIN) {
        // What reads it learns that nothing more is coming.
        close(ends[0]);
        ends[0] = input = -1;
      }
    }
    if (watched[5].revents && waitingCount) {
      ssize_t written = write(ends[0], waiting + waitingAt, waitingCount);
      if (written > 0) {
        waitingAt += (size_t)written;
        waitingCount -= (size_t)written;
      } else if (written < 0 && errno != EAGAIN && errno != EINTR) {
        // The tool reads no more.
        close(ends[0]);
        ends[0] = input = -1;
        waitingCount = 0;
      }
    }
    for (int index = 1; index <= 2; index++) {
      if (watched[index].revents && !brokered_pass(ends[index], index)) {
        close(ends[index]);
        ends[index] = -1;
      }
    }
    if (watched[4].revents & POLLIN) {
      unsigned char number, record[9] = {'k', 0, 0, 0, 4};
      if (read(brokered_signals[0], &number, 1) == 1 && !isOver) {
        brokered_put32(record + 5, number);
        (void)brokered_all((int)channel, record, sizeof record, 1);
      }
    }
    if (watched[3].revents) {
      // How the tool ended, as waitpid has it.
      unsigned char answer[9];
      if (!brokered_all((int)channel, answer, sizeof answer, 0) || answer[0]) {
        status = SIGKILL;
      } else {
        status = (uint32_t)answer[5] << 24 | (uint32_t)answer[6] << 16 | (uint32_t)answer[7] << 8 | answer[8];
      }
      isOver = 1;
    }
  }
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  int number = WIFSIGNALED(status) ? WTERMSIG(status) : SIGKILL;
  signal(number, SIG_DFL);
  raise(number);
  return 128 + number;
}
