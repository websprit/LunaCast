#include "include/lunacast.h"
#include <string.h>

#define LC_MAX_STAGE_BYTES ((size_t)16777216u)

#if defined(_WIN32) || defined(_WIN64)
#include <windows.h>
static INIT_ONCE g_lc_init_once = INIT_ONCE_STATIC_INIT;
static SRWLOCK g_lc_srw = SRWLOCK_INIT;
#else
#include <pthread.h>
static pthread_mutex_t g_lc_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_lc_inited = 0;
#endif

/* MoonBit runtime initializer & pure integer staging exports (`ffi/c_abi.mbt`). */
extern void moonbit_init(void);
extern void mbt_lc_stage_reset(int32_t slot);
extern void mbt_lc_stage_push_u32(int32_t slot, uint32_t word, int32_t count);
extern int32_t mbt_lc_out_len(void);
extern uint32_t mbt_lc_out_read_u32(int32_t offset);
extern uint64_t mbt_lc_out_u64(int32_t which);
extern int32_t mbt_lc_out_i32(int32_t which);

extern int32_t mbt_lc_varint_encode(uint64_t val);
extern int32_t mbt_lc_varint_decode(void);
extern int32_t mbt_lc_loc_encode_properties(
    uint64_t timescale,
    uint64_t timestamp,
    int32_t include_marking,
    int32_t is_keyframe,
    int32_t temporal_id,
    int32_t spatial_lid,
    int32_t audio_level_byte);
extern int32_t mbt_lc_loc_decode_properties(void);
extern int32_t mbt_lc_loc_pack_private_0a(void);
extern int32_t mbt_lc_loc_unpack_private_0a(void);
extern int32_t mbt_lc_msf_validate_catalog(int32_t allow_inline_key);
extern int32_t mbt_lc_msf_count_event_timeline_records(void);

extern int32_t mbt_lc_sframe_keyring_create_passphrase(int32_t suite_id, uint32_t epoch);
extern int32_t mbt_lc_sframe_keyring_create_raw_secret(int32_t suite_id, uint32_t epoch);
extern int32_t mbt_lc_sframe_keyring_rotate_ratchet(
    int32_t handle, uint32_t steps, uint64_t now_ms, uint64_t grace_ms);
extern int32_t mbt_lc_sframe_encryptor_create(int32_t kr_handle, uint64_t kid);
extern int32_t mbt_lc_sframe_encryptor_seal(
    int32_t enc_handle, uint64_t group_id, uint64_t object_id, int32_t is_keyframe);
extern int32_t mbt_lc_sframe_keyring_open(
    int32_t kr_handle, uint64_t group_id, uint64_t object_id, int32_t is_keyframe, uint64_t now_ms);
extern int32_t mbt_lc_sframe_encryptor_free(int32_t handle);
extern int32_t mbt_lc_sframe_keyring_free(int32_t handle);

extern int32_t mbt_lc_secure_objects_create(int32_t suite_id, uint64_t kid);
extern int32_t mbt_lc_secure_objects_seal(int32_t handle, uint64_t group_id, uint64_t object_id);
extern int32_t mbt_lc_secure_objects_open(int32_t handle, uint64_t group_id, uint64_t object_id);
extern int32_t mbt_lc_secure_objects_free(int32_t handle);

#if defined(_WIN32) || defined(_WIN64)
static BOOL CALLBACK win_init_cb(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once; (void)param; (void)ctx;
  moonbit_init();
  return TRUE;
}
static void lc_lock_enter(void) {
  InitOnceExecuteOnce(&g_lc_init_once, win_init_cb, NULL, NULL);
  AcquireSRWLockExclusive(&g_lc_srw);
}
static void lc_lock_leave(void) {
  ReleaseSRWLockExclusive(&g_lc_srw);
}
#else
static void lc_lock_enter(void) {
  pthread_mutex_lock(&g_lc_mu);
  if (!g_lc_inited) {
    moonbit_init();
    g_lc_inited = 1;
  }
}
static void lc_lock_leave(void) {
  pthread_mutex_unlock(&g_lc_mu);
}
#endif

static int32_t lc_stage_bytes(int32_t slot, const uint8_t *buf, size_t len) {
  if (len > LC_MAX_STAGE_BYTES || (len > 0 && buf == NULL)) {
    return LC_ERR_INVALID_ARG;
  }
  mbt_lc_stage_reset(slot);
  if (len == 0) return LC_OK;
  size_t off = 0;
  while (off + 4 <= len) {
    uint32_t w = (uint32_t)buf[off]
               | ((uint32_t)buf[off + 1] << 8)
               | ((uint32_t)buf[off + 2] << 16)
               | ((uint32_t)buf[off + 3] << 24);
    mbt_lc_stage_push_u32(slot, w, 4);
    off += 4;
  }
  if (off < len) {
    uint32_t w = 0;
    int32_t rem = (int32_t)(len - off);
    for (int32_t i = 0; i < rem; i++) {
      w |= ((uint32_t)buf[off + (size_t)i] << (i * 8));
    }
    mbt_lc_stage_push_u32(slot, w, rem);
  }
  return LC_OK;
}

static int32_t lc_stage_cstr(int32_t slot, const char *s) {
  if (s == NULL) {
    mbt_lc_stage_reset(slot);
    return LC_OK;
  }
  return lc_stage_bytes(slot, (const uint8_t *)s, strlen(s));
}

static int32_t lc_copy_out(uint8_t *out_buf, size_t out_cap) {
  int32_t n = mbt_lc_out_len();
  if (n < 0) {
    mbt_lc_stage_reset(0);
    return n;
  }
  if ((size_t)n > out_cap || (n > 0 && out_buf == NULL)) {
    mbt_lc_stage_reset(0);
    return LC_ERR_BUFFER_SMALL;
  }
  int32_t off = 0;
  while (off + 4 <= n) {
    uint32_t w = mbt_lc_out_read_u32(off);
    out_buf[off]     = (uint8_t)(w & 0xFFu);
    out_buf[off + 1] = (uint8_t)((w >> 8) & 0xFFu);
    out_buf[off + 2] = (uint8_t)((w >> 16) & 0xFFu);
    out_buf[off + 3] = (uint8_t)((w >> 24) & 0xFFu);
    off += 4;
  }
  if (off < n) {
    uint32_t w = mbt_lc_out_read_u32(off);
    for (int32_t i = 0; off + i < n; i++) {
      out_buf[off + i] = (uint8_t)((w >> (i * 8)) & 0xFFu);
    }
  }
  /* Release staged plaintext/ciphertext from global FFI state immediately after copy. */
  mbt_lc_stage_reset(0);
  return n;
}

static void lc_read_loc_meta(lc_loc_meta_t *out_meta) {
  if (out_meta == NULL) return;
  int32_t bits = mbt_lc_out_i32(0);
  out_meta->timescale         = mbt_lc_out_u64(0);
  out_meta->timestamp         = mbt_lc_out_u64(1);
  out_meta->has_timescale     = (bits & 1) ? 1 : 0;
  out_meta->has_timestamp     = (bits & 2) ? 1 : 0;
  out_meta->has_video_marking = (bits & 4) ? 1 : 0;
  out_meta->is_independent    = (bits & 8) ? 1 : 0;
  out_meta->is_discardable    = (bits & 16) ? 1 : 0;
  out_meta->base_layer_sync   = (bits & 32) ? 1 : 0;
  out_meta->voice_activity    = (bits & 64) ? 1 : 0;
  out_meta->temporal_id       = (uint8_t)(mbt_lc_out_i32(1) & 0x07);
  out_meta->spatial_layer_id  = mbt_lc_out_i32(2);
  out_meta->audio_level_dbov  = mbt_lc_out_i32(3);
}

LC_API const char *lc_version(void) {
  return "lunacast-core/0.2.12";
}

LC_API void lc_core_init(void) {
  lc_lock_enter();
  lc_lock_leave();
}

LC_API int32_t lc_varint_encode(uint64_t val, uint8_t *out_buf, size_t out_cap) {
  lc_lock_enter();
  int32_t rc = mbt_lc_varint_encode(val);
  if (rc >= 0) rc = lc_copy_out(out_buf, out_cap);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_varint_decode(
    const uint8_t *in_buf,
    size_t in_len,
    uint64_t *out_val,
    size_t *out_consumed) {
  if (in_buf == NULL || in_len == 0) return LC_ERR_INVALID_ARG;
  lc_lock_enter();
  if (lc_stage_bytes(1, in_buf, in_len) != LC_OK) {
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t used = mbt_lc_varint_decode();
  if (used > 0) {
    if (out_val) *out_val = mbt_lc_out_u64(0);
    if (out_consumed) *out_consumed = (size_t)used;
    lc_lock_leave();
    return LC_OK;
  }
  lc_lock_leave();
  return used;
}

LC_API int32_t lc_loc_encode_properties(
    uint64_t timescale,
    uint64_t timestamp,
    int32_t include_video_marking,
    int32_t is_keyframe,
    uint8_t temporal_id,
    int32_t spatial_lid,
    int32_t audio_level_byte,
    uint8_t *out_buf,
    size_t out_cap) {
  lc_lock_enter();
  int32_t rc = mbt_lc_loc_encode_properties(
      timescale,
      timestamp,
      include_video_marking,
      is_keyframe,
      (int32_t)temporal_id,
      spatial_lid,
      audio_level_byte);
  if (rc >= 0) rc = lc_copy_out(out_buf, out_cap);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_loc_decode_properties(
    const uint8_t *in_buf,
    size_t in_len,
    lc_loc_meta_t *out_meta) {
  if ((in_len > 0 && in_buf == NULL) || out_meta == NULL) return LC_ERR_INVALID_ARG;
  lc_lock_enter();
  if (lc_stage_bytes(1, in_buf, in_len) != LC_OK) {
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t rc = mbt_lc_loc_decode_properties();
  if (rc == 0) lc_read_loc_meta(out_meta);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_loc_pack_private_0a(
    const uint8_t *priv_kvps,
    size_t priv_len,
    const uint8_t *media_payload,
    size_t media_len,
    uint8_t *out_buf,
    size_t out_cap) {
  if ((priv_len > 0 && priv_kvps == NULL) || (media_len > 0 && media_payload == NULL)) {
    return LC_ERR_INVALID_ARG;
  }
  lc_lock_enter();
  if (lc_stage_bytes(1, priv_kvps, priv_len) != LC_OK ||
      lc_stage_bytes(2, media_payload, media_len) != LC_OK) {
    mbt_lc_stage_reset(0);
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t rc = mbt_lc_loc_pack_private_0a();
  if (rc >= 0) rc = lc_copy_out(out_buf, out_cap);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_loc_unpack_private_0a(
    const uint8_t *plaintext,
    size_t plain_len,
    lc_loc_meta_t *out_meta,
    uint8_t *out_media,
    size_t out_media_cap) {
  if (plaintext == NULL || plain_len == 0) return LC_ERR_INVALID_ARG;
  lc_lock_enter();
  if (lc_stage_bytes(1, plaintext, plain_len) != LC_OK) {
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t rc = mbt_lc_loc_unpack_private_0a();
  if (rc >= 0) {
    lc_read_loc_meta(out_meta);
    rc = lc_copy_out(out_media, out_media_cap);
  }
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_msf_validate_catalog(
    const char *catalog_json,
    size_t json_len,
    int32_t allow_inline_track_base_key,
    char *err_buf,
    size_t err_cap) {
  if (catalog_json == NULL || json_len == 0) return LC_ERR_INVALID_ARG;
  lc_lock_enter();
  if (lc_stage_bytes(1, (const uint8_t *)catalog_json, json_len) != LC_OK) {
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t rc = mbt_lc_msf_validate_catalog(allow_inline_track_base_key);
  if (rc != 0 && err_buf != NULL && err_cap > 0) {
    int32_t elen = mbt_lc_out_len();
    size_t copy_max = err_cap - 1;
    if (elen <= 0) {
      copy_max = 0;
    } else if ((size_t)elen < copy_max) {
      copy_max = (size_t)elen;
    }
    for (size_t i = 0; i < copy_max; i++) {
      uint32_t w = mbt_lc_out_read_u32((int32_t)(i & ~(size_t)3));
      err_buf[i] = (char)((w >> ((i & 3u) * 8u)) & 0xFFu);
    }
    err_buf[copy_max] = '\0';
  }
  mbt_lc_stage_reset(0);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_msf_count_event_timeline_records(
    const char *timeline_json,
    size_t json_len) {
  if (timeline_json == NULL || json_len == 0) return LC_ERR_INVALID_ARG;
  lc_lock_enter();
  if (lc_stage_bytes(1, (const uint8_t *)timeline_json, json_len) != LC_OK) {
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t rc = mbt_lc_msf_count_event_timeline_records();
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_sframe_keyring_create_passphrase(
    const char *room_id,
    const char *passphrase,
    uint16_t suite_id,
    uint32_t epoch) {
  if (room_id == NULL || passphrase == NULL) return LC_ERR_INVALID_ARG;
  lc_lock_enter();
  if (lc_stage_cstr(1, room_id) != LC_OK || lc_stage_cstr(2, passphrase) != LC_OK) {
    mbt_lc_stage_reset(0);
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t h = mbt_lc_sframe_keyring_create_passphrase((int32_t)suite_id, epoch);
  lc_lock_leave();
  return h;
}

LC_API int32_t lc_sframe_keyring_create_raw_secret(
    const char *room_id,
    const uint8_t *raw_secret,
    size_t secret_len,
    uint16_t suite_id,
    uint32_t epoch) {
  if (room_id == NULL || raw_secret == NULL || secret_len < 32) return LC_ERR_INVALID_ARG;
  lc_lock_enter();
  if (lc_stage_cstr(1, room_id) != LC_OK || lc_stage_bytes(2, raw_secret, secret_len) != LC_OK) {
    mbt_lc_stage_reset(0);
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t h = mbt_lc_sframe_keyring_create_raw_secret((int32_t)suite_id, epoch);
  lc_lock_leave();
  return h;
}

LC_API int32_t lc_sframe_keyring_rotate_ratchet(
    int32_t keyring_handle,
    uint32_t steps,
    uint64_t now_ms,
    uint64_t grace_ms) {
  lc_lock_enter();
  int32_t rc = mbt_lc_sframe_keyring_rotate_ratchet(keyring_handle, steps, now_ms, grace_ms);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_sframe_encryptor_create(
    int32_t keyring_handle,
    const char *publisher_uid,
    const char *media_kind,
    uint64_t kid) {
  if (publisher_uid == NULL || media_kind == NULL) return LC_ERR_INVALID_ARG;
  lc_lock_enter();
  if (lc_stage_cstr(1, publisher_uid) != LC_OK || lc_stage_cstr(2, media_kind) != LC_OK) {
    mbt_lc_stage_reset(0);
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t h = mbt_lc_sframe_encryptor_create(keyring_handle, kid);
  lc_lock_leave();
  return h;
}

LC_API int32_t lc_sframe_encryptor_seal(
    int32_t enc_handle,
    uint64_t group_id,
    uint64_t object_id,
    int32_t is_keyframe,
    const uint8_t *plain,
    size_t plain_len,
    uint8_t *out_buf,
    size_t out_cap) {
  if (plain_len > 0 && plain == NULL) return LC_ERR_INVALID_ARG;
  lc_lock_enter();
  if (lc_stage_bytes(1, plain, plain_len) != LC_OK) {
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t rc = mbt_lc_sframe_encryptor_seal(enc_handle, group_id, object_id, is_keyframe);
  if (rc >= 0) rc = lc_copy_out(out_buf, out_cap);
  lc_lock_leave();
  return rc;
}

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
    size_t out_cap) {
  if (publisher_uid == NULL || media_kind == NULL || cipher == NULL || cipher_len == 0) {
    return LC_ERR_INVALID_ARG;
  }
  lc_lock_enter();
  if (lc_stage_cstr(1, publisher_uid) != LC_OK ||
      lc_stage_cstr(2, media_kind) != LC_OK ||
      lc_stage_bytes(3, cipher, cipher_len) != LC_OK) {
    mbt_lc_stage_reset(0);
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t rc = mbt_lc_sframe_keyring_open(
      keyring_handle, group_id, object_id, is_keyframe, now_ms);
  if (rc >= 0) rc = lc_copy_out(out_buf, out_cap);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_sframe_encryptor_free(int32_t enc_handle) {
  lc_lock_enter();
  int32_t rc = mbt_lc_sframe_encryptor_free(enc_handle);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_sframe_keyring_free(int32_t keyring_handle) {
  lc_lock_enter();
  int32_t rc = mbt_lc_sframe_keyring_free(keyring_handle);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_secure_objects_create(
    uint16_t suite_id,
    const uint8_t *track_base_key,
    size_t key_len,
    const uint8_t *track_ns_wire,
    size_t ns_len,
    const uint8_t *track_name,
    size_t name_len,
    uint64_t kid) {
  if (track_base_key == NULL || key_len < 16 ||
      (ns_len > 0 && track_ns_wire == NULL) ||
      (name_len > 0 && track_name == NULL)) {
    return LC_ERR_INVALID_ARG;
  }
  lc_lock_enter();
  if (lc_stage_bytes(1, track_base_key, key_len) != LC_OK ||
      lc_stage_bytes(2, track_ns_wire, ns_len) != LC_OK ||
      lc_stage_bytes(3, track_name, name_len) != LC_OK) {
    mbt_lc_stage_reset(0);
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t h = mbt_lc_secure_objects_create((int32_t)suite_id, kid);
  lc_lock_leave();
  return h;
}

LC_API int32_t lc_secure_objects_seal(
    int32_t so_handle,
    uint64_t group_id,
    uint64_t object_id,
    const uint8_t *immutable_props,
    size_t imm_len,
    const uint8_t *plain,
    size_t plain_len,
    uint8_t *out_buf,
    size_t out_cap) {
  if ((imm_len > 0 && immutable_props == NULL) || (plain_len > 0 && plain == NULL)) {
    return LC_ERR_INVALID_ARG;
  }
  lc_lock_enter();
  if (lc_stage_bytes(1, immutable_props, imm_len) != LC_OK ||
      lc_stage_bytes(2, plain, plain_len) != LC_OK) {
    mbt_lc_stage_reset(0);
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t rc = mbt_lc_secure_objects_seal(so_handle, group_id, object_id);
  if (rc >= 0) rc = lc_copy_out(out_buf, out_cap);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_secure_objects_open(
    int32_t so_handle,
    uint64_t group_id,
    uint64_t object_id,
    const uint8_t *immutable_props,
    size_t imm_len,
    const uint8_t *cipher,
    size_t cipher_len,
    uint8_t *out_buf,
    size_t out_cap) {
  if (cipher == NULL || cipher_len == 0 || (imm_len > 0 && immutable_props == NULL)) {
    return LC_ERR_INVALID_ARG;
  }
  lc_lock_enter();
  if (lc_stage_bytes(1, immutable_props, imm_len) != LC_OK ||
      lc_stage_bytes(2, cipher, cipher_len) != LC_OK) {
    mbt_lc_stage_reset(0);
    lc_lock_leave();
    return LC_ERR_INVALID_ARG;
  }
  int32_t rc = mbt_lc_secure_objects_open(so_handle, group_id, object_id);
  if (rc >= 0) rc = lc_copy_out(out_buf, out_cap);
  lc_lock_leave();
  return rc;
}

LC_API int32_t lc_secure_objects_free(int32_t so_handle) {
  lc_lock_enter();
  int32_t rc = mbt_lc_secure_objects_free(so_handle);
  lc_lock_leave();
  return rc;
}
