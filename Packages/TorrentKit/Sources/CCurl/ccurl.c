#include "ccurl.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

// The same calls on every system. macOS has libcurl with its headers, Android's Swift SDK brings the library without them,
// and on iOS Package.swift links the one that Scripts/build-curl.sh builds.
#if defined(__ANDROID__)
#include "curl_android.h"
#elif __has_include(<curl/curl.h>)
#include <curl/curl.h>
#else
#error "FTP on iOS needs libcurl: run Scripts/build-curl.sh, which puts it in Vendor/Curl, then build again. Xcode may need File > Packages > Reset Package Caches to see it."
#endif

// Names that older headers lack, such as the curl 7.81 of Ubuntu 22.04, where Swirl Server's package for Linux is built. The
// numbers are curl's own. A library that doesn't know one answers with an error: then the protocols are given the older way,
// and the connection's number stays unknown, which ccurl_perform allows for.
#if !defined(__ANDROID__) && LIBCURL_VERSION_NUM < 0x075500
#define CURLOPT_PROTOCOLS_STR ((CURLoption)10318)
#endif
#if !defined(__ANDROID__) && LIBCURL_VERSION_NUM < 0x080200
#define CURLINFO_CONN_ID ((CURLINFO)0x600040)
#endif

const size_t ccurl_stop = CURL_READFUNC_ABORT;

struct ccurl {
  CURL *curl;
  // The connection that was asked for names in UTF-8, by curl's number for it, and the one the last request used.
  curl_off_t utf8_connection;
  curl_off_t connection;
};

static pthread_once_t once = PTHREAD_ONCE_INIT;
static int is_ready = 0, resumes_tls13 = 0;

// Whether the TLS library in use continues TLS 1.3 sessions on other connections. LibreSSL, which macOS's libcurl uses,
// doesn't, and Secure Transport stopped at TLS 1.2. With several libraries, the one in use has no parentheses.
static int continues_tls13(const char *tls) {
  while (*tls == ' ' || *tls == '(') {
    if (*tls == ' ') {
      tls++;
      continue;
    }
    const char *end = strchr(tls, ')');
    if (!end) return 0;
    tls = end + 1;
  }
  if (!strncmp(tls, "OpenSSL/", 8)) return atoi(tls + 8) >= 3 || !strncmp(tls + 8, "1.1.1", 5);
  return !strncmp(tls, "BoringSSL", 9) || !strncmp(tls, "AWS-LC", 6) || !strncmp(tls, "quictls", 7);
}

static void start(void) {
  is_ready = curl_global_init(CURL_GLOBAL_DEFAULT) == CURLE_OK;
  const curl_version_info_data *info = is_ready ? curl_version_info(CURLVERSION_FIRST) : NULL;
  resumes_tls13 = info && info->ssl_version && continues_tls13(info->ssl_version);
}

int ccurl_resumes_tls13(void) {
  pthread_once(&once, start);
  return resumes_tls13;
}

void *ccurl_open(void) {
  pthread_once(&once, start);
  if (!is_ready) return NULL;
  struct ccurl *c = calloc(1, sizeof *c);
  if (!c) return NULL;
  c->curl = curl_easy_init();
  if (!c->curl) {
    free(c);
    return NULL;
  }
  c->utf8_connection = -1;
  c->connection = -2;
  return c;
}

void ccurl_close(void *handle) {
  struct ccurl *c = handle;
  curl_easy_cleanup(c->curl);
  free(c);
}

struct progress {
  ccurl_progress report;
  void *context;
};

static int report(void *data, curl_off_t dltotal, curl_off_t dlnow, curl_off_t ultotal, curl_off_t ulnow) {
  struct progress *progress = data;
  return progress->report(progress->context, ulnow);
}

static size_t pass_bytes(char *bytes, size_t size, size_t count, void *data) {
  void **pair = data;
  return ((ccurl_data)pair[0])(bytes, size * count, pair[1]);
}

// Only these protocols: by name, or where the library is older than 7.85 as the older bits (CURLOPT_PROTOCOLS, 181).
static void allow_only(CURL *curl, const char *names, long bits) {
  if (curl_easy_setopt(curl, CURLOPT_PROTOCOLS_STR, names) != CURLE_OK) curl_easy_setopt(curl, 181, bits);
}

// What every request has: the way out, time limits, and progress, which also asks whether to stop.
static void set_common(CURL *curl, const char *proxy, struct progress *state) {
  curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
  // An empty proxy keeps curl from taking one from the environment, and an empty list of exceptions keeps it from
  // going around the relay for some names.
  curl_easy_setopt(curl, CURLOPT_PROXY, proxy ? proxy : "");
  if (proxy) curl_easy_setopt(curl, CURLOPT_NOPROXY, "");
  curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, 20L);
  curl_easy_setopt(curl, CURLOPT_TCP_KEEPALIVE, 1L);
  curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
  curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, report);
  curl_easy_setopt(curl, CURLOPT_XFERINFODATA, state);
}

// The certificates the system trusts. Android has no file of them, so the app writes one from those Android trusts. On iOS,
// iOS itself checks them (Apple SecTrust in Scripts/build-curl.sh), and macOS's libcurl knows the Mac's.
static void trust_system(CURL *curl) {
  curl_easy_setopt(curl, CURLOPT_SSL_VERIFYPEER, 1L);
  curl_easy_setopt(curl, CURLOPT_SSL_VERIFYHOST, 2L);
#ifdef __ANDROID__
  const char *trusted = getenv("URLSessionCertificateAuthorityInfoFile");
  if (trusted) curl_easy_setopt(curl, CURLOPT_CAINFO, trusted);
#endif
}

int ccurl_perform(
  void *handle, const ccurl_request *request, ccurl_data receive, ccurl_data send, ccurl_progress progress, void *context, long *reply) {
  struct ccurl *c = handle;
  CURL *curl = c->curl;
  struct progress state = {progress, context};
  void *receiver[2] = {(void *)receive, context};
  void *sender[2] = {(void *)send, context};
  struct curl_slist *commands = NULL;
  *reply = 0;

  curl_easy_reset(curl);  // Keeps the connection for the next request.
  curl_easy_setopt(curl, CURLOPT_URL, request->url);
  allow_only(curl, "ftp,ftps", 4L | 8L);
  curl_easy_setopt(curl, CURLOPT_USERNAME, request->user);
  curl_easy_setopt(curl, CURLOPT_PASSWORD, request->password);
  curl_easy_setopt(curl, CURLOPT_USE_SSL, (long)(request->security == ccurl_plain ? CURLUSESSL_NONE : CURLUSESSL_ALL));
  // AUTH TLS, as RFC 4217 has it. curl would ask for the older AUTH SSL first.
  curl_easy_setopt(curl, CURLOPT_FTPSSLAUTH, (long)CURLFTPAUTH_TLS);
  // Many servers only take file data over the same TLS session as the commands, so TLS 1.3 only where its sessions continue.
  long versions = CURL_SSLVERSION_TLSv1_2 | (resumes_tls13 ? CURL_SSLVERSION_MAX_DEFAULT : CURL_SSLVERSION_MAX_TLSv1_2);
  if (request->tls == ccurl_tls_12) versions = CURL_SSLVERSION_TLSv1_2 | CURL_SSLVERSION_MAX_TLSv1_2;
  if (request->tls == ccurl_tls_13) versions = CURL_SSLVERSION_TLSv1_3 | CURL_SSLVERSION_MAX_TLSv1_3;
  curl_easy_setopt(curl, CURLOPT_SSLVERSION, versions);
  trust_system(curl);
  set_common(curl, request->proxy, &state);
  curl_easy_setopt(curl, CURLOPT_SERVER_RESPONSE_TIMEOUT, 60L);
  curl_easy_setopt(curl, CURLOPT_FTP_FILEMETHOD, (long)CURLFTPMETHOD_NOCWD);
  // The address in PASV's answer isn't used: servers behind a router often give one that only works on their own network.
  curl_easy_setopt(curl, CURLOPT_FTP_SKIP_PASV_IP, 1L);
  curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, pass_bytes);
  curl_easy_setopt(curl, CURLOPT_WRITEDATA, (void *)receiver);
  // File names in UTF-8, asked for once on each connection. A server that doesn't know the command, which may fail, uses
  // whatever it likes anyway.
  int asks_utf8 = c->utf8_connection != c->connection;
  if (asks_utf8) commands = curl_slist_append(commands, "*OPTS UTF8 ON");
  if (request->listing) curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, request->listing);
  if (request->range) curl_easy_setopt(curl, CURLOPT_RANGE, request->range);
  if (request->command) {
    commands = curl_slist_append(commands, request->command);
    if (request->then) commands = curl_slist_append(commands, request->then);
    curl_easy_setopt(curl, CURLOPT_NOBODY, 1L);
    // The server's answers arrive as headers. Some commands, such as HASH and FEAT, answer with what was asked for.
    curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, pass_bytes);
    curl_easy_setopt(curl, CURLOPT_HEADERDATA, (void *)receiver);
  }
  if (commands) curl_easy_setopt(curl, CURLOPT_QUOTE, commands);
  if (request->upload) {
    curl_easy_setopt(curl, CURLOPT_UPLOAD, 1L);
    curl_easy_setopt(curl, CURLOPT_APPEND, (long)request->append);
    curl_easy_setopt(curl, CURLOPT_READFUNCTION, pass_bytes);
    curl_easy_setopt(curl, CURLOPT_READDATA, (void *)sender);
  } else {
    // A server that stops sending for this long has stopped. Uploads wait for what's sent, which can take longer.
    curl_easy_setopt(curl, CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(curl, CURLOPT_LOW_SPEED_TIME, 60L);
  }
  CURLcode code = curl_easy_perform(curl);
  curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, reply);
  // A connection that curl opened again by itself, such as after the server hung up while it was idle, is asked again
  // with the next request. Without the connection's number, every request asks.
  curl_off_t connection = -1;
  if (curl_easy_getinfo(curl, CURLINFO_CONN_ID, &connection) != CURLE_OK || connection < 0) connection = -2;
  c->connection = connection;
  if (asks_utf8 && code == CURLE_OK && connection >= 0) c->utf8_connection = connection;
  curl_slist_free_all(commands);
  return code;
}

int ccurl_http(
  void *handle, const ccurl_http_request *request, ccurl_data header, ccurl_data receive, ccurl_data send, ccurl_progress progress,
  void *context, long *status) {
  struct ccurl *c = handle;
  CURL *curl = c->curl;
  struct progress state = {progress, context};
  void *heads[2] = {(void *)header, context};
  void *receiver[2] = {(void *)receive, context};
  void *sender[2] = {(void *)send, context};
  struct curl_slist *lines = NULL;
  *status = 0;
  // A key is needed to take only that key.
  if (request->check == ccurl_check_pinned && (!request->pinned_key || strncmp(request->pinned_key, "sha256//", 8))) return CURLE_BAD_FUNCTION_ARGUMENT;

  curl_easy_reset(curl);  // Keeps the connection for the next request.
  curl_easy_setopt(curl, CURLOPT_URL, request->url);
  // Only HTTPS, and redirects are the caller's: following one would hand the request's keys to another server.
  allow_only(curl, "https", 2L);
  curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 0L);
  curl_easy_setopt(curl, CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
  curl_easy_setopt(curl, CURLOPT_SSLVERSION, (long)(CURL_SSLVERSION_TLSv1_2 | CURL_SSLVERSION_MAX_DEFAULT));
  int is_probe = request->probe || request->check == ccurl_check_none;
  if (request->check == ccurl_check_system) {
    trust_system(curl);
  } else {
    // The person's choice, not an authority's: neither who signed the certificate nor its name count, only its key, which
    // curl compares before it sends or reads anything.
    curl_easy_setopt(curl, CURLOPT_SSL_VERIFYPEER, 0L);
    curl_easy_setopt(curl, CURLOPT_SSL_VERIFYHOST, 0L);
    if (request->check == ccurl_check_pinned) curl_easy_setopt(curl, CURLOPT_PINNEDPUBLICKEY, request->pinned_key);
  }
  set_common(curl, request->proxy, &state);
  long patience = request->patience >= 10 && request->patience <= 600 ? request->patience : 60L;
  curl_easy_setopt(curl, CURLOPT_LOW_SPEED_LIMIT, 1L);
  curl_easy_setopt(curl, CURLOPT_LOW_SPEED_TIME, patience);
  if (is_probe) {
    curl_easy_setopt(curl, CURLOPT_CONNECT_ONLY, 1L);
    curl_easy_setopt(curl, CURLOPT_CERTINFO, 1L);
  } else {
    curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, pass_bytes);
    curl_easy_setopt(curl, CURLOPT_HEADERDATA, (void *)heads);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, pass_bytes);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, (void *)receiver);
    for (int index = 0; request->headers && index < request->header_count; index++) lines = curl_slist_append(lines, request->headers[index]);
    // curl would wait for "100 Continue" before larger bodies, which some servers never send.
    lines = curl_slist_append(lines, "Expect:");
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, lines);
    // HEAD's answer says how long a body is that it doesn't have.
    if (!strcmp(request->method, "HEAD")) curl_easy_setopt(curl, CURLOPT_NOBODY, 1L);
    else if (strcmp(request->method, "GET")) curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, request->method);
    if (request->body_size != CCURL_NO_BODY) {
      curl_easy_setopt(curl, CURLOPT_UPLOAD, 1L);
      curl_easy_setopt(curl, CURLOPT_READFUNCTION, pass_bytes);
      curl_easy_setopt(curl, CURLOPT_READDATA, (void *)sender);
      // Without a size, the body goes in chunks.
      if (request->body_size >= 0) curl_easy_setopt(curl, CURLOPT_INFILESIZE_LARGE, (curl_off_t)request->body_size);
    }
  }
  CURLcode code = curl_easy_perform(curl);
  if (!is_probe) curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, status);
  curl_slist_free_all(lines);
  return code;
}

size_t ccurl_certificate(void *handle, char *text, size_t size) {
  struct ccurl *c = handle;
  struct curl_certinfo *info = NULL;
  if (curl_easy_getinfo(c->curl, CURLINFO_CERTINFO, &info) != CURLE_OK || !info || info->num_of_certs < 1 || !info->certinfo) return 0;
  // The server's own certificate comes first, with its PEM among the other things curl says about it.
  for (struct curl_slist *line = info->certinfo[0]; line; line = line->next) {
    if (!line->data || strncmp(line->data, "Cert:", 5)) continue;
    const char *pem = line->data + 5;
    size_t length = strlen(pem);
    if (text && length < size) memcpy(text, pem, length + 1);
    return length;
  }
  return 0;
}

void ccurl_wipe(char *text) {
  volatile char *byte = text;
  while (*byte) *byte++ = 0;
}
