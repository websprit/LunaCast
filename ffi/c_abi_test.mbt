///|
/// The C bridge stages up to four bytes at a time in little-endian order.
fn stage(slot : Int32, bytes : Bytes) -> Unit {
  @ffi.mbt_lc_stage_reset(slot)
  for off = 0; off < bytes.length(); off = off + 4 {
    let n = (bytes.length() - off).min(4)
    let mut word = 0U
    for i in 0..<n {
      word = word | (bytes[off + i].to_uint() << (8 * i))
    }
    @ffi.mbt_lc_stage_push_u32(slot, word, n)
  }
}

///|
fn output() -> Bytes {
  Bytes::makei(@ffi.mbt_lc_out_len(), i => {
    let offset = i % 4
    (@ffi.mbt_lc_out_read_u32(i - offset) >> (8 * offset)).to_byte()
  })
}

///|
test "foreign library stages partial words and consumes input exactly once" {
  @ffi.mbt_lc_stage_reset(0)
  assert_eq(@ffi.mbt_lc_out_len(), 0)
  for value in [0UL, 127UL, 128UL, 15293UL, 0xFFFF_FFFF_FFFF_FFFFUL] {
    let n = @ffi.mbt_lc_varint_encode(value)
    assert_true(n > 0)
    assert_eq(@ffi.mbt_lc_out_read_u32(-1), 0U)
    assert_eq(@ffi.mbt_lc_out_read_u32(n), 0U)
    stage(1, output())
    assert_eq(@ffi.mbt_lc_varint_decode(), n)
    assert_eq(@ffi.mbt_lc_out_u64(0), value)
    assert_eq(@ffi.mbt_lc_varint_decode(), -3)
  }
  @ffi.mbt_lc_stage_push_u32(1, 0x01020304U, 0)
  assert_eq(@ffi.mbt_lc_varint_decode(), -3)
}

///|
test "foreign library LOC audio, video and private payload round trips" {
  for
    (mark, independent, layer, audio) in [
      (1, 1, 1, 0x9E),
      (1, 0, -1, -1),
      (0, 0, -1, 18),
      (0, 0, -1, -1),
    ] {
    assert_true(
      @ffi.mbt_lc_loc_encode_properties(
        48000UL, 960000UL, mark, independent, 2, layer, audio,
      ) >
      0,
    )
    let props = output()
    stage(1, props)
    assert_eq(@ffi.mbt_lc_loc_decode_properties(), 0)
    assert_eq(@ffi.mbt_lc_out_u64(0), 48000UL)
    assert_eq(@ffi.mbt_lc_out_u64(1), 960000UL)
    assert_eq(@ffi.mbt_lc_out_i32(0) & 15, 3 + 4 * mark + 8 * independent)
    assert_eq(@ffi.mbt_lc_out_i32(1), 2 * mark)
    assert_eq(@ffi.mbt_lc_out_i32(2), layer)
    assert_eq(@ffi.mbt_lc_out_i32(3), if audio < 0 { -1 } else { audio & 127 })
    stage(1, props)
    stage(2, b"payload")
    assert_true(@ffi.mbt_lc_loc_pack_private_0a() > 7)
    stage(1, output())
    assert_eq(@ffi.mbt_lc_loc_unpack_private_0a(), 7)
    assert_eq(output(), b"payload")
    assert_eq(@ffi.mbt_lc_out_i32(2), layer)
  }
}

///|
test "foreign library returns UTF-8 catalog diagnostics and timeline counts" {
  stage(1, b"{")
  assert_eq(@ffi.mbt_lc_msf_validate_catalog(0), -3)
  assert_true(output().length() > 0)
  stage(
    1, b"{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"a\",\"packaging\":\"loc\",\"isLive\":true,\"role\":\"audio\",\"codec\":\"opus\",\"bitrate\":48000,\"samplerate\":48000,\"channelConfig\":\"1\"}]}",
  )
  assert_eq(@ffi.mbt_lc_msf_validate_catalog(0), 0)
  assert_true(output().is_empty())
  stage(1, b"[{\"T\":1750000000000,\"data\":{}},{\"M\":2000,\"data\":42}]")
  assert_eq(@ffi.mbt_lc_msf_count_event_timeline_records(), 2)
  stage(1, b"invalid")
  assert_eq(@ffi.mbt_lc_msf_count_event_timeline_records(), -3)
}

///|
test "MSF ABI preserves multilingual track names in validation errors and clears them after a valid delta" {
  // é, 中 and 🚀 occupy two, three and four bytes respectively.
  let name = b"\xc3\xa9\xe4\xb8\xad\xf0\x9f\x9a\x80"
  let track = b"{\"name\":\"" +
    name +
    b"\",\"packaging\":\"loc\",\"isLive\":true,\"trackBaseKey\":\"test-only\"}"
  let expected = b"track `" +
    name +
    b"` MUST NOT include plaintext `trackBaseKey` in an unencrypted Catalog"
  for
    doc in [
      b"{\"version\":\"draft-02\",\"tracks\":[" + track + b"]}",
      b"{\"generatedAt\":2,\"deltaUpdate\":[{\"op\":\"add\",\"tracks\":[" +
      track +
      b"]}]}",
    ] {
    stage(1, doc)
    assert_eq(@ffi.mbt_lc_msf_validate_catalog(0), -3)
    assert_eq(output(), expected)
  }
  stage(
    1, b"{\"generatedAt\":3,\"deltaUpdate\":[{\"op\":\"remove\",\"tracks\":[{\"name\":\"old\"}]}]}",
  )
  assert_eq(@ffi.mbt_lc_msf_validate_catalog(0), 0)
  assert_eq(output(), b"")
}

///|
test "foreign library reports missing arguments, unsupported suites and invalid key lengths" {
  for suite in [4, 0xffff] {
    let expected = if suite == 4 { -4 } else { -1 }
    stage(1, b"room")
    stage(2, b"")
    assert_eq(@ffi.mbt_lc_sframe_keyring_create_passphrase(suite, 0U), expected)
    stage(1, b"room")
    stage(2, b"short")
    assert_eq(@ffi.mbt_lc_sframe_keyring_create_raw_secret(suite, 0U), expected)
    stage(1, b"")
    stage(2, b"\x01\x04room")
    stage(3, b"video")
    assert_eq(@ffi.mbt_lc_secure_objects_create(suite, 7UL), expected)
  }
  stage(1, b"room")
  stage(2, Bytes::make(32, 0x41))
  let h = @ffi.mbt_lc_sframe_keyring_create_raw_secret(4, 0U)
  assert_true(h > 0)
  defer ignore(@ffi.mbt_lc_sframe_keyring_free(h))
  assert_eq(@ffi.mbt_lc_sframe_keyring_rotate_ratchet(h, 0U, 100UL, 0UL), -4)
  assert_eq(@ffi.mbt_lc_sframe_keyring_rotate_ratchet(h, 1U, 100UL, 0UL), 1)
  stage(1, b"alice")
  stage(2, b"audio")
  stage(3, b"")
  assert_eq(@ffi.mbt_lc_sframe_keyring_open(h, 1UL, 0UL, 1, 100UL), -4)
}

///|
test "SFrame ABI round trips, advances the epoch and releases every handle" {
  for use_raw in [false, true] {
    let rings = []
    for _ in 0..<2 {
      stage(1, b"test-room")
      stage(
        2,
        if use_raw {
          Bytes::make(32, b'\x07')
        } else {
          b"test-passphrase"
        },
      )
      let h = if use_raw {
        @ffi.mbt_lc_sframe_keyring_create_raw_secret(4, 0U)
      } else {
        @ffi.mbt_lc_sframe_keyring_create_passphrase(4, 0U)
      }
      assert_true(h > 0)
      rings.push(h)
    }
    assert_not_eq(rings[0], rings[1])
    stage(1, b"alice")
    stage(2, b"audio")
    let enc = @ffi.mbt_lc_sframe_encryptor_create(rings[0], 42UL)
    assert_true(enc > 0)
    stage(1, b"audio-frame")
    assert_true(@ffi.mbt_lc_sframe_encryptor_seal(enc, 1UL, 0UL, 1) > 11)
    stage(3, output())
    stage(2, b"audio")
    stage(1, b"alice")
    assert_eq(@ffi.mbt_lc_sframe_keyring_open(rings[1], 1UL, 0UL, 1, 100UL), 11)
    assert_eq(output(), b"audio-frame")
    assert_eq(@ffi.mbt_lc_sframe_encryptor_free(enc), 0)
    assert_eq(@ffi.mbt_lc_sframe_encryptor_free(enc), -5)
    for h in rings {
      assert_eq(
        @ffi.mbt_lc_sframe_keyring_rotate_ratchet(h, 1U, 200UL, 100UL),
        1,
      )
      assert_eq(@ffi.mbt_lc_sframe_keyring_free(h), 0)
      assert_eq(@ffi.mbt_lc_sframe_keyring_free(h), -5)
    }
  }
}

///|
test "Secure Objects ABI preserves media bytes and rejects duplicate object numbers" {
  stage(1, Bytes::make(32, b'\x5A'))
  stage(2, b"\x01\x04room")
  stage(3, b"video-hd")
  let handle = @ffi.mbt_lc_secure_objects_create(4, 42UL)
  assert_true(handle > 0)
  let meta = b"\x02\x2A"
  let plain = b"hello-secure-objects"
  stage(1, meta)
  stage(2, plain)
  assert_eq(
    @ffi.mbt_lc_secure_objects_seal(handle, 10UL, 2UL),
    plain.length() + 16,
  )
  let encrypted = output()
  stage(1, meta)
  stage(2, encrypted)
  assert_eq(@ffi.mbt_lc_secure_objects_open(handle, 10UL, 2UL), plain.length())
  assert_eq(output(), plain)
  stage(1, meta)
  stage(2, plain)
  assert_eq(@ffi.mbt_lc_secure_objects_seal(handle, 10UL, 2UL), -4)
  assert_eq(@ffi.mbt_lc_secure_objects_free(handle), 0)
  assert_eq(@ffi.mbt_lc_secure_objects_free(handle), -5)
}
