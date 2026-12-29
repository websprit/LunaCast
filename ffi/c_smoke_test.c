#include "include/lunacast.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(void) {
  lc_core_init();
  assert(strcmp(lc_version(), "lunacast-core/0.2.15") == 0);

  /* 1. MOQT 62-bit varint round-trip */
  uint8_t vbuf[16];
  int32_t vlen = lc_varint_encode(15293ULL, vbuf, sizeof(vbuf));
  assert(vlen == 2);
  uint64_t vdec = 0;
  size_t vused = 0;
  assert(lc_varint_decode(vbuf, (size_t)vlen, &vdec, &vused) == LC_OK);
  assert(vdec == 15293ULL && vused == 2);

  /* 2. LOC-05 SVC properties + Private Properties (0x0A) round-trip */
  uint8_t pbuf[64];
  int32_t plen = lc_loc_encode_properties(
      48000ULL, 960000ULL, 1, 1, 2, 1, 0x9E, pbuf, sizeof(pbuf));
  assert(plen > 0);
  lc_loc_meta_t meta;
  memset(&meta, 0, sizeof(meta));
  assert(lc_loc_decode_properties(pbuf, (size_t)plen, &meta) == LC_OK);
  assert(meta.timescale == 48000ULL && meta.timestamp == 960000ULL);
  assert(meta.is_independent == 1 && meta.temporal_id == 2 && meta.spatial_layer_id == 1);
  assert(meta.voice_activity == 1 && meta.audio_level_dbov == 0x1E);

  const uint8_t media[] = "opus-c-ffi-frame";
  uint8_t packed0a[128];
  int32_t pack_len = lc_loc_pack_private_0a(
      pbuf, (size_t)plen, media, sizeof(media) - 1, packed0a, sizeof(packed0a));
  assert(pack_len > (int32_t)(sizeof(media) - 1));
  lc_loc_meta_t priv_meta;
  uint8_t unpacked_media[64];
  int32_t mlen = lc_loc_unpack_private_0a(
      packed0a, (size_t)pack_len, &priv_meta, unpacked_media, sizeof(unpacked_media));
  assert(mlen == (int32_t)(sizeof(media) - 1));
  assert(memcmp(unpacked_media, media, sizeof(media) - 1) == 0);
  assert(priv_meta.spatial_layer_id == 1);

  /* 3. MSF Catalog & Event Timeline validation (including trackBaseKey leak rejection) */
  const char *ok_cat =
      "{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"a\",\"packaging\":\"loc\","
      "\"isLive\":true,\"role\":\"audio\",\"codec\":\"opus\",\"bitrate\":48000,"
      "\"samplerate\":48000,\"channelConfig\":\"1\"}]}";
  char err_msg[128];
  assert(lc_msf_validate_catalog(ok_cat, strlen(ok_cat), 0, err_msg, sizeof(err_msg)) == LC_OK);

  const char *leak_cat =
      "{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"a\",\"packaging\":\"loc\","
      "\"isLive\":true,\"role\":\"audio\",\"codec\":\"opus\",\"bitrate\":48000,"
      "\"samplerate\":48000,\"channelConfig\":\"1\",\"encryptionScheme\":\"moq-secure-objects\","
      "\"cipherSuite\":\"aes-128-gcm-sha256\",\"keyId\":\"k1\",\"trackBaseKey\":\"WlpZWlpZWlo=\"}]}";
  assert(lc_msf_validate_catalog(leak_cat, strlen(leak_cat), 0, err_msg, sizeof(err_msg)) == LC_ERR_PARSE);
  assert(strstr(err_msg, "trackBaseKey") != NULL);

  const char *ev_json = "[{\"T\":1750000000000,\"data\":{\"msg\":\"hi\"}},{\"M\":2000,\"data\":42}]";
  assert(lc_msf_count_event_timeline_records(ev_json, strlen(ev_json)) == 2);

  /* 4. RFC 9605 RoomSFrameKeyring seal/open + ratchet + free */
  int32_t kr_tx = lc_sframe_keyring_create_passphrase(
      "ffi-room", "ffi-pass-2026", LC_SUITE_AES_128_GCM_SHA256_128, 0);
  int32_t kr_rx = lc_sframe_keyring_create_passphrase(
      "ffi-room", "ffi-pass-2026", LC_SUITE_AES_128_GCM_SHA256_128, 0);
  assert(kr_tx > 0 && kr_rx > 0);
  int32_t enc = lc_sframe_encryptor_create(kr_tx, "agent", "audio", 0x11223344ULL);
  assert(enc > 0);

  uint8_t ct[128];
  int32_t ct_len = lc_sframe_encryptor_seal(
      enc, 1ULL, 0ULL, 1, media, sizeof(media) - 1, ct, sizeof(ct));
  assert(ct_len > (int32_t)(sizeof(media) - 1));
  uint8_t pt[128];
  int32_t pt_len = lc_sframe_keyring_open(
      kr_rx, "agent", "audio", 1ULL, 0ULL, 1, 1000ULL, ct, (size_t)ct_len, pt, sizeof(pt));
  assert(pt_len == (int32_t)(sizeof(media) - 1));
  assert(memcmp(pt, media, sizeof(media) - 1) == 0);

  assert(lc_sframe_keyring_rotate_ratchet(kr_tx, 1, 2000ULL, 5000ULL) == 1);
  assert(lc_sframe_encryptor_free(enc) == LC_OK);
  assert(lc_sframe_keyring_free(kr_tx) == LC_OK);
  assert(lc_sframe_keyring_free(kr_rx) == LC_OK);

  /* 5. IETF moq-secure-objects golden vector match & monotonic nonce-reuse rejection */
  uint8_t base_key[32];
  memset(base_key, 0x5A, sizeof(base_key));
  const uint8_t ns_wire[] = {0x01, 0x04, 'r', 'o', 'o', 'm'};
  const uint8_t tr_name[] = "video-hd";
  const uint8_t imm[] = {0x02, 0x2A};
  const uint8_t so_pt[] = "hello-secure-objects";
  int32_t so = lc_secure_objects_create(
      LC_SUITE_AES_128_GCM_SHA256_128,
      base_key, sizeof(base_key),
      ns_wire, sizeof(ns_wire),
      tr_name, sizeof(tr_name) - 1,
      42ULL);
  assert(so > 0);
  uint8_t so_ct[128];
  int32_t so_ct_len = lc_secure_objects_seal(
      so, 10ULL, 2ULL, imm, sizeof(imm), so_pt, sizeof(so_pt) - 1, so_ct, sizeof(so_ct));
  assert(so_ct_len == (int32_t)(sizeof(so_pt) - 1 + 16));
  /* Golden first 4 bytes: f5 5f da 8d */
  assert(so_ct[0] == 0xF5 && so_ct[1] == 0x5F && so_ct[2] == 0xDA && so_ct[3] == 0x8D);
  /* Nonce reuse on same (10, 2) MUST fail */
  assert(lc_secure_objects_seal(
      so, 10ULL, 2ULL, imm, sizeof(imm), so_pt, sizeof(so_pt) - 1, so_ct, sizeof(so_ct)) == LC_ERR_CRYPTO);
  uint8_t so_dec[128];
  int32_t so_dec_len = lc_secure_objects_open(
      so, 10ULL, 2ULL, imm, sizeof(imm), so_ct, (size_t)so_ct_len, so_dec, sizeof(so_dec));
  assert(so_dec_len == (int32_t)(sizeof(so_pt) - 1));
  assert(memcmp(so_dec, so_pt, sizeof(so_pt) - 1) == 0);

  /* 6. Boundary & safety guards: NULL+nonzero len, >16MiB oversize rejection, buffer-too-small */
  assert(lc_secure_objects_seal(so, 11ULL, 0ULL, NULL, 4, so_pt, 5, so_ct, sizeof(so_ct)) == LC_ERR_INVALID_ARG);
  assert(lc_secure_objects_seal(so, 11ULL, 0ULL, imm, sizeof(imm), so_pt, 16777217u, so_ct, sizeof(so_ct)) == LC_ERR_INVALID_ARG);
  assert(lc_varint_encode(15293ULL, vbuf, 1) == LC_ERR_BUFFER_SMALL);

  assert(lc_secure_objects_free(so) == LC_OK);

  printf("C_FFI_SMOKE_TEST_OK (%s)\n", lc_version());
  return 0;
}
