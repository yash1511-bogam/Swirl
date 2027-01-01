// Stands in for QuickJS, which yt-dlp uses to run scripts from sites such as YouTube. The app runs them in Android's
// own JavaScript sandbox, which is far faster and can't reach the network or any files. It listens on a socket that
// only this app can use, named in SWIRL_SCRIPTS.
// Usage: libqjs.so --script <file>. Inside yt-dlp's own isolated process, where SWIRL_BROKER names its channel, it hands the
// script to ytdlp-sandbox.c instead, which runs this again with the app's rights (brokered.h).
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include "brokered.h"

static int all(int fd, void *bytes, size_t count, int writing) {
  for (size_t done = 0; done < count;) {
    ssize_t part = writing ? write(fd, (char *)bytes + done, count - done) : read(fd, (char *)bytes + done, count - done);
    if (part <= 0) return 0;
    done += part;
  }
  return 1;
}

int main(int argc, char **argv) {
  if (argc < 3 || strcmp(argv[1], "--script")) {
    // What yt-dlp looks at to see what it's dealing with.
    puts("QuickJS-ng version 0.19.0");
    return 1;
  }
  if (getenv("SWIRL_BROKER")) return brokered_run('j', argc, argv);
  const char *name = getenv("SWIRL_SCRIPTS");
  FILE *file = fopen(argv[2], "rb");
  if (!name || !file) return 1;
  fseek(file, 0, SEEK_END);
  uint32_t size = (uint32_t)ftell(file);
  rewind(file);
  char *script = malloc(size ? size : 1);
  if (!script || fread(script, 1, size, file) != size) return 1;

  struct sockaddr_un address = {.sun_family = AF_UNIX};
  // An abstract name, which starts with a zero.
  strncpy(address.sun_path + 1, name, sizeof address.sun_path - 2);
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0 || connect(fd, (struct sockaddr *)&address, sizeof(sa_family_t) + 1 + strlen(address.sun_path + 1))) {
    perror("scripts");
    return 1;
  }
  // Both ways: a length, then as many bytes. The answer starts with a byte that says whether it worked.
  uint8_t length[4] = {size >> 24, size >> 16, size >> 8, size}, worked = 0;
  if (!all(fd, length, 4, 1) || !all(fd, script, size, 1) || !all(fd, &worked, 1, 0) || !all(fd, length, 4, 0)) return 1;
  size = (uint32_t)length[0] << 24 | length[1] << 16 | length[2] << 8 | length[3];
  char *answer = malloc(size ? size : 1);
  if (!answer || !all(fd, answer, size, 0)) return 1;
  fwrite(answer, 1, size, worked ? stdout : stderr);
  return worked ? 0 : 1;
}
