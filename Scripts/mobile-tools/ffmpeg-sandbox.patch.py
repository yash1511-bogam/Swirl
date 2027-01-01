"""Lets FFmpeg work in Android's isolated process. Usage: ffmpeg-sandbox.patch.py <source>

There it can't open a file or make a connection of its own. sandbox.c, which starts it through the app, opens the files on
the command line and passes them on, and makes connections to Swirl's relay for it. These changes find them:

- Opening a file looks up its name in SWIRL_FILE_<n>=<r|w|e>:<number>:<name>, the descriptor for reading or writing it,
  each handed out once, or the reason there's none.
- A TCP connection is asked for on the descriptor in SWIRL_CONNECT, which answers with a connected one, or none.

Both only apply when SWIRL_SANDBOXED is set, so FFmpeg is the same as ever otherwise. build-ffmpeg.sh runs this on
FFmpeg's sources for Android.
"""
import pathlib
import re
import sys

source = pathlib.Path(sys.argv[1])


def patch(name, pattern, by):
    file = source / name
    text, found = re.subn(pattern, by, file.read_text(), count=1, flags=re.M)
    assert found == 1, f"{name}: {pattern} isn't there"
    file.write_text(text)


OPEN = r"""
/* Swirl: in Android's isolated process, the files come as descriptors. See Scripts/mobile-tools/ffmpeg-sandbox.patch.py. */
#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
extern char **environ;
static pthread_mutex_t swirl_files_lock = PTHREAD_MUTEX_INITIALIZER;
static char swirl_files_taken[1024];

static int swirl_open(const char *name, int flags, unsigned int mode)
{
    int writing = (flags & O_ACCMODE) != O_RDONLY, found = -1, problem = EACCES;
    if (!getenv("SWIRL_SANDBOXED"))
        return open(name, flags, mode);
    pthread_mutex_lock(&swirl_files_lock);
    for (char **entry = environ; *entry && found < 0; entry++) {
        const char *value = strchr(*entry, '=');
        char *end;
        long number;
        if (strncmp(*entry, "SWIRL_FILE_", 11) || !value || !value[1] || value[2] != ':')
            continue;
        number = strtol(value + 3, &end, 10);
        if (end == value + 3 || *end != ':' || strcmp(end + 1, name) || number < 0)
            continue;
        if (value[1] == 'e') {
            problem = (int)number;
            continue;
        }
        if ((value[1] == 'w') != writing || number >= (long)sizeof(swirl_files_taken) || swirl_files_taken[number])
            continue;
        swirl_files_taken[number] = 1;
        found = (int)number;
    }
    pthread_mutex_unlock(&swirl_files_lock);
    if (found < 0) {
        errno = problem;
        return -1;
    }
    if (writing && (flags & O_TRUNC) && ftruncate(found, 0) < 0) {
        problem = errno;
        close(found);
        errno = problem;
        return -1;
    }
    if (flags & O_APPEND)
        fcntl(found, F_SETFL, fcntl(found, F_GETFL) | O_APPEND);
    return found;
}

"""

CONNECT = r"""
/* Swirl: in Android's isolated process, connections come from the program that started FFmpeg, and only to Swirl's relay.
 * See Scripts/mobile-tools/ffmpeg-sandbox.patch.py. */
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>
static pthread_mutex_t swirl_connect_lock = PTHREAD_MUTEX_INITIALIZER;

static int swirl_direct_open(URLContext *h, const char *uri, int flags);

static int swirl_relay_open(URLContext *h, const char *uri)
{
    TCPContext *s = h->priv_data;
    char proto[16], host[256], path[16], listening[16];
    const char *channel = getenv("SWIRL_CONNECT"), *query = strchr(uri, '?');
    unsigned char request[3 + sizeof(host)], status = 1;
    char control[CMSG_SPACE(sizeof(int))];
    struct iovec part = { &status, 1 };
    struct msghdr message = { 0 };
    struct cmsghdr *header;
    size_t length;
    int port = -1, link, fd = -1;

    av_url_split(proto, sizeof(proto), NULL, 0, host, sizeof(host), &port, path, sizeof(path), uri);
    if (strcmp(proto, "tcp") || port <= 0 || port >= 65536)
        return AVERROR(EINVAL);
    if (query && av_find_info_tag(listening, sizeof(listening), "listen", query))
        return AVERROR(EACCES);
    if (!channel)
        return AVERROR(EACCES);
    length = strlen(host);
    request[0] = port >> 8;
    request[1] = port & 255;
    request[2] = (unsigned char)length;
    memcpy(request + 3, host, length);
    link = atoi(channel);
    message.msg_iov = &part;
    message.msg_iovlen = 1;
    message.msg_control = control;
    message.msg_controllen = sizeof(control);
    pthread_mutex_lock(&swirl_connect_lock);
    if (write(link, request, 3 + length) == (ssize_t)(3 + length) && recvmsg(link, &message, MSG_CMSG_CLOEXEC) == 1) {
        header = CMSG_FIRSTHDR(&message);
        if (header && header->cmsg_level == SOL_SOCKET && header->cmsg_type == SCM_RIGHTS)
            memcpy(&fd, CMSG_DATA(header), sizeof(int));
        if (status && fd >= 0) {
            close(fd);
            fd = -1;
        }
    }
    pthread_mutex_unlock(&swirl_connect_lock);
    if (fd < 0)
        return AVERROR(ECONNREFUSED);
    ff_socket_nonblock(fd, 1);
    if (s->rw_timeout >= 0)
        h->rw_timeout = s->rw_timeout;
    h->is_streamed = 1;
    s->fd = fd;
    return 0;
}

static int tcp_open(URLContext *h, const char *uri, int flags)
{
    if (getenv("SWIRL_SANDBOXED"))
        return swirl_relay_open(h, uri);
    return swirl_direct_open(h, uri, flags);
}

static int swirl_direct_open(URLContext *h, const char *uri, int flags)"""

patch("libavutil/file_open.c", r"^int avpriv_open\(const char \*filename, int flags, \.\.\.\)$", lambda m: OPEN + m.group(0))
patch("libavutil/file_open.c", r"^(\s*)fd = open\(filename, flags, mode\);$", lambda m: m.group(1) + "fd = swirl_open(filename, flags, mode);")
patch("libavformat/tcp.c", r"^static int tcp_open\(URLContext \*h, const char \*uri, int flags\)$", lambda m: CONNECT)
