// HTTP trackers over one kind of address on Android and Linux (TrackerHTTP+Curl.swift): one GET to an address that was looked
// up the route's way already, over that kind of address only, bound to the route's network if it has one, and with TLS that
// checks the certificate against what the system trusts. Redirects aren't followed and nothing is unpacked: Swift does both,
// the same way as on Apple's systems, which use Network.framework instead.
#include "ccurl.h"

#ifdef __linux__
#ifdef __ANDROID__
#include "curl_android.h"
#else
// The callbacks here take curl's types as plain numbers, which its checks for GCC would take for mistakes.
#define CURL_DISABLE_TYPECHECK
#include <curl/curl.h>
#endif
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

// curl's numbers for what this file asks of it, under names of its own.
enum {
  tracker_url = 10002,
  tracker_write_data = 10001,
  tracker_write_function = 20011,
  tracker_header_data = 10029,
  tracker_header_function = 20079,
  tracker_header_list = 10023,
  tracker_proxy = 10004,
  tracker_ca_info = 10065,
  tracker_ssl_version = 32,
  tracker_verify_peer = 64,
  tracker_verify_host = 81,
  tracker_no_signal = 99,
  tracker_no_progress = 43,
  tracker_progress_function = 20219,
  tracker_progress_data = 10057,
  tracker_protocols = 10318,
  // The same as bits, for a library older than 7.85, such as Ubuntu 22.04's.
  tracker_protocol_bits = 181,
  tracker_follow_location = 52,
  tracker_http_version = 84,
  tracker_content_decoding = 158,
  tracker_resolve = 10203,
  tracker_ip_resolve = 113,
  tracker_sockopt_function = 20148,
  tracker_sockopt_data = 10149,
  tracker_timeout_ms = 155,
  tracker_connect_timeout_ms = 156,
  tracker_max_file_size = 114,
};
enum { tracker_info_status = 0x200002, tracker_failed_init = 2, tracker_out_of_memory = 27 };

const char *curl_easy_strerror(CURLcode code);

struct exchange {
  ccurl_tracker_data head;
  ccurl_tracker_data body;
  ccurl_tracker_socket bind;
  ccurl_tracker_stop stop;
  void *context;
};

static size_t take_head(char *bytes, size_t size, size_t count, void *data) {
  struct exchange *exchange = data;
  return exchange->head(bytes, size * count, exchange->context);
}

static size_t take_body(char *bytes, size_t size, size_t count, void *data) {
  struct exchange *exchange = data;
  return exchange->body(bytes, size * count, exchange->context);
}

// Each new socket, before it connects: that's when it's bound, so that not even the first packet goes another way.
static int prepare(void *data, int fd, int purpose) {
  struct exchange *exchange = data;
  return exchange->bind(exchange->context, fd) == 0 ? 0 : 1;
}

static int report(void *data, curl_off_t down_total, curl_off_t down, curl_off_t up_total, curl_off_t up) {
  struct exchange *exchange = data;
  return exchange->stop(exchange->context);
}

static pthread_once_t once = PTHREAD_ONCE_INIT;
static void start(void) { curl_global_init(3L); }

static void wipe(char *text) {
  volatile char *byte = text;
  while (*byte) *byte++ = 0;
}

// curl's copies of the header lines, wiped before they're freed like the others.
static void free_lines(struct curl_slist *list) {
  for (struct curl_slist *line = list; line; line = line->next) {
    if (line->data) wipe(line->data);
  }
  curl_slist_free_all(list);
}

// The header lines, one for each line of `text`. A copy that held a login is wiped before it's freed. NULL in `failed` when
// one couldn't be added, and then nothing is sent: a request without its login would only fail in another way.
static struct curl_slist *header_lines(const char *text, int *failed) {
  struct curl_slist *list = NULL;
  *failed = 0;
  while (*text) {
    const char *end = strchr(text, '\n');
    size_t length = end ? (size_t)(end - text) : strlen(text);
    if (length > 0) {
      char *line = strndup(text, length);
      struct curl_slist *longer = line ? curl_slist_append(list, line) : NULL;
      if (line) {
        wipe(line);
        free(line);
      }
      if (!longer) {
        *failed = 1;
        return list;
      }
      list = longer;
    }
    text += length;
    if (*text == '\n') text++;
  }
  return list;
}

int ccurl_tracker_get(
  const ccurl_tracker_request *request, ccurl_tracker_data head, ccurl_tracker_data body, ccurl_tracker_socket bind,
  ccurl_tracker_stop stop, void *context, long *status) {
  *status = 0;
  pthread_once(&once, start);
  void *handle = curl_easy_init();
  if (!handle) return tracker_failed_init;
  struct exchange exchange = {head, body, bind, stop, context};
  int failed = 0;
  struct curl_slist *fields = header_lines(request->headers, &failed);
  struct curl_slist *resolve = request->resolve ? curl_slist_append(NULL, request->resolve) : NULL;
  if (failed || (request->resolve && !resolve)) {
    free_lines(fields);
    curl_slist_free_all(resolve);
    curl_easy_cleanup(handle);
    return tracker_out_of_memory;
  }
  curl_easy_setopt(handle, tracker_url, request->url);
  if (curl_easy_setopt(handle, tracker_protocols, "http,https") != 0) curl_easy_setopt(handle, tracker_protocol_bits, 3L);
  curl_easy_setopt(handle, tracker_follow_location, 0L);
  // HTTP/1.1.
  curl_easy_setopt(handle, tracker_http_version, 2L);
  // Only this kind of address, and the one that was looked up the route's way instead of curl's own lookup.
  curl_easy_setopt(handle, tracker_ip_resolve, request->family == 6 ? 2L : 1L);
  if (resolve) curl_easy_setopt(handle, tracker_resolve, resolve);
  // Never a proxy from the environment, such as the relay that URLSession may go through: this goes the way it was decided.
  curl_easy_setopt(handle, tracker_proxy, "");
  curl_easy_setopt(handle, tracker_header_list, fields);
  // The body comes as it was sent, and Swift unpacks it within its limits.
  curl_easy_setopt(handle, tracker_content_decoding, 0L);
  curl_easy_setopt(handle, tracker_verify_peer, 1L);
  curl_easy_setopt(handle, tracker_verify_host, 2L);
  // TLS 1.2 at least.
  curl_easy_setopt(handle, tracker_ssl_version, 6L);
  // Written by the Android app from the certificates Android trusts. Elsewhere curl knows the system's own.
  const char *trusted = getenv("URLSessionCertificateAuthorityInfoFile");
  if (trusted) curl_easy_setopt(handle, tracker_ca_info, trusted);
  curl_easy_setopt(handle, tracker_no_signal, 1L);
  curl_easy_setopt(handle, tracker_timeout_ms, request->timeout_ms);
  curl_easy_setopt(handle, tracker_connect_timeout_ms, request->connect_timeout_ms);
  if (request->limit > 0) curl_easy_setopt(handle, tracker_max_file_size, request->limit);
  curl_easy_setopt(handle, tracker_sockopt_function, prepare);
  curl_easy_setopt(handle, tracker_sockopt_data, &exchange);
  curl_easy_setopt(handle, tracker_header_function, take_head);
  curl_easy_setopt(handle, tracker_header_data, &exchange);
  curl_easy_setopt(handle, tracker_write_function, take_body);
  curl_easy_setopt(handle, tracker_write_data, &exchange);
  curl_easy_setopt(handle, tracker_no_progress, 0L);
  curl_easy_setopt(handle, tracker_progress_function, report);
  curl_easy_setopt(handle, tracker_progress_data, &exchange);
  CURLcode code = curl_easy_perform(handle);
  curl_easy_getinfo(handle, tracker_info_status, status);
  curl_easy_cleanup(handle);
  free_lines(fields);
  curl_slist_free_all(resolve);
  return (int)code;
}

const char *ccurl_tracker_problem(int code) { return curl_easy_strerror((CURLcode)code); }
#endif
