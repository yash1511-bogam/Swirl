#ifndef CTLS_H
#define CTLS_H
// TLS as a client on Android and Linux, whose stand-in for Network.framework has none: to an HTTPS proxy, and for players'
// web addresses through the relay (Docs/ARCHITECTURE.md, "Proxies"). Over the BoringSSL that Swift's Android SDK links for
// curl, and over the system's OpenSSL 3 on Linux. Swift sees only these functions, never the library's own types and macros.
// A connection's bytes go in and out through memory, so the connection stays Swift's, with its time and size limits.
//
// The certificate is always checked: against the authorities that Swift hands in and nothing else, for the name or the address
// that was dialed, from its alternative names only, with TLS 1.2 at least. Nothing here turns any of that off.
#include <stddef.h>
#include <stdint.h>

typedef struct swirl_trust swirl_trust;
typedef struct swirl_client swirl_client;

// The authorities that certificates have to lead to. It trusts nothing until some are added; once connections use it, it isn't
// changed any more. NULL when the library can't make one.
swirl_trust *_Nullable swirl_trust_new(void);
// Adds one authority's certificate, in DER: 1, or 0 when it isn't one.
int swirl_trust_add(swirl_trust *_Nonnull trust, const uint8_t *_Nonnull der, size_t length);
void swirl_trust_free(swirl_trust *_Nullable trust);

// One connection to `name`, which the certificate has to be for and which the server is told (SNI), or, with `name` NULL, to the
// address in `address` (4 or 16 bytes), which the certificate has to list. It keeps what it needs of `trust`. NULL on failure.
swirl_client *_Nullable swirl_client_new(swirl_trust *_Nonnull trust, const char *_Nullable name, const uint8_t *_Nullable address,
                                         size_t address_length);
void swirl_client_free(swirl_client *_Nullable client);

// Bytes from the network, at most 1 MB at a time: 1, or 0 when they can't be taken.
int swirl_client_feed(swirl_client *_Nonnull client, const uint8_t *_Nonnull bytes, size_t length);
// 1 once the handshake is done and the certificate was accepted, 0 while it needs more from the network, -1 when it failed.
int swirl_client_handshake(swirl_client *_Nonnull client);
// After a failed handshake: why the certificate was refused, as X509_V_ERR_* numbers it (the same in BoringSSL and OpenSSL),
// or 0 when it wasn't the certificate.
long swirl_client_refusal(swirl_client *_Nonnull client);
// The words for such a number, in the library's English.
void swirl_client_refusal_text(long refusal, char *_Nonnull out, size_t length);
// Plaintext: how many bytes, 0 while more is needed, -1 at the other side's close_notify, -2 for an error.
long swirl_client_read(swirl_client *_Nonnull client, uint8_t *_Nonnull buffer, size_t capacity);
// Encrypts all of it: how many bytes, or -2.
long swirl_client_write(swirl_client *_Nonnull client, const uint8_t *_Nonnull bytes, size_t length);
// Says goodbye (close_notify).
void swirl_client_close(swirl_client *_Nonnull client);
// Bytes for the network: how many wait, and taking them.
size_t swirl_client_output_pending(swirl_client *_Nonnull client);
long swirl_client_take_output(swirl_client *_Nonnull client, uint8_t *_Nonnull buffer, size_t capacity);
// What went wrong last on this thread, in the library's words, which never name the other side. Clears it.
void swirl_client_last_error(char *_Nonnull out, size_t length);

#endif
