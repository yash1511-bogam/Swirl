// The few parts of BoringSSL's stable interface that CTLS.c uses. Swift's Android SDK links BoringSSL (its SBOM says which) as
// libssl.a and libcrypto.a for its libcurl, but without the headers. The declarations and numbers are BoringSSL's own, which are
// OpenSSL's where both have them; what OpenSSL has as macros are functions in BoringSSL.
#include <stddef.h>
#include <stdint.h>

typedef struct ssl_st SSL;
typedef struct ssl_ctx_st SSL_CTX;
typedef struct ssl_method_st SSL_METHOD;
typedef struct bio_st BIO;
typedef struct bio_method_st BIO_METHOD;
typedef struct x509_st X509;
typedef struct x509_store_st X509_STORE;
typedef struct x509_store_ctx_st X509_STORE_CTX;
typedef struct X509_VERIFY_PARAM_st X509_VERIFY_PARAM;

#define SSL_ERROR_WANT_READ 2
#define SSL_ERROR_WANT_WRITE 3
#define SSL_ERROR_ZERO_RETURN 6
#define SSL_VERIFY_PEER 0x01
#define SSL_SESS_CACHE_OFF 0x0000
#define TLS1_2_VERSION 0x0303
#define X509_V_OK 0
// BoringSSL always matches wildcards this way, so the flag is 0 there.
#define X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS 0
#define X509_CHECK_FLAG_NEVER_CHECK_SUBJECT 0x20

const SSL_METHOD *TLS_client_method(void);
SSL_CTX *SSL_CTX_new(const SSL_METHOD *method);
void SSL_CTX_free(SSL_CTX *ctx);
int SSL_CTX_set_min_proto_version(SSL_CTX *ctx, uint16_t version);
void SSL_CTX_set_verify(SSL_CTX *ctx, int mode, int (*callback)(int ok, X509_STORE_CTX *store_ctx));
void SSL_CTX_set_verify_depth(SSL_CTX *ctx, int depth);
int SSL_CTX_set_session_cache_mode(SSL_CTX *ctx, int mode);
X509_STORE *SSL_CTX_get_cert_store(const SSL_CTX *ctx);

SSL *SSL_new(SSL_CTX *ctx);
void SSL_free(SSL *ssl);
void SSL_set_bio(SSL *ssl, BIO *rbio, BIO *wbio);
void SSL_set_connect_state(SSL *ssl);
int SSL_set_tlsext_host_name(SSL *ssl, const char *name);
X509_VERIFY_PARAM *SSL_get0_param(SSL *ssl);
int SSL_do_handshake(SSL *ssl);
int SSL_get_error(const SSL *ssl, int ret_code);
int SSL_read(SSL *ssl, void *buf, int num);
int SSL_write(SSL *ssl, const void *buf, int num);
int SSL_shutdown(SSL *ssl);
long SSL_get_verify_result(const SSL *ssl);
int SSL_version(const SSL *ssl);
X509 *SSL_get_peer_certificate(const SSL *ssl);

BIO *BIO_new(const BIO_METHOD *method);
const BIO_METHOD *BIO_s_mem(void);
int BIO_free(BIO *bio);
int BIO_read(BIO *bio, void *data, int len);
int BIO_write(BIO *bio, const void *data, int len);
size_t BIO_ctrl_pending(const BIO *bio);
int BIO_set_mem_eof_return(BIO *bio, int eof_value);

X509 *d2i_X509(X509 **out, const uint8_t **inp, long len);
void X509_free(X509 *x509);
int X509_STORE_add_cert(X509_STORE *store, X509 *x509);
int X509_STORE_CTX_get_error(X509_STORE_CTX *ctx);
int X509_VERIFY_PARAM_set1_host(X509_VERIFY_PARAM *param, const char *name, size_t name_len);
void X509_VERIFY_PARAM_set_hostflags(X509_VERIFY_PARAM *param, unsigned int flags);
int X509_VERIFY_PARAM_set1_ip(X509_VERIFY_PARAM *param, const uint8_t *ip, size_t ip_len);
const char *X509_verify_cert_error_string(long err);

uint32_t ERR_get_error(void);
void ERR_clear_error(void);
char *ERR_error_string_n(uint32_t packed_error, char *buf, size_t len);
