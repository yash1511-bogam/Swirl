// FTP for iOS, which has no libcurl. Does what ccurl.c asks of curl, with the same error codes. TLS comes from
// Secure Transport: unlike Network.framework it can start halfway through a connection, and continue the session of
// the command connection on the one for data, which many servers insist on.
#ifdef __APPLE__
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE || defined(CCURL_OWN)
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include "ccurl.h"
#include <Security/SecureTransport.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

const size_t ccurl_stop = 0x10000000;

enum {
  OK = 0, HOST = 6, CONNECT = 7, WEIRD = 8, ACCESS = 9, PARTIAL = 18, RETRIEVE = 19, QUOTE = 21, UPLOAD = 25, MEMORY = 27, TIMEOUT = 28,
  TLS = 35, STOPPED = 42, SEND = 55, RECEIVE = 56, UNTRUSTED = 60, NO_TLS = 64, LOGIN = 67, FULL = 70, MISSING = 78
};

typedef struct client client;

typedef struct {
  client *owner;
  int fd;
  SSLContextRef tls;
} channel;

struct client {
  channel control;
  char input[4096];
  size_t start, end;
  // Who it's connected to and as whom, so another account never gets this connection.
  char *identity;
  char host[256], port[8];
  int security;
  long reply;
  int failure;
  // Only during a request.
  ccurl_progress progress;
  void *context;
  long long uploaded;
};

static int stopped(client *c) {
  if (c->progress && c->progress(c->context, c->uploaded)) c->failure = STOPPED;
  return c->failure == STOPPED;
}

// Waits for a socket, asking every half second whether to stop.
static int ready(client *c, int fd, short events, int seconds) {
  for (int waited = 0; waited < seconds * 2; waited++) {
    if (stopped(c)) return 0;
    struct pollfd wait = {fd, events, 0};
    int count = poll(&wait, 1, 500);
    if (count > 0) return 1;
    if (count < 0 && errno != EINTR) break;
  }
  if (!c->failure) c->failure = TIMEOUT;
  return 0;
}

static ssize_t raw_read(channel *l, void *bytes, size_t count) {
  while (1) {
    ssize_t got = read(l->fd, bytes, count);
    if (got >= 0) return got;
    if (errno == EAGAIN) {
      if (!ready(l->owner, l->fd, POLLIN, 60)) return -1;
    } else if (errno != EINTR) {
      l->owner->failure = RECEIVE;
      return -1;
    }
  }
}

static int raw_write(channel *l, const char *bytes, size_t count) {
  while (count) {
    ssize_t sent = write(l->fd, bytes, count);
    if (sent > 0) {
      bytes += sent;
      count -= sent;
    } else if (errno == EAGAIN) {
      if (!ready(l->owner, l->fd, POLLOUT, 60)) return 0;
    } else if (errno != EINTR) {
      l->owner->failure = SEND;
      return 0;
    }
  }
  return 1;
}

static OSStatus tls_read(SSLConnectionRef link, void *data, size_t *length) {
  channel *l = (channel *)link;
  size_t wanted = *length, done = 0;
  while (done < wanted) {
    ssize_t got = raw_read(l, (char *)data + done, wanted - done);
    if (got <= 0) {
      *length = done;
      return got == 0 ? errSSLClosedNoNotify : errSSLClosedAbort;
    }
    done += got;
  }
  return noErr;
}

static OSStatus tls_write(SSLConnectionRef link, const void *data, size_t *length) {
  if (raw_write((channel *)link, data, *length)) return noErr;
  *length = 0;
  return errSSLClosedAbort;
}

static ssize_t link_read(channel *l, char *bytes, size_t count) {
  if (!l->tls) return raw_read(l, bytes, count);
  size_t got = 0;
  OSStatus status = SSLRead(l->tls, bytes, count, &got);
  if (got) return got;
  // Many servers just hang up instead of saying goodbye. The answer on the command connection tells if all arrived.
  if (status == errSSLClosedGraceful || status == errSSLClosedNoNotify) return 0;
  if (!l->owner->failure) l->owner->failure = RECEIVE;
  return -1;
}

static int link_write(channel *l, const char *bytes, size_t count) {
  if (!l->tls) return raw_write(l, bytes, count);
  while (count) {
    size_t sent = 0;
    if (SSLWrite(l->tls, bytes, count, &sent) != noErr) {
      if (!l->owner->failure) l->owner->failure = SEND;
      return 0;
    }
    bytes += sent;
    count -= sent;
  }
  return 1;
}

static void link_close(channel *l) {
  if (l->tls) {
    if (!l->owner->failure) SSLClose(l->tls);
    CFRelease(l->tls);
    l->tls = NULL;
  }
  if (l->fd >= 0) close(l->fd);
  l->fd = -1;
}

static int link_protect(channel *l) {
  client *c = l->owner;
  l->tls = SSLCreateContext(NULL, kSSLClientSide, kSSLStreamType);
  if (!l->tls) return MEMORY;
  char peer[300];
  snprintf(peer, sizeof peer, "%s:%s", c->host, c->port);
  SSLSetIOFuncs(l->tls, tls_read, tls_write);
  SSLSetConnection(l->tls, l);
  // Sessions can be continued with TLS 1.2, but not with 1.3.
  SSLSetProtocolVersionMin(l->tls, kTLSProtocol12);
  SSLSetProtocolVersionMax(l->tls, kTLSProtocol12);
  SSLSetPeerDomainName(l->tls, c->host, strlen(c->host));
  SSLSetPeerID(l->tls, peer, strlen(peer));
  OSStatus status;
  do status = SSLHandshake(l->tls);
  while (status == errSSLWouldBlock);
  if (status == noErr) return OK;
  if (c->failure == STOPPED || c->failure == TIMEOUT) return c->failure;
  switch (status) {
    case errSSLXCertChainInvalid: case errSSLBadCert: case errSSLUnknownRootCert: case errSSLNoRootCert: case errSSLCertExpired:
    case errSSLCertNotYetValid: case errSSLHostNameMismatch: case errSSLPeerAuthCompleted:
      return c->failure = UNTRUSTED;
    default: return c->failure = TLS;
  }
}

static int link_open(channel *l, const char *host, const char *port) {
  client *c = l->owner;
  struct addrinfo hints = {.ai_socktype = SOCK_STREAM}, *list = NULL;
  if (getaddrinfo(host, port, &hints, &list)) return c->failure = HOST;
  int result = CONNECT;
  for (struct addrinfo *a = list; a && l->fd < 0; a = a->ai_next) {
    int fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol), yes = 1;
    if (fd < 0) continue;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &yes, sizeof yes);
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof yes);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    int code = 0;
    socklen_t size = sizeof code;
    c->failure = OK;
    if (connect(fd, a->ai_addr, a->ai_addrlen) == 0
        || (errno == EINPROGRESS && ready(c, fd, POLLOUT, 20) && getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0 && code == 0)) {
      l->fd = fd;
      result = OK;
    } else {
      result = c->failure ? c->failure : CONNECT;
      close(fd);
      if (result == STOPPED) break;
    }
  }
  freeaddrinfo(list);
  return c->failure = result;
}

// One line from the server, without its end.
static int read_line(client *c, char *line, size_t size) {
  size_t count = 0;
  while (1) {
    if (c->start == c->end) {
      ssize_t got = link_read(&c->control, c->input, sizeof c->input);
      if (got <= 0) {
        if (!c->failure) c->failure = RECEIVE;
        return 0;
      }
      c->start = 0;
      c->end = got;
    }
    char byte = c->input[c->start++];
    if (byte == '\n') break;
    if (byte != '\r' && count + 1 < size) line[count++] = byte;
  }
  line[count] = 0;
  return 1;
}

// A whole answer, whose last line starts with its code and a space.
static long answer(client *c, char *text, size_t size) {
  char line[1024], code[4] = "";
  for (int lines = 0; lines < 1000; lines++) {
    if (!read_line(c, line, sizeof line)) return 0;
    int is_code = line[0] >= '1' && line[0] <= '5' && strlen(line) >= 3;
    if (!code[0] && is_code) memcpy(code, line, 3);
    if (is_code && !strncmp(line, code, 3) && line[3] != '-') {
      if (text) strlcpy(text, line, size);
      return c->reply = atol(code);
    }
  }
  c->failure = WEIRD;
  return 0;
}

static long ask(client *c, const char *command, const char *argument, char *text, size_t size) {
  size_t length = strlen(command) + (argument ? strlen(argument) + 1 : 0) + 3;
  char *line = malloc(length);
  if (!line) return 0;
  snprintf(line, length, argument ? "%s %s\r\n" : "%s\r\n", command, argument);
  int sent = link_write(&c->control, line, strlen(line));
  ccurl_wipe(line);
  free(line);
  return sent ? answer(c, text, size) : 0;
}

static void hang_up(client *c) {
  link_close(&c->control);
  c->start = c->end = 0;
  if (c->identity) {
    ccurl_wipe(c->identity);
    free(c->identity);
  }
  c->identity = NULL;
}

static int sign_in(client *c, const ccurl_request *request) {
  int code = link_open(&c->control, c->host, c->port);
  if (code) return code;
  if (c->security == ccurl_implicit_tls && (code = link_protect(&c->control))) return code;
  long reply = answer(c, NULL, 0);
  while (reply == 120) reply = answer(c, NULL, 0);
  if (!reply) return c->failure;
  if (reply != 220) return reply == 421 ? CONNECT : WEIRD;
  if (c->security == ccurl_explicit_tls) {
    reply = ask(c, "AUTH", "TLS", NULL, 0);
    if (!reply) return c->failure;
    // Anything that was sent along before TLS started could come from someone in between.
    if (reply != 234 || c->start != c->end) return NO_TLS;
    if ((code = link_protect(&c->control))) return code;
  }
  reply = ask(c, "USER", request->user, NULL, 0);
  if (reply == 331) reply = ask(c, "PASS", request->password, NULL, 0);
  if (!reply) return c->failure;
  if (reply != 230 && reply != 202) return LOGIN;
  if (c->security != ccurl_plain) {
    if (!ask(c, "PBSZ", "0", NULL, 0)) return c->failure;
    if (ask(c, "PROT", "P", NULL, 0) != 200) return c->failure ? c->failure : NO_TLS;
  }
  // File names in UTF-8. Servers that don't know the command use whatever they like anyway.
  if (!ask(c, "OPTS", "UTF8 ON", NULL, 0) || !ask(c, "TYPE", "I", NULL, 0)) return c->failure;
  return OK;
}

static int open_data(client *c, channel *data) {
  char text[1024], port[8] = "";
  long reply = ask(c, "EPSV", NULL, text, sizeof text);
  if (!reply) return c->failure;
  char *open = strchr(text, '(');
  int number = 0;
  if (reply == 229 && open && sscanf(open, "(|||%d|)", &number) == 1 && number > 0 && number < 65536) {
    snprintf(port, sizeof port, "%d", number);
  } else {
    reply = ask(c, "PASV", NULL, text, sizeof text);
    if (!reply) return c->failure;
    int n[6];
    char *digits = text + 3;
    digits += strcspn(digits, "0123456789");
    if (reply != 227 || sscanf(digits, "%d,%d,%d,%d,%d,%d", n, n + 1, n + 2, n + 3, n + 4, n + 5) != 6) return WEIRD;
    // The address isn't used: servers behind a router often give one that only works on their own network.
    snprintf(port, sizeof port, "%d", (n[4] & 255) << 8 | (n[5] & 255));
  }
  return link_open(data, c->host, port);
}

// ftp://[host]:port/path, as FTPServer.url makes it.
static char *parse(client *c, const char *url) {
  const char *at = strstr(url, "://");
  if (!at) return NULL;
  strlcpy(c->port, strncmp(url, "ftps", 4) ? "21" : "990", sizeof c->port);
  at += 3;
  const char *end = at + strcspn(at, "/"), *host = at, *host_end;
  if (*at == '[') {
    host = at + 1;
    host_end = memchr(host, ']', end - host);
    if (!host_end) return NULL;
    at = host_end + 1;
  } else {
    host_end = at + strcspn(at, ":/");
    at = host_end;
  }
  if (*at == ':') snprintf(c->port, sizeof c->port, "%.*s", (int)(end - at - 1), at + 1);
  snprintf(c->host, sizeof c->host, "%.*s", (int)(host_end - host), host);
  char *path = strdup(*end ? end + 1 : ""), *to = path;
  if (!path) return NULL;
  for (char *from = path; *from; from++) {
    char hex[3] = {from[0], from[0] ? from[1] : 0, 0};
    if (*from == '%' && from[1] && from[2]) {
      hex[0] = from[1];
      hex[1] = from[2];
      *to++ = (char)strtol(hex, NULL, 16);
      from += 2;
    } else {
      *to++ = *from;
    }
  }
  while (to > path && to[-1] == '/') to--;
  *to = 0;
  return path;
}

static int transfer(client *c, const ccurl_request *request, const char *path, ccurl_data receive, ccurl_data send, void *context) {
  if (request->command) {
    long reply = ask(c, request->command, NULL, NULL, 0);
    if (reply && reply < 400 && request->then) reply = ask(c, request->then, NULL, NULL, 0);
    return !reply ? c->failure : reply >= 400 ? QUOTE : OK;
  }
  int is_listing = !request->upload && (request->listing || !*path || request->url[strlen(request->url) - 1] == '/');
  channel data = {c, -1, NULL};
  int code = open_data(c, &data);
  if (code) return code;

  long long left = -1;
  if (request->range) {
    long long first = 0, last = 0;
    if (sscanf(request->range, "%lld-%lld", &first, &last) == 2) left = last - first + 1;
    char number[24];
    snprintf(number, sizeof number, "%lld", first);
    if (ask(c, "REST", number, NULL, 0) != 350) {
      link_close(&data);
      return c->failure ? c->failure : 31;
    }
  }
  const char *command = request->upload ? (request->append ? "APPE" : "STOR") : is_listing ? (request->listing ? request->listing : "LIST") : "RETR";
  long reply = ask(c, command, *path ? path : NULL, NULL, 0);
  if (reply < 100 || reply >= 200) {
    link_close(&data);
    if (!reply) return c->failure;
    if (is_listing && reply == 450) return OK;  // Nothing in it.
    if (request->upload) return reply == 452 || reply == 552 ? FULL : UPLOAD;
    return !is_listing && reply == 550 ? MISSING : RETRIEVE;
  }
  if (c->security != ccurl_plain && (code = link_protect(&data))) {
    link_close(&data);
    return code;
  }

  const size_t size = 65536;
  char *bytes = malloc(size);
  if (!bytes) code = MEMORY;
  int is_cut = 0;
  while (!code) {
    if (stopped(c)) {
      code = STOPPED;
    } else if (request->upload) {
      size_t count = send(bytes, size, context);
      if (count == ccurl_stop) code = STOPPED;
      else if (!count) break;
      else if (!link_write(&data, bytes, count)) code = c->failure;
      else c->uploaded += count;
    } else {
      ssize_t count = link_read(&data, bytes, size);
      if (count < 0) code = c->failure;
      if (count <= 0) break;
      if (left >= 0 && count >= left) {
        count = left;
        is_cut = 1;
      }
      if (left >= 0) left -= count;
      if (receive(bytes, count, context) != (size_t)count) code = STOPPED;
      if (is_cut) break;
    }
  }
  free(bytes);
  link_close(&data);
  // After a broken upload the server still says why, such as a full disk.
  if (code && code != SEND) return code;
  c->failure = OK;
  reply = answer(c, NULL, 0);
  if (!reply) return code ? code : c->failure;
  if (reply < 300 || is_cut) return code;
  return reply == 452 || reply == 552 ? FULL : request->upload ? UPLOAD : PARTIAL;
}

void *ccurl_open(void) {
  client *c = calloc(1, sizeof(client));
  if (!c) return NULL;
  c->control = (channel){c, -1, NULL};
  return c;
}

void ccurl_close(void *handle) {
  hang_up(handle);
  free(handle);
}

int ccurl_perform(
  void *handle, const ccurl_request *request, ccurl_data receive, ccurl_data send, ccurl_progress progress, void *context, long *reply) {
  client *c = handle;
  c->progress = progress;
  c->context = context;
  c->uploaded = 0;
  c->failure = OK;
  c->reply = 0;
  *reply = 0;
  if (strpbrk(request->user, "\r\n") || strpbrk(request->password, "\r\n")) return LOGIN;

  char host[sizeof c->host], port[sizeof c->port];
  memcpy(host, c->host, sizeof host);
  memcpy(port, c->port, sizeof port);
  char *path = parse(c, request->url);
  if (!path) return 3;
  char *identity = NULL;
  asprintf(&identity, "%s\n%s\n%d", request->user, request->password, request->security);
  int code = MEMORY, is_reused = c->control.fd >= 0;
  if (is_reused && (!identity || !c->identity || strcmp(identity, c->identity) || strcmp(host, c->host) || strcmp(port, c->port))) is_reused = 0;
  if (is_reused) {
    // A server that lost patience has hung up or said goodbye.
    struct pollfd wait = {c->control.fd, POLLIN, 0};
    if (poll(&wait, 1, 0) != 0) is_reused = 0;
  }
  if (!is_reused) {
    c->failure = STOPPED;  // Closes without a goodbye that nobody hears.
    hang_up(c);
    c->failure = OK;
    c->security = request->security;
    c->identity = identity;
    code = identity ? sign_in(c, request) : MEMORY;
  } else {
    ccurl_wipe(identity);
    free(identity);
    code = OK;
  }
  if (!code) code = transfer(c, request, path, receive, send, context);
  free(path);
  *reply = c->reply;
  c->progress = NULL;
  c->context = NULL;
  return code;
}
#endif
#endif
