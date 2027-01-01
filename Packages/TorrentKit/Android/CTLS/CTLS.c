#include "CTLS.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __ANDROID__
#include "boringssl.h"
typedef uint32_t error_code;
#else
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#if OPENSSL_VERSION_NUMBER < 0x10101000L
#error "TLS to proxies on Linux needs OpenSSL 1.1.1 or later, and OpenSSL 3 is what Docs/BUILDING.md names"
#endif
typedef unsigned long error_code;
#endif

struct swirl_trust {
  SSL_CTX *ctx;
};

struct swirl_client {
  SSL *ssl;
  // Both belong to `ssl`.
  BIO *input;
  BIO *output;
  // The first reason the certificate was refused, as `judged` saw it.
  long refusal;
};

// The connection whose handshake runs on this thread now: OpenSSL asks `judged` in the middle of it, on the same thread.
static _Thread_local struct swirl_client *judging = NULL;

// OpenSSL's verdict on each certificate of the chain stays as it is. This only notes why it refused, for the person's words.
static int judged(int ok, X509_STORE_CTX *store) {
  if (!ok && judging != NULL && judging->refusal == 0) {
    long reason = X509_STORE_CTX_get_error(store);
    judging->refusal = reason != 0 ? reason : -1;
  }
  return ok;
}

static int has_certificate(SSL *ssl) {
#if !defined(__ANDROID__) && OPENSSL_VERSION_NUMBER >= 0x30000000L
  return SSL_get0_peer_certificate(ssl) != NULL;
#else
  X509 *certificate = SSL_get_peer_certificate(ssl);
  int has = certificate != NULL;
  X509_free(certificate);
  return has;
#endif
}

swirl_trust *swirl_trust_new(void) {
  ERR_clear_error();
  struct swirl_trust *trust = calloc(1, sizeof *trust);
  if (trust == NULL) return NULL;
  SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
  if (ctx == NULL || SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) != 1) {
    SSL_CTX_free(ctx);
    free(trust);
    ERR_clear_error();
    return NULL;
  }
  // Only the authorities that are added count: none of the library's own places, which Android doesn't have anyway.
  SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, judged);
  SSL_CTX_set_verify_depth(ctx, 10);
  // Every connection with a full handshake: nothing of an earlier one is kept or offered again.
  SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
#ifndef __ANDROID__
  // BoringSSL has neither compression nor renegotiation unless asked, and gives idle buffers back by itself.
  SSL_CTX_set_options(ctx, SSL_OP_NO_COMPRESSION | SSL_OP_NO_RENEGOTIATION | SSL_OP_NO_TICKET);
  SSL_CTX_set_mode(ctx, SSL_MODE_RELEASE_BUFFERS);
#endif
  trust->ctx = ctx;
  ERR_clear_error();
  return trust;
}

int swirl_trust_add(swirl_trust *trust, const uint8_t *der, size_t length) {
  // An authority's certificate has a few kilobytes.
  if (length == 0 || length > (64 << 10)) return 0;
  ERR_clear_error();
  const uint8_t *cursor = der;
  X509 *certificate = d2i_X509(NULL, &cursor, (long)length);
  int added = certificate != NULL && cursor == der + length && X509_STORE_add_cert(SSL_CTX_get_cert_store(trust->ctx), certificate) == 1;
  // The store keeps a reference of its own.
  X509_free(certificate);
  ERR_clear_error();
  return added ? 1 : 0;
}

void swirl_trust_free(swirl_trust *trust) {
  if (trust == NULL) return;
  // Connections made with it hold the context until they're freed.
  SSL_CTX_free(trust->ctx);
  free(trust);
}

swirl_client *swirl_client_new(swirl_trust *trust, const char *name, const uint8_t *address, size_t address_length) {
  ERR_clear_error();
  size_t name_length = name != NULL ? strlen(name) : 0;
  int usable = name != NULL ? name_length > 0 && name_length <= 253 : address != NULL && (address_length == 4 || address_length == 16);
  if (!usable) return NULL;
  struct swirl_client *client = calloc(1, sizeof *client);
  if (client == NULL) return NULL;
  SSL *ssl = SSL_new(trust->ctx);
  BIO *input = BIO_new(BIO_s_mem());
  BIO *output = BIO_new(BIO_s_mem());
  if (ssl == NULL || input == NULL || output == NULL) {
    BIO_free(input);
    BIO_free(output);
    SSL_free(ssl);
    free(client);
    ERR_clear_error();
    return NULL;
  }
  // An empty buffer means that more comes later, not that the connection ended: Swift says when it did.
  BIO_set_mem_eof_return(input, -1);
  BIO_set_mem_eof_return(output, -1);
  SSL_set_bio(ssl, input, output);
  client->ssl = ssl;
  client->input = input;
  client->output = output;
  X509_VERIFY_PARAM *param = SSL_get0_param(ssl);
  // Names only from the certificate's alternative names, as browsers and Apple's systems read them, and a wildcard only for a
  // whole label.
  X509_VERIFY_PARAM_set_hostflags(param, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS | X509_CHECK_FLAG_NEVER_CHECK_SUBJECT);
  int named = name != NULL ? X509_VERIFY_PARAM_set1_host(param, name, name_length) == 1 && SSL_set_tlsext_host_name(ssl, name) == 1
                           : X509_VERIFY_PARAM_set1_ip(param, address, address_length) == 1;
  if (!named) {
    swirl_client_free(client);
    ERR_clear_error();
    return NULL;
  }
  SSL_set_connect_state(ssl);
  return client;
}

void swirl_client_free(swirl_client *client) {
  if (client == NULL) return;
  SSL_free(client->ssl);
  free(client);
}

int swirl_client_feed(swirl_client *client, const uint8_t *bytes, size_t length) {
  if (length == 0) return 1;
  if (length > (1 << 20)) return 0;
  ERR_clear_error();
  return BIO_write(client->input, bytes, (int)length) == (int)length ? 1 : 0;
}

int swirl_client_handshake(swirl_client *client) {
  // The error queue belongs to the thread, and Swift's tasks move between threads: what another connection left there would
  // make SSL_get_error say the wrong thing.
  ERR_clear_error();
  judging = client;
  int result = SSL_do_handshake(client->ssl);
  judging = NULL;
  if (result == 1) {
    // What SSL_VERIFY_PEER promises, looked at once more: a certificate came, it was accepted, and the version is new enough.
    int accepted = has_certificate(client->ssl) && SSL_get_verify_result(client->ssl) == X509_V_OK && SSL_version(client->ssl) >= TLS1_2_VERSION;
    return accepted ? 1 : -1;
  }
  int error = SSL_get_error(client->ssl, result);
  return (error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE) ? 0 : -1;
}

long swirl_client_refusal(swirl_client *client) { return client->refusal; }

void swirl_client_refusal_text(long refusal, char *out, size_t length) {
  if (length == 0) return;
  const char *text = refusal > 0 ? X509_verify_cert_error_string(refusal) : NULL;
  snprintf(out, length, "%s", text != NULL ? text : "the certificate was refused");
}

long swirl_client_read(swirl_client *client, uint8_t *buffer, size_t capacity) {
  if (capacity == 0) return 0;
  ERR_clear_error();
  int result = SSL_read(client->ssl, buffer, capacity > INT_MAX ? INT_MAX : (int)capacity);
  if (result > 0) return result;
  switch (SSL_get_error(client->ssl, result)) {
  case SSL_ERROR_WANT_READ:
  case SSL_ERROR_WANT_WRITE:
    return 0;
  case SSL_ERROR_ZERO_RETURN:
    return -1;
  default:
    return -2;
  }
}

long swirl_client_write(swirl_client *client, const uint8_t *bytes, size_t length) {
  size_t done = 0;
  while (done < length) {
    size_t chunk = length - done;
    if (chunk > (1 << 20)) chunk = 1 << 20;
    ERR_clear_error();
    // The output is memory, which always takes everything.
    int result = SSL_write(client->ssl, bytes + done, (int)chunk);
    if (result <= 0) return -2;
    done += (size_t)result;
  }
  return (long)done;
}

void swirl_client_close(swirl_client *client) {
  ERR_clear_error();
  // 0 means it went out and the other side's hasn't come, which nobody waits for.
  (void)SSL_shutdown(client->ssl);
  ERR_clear_error();
}

size_t swirl_client_output_pending(swirl_client *client) { return BIO_ctrl_pending(client->output); }

long swirl_client_take_output(swirl_client *client, uint8_t *buffer, size_t capacity) {
  if (capacity == 0) return 0;
  int result = BIO_read(client->output, buffer, capacity > INT_MAX ? INT_MAX : (int)capacity);
  return result > 0 ? result : 0;
}

void swirl_client_last_error(char *out, size_t length) {
  if (length == 0) return;
  error_code code = ERR_get_error();
  if (code == 0) {
    snprintf(out, length, "no details");
  } else {
    ERR_error_string_n(code, out, length);
  }
  ERR_clear_error();
}
