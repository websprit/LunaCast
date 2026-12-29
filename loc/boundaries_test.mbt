///|
test "four-byte marking, audio marker and absent metadata round-trip" {
  let missing = @loc.LocFastMeta::build()
  assert_eq(missing.timestamp_us(), None)
  assert_eq(missing.tl0_pic_idx(), None)
  let meta = @loc.LocFastMeta::build(marking=b"\xe1\x02\x03\xfe")
  let props = Buffer()
  @loc.encode_loc_properties(props, meta, extra=[@wire.lunacast_audio_track])
  let parsed = @loc.parse_loc_properties(props.to_bytes())
  assert_true(parsed.is_live_audio())
  assert_eq(parsed.tl0_pic_idx(), Some(b'\x03'))
  let copy = Buffer()
  @loc.encode_loc_properties(copy, parsed)
  assert_eq(copy.to_bytes(), props.to_bytes())
  let invalid = Ok(@loc.LocFastMeta::build(marking=b"12345")) catch {
    e => Err(e)
  }
  assert_true(invalid is Err(@loc.LocError(_)))
  let duplicate = Ok(@loc.parse_loc_properties(b"\x09\x01a\x00\x01b")) catch {
    e => Err(e)
  }
  assert_true(duplicate is Err(@loc.LocError("duplicate LOC property")))
}

///|
test "timestamp saturates when only the fractional microseconds overflow" {
  let max = 0xffff_ffff_ffff_ffffUL
  let scale = 999999UL
  let start = max / 1000000UL * scale
  assert_eq(
    @loc.LocFastMeta::build(timescale=scale, timestamp=start).timestamp_us(),
    Some(max - max % 1000000UL),
  )
  assert_eq(
    @loc.LocFastMeta::build(timescale=scale, timestamp=start + scale - 1UL).timestamp_us(),
    Some(max),
  )
}

///|
test "truncated private properties and malformed immutable KVPs fail closed" {
  for raw in [b"", b"\xff", b"\x0a", b"\x0a\x80"] {
    let decoded = Ok(@loc.decode_private_loc_payload(raw)) catch { e => Err(e) }
    assert_true(
      decoded is Err(@loc.LocError(reason)) && reason.contains("truncated"),
    )
  }
  for raw in [b"\x0b\x01\xff", b"\x0b\xff", b"\xff"] {
    assert_true(@loc.extract_immutable_properties(raw) is None)
    assert_eq(@loc.extract_secure_object_kid(raw), None)
  }
  let bad : Array[@wire.KeyValuePair] = [
    IntPair(2UL, 0UL),
    BytesPair(11UL, b""),
    IntPair(3UL, 1UL),
  ]
  for extra in bad {
    let encoded = Ok(
      @loc.encode_secure_object_immutable_props(1UL, extra_kvps=[extra]),
    ) catch {
      e => Err(e)
    }
    assert_true(encoded is Err(@loc.LocError(_)))
  }
}
