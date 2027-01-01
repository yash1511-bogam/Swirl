#ifndef CCURL_H
#define CCURL_H
#include <stddef.h>

// A small wrapper around libcurl, the same on every system: its option function takes any number of arguments, which Swift
// can't call. macOS has libcurl, Android's Swift SDK brings it, and iOS gets the one Scripts/build-curl.sh builds with
// OpenSSL. It carries FTP everywhere, and on Android the requests to a server whose own certificate the person trusted.

typedef enum { ccurl_plain = 0, ccurl_explicit_tls = 1, ccurl_implicit_tls = 2 } ccurl_security;

// Which versions of TLS FTP may use. The best is 1.3 where the TLS library continues its sessions on the connections for
// data, as servers want, and 1.2 elsewhere. The others are for servers that take only one, and for tests.
typedef enum { ccurl_tls_best = 0, ccurl_tls_12 = 1, ccurl_tls_13 = 2 } ccurl_tls;

typedef struct {
  const char *_Nonnull url;
  const char *_Nonnull user;
  const char *_Nonnull password;
  ccurl_security security;
  ccurl_tls tls;
  // Sent instead of the usual listing command.
  const char *_Nullable listing;
  // Sent on its own after signing in, such as "DELE name". The lines of the server's answers to it go to `receive`.
  const char *_Nullable command;
  // Sent right after it, for commands that belong together: "RNFR old" and "RNTO new".
  const char *_Nullable then;
  const char *_Nullable range;
  int upload;
  int append;
  // The way out: Swirl's relay on this device as a SOCKS5 proxy that looks names up itself, as
  // "socks5h://name:password@127.0.0.1:port", or NULL to go straight there. Nothing else is ever used,
  // not even a proxy from the environment.
  const char *_Nullable proxy;
} ccurl_request;

// Gets or fills bytes. Returning fewer than offered stops a download; 0 ends an upload.
typedef size_t (*ccurl_data)(char *_Nonnull bytes, size_t count, void *_Nullable context);
// Returns something other than 0 to stop.
typedef int (*ccurl_progress)(void *_Nullable context, long long uploaded);

// NULL when libcurl can't start.
void *_Nullable ccurl_open(void);
void ccurl_close(void *_Nonnull handle);
// Returns curl's error code, 0 if it worked. `reply` gets the server's last answer code.
int ccurl_perform(
  void *_Nonnull handle, const ccurl_request *_Nonnull request, ccurl_data _Nonnull receive, ccurl_data _Nonnull send,
  ccurl_progress _Nonnull progress, void *_Nullable context, long *_Nonnull reply);

// Whether this libcurl's TLS library continues TLS 1.3 sessions on FTP's connections for data: OpenSSL and BoringSSL do.
int ccurl_resumes_tls13(void);

// How a request over HTTPS knows that the server is the right one.
typedef enum {
  // The system's certificates decide, as everywhere else.
  ccurl_check_system = 0,
  // Only the public key in `pinned_key` is taken, whoever signed its certificate and whatever name it has: the one the
  // person said yes to.
  ccurl_check_pinned = 1,
  // Nothing is checked, so nothing is sent: it only connects and keeps the certificate for ccurl_certificate.
  ccurl_check_none = 2,
} ccurl_check;

// `body_size` when there's nothing to send.
#define CCURL_NO_BODY (-2LL)

typedef struct {
  const char *_Nonnull url;
  const char *_Nonnull method;
  // "Name: value", without line breaks.
  const char *_Nonnull const *_Nullable headers;
  int header_count;
  // What `send` gives, in bytes: -1 when that's only known at its end, or CCURL_NO_BODY.
  long long body_size;
  ccurl_check check;
  // "sha256//" and the Base64 of the SHA-256 of the key's SubjectPublicKeyInfo, as curl takes it.
  const char *_Nullable pinned_key;
  // Only connects, and keeps the certificate: nothing is sent.
  int probe;
  // How long the server may send nothing, in seconds.
  long patience;
  // The same as for FTP.
  const char *_Nullable proxy;
} ccurl_http_request;

// Sends a request over HTTPS, without following redirects. The lines of the answer's head go to `header`, its body to
// `receive`, and `send` gives the body to send. Returns curl's error code, and `status` gets the answer's status.
int ccurl_http(
  void *_Nonnull handle, const ccurl_http_request *_Nonnull request, ccurl_data _Nonnull header, ccurl_data _Nonnull receive,
  ccurl_data _Nonnull send, ccurl_progress _Nonnull progress, void *_Nullable context, long *_Nonnull status);

// The server's own certificate after a probe, in PEM. Returns its length, and copies it with its end to `text` if it fits.
size_t ccurl_certificate(void *_Nonnull handle, char *_Nullable text, size_t size);

extern const size_t ccurl_stop;

// Clears a text that held a password.
void ccurl_wipe(char *_Nonnull text);

// HTTP trackers over one kind of address, on Android and Linux only (tracker.c): one GET to an address that was looked up already,
// over that kind of address, bound to the route's network if it has one. Swift follows redirects and unpacks the body.
typedef struct {
  const char *_Nonnull url;
  // "name:port:address", which curl takes instead of looking the name up itself, or NULL for an address in numbers.
  const char *_Nullable resolve;
  // 4 or 6.
  int family;
  // Header lines, each ending with a line feed.
  const char *_Nonnull headers;
  long timeout_ms;
  long connect_timeout_ms;
  // The longest body a server may announce.
  long limit;
} ccurl_tracker_request;

// Takes bytes. Returning fewer than offered stops it.
typedef size_t (*ccurl_tracker_data)(char *_Nonnull bytes, size_t count, void *_Nullable context);
// Binds a new socket to the network it has to use, before it connects. Returns 0, or anything else to stop.
typedef int (*ccurl_tracker_socket)(void *_Nullable context, int fd);
// Returns something other than 0 to stop.
typedef int (*ccurl_tracker_stop)(void *_Nullable context);

// Returns curl's error code, 0 if it worked, and `status` gets the answer's status. The lines of the head go to `head`.
int ccurl_tracker_get(
  const ccurl_tracker_request *_Nonnull request, ccurl_tracker_data _Nonnull head, ccurl_tracker_data _Nonnull body,
  ccurl_tracker_socket _Nonnull bind, ccurl_tracker_stop _Nonnull stop, void *_Nullable context, long *_Nonnull status);
// curl's words for an error code.
const char *_Nonnull ccurl_tracker_problem(int code);

#endif
