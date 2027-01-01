#ifndef COPENSSL_H
#define COPENSSL_H
// TLS 1.3 for remote control on Linux (Docs/REMOTE.md, "Linux"), over the system's OpenSSL 3. Swift sees only these functions,
// never OpenSSL's own types and macros. A connection's bytes go in and out through memory, so the socket stays Swift's, with its
// time and size limits. Package.swift only builds this for Linux.
#include <stddef.h>
#include <stdint.h>

typedef struct swirl_tls_context swirl_tls_context;
typedef struct swirl_tls swirl_tls;

// Decides about the other side's key during the handshake, from its SubjectPublicKeyInfo in DER: 1 lets the handshake go on.
typedef int (*_Nullable swirl_tls_decide)(void *_Nullable context, const uint8_t *_Nonnull spki, size_t length);

// A context for one side: TLS 1.3 only, no tickets, no session cache, no early data. `certificate` is DER and `key` PKCS #8 DER.
// `protocols` is the ALPN list as it travels (each name with its length in front). A client always judges the server's key; a
// server with `peer_required` wants a certificate and judges its key. NULL on failure, with what went wrong in `error`.
swirl_tls_context *_Nullable swirl_tls_context_new(int is_server, const uint8_t *_Nonnull certificate, size_t certificate_length,
                                                   const uint8_t *_Nonnull key, size_t key_length, const uint8_t *_Nonnull protocols,
                                                   size_t protocols_length, int peer_required, char *_Nonnull error, size_t error_length);
void swirl_tls_context_free(swirl_tls_context *_Nullable context);

// A server's context for a web page, with the same rules but without a certificate of the other side's: the certificate chain and
// its key from PEM files, such as `tailscale cert` or an ACME client makes them.
swirl_tls_context *_Nullable swirl_tls_context_from_files(const char *_Nonnull chain, const char *_Nonnull key, const uint8_t *_Nonnull protocols,
                                                          size_t protocols_length, char *_Nonnull error, size_t error_length);

// One connection. `decide` is asked with `decide_context` on the thread that drives the handshake.
swirl_tls *_Nullable swirl_tls_new(swirl_tls_context *_Nonnull context, swirl_tls_decide _Nullable decide, void *_Nullable decide_context);
void swirl_tls_free(swirl_tls *_Nullable tls);

// Bytes from the network, at most 1 MB at a time: 1, or 0 when they can't be taken.
int swirl_tls_feed(swirl_tls *_Nonnull tls, const uint8_t *_Nonnull bytes, size_t length);
// 1 once the handshake is done, 0 while it needs more from the network, -1 when it failed.
int swirl_tls_handshake(swirl_tls *_Nonnull tls);
// Plaintext: how many bytes, 0 while more is needed, -1 at the other side's close_notify, -2 for an error.
long swirl_tls_read(swirl_tls *_Nonnull tls, uint8_t *_Nonnull buffer, size_t capacity);
// Encrypts all of it: how many bytes, or -2.
long swirl_tls_write(swirl_tls *_Nonnull tls, const uint8_t *_Nonnull bytes, size_t length);
// Says goodbye (close_notify).
void swirl_tls_close(swirl_tls *_Nonnull tls);
// Bytes for the network: how many wait, and taking them.
size_t swirl_tls_output_pending(swirl_tls *_Nonnull tls);
long swirl_tls_take_output(swirl_tls *_Nonnull tls, uint8_t *_Nonnull buffer, size_t capacity);

// After the handshake: 1 when it's TLS 1.3 and both agreed on `protocol`, 0 otherwise.
int swirl_tls_check(swirl_tls *_Nonnull tls, const char *_Nonnull protocol);
// The other side's SubjectPublicKeyInfo as `decide` saw it: its length, or -1 when there was none.
long swirl_tls_peer_key(swirl_tls *_Nonnull tls, uint8_t *_Nonnull buffer, size_t capacity);
// RFC 8446, section 7.5, without a context: 1, or 0 on failure.
int swirl_tls_export(swirl_tls *_Nonnull tls, const char *_Nonnull label, uint8_t *_Nonnull out, size_t length);
// What went wrong last on this thread, in OpenSSL's words, which never name the other side. Clears it.
void swirl_tls_last_error(char *_Nonnull out, size_t length);

#endif
