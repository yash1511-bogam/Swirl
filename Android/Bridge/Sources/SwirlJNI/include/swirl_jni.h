#ifndef SWIRL_JNI_H
#define SWIRL_JNI_H
#include <stddef.h>
#include <stdint.h>

// Text travels as UTF-8 bytes: JNI's own strings use an encoding of their own that breaks emoji.

// Implemented in Swift.
void swirl_start(const uint8_t *_Nonnull options, size_t count);
// The answer is freed with free().
uint8_t *_Nonnull swirl_call(const char *_Nonnull method, const uint8_t *_Nonnull arguments, size_t count, size_t *_Nonnull length);
void swirl_stop(void);

// Hands an event to the app.
void swirl_emit(const char *_Nonnull name, const uint8_t *_Nonnull json, size_t count);
// Wraps or unwraps a key with the one in Android's Keystore. Null if that doesn't work.
uint8_t *_Nullable swirl_protect(int unwrap, const uint8_t *_Nonnull key, size_t count, size_t *_Nonnull length);

#endif
