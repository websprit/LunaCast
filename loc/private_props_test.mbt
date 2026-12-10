///|
test "loc private properties (0x0A) & immutable KID (0x0B/0x02) round-trip" {
  // Encode sensitive LOC properties (AudioLevel + Timestamp + VideoFrameMarking) as Private Properties.
  let meta = @loc.LocFastMeta::build(
    timescale=48000UL,
    timestamp=960000UL,
    marking=b"\xE1\x02"[:],
    audio_level=b'\x9E',
  )
  let priv_buf = Buffer()
  @loc.encode_loc_properties(priv_buf, meta)
  let priv_kvps = priv_buf.to_bytes()
  let media = b"\xDE\xAD\xBE\xEF"
  let packed = @loc.encode_private_loc_payload(priv_kvps[:], media[:])

  let decoded = @loc.decode_private_loc_payload(packed[:])
  assert_eq(decoded.media_payload.to_owned(), media)
  assert_eq(decoded.meta.timescale, 48000UL)
  assert_eq(decoded.meta.timestamp, 960000UL)
  assert_eq(decoded.meta.temporal_id(), b'\x01')
  assert_eq(decoded.meta.layer_id(), Some(b'\x02'))
  assert_true(decoded.meta.voice_activity())
  assert_eq(decoded.meta.audio_level_dbov(), b'\x1E')

  // Immutable KID property (0x0B wrapping 0x02 + optional extra_kvps).
  let (outer_props, inner_imm) = @loc.encode_secure_object_immutable_props(
    0x1234_5678UL,
    extra_kvps=[IntPair(@loc.prop_timescale, 48000UL)],
  )
  assert_eq(
    @loc.extract_immutable_properties(outer_props[:]).map(fn(v) { v.to_owned() }),
    Some(inner_imm),
  )
  assert_eq(@loc.extract_secure_object_kid(outer_props[:]), Some(0x1234_5678UL))

  // Duplicate 0x0B (delta=0) or nested 0x0B inside 0x0B MUST return None (`draft-23` §10.7 AAD safety).
  let dup_buf = Buffer()
  @wire.encode_kvps(dup_buf, [
    BytesPair(@loc.prop_immutable_properties, inner_imm),
    BytesPair(@loc.prop_immutable_properties, inner_imm),
  ])
  assert_eq(@loc.extract_immutable_properties(dup_buf.to_bytes()[:]), None)
  let nested_buf = Buffer()
  @wire.encode_kvps(nested_buf, [
    BytesPair(@loc.prop_immutable_properties, outer_props),
  ])
  assert_eq(@loc.extract_immutable_properties(nested_buf.to_bytes()[:]), None)

  // Corrupted / truncated Private Properties tag or length MUST fail with LocError.
  let bad_tag : Result[@loc.PrivateLocPayload, @loc.LocError] = Ok(
    @loc.decode_private_loc_payload(b"\x09\x00abc"[:]),
  ) catch {
    e => Err(e)
  }
  assert_true(bad_tag is Err(_))
  let bad_len : Result[@loc.PrivateLocPayload, @loc.LocError] = Ok(
    @loc.decode_private_loc_payload(b"\x0A\x20short"[:]),
  ) catch {
    e => Err(e)
  }
  assert_true(bad_len is Err(_))
}
