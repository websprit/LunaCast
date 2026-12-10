///|
/// Deterministic LOC-05 (`draft-ietf-moq-loc-05`) conformance & boundary test suite
/// (pure Sans-I/O, runs identically on Native and Wasm-GC).

///|
test "loc_immutable_nesting_and_private_properties_conformance" {
  // 1. All 7 LOC-05 standard properties roundtrip across hot metadata + config refs.
  let b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent=true,
    discardable=false,
    base_layer_sync=true,
    temporal_id=b'\x02',
  )
  let marking = Bytes::from_array([b0, b'\x01', b'\x2A'])
  let meta = try! @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=45_000UL,
    marking=marking[:],
    audio_level=b'\x95',
  )
  let cfgs : @loc.LocConfigRefs = {
    video_config: b"\x00\x00\x00\x01\x67"[:],
    audio_config: b"\x4F\x70\x75\x73"[:],
    codec_string: b"avc1.420028"[:],
  }
  // Private unknown even (0x100) and odd (0x101) properties MUST survive encoding and be
  // silently ignored by standard LOC parsers while remaining intact on the wire!
  let priv_extras : Array[@wire.KeyValuePair] = [
    @wire.IntPair(0x100UL, 4242UL),
    @wire.BytesPair(0x101UL, b"vendor-ext-payload"),
  ]
  let buf = Buffer(capacity=128)
  try! @loc.encode_loc_properties(buf, meta, configs=cfgs, extra=priv_extras)
  let wire = buf.to_bytes()

  let parsed = try! @loc.parse_loc_properties(wire[:])
  assert_true(parsed.has_timescale())
  assert_true(parsed.has_timestamp())
  assert_true(parsed.has_video_marking())
  assert_true(parsed.has_audio_level())
  assert_true(parsed.is_independent())
  assert_true(parsed.base_layer_sync())
  assert_eq(parsed.temporal_id(), b'\x02')
  assert_eq(parsed.layer_id(), Some(b'\x01'))
  assert_eq(parsed.tl0_pic_idx(), Some(b'\x2A'))
  assert_true(parsed.voice_activity())
  assert_eq(parsed.audio_level_dbov(), b'\x15')
  assert_eq(parsed.timestamp_us(), Some(500_000UL))

  let parsed_cfgs = try! @loc.extract_loc_configs(wire[:])
  assert_eq(parsed_cfgs.video_config.to_owned(), b"\x00\x00\x00\x01\x67")
  assert_eq(parsed_cfgs.audio_config.to_owned(), b"\x4F\x70\x75\x73")
  assert_eq(parsed_cfgs.codec_string.to_owned(), b"avc1.420028")

  // Verify the private extension properties remain verbatim on the wire.
  let mut saw_even_priv = false
  let mut saw_odd_priv = false
  try! @wire.each_kvp(wire[:], @wire.err_malformed_object, fn(k, iv, bv) {
    if k == 0x100UL && iv == 4242UL {
      saw_even_priv = true
    }
    if k == 0x101UL && bv.to_owned() == b"vendor-ext-payload" {
      saw_odd_priv = true
    }
  })
  assert_true(saw_even_priv)
  assert_true(saw_odd_priv)

  // Colliding `extra` with a standard LOC property ID MUST fail encoding.
  let bad_buf = Buffer(capacity=32)
  assert_true(
    (Some(
      @loc.encode_loc_properties(bad_buf, meta, extra=[
        @wire.IntPair(@loc.prop_timestamp, 1UL),
      ]),
    ) catch {
      _ => None
    })
    is None,
  )

  // 2. Single-level `IMMUTABLE_PROPERTIES (0x0B)` is valid; nested 0x0B, duplicate 0x0B,
  //    and duplicate property across outer + 0x0B MUST all be rejected.
  let inner_buf = Buffer(capacity=32)
  try! @wire.encode_kvps(inner_buf, [
    @wire.IntPair(@loc.prop_timescale, 48_000UL),
    @wire.BytesPair(@loc.prop_codec_string, b"opus"),
  ])
  let inner_bytes = inner_buf.to_bytes()
  let single_imm_buf = Buffer(capacity=64)
  try! @wire.encode_kvps(single_imm_buf, [
    @wire.BytesPair(@loc.prop_immutable_properties, inner_bytes),
    @wire.IntPair(@loc.prop_timestamp, 960UL),
  ])
  let single_imm_wire = single_imm_buf.to_bytes()
  let imm_meta = try! @loc.parse_loc_properties(single_imm_wire[:])
  assert_eq(imm_meta.timestamp_us(), Some(20_000UL))
  let imm_cfgs = try! @loc.extract_loc_configs(single_imm_wire[:])
  assert_eq(imm_cfgs.codec_string.to_owned(), b"opus")

  // Nested 0x0B inside 0x0B -> rejected!
  let nested_imm_buf = Buffer(capacity=64)
  try! @wire.encode_kvps(nested_imm_buf, [
    @wire.BytesPair(@loc.prop_immutable_properties, single_imm_wire),
  ])
  assert_true(
    (Some(@loc.parse_loc_properties(nested_imm_buf.to_bytes()[:])) catch {
      _ => None
    })
    is None,
  )
  assert_true(
    (Some(@loc.extract_loc_configs(nested_imm_buf.to_bytes()[:])) catch {
      _ => None
    })
    is None,
  )

  // Duplicate 0x0B container -> rejected!
  let dup_imm_buf = Buffer(capacity=64)
  try! @wire.encode_kvps(dup_imm_buf, [
    @wire.BytesPair(@loc.prop_immutable_properties, inner_bytes),
    @wire.BytesPair(@loc.prop_immutable_properties, inner_bytes),
  ])
  assert_true(
    (Some(@loc.parse_loc_properties(dup_imm_buf.to_bytes()[:])) catch {
      _ => None
    })
    is None,
  )

  // Duplicate property across outer and inner 0x0B -> rejected!
  let dup_cross_buf = Buffer(capacity=64)
  try! @wire.encode_kvps(dup_cross_buf, [
    @wire.IntPair(@loc.prop_timescale, 48_000UL),
    @wire.BytesPair(@loc.prop_immutable_properties, inner_bytes),
  ])
  assert_true(
    (Some(@loc.parse_loc_properties(dup_cross_buf.to_bytes()[:])) catch {
      _ => None
    })
    is None,
  )
}

///|
test "loc_timestamp_overflow_and_e2ee_hidden_audio_level_bytes" {
  // 1. timescale = 0 MUST safely yield None (zero division-by-zero panic).
  let zero_scale = try! @loc.LocFastMeta::build(
    timescale=0UL,
    timestamp=12345UL,
  )
  assert_eq(zero_scale.timestamp_us(), None)

  // 2. timestamp = u64::MAX MUST saturate cleanly without wraparound.
  let max_u64 = 0xFFFF_FFFF_FFFF_FFFFUL
  let max_90k = try! @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=max_u64,
  )
  assert_eq(max_90k.timestamp_us(), Some(max_u64))

  // Non-standard 48kHz & 90kHz precision checks.
  let audio_48k = try! @loc.LocFastMeta::build(
    timescale=48_000UL,
    timestamp=960UL,
  )
  assert_eq(audio_48k.timestamp_us(), Some(20_000UL))
  let video_90k = try! @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=3_000UL,
  )
  assert_eq(video_90k.timestamp_us(), Some(33_333UL))

  // 3. E2EE privacy-mode audio LOC header (no 0x0C Audio Level, no 0x09 Video Frame Marking):
  //    MUST encode ONLY TIMESCALE (0x08) and TIMESTAMP (0x10).
  let priv_audio_meta = try! @loc.LocFastMeta::build(
    timescale=1_000_000UL,
    timestamp=250_000UL,
  )
  let pbuf = Buffer(capacity=24)
  try! @loc.encode_loc_properties(pbuf, priv_audio_meta)
  let wire = pbuf.to_bytes()
  let keys : Array[UInt64] = []
  try! @wire.each_kvp(wire[:], @wire.err_malformed_object, fn(k, _iv, _bv) {
    keys.push(k)
  })
  assert_eq(keys, [@loc.prop_timescale, @loc.prop_timestamp])
  let parsed = try! @loc.parse_loc_properties(wire[:])
  assert_false(parsed.has_audio_level())
  assert_false(parsed.has_video_marking())
  assert_eq(parsed.timestamp_us(), Some(250_000UL))
}
