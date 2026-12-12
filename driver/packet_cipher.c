/* Linux 1-RTT ChaCha20-Poly1305 provider. Load the system OpenSSL 3
 * implementation at runtime so portable builds need no extra libraries. */
#include <moonbit.h>
#include <stdint.h>
#include <string.h>

#if defined(__linux__) && defined(__has_include)
#if __has_include(<openssl/evp.h>)
#include <openssl/evp.h>
#if OPENSSL_VERSION_MAJOR == 3
#define LC_PACKET_EVP 1
#include <dlfcn.h>
#include <pthread.h>
#include <stdlib.h>

#define LC_SYMBOLS(F) \
  F(EVP_CIPHER_CTX_new) F(EVP_CIPHER_CTX_free) F(EVP_CIPHER_CTX_ctrl) \
  F(EVP_chacha20_poly1305) F(EVP_chacha20) F(EVP_CipherInit_ex) \
  F(EVP_CipherUpdate) F(EVP_CipherFinal_ex) F(OPENSSL_cleanse)

#define DECLARE(name) __typeof__(&name) name;
static struct {
  LC_SYMBOLS(DECLARE)
  int ready;
} evp;
#undef DECLARE

static pthread_once_t once = PTHREAD_ONCE_INIT;
static void load_evp(void) {
  const char *disable = getenv("LUNACAST_DISABLE_NATIVE_CRYPTO");
  if (disable && !strcmp(disable, "1")) return;
  void *lib = dlopen("libcrypto.so.3", RTLD_NOW | RTLD_LOCAL);
  if (!lib) return;
#define LOAD(name) do { \
    if (!(evp.name = dlsym(lib, #name))) { dlclose(lib); return; } \
  } while (0);
  LC_SYMBOLS(LOAD)
#undef LOAD
  /* A provider policy can disallow ChaCha even with all symbols present. */
  EVP_CIPHER_CTX *probe = evp.EVP_CIPHER_CTX_new();
  if (!probe) return;
  evp.ready = evp.EVP_CipherInit_ex(probe, evp.EVP_chacha20_poly1305(),
                                    NULL, NULL, NULL, 1) == 1 &&
              evp.EVP_CipherInit_ex(probe, evp.EVP_chacha20(),
                                    NULL, NULL, NULL, 1) == 1;
  evp.EVP_CIPHER_CTX_free(probe);
}

typedef struct {
  EVP_CIPHER_CTX *aead, *mask;
  int dir, mask_ready;
} contexts;

static void drop_contexts(void *payload) {
  contexts *c = payload;
  evp.EVP_CIPHER_CTX_free(c->aead);
  evp.EVP_CIPHER_CTX_free(c->mask);
}
#endif
#endif
#endif

MOONBIT_FFI_EXPORT int32_t lc_packet_cipher_available(void) {
#ifdef LC_PACKET_EVP
  pthread_once(&once, load_evp);
  return evp.ready;
#else
  return 0;
#endif
}

MOONBIT_FFI_EXPORT void *lc_packet_contexts_new(void) {
#ifdef LC_PACKET_EVP
  contexts *c = moonbit_make_external_object(drop_contexts, sizeof(contexts));
  c->aead = evp.EVP_CIPHER_CTX_new();
  c->mask = evp.EVP_CIPHER_CTX_new();
  c->mask_ready = 0;
  c->dir = -1;
  return c;
#else
  /* The MoonBit provider is disabled on this platform. */
  return NULL;
#endif
}

MOONBIT_FFI_EXPORT int32_t lc_packet_contexts_ready(void *payload) {
#ifdef LC_PACKET_EVP
  contexts *c = payload;
  return c->aead && c->mask;
#else
  (void)payload;
  return 0;
#endif
}

/* 1 = complete, 0 = authentication failed, -1 = provider unavailable.
 * Only the last case may retry using the software implementation. */
MOONBIT_FFI_EXPORT int32_t lc_packet_cipher(
    void *payload, int32_t enc, const uint8_t *key, const uint8_t *nonce,
    int32_t nonce_at, const uint8_t *aad, int32_t aad_at, int32_t aad_len,
    const uint8_t *in, int32_t start, int32_t length, uint8_t *out) {
#ifdef LC_PACKET_EVP
  contexts *c = payload;
  EVP_CIPHER_CTX *ctx = c->aead;
  const int n = length - (enc ? 0 : 16);
  if (!ctx || n < 0 || Moonbit_array_length(key) != 32 ||
      Moonbit_array_length(out) != n + (enc ? 16 : 0)) return -1;
  int len = 0, last = 0, status = -1;
  uint8_t tail[EVP_MAX_BLOCK_LENGTH];
  in += start;
  /* EVP state belongs solely to this key direction. Set a distinct IV
   * for every packet, including after an authentication failure. */
  const EVP_CIPHER *alg = c->dir == enc ? NULL : evp.EVP_chacha20_poly1305();
  if (evp.EVP_CipherInit_ex(ctx, alg, NULL, key, nonce + nonce_at, enc) != 1 ||
      (!enc && evp.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_SET_TAG, 16, (void *)(in + n)) != 1) ||
      (aad_len && evp.EVP_CipherUpdate(ctx, NULL, &len, aad + aad_at, aad_len) != 1) ||
      evp.EVP_CipherUpdate(ctx, out, &len, in, n) != 1 || len != n)
    goto fail;
  if (evp.EVP_CipherFinal_ex(ctx, tail, &last) != 1) {
    if (!enc) status = 0;
    goto fail;
  }
  if (last != 0 ||
      (enc && evp.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_GET_TAG, 16, out + n) != 1))
    goto fail;
  c->dir = enc;
  return 1;
fail:
  c->dir = -1;
  evp.OPENSSL_cleanse(out, n);
  return status;
#else
  (void)payload; (void)enc; (void)key; (void)nonce; (void)nonce_at;
  (void)aad; (void)aad_at; (void)aad_len; (void)in; (void)start;
  (void)length; (void)out;
  return -1;
#endif
}

MOONBIT_FFI_EXPORT int32_t lc_packet_mask(void *payload, const uint8_t *key,
                                          const uint8_t *sample, int32_t start,
                                          uint8_t *out) {
#ifdef LC_PACKET_EVP
  contexts *c = payload;
  static const uint8_t zeros[5] = {0};
  int len = 0;
  /* RFC 9001 section 5.4.4 uses the 16-byte sample as counter || nonce.
   * Only the first five bytes of one ChaCha20 block are consumed. */
  const EVP_CIPHER *alg = c->mask_ready ? NULL : evp.EVP_chacha20();
  c->mask_ready = c->mask && Moonbit_array_length(key) == 32 &&
      evp.EVP_CipherInit_ex(c->mask, alg, NULL, key, sample + start, 1) == 1 &&
      evp.EVP_CipherUpdate(c->mask, out, &len, zeros, 5) == 1 && len == 5;
  return c->mask_ready;
#else
  (void)payload; (void)key; (void)sample; (void)start; (void)out;
  return 0;
#endif
}
