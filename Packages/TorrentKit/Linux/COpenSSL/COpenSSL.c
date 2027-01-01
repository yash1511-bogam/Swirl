#include "COpenSSL.h"

#include <limits.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if OPENSSL_VERSION_NUMBER < 0x10101000L
#error "Remote control on Linux needs OpenSSL 1.1.1 or later for TLS 1.3, and OpenSSL 3 is what Docs/BUILDING.md names"
#endif

// ALPN names have at most 255 bytes, and a list of them is short.
#define SWIRL_PROTOCOLS 256

struct swirl_tls_context {
  SSL_CTX *ctx;
  int is_server;
  unsigned char protocols[SWIRL_PROTOCOLS];
  size_t protocols_length;
};

struct swirl_tls {
  SSL *ssl;
  // Both belong to `ssl` once it has them.
  BIO *input;
  BIO *output;
  swirl_tls_decide decide;
  void *decide_context;
  // A P-256 key's is 91 bytes; anything much larger isn't one that's accepted anyway.
  unsigned char peer_key[1024];
  long peer_key_length;
};

static void describe(char *error, size_t length, const char *what) {
  unsigned long code = ERR_peek_last_error();
  if (code != 0) {
    char reason[200];
    ERR_error_string_n(code, reason, sizeof reason);
    snprintf(error, length, "%s: %s", what, reason);
  } else {
    snprintf(error, length, "%s", what);
  }
  ERR_clear_error();
}

// Nobody vouches for these certificates, so OpenSSL's own checks of the chain, dates and names are replaced: only the key
// counts, and Swift decides about it.
static int verify(X509_STORE_CTX *store, void *argument) {
  (void)argument;
  SSL *ssl = X509_STORE_CTX_get_ex_data(store, SSL_get_ex_data_X509_STORE_CTX_idx());
  struct swirl_tls *tls = ssl ? SSL_get_app_data(ssl) : NULL;
  X509 *leaf = X509_STORE_CTX_get0_cert(store);
  EVP_PKEY *key = leaf ? X509_get0_pubkey(leaf) : NULL;
  if (tls == NULL || key == NULL) {
    X509_STORE_CTX_set_error(store, X509_V_ERR_CERT_REJECTED);
    return 0;
  }
  int length = i2d_PUBKEY(key, NULL);
  if (length <= 0 || (size_t)length > sizeof tls->peer_key) {
    X509_STORE_CTX_set_error(store, X509_V_ERR_CERT_REJECTED);
    return 0;
  }
  unsigned char *cursor = tls->peer_key;
  if (i2d_PUBKEY(key, &cursor) != length) {
    X509_STORE_CTX_set_error(store, X509_V_ERR_CERT_REJECTED);
    return 0;
  }
  tls->peer_key_length = length;
  if (tls->decide == NULL || tls->decide(tls->decide_context, tls->peer_key, (size_t)length) != 1) {
    X509_STORE_CTX_set_error(store, X509_V_ERR_CERT_REJECTED);
    return 0;
  }
  X509_STORE_CTX_set_error(store, X509_V_OK);
  return 1;
}

// The server takes only a protocol of its own list; a client that offers none of them gets no_application_protocol.
static int choose(SSL *ssl, const unsigned char **out, unsigned char *out_length, const unsigned char *offered, unsigned int offered_length,
                  void *argument) {
  (void)ssl;
  const struct swirl_tls_context *context = argument;
  unsigned int index = 0;
  while (index < offered_length) {
    unsigned int length = offered[index];
    if (length == 0 || length > offered_length - index - 1) break;
    size_t own = 0;
    while (own < context->protocols_length) {
      unsigned int own_length = context->protocols[own];
      if (own_length == 0 || own_length > context->protocols_length - own - 1) break;
      if (own_length == length && memcmp(context->protocols + own + 1, offered + index + 1, length) == 0) {
        *out = context->protocols + own + 1;
        *out_length = (unsigned char)own_length;
        return SSL_TLSEXT_ERR_OK;
      }
      own += 1 + own_length;
    }
    index += 1 + length;
  }
  return SSL_TLSEXT_ERR_ALERT_FATAL;
}

swirl_tls_context *swirl_tls_context_new(int is_server, const uint8_t *certificate, size_t certificate_length, const uint8_t *key,
                                         size_t key_length, const uint8_t *protocols, size_t protocols_length, int peer_required, char *error,
                                         size_t error_length) {
  ERR_clear_error();
  if (protocols_length == 0 || protocols_length > SWIRL_PROTOCOLS || certificate_length > LONG_MAX || key_length > LONG_MAX) {
    snprintf(error, error_length, "unusable arguments");
    return NULL;
  }
  struct swirl_tls_context *context = calloc(1, sizeof *context);
  if (context == NULL) {
    snprintf(error, error_length, "out of memory");
    return NULL;
  }
  context->is_server = is_server;
  memcpy(context->protocols, protocols, protocols_length);
  context->protocols_length = protocols_length;
  SSL_CTX *ctx = SSL_CTX_new(is_server ? TLS_server_method() : TLS_client_method());
  if (ctx == NULL) {
    describe(error, error_length, "SSL_CTX_new");
    free(context);
    return NULL;
  }
  context->ctx = ctx;
  X509 *x509 = NULL;
  EVP_PKEY *pkey = NULL;
  const unsigned char *cursor = NULL;
  const char *failed = NULL;

  // TLS 1.3 only, and every connection with a full handshake: no tickets, no session cache and no early data, so that a
  // recorded connection can't be played again.
  if (SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION) != 1 || SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) != 1) {
    failed = "TLS 1.3";
    goto fail;
  }
  SSL_CTX_set_options(ctx, SSL_OP_NO_TICKET | SSL_OP_NO_COMPRESSION | SSL_OP_NO_RENEGOTIATION);
  if (SSL_CTX_set_num_tickets(ctx, 0) != 1) {
    failed = "tickets";
    goto fail;
  }
  SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
  SSL_CTX_set_max_early_data(ctx, 0);
  SSL_CTX_set_recv_max_early_data(ctx, 0);
  // Idle connections give their buffers back.
  SSL_CTX_set_mode(ctx, SSL_MODE_RELEASE_BUFFERS);

  cursor = certificate;
  x509 = d2i_X509(NULL, &cursor, (long)certificate_length);
  if (x509 == NULL || cursor != certificate + certificate_length) {
    failed = "the certificate";
    goto fail;
  }
  if (SSL_CTX_use_certificate(ctx, x509) != 1) {
    failed = "using the certificate";
    goto fail;
  }
  cursor = key;
  pkey = d2i_AutoPrivateKey(NULL, &cursor, (long)key_length);
  if (pkey == NULL || SSL_CTX_use_PrivateKey(ctx, pkey) != 1 || SSL_CTX_check_private_key(ctx) != 1) {
    failed = "the key";
    goto fail;
  }

  if (is_server) {
    SSL_CTX_set_alpn_select_cb(ctx, choose, context);
    static const unsigned char name[] = "swirl";
    SSL_CTX_set_session_id_context(ctx, name, sizeof name - 1);
  } else if (SSL_CTX_set_alpn_protos(ctx, protocols, (unsigned int)protocols_length) != 0) {
    failed = "ALPN";
    goto fail;
  }
  if (!is_server || peer_required) {
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | (is_server ? SSL_VERIFY_FAIL_IF_NO_PEER_CERT : 0), NULL);
    SSL_CTX_set_cert_verify_callback(ctx, verify, NULL);
  } else {
    SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
  }
  X509_free(x509);
  EVP_PKEY_free(pkey);
  ERR_clear_error();
  return context;

fail:
  describe(error, error_length, failed);
  X509_free(x509);
  EVP_PKEY_free(pkey);
  SSL_CTX_free(ctx);
  free(context);
  return NULL;
}

swirl_tls_context *swirl_tls_context_from_files(const char *chain, const char *key, const uint8_t *protocols, size_t protocols_length, char *error,
                                                size_t error_length) {
  ERR_clear_error();
  if (protocols_length == 0 || protocols_length > SWIRL_PROTOCOLS) {
    snprintf(error, error_length, "unusable arguments");
    return NULL;
  }
  struct swirl_tls_context *context = calloc(1, sizeof *context);
  if (context == NULL) {
    snprintf(error, error_length, "out of memory");
    return NULL;
  }
  context->is_server = 1;
  memcpy(context->protocols, protocols, protocols_length);
  context->protocols_length = protocols_length;
  SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
  const char *failed = NULL;
  if (ctx == NULL) {
    failed = "SSL_CTX_new";
  } else if (SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION) != 1 || SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) != 1) {
    failed = "TLS 1.3";
  } else if (SSL_CTX_set_num_tickets(ctx, 0) != 1) {
    failed = "tickets";
  } else if (SSL_CTX_use_certificate_chain_file(ctx, chain) != 1) {
    failed = "the certificate file";
  } else if (SSL_CTX_use_PrivateKey_file(ctx, key, SSL_FILETYPE_PEM) != 1 || SSL_CTX_check_private_key(ctx) != 1) {
    failed = "the key file";
  }
  if (failed != NULL) {
    describe(error, error_length, failed);
    SSL_CTX_free(ctx);
    free(context);
    return NULL;
  }
  SSL_CTX_set_options(ctx, SSL_OP_NO_TICKET | SSL_OP_NO_COMPRESSION | SSL_OP_NO_RENEGOTIATION);
  SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
  SSL_CTX_set_max_early_data(ctx, 0);
  SSL_CTX_set_recv_max_early_data(ctx, 0);
  SSL_CTX_set_mode(ctx, SSL_MODE_RELEASE_BUFFERS);
  SSL_CTX_set_alpn_select_cb(ctx, choose, context);
  SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
  context->ctx = ctx;
  ERR_clear_error();
  return context;
}

void swirl_tls_context_free(swirl_tls_context *context) {
  if (context == NULL) return;
  SSL_CTX_free(context->ctx);
  free(context);
}

swirl_tls *swirl_tls_new(swirl_tls_context *context, swirl_tls_decide decide, void *decide_context) {
  ERR_clear_error();
  struct swirl_tls *tls = calloc(1, sizeof *tls);
  if (tls == NULL) return NULL;
  tls->ssl = SSL_new(context->ctx);
  tls->input = BIO_new(BIO_s_mem());
  tls->output = BIO_new(BIO_s_mem());
  if (tls->ssl == NULL || tls->input == NULL || tls->output == NULL) {
    BIO_free(tls->input);
    BIO_free(tls->output);
    SSL_free(tls->ssl);
    free(tls);
    ERR_clear_error();
    return NULL;
  }
  // An empty buffer means that more comes later, not that the connection ended: Swift says when it did.
  BIO_set_mem_eof_return(tls->input, -1);
  BIO_set_mem_eof_return(tls->output, -1);
  SSL_set_bio(tls->ssl, tls->input, tls->output);
  SSL_set_app_data(tls->ssl, tls);
  tls->decide = decide;
  tls->decide_context = decide_context;
  tls->peer_key_length = -1;
  if (context->is_server) {
    SSL_set_accept_state(tls->ssl);
  } else {
    SSL_set_connect_state(tls->ssl);
  }
  return tls;
}

void swirl_tls_free(swirl_tls *tls) {
  if (tls == NULL) return;
  SSL_free(tls->ssl);
  free(tls);
}

int swirl_tls_feed(swirl_tls *tls, const uint8_t *bytes, size_t length) {
  if (length == 0) return 1;
  if (length > (1 << 20)) return 0;
  ERR_clear_error();
  return BIO_write(tls->input, bytes, (int)length) == (int)length ? 1 : 0;
}

int swirl_tls_handshake(swirl_tls *tls) {
  // The error queue belongs to the thread, and Swift's queues move between threads: what another connection left there
  // would make SSL_get_error say the wrong thing.
  ERR_clear_error();
  int result = SSL_do_handshake(tls->ssl);
  if (result == 1) return 1;
  int error = SSL_get_error(tls->ssl, result);
  return (error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE) ? 0 : -1;
}

long swirl_tls_read(swirl_tls *tls, uint8_t *buffer, size_t capacity) {
  if (capacity == 0) return 0;
  ERR_clear_error();
  int result = SSL_read(tls->ssl, buffer, capacity > INT_MAX ? INT_MAX : (int)capacity);
  if (result > 0) return result;
  switch (SSL_get_error(tls->ssl, result)) {
  case SSL_ERROR_WANT_READ:
  case SSL_ERROR_WANT_WRITE:
    return 0;
  case SSL_ERROR_ZERO_RETURN:
    return -1;
  default:
    return -2;
  }
}

long swirl_tls_write(swirl_tls *tls, const uint8_t *bytes, size_t length) {
  size_t done = 0;
  while (done < length) {
    size_t chunk = length - done;
    if (chunk > (1 << 20)) chunk = 1 << 20;
    ERR_clear_error();
    // The output is memory, which always takes everything.
    int result = SSL_write(tls->ssl, bytes + done, (int)chunk);
    if (result <= 0) return -2;
    done += (size_t)result;
  }
  return (long)done;
}

void swirl_tls_close(swirl_tls *tls) {
  ERR_clear_error();
  // 0 means it went out and the other side's hasn't come yet, which nobody waits for.
  (void)SSL_shutdown(tls->ssl);
  ERR_clear_error();
}

size_t swirl_tls_output_pending(swirl_tls *tls) { return BIO_ctrl_pending(tls->output); }

long swirl_tls_take_output(swirl_tls *tls, uint8_t *buffer, size_t capacity) {
  if (capacity == 0) return 0;
  int result = BIO_read(tls->output, buffer, capacity > INT_MAX ? INT_MAX : (int)capacity);
  return result > 0 ? result : 0;
}

int swirl_tls_check(swirl_tls *tls, const char *protocol) {
  if (SSL_version(tls->ssl) != TLS1_3_VERSION) return 0;
  const unsigned char *chosen = NULL;
  unsigned int length = 0;
  SSL_get0_alpn_selected(tls->ssl, &chosen, &length);
  size_t expected = strlen(protocol);
  return chosen != NULL && length == expected && memcmp(chosen, protocol, expected) == 0;
}

long swirl_tls_peer_key(swirl_tls *tls, uint8_t *buffer, size_t capacity) {
  if (tls->peer_key_length <= 0 || (size_t)tls->peer_key_length > capacity) return -1;
  memcpy(buffer, tls->peer_key, (size_t)tls->peer_key_length);
  return tls->peer_key_length;
}

int swirl_tls_export(swirl_tls *tls, const char *label, uint8_t *out, size_t length) {
  ERR_clear_error();
  return SSL_export_keying_material(tls->ssl, out, length, label, strlen(label), NULL, 0, 0) == 1 ? 1 : 0;
}

void swirl_tls_last_error(char *out, size_t length) {
  if (length == 0) return;
  unsigned long code = ERR_get_error();
  if (code == 0) {
    snprintf(out, length, "no details");
  } else {
    ERR_error_string_n(code, out, length);
  }
  ERR_clear_error();
}
