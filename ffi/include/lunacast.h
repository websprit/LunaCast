#ifndef LUNACAST_FFI_H
#define LUNACAST_FFI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32) || defined(_WIN64)
#if defined(LC_BUILD_DLL)
#define LC_API __declspec(dllexport)
#else
#define LC_API
#endif
#else
#define LC_API
#endif

/* Status codes returned by `lc_*` synchronous core functions. */
#define LC_OK                 0
#define LC_ERR_INVALID_ARG   -1
#define LC_ERR_BUFFER_SMALL  -2
#define LC_ERR_PARSE         -3
#define LC_ERR_CRYPTO        -4
#define LC_ERR_BAD_HANDLE    -5
#define LC_ERR_CAPACITY      -6

/* SFrame / Secure-Objects IANA cipher suite IDs. */
#define LC_SUITE_AES_128_CTR_HMAC_SHA256_80 0x0001
#define LC_SUITE_AES_128_GCM_SHA256_128     0x0004
#define LC_SUITE_AES_256_GCM_SHA512_128     0x0005

/* Decoded LOC-05 public/private object header summary. */
typedef struct lc_loc_meta {
  uint64_t timescale;
  uint64_t timestamp;
  int32_t  has_timescale;
  int32_t  has_timestamp;
  int32_t  has_video_marking;
  int32_t  is_independent;
  int32_t  is_discardable;
  int32_t  base_layer_sync;
  uint8_t  temporal_id;
  int32_t  spatial_layer_id; /* -1 when absent, 0..255 when present */
  int32_t  audio_level_dbov; /* -1 when absent, 0..127 when present */
  int32_t  voice_activity;
} lc_loc_meta_t;

/* Return static version string ("lunacast-core/0.2.15"). */
LC_API const char *lc_version(void);

/* Idempotent explicit initialization (also invoked automatically on first call). */
LC_API void lc_core_init(void);

/* MOQT / QUIC 62-bit variable-length integer codec.
 * Returns encoded byte length (1..8) on success, or negative LC_ERR_*. */
LC_API int32_t lc_varint_encode(uint64_t val, uint8_t *out_buf, size_t out_cap);
LC_API int32_t lc_varint_decode(
    const uint8_t *in_buf,
    size_t in_len,
    uint64_t *out_val,
    size_t *out_consumed);

/* LOC-05 (`draft-ietf-moq-loc-05`) Object Property codec & Private Properties (0x0A).
 * `audio_level_byte`: < 0 omits 0x0C; 0..255 encodes RFC 6464 V-bit + 7-bit dBov.
 * `spatial_lid`: < 0 writes 1-byte marking; 0..255 writes 2-byte SVC marking [b0, LID].
 * Returns encoded byte count >= 0, or negative LC_ERR_*. */
LC_API int32_t lc_loc_encode_properties(
    uint64_t timescale,
    uint64_t timestamp,
    int32_t include_video_marking,
    int32_t is_keyframe,
    uint8_t temporal_id,
    int32_t spatial_lid,
    int32_t audio_level_byte,
    uint8_t *out_buf,
    size_t out_cap);

LC_API int32_t lc_loc_decode_properties(
    const uint8_t *in_buf,
    size_t in_len,
    lc_loc_meta_t *out_meta);

LC_API int32_t lc_loc_pack_private_0a(
    const uint8_t *priv_kvps,
    size_t priv_len,
    const uint8_t *media_payload,
    size_t media_len,
    uint8_t *out_buf,
    size_t out_cap);

LC_API int32_t lc_loc_unpack_private_0a(
    const uint8_t *plaintext,
    size_t plain_len,
    lc_loc_meta_t *out_meta,
    uint8_t *out_media,
    size_t out_media_cap);

/* MSF (`draft-ietf-moq-msf-02`) Catalog & Event Timeline validation.
 * `lc_msf_validate_catalog`: returns LC_OK (0) when valid, or negative LC_ERR_* (writing
 * first violation message into `err_buf` if non-NULL).
 * `lc_msf_count_event_timeline_records`: returns record count >= 0, or negative LC_ERR_*. */
LC_API int32_t lc_msf_validate_catalog(
    const char *catalog_json,
    size_t json_len,
    int32_t allow_inline_track_base_key,
    char *err_buf,
    size_t err_cap);

LC_API int32_t lc_msf_count_event_timeline_records(
    const char *timeline_json,
    size_t json_len);

/* Handle-based RFC 9605 / RFC 10079 RoomSFrameKeyring & Stream Encryptor C ABI. */
LC_API int32_t lc_sframe_keyring_create_passphrase(
    const char *room_id,
    const char *passphrase,
    uint16_t suite_id,
    uint32_t epoch);

LC_API int32_t lc_sframe_keyring_create_raw_secret(
    const char *room_id,
    const uint8_t *raw_secret,
    size_t secret_len,
    uint16_t suite_id,
    uint32_t epoch);

LC_API int32_t lc_sframe_keyring_rotate_ratchet(
    int32_t keyring_handle,
    uint32_t steps,
    uint64_t now_ms,
    uint64_t grace_ms);

LC_API int32_t lc_sframe_encryptor_create(
    int32_t keyring_handle,
    const char *publisher_uid,
    const char *media_kind,
    uint64_t kid);

LC_API int32_t lc_sframe_encryptor_seal(
    int32_t enc_handle,
    uint64_t group_id,
    uint64_t object_id,
    int32_t is_keyframe,
    const uint8_t *plain,
    size_t plain_len,
    uint8_t *out_buf,
    size_t out_cap);

LC_API int32_t lc_sframe_keyring_open(
    int32_t keyring_handle,
    const char *publisher_uid,
    const char *media_kind,
    uint64_t group_id,
    uint64_t object_id,
    int32_t is_keyframe,
    uint64_t now_ms,
    const uint8_t *cipher,
    size_t cipher_len,
    uint8_t *out_buf,
    size_t out_cap);

LC_API int32_t lc_sframe_encryptor_free(int32_t enc_handle);
LC_API int32_t lc_sframe_keyring_free(int32_t keyring_handle);

/* Handle-based IETF `moq-secure-objects` C ABI. */
LC_API int32_t lc_secure_objects_create(
    uint16_t suite_id,
    const uint8_t *track_base_key,
    size_t key_len,
    const uint8_t *track_ns_wire,
    size_t ns_len,
    const uint8_t *track_name,
    size_t name_len,
    uint64_t kid);

LC_API int32_t lc_secure_objects_seal(
    int32_t so_handle,
    uint64_t group_id,
    uint64_t object_id,
    const uint8_t *immutable_props,
    size_t imm_len,
    const uint8_t *plain,
    size_t plain_len,
    uint8_t *out_buf,
    size_t out_cap);

LC_API int32_t lc_secure_objects_open(
    int32_t so_handle,
    uint64_t group_id,
    uint64_t object_id,
    const uint8_t *immutable_props,
    size_t imm_len,
    const uint8_t *cipher,
    size_t cipher_len,
    uint8_t *out_buf,
    size_t out_cap);

LC_API int32_t lc_secure_objects_free(int32_t so_handle);

#ifdef __cplusplus
}
#endif

#endif /* LUNACAST_FFI_H */
