///|
fn hex(s : String) -> Bytes {
  let buf = Buffer()
  let mut hi = -1
  for ch in s {
    let c = ch.to_int()
    let v = if c >= 48 && c <= 57 {
      c - 48
    } else if c >= 65 && c <= 70 {
      c - 55
    } else if c >= 97 && c <= 102 {
      c - 87
    } else {
      -1
    }
    if v >= 0 {
      if hi < 0 {
        hi = v
      } else {
        buf.write_byte((hi * 16 + v).to_byte())
        hi = -1
      }
    }
  }
  buf.to_bytes()
}

///|
test "LOC-05 property bytes: frame marking and timestamp" {
  // VIDEO_FRAME_MARKING (0x09, 1 byte S|E|I = 0xE0), TIMESTAMP (0x10 = 1000 as 83 E8 in vi64).
  let props = hex("09 01 E0 07 83E8")
  let m = @loc.parse_loc_properties(props[:])
  assert_true(m.is_independent())
  assert_false(m.is_discardable())
  assert_eq(m.marking_len(), 1)
  assert_eq(m.layer_id(), None)
  assert_true(m.has_timestamp())
  assert_eq(m.timestamp, 1000UL)
  assert_false(m.has_timescale())
  let b = Buffer()
  @loc.encode_loc_properties(b, m)
  assert_eq(b.to_bytes(), props)
}

///|
test "LOC scalable marking, audio level, configs and unknown properties" {
  let b0 = @loc.frame_marking_byte0(
    independent=false,
    discardable=true,
    base_layer_sync=true,
    temporal_id=b'\x02',
  )
  let marking = Buffer()
  marking.write_byte(b0)
  marking.write_byte(b'\x01')
  marking.write_byte(b'\x07')
  let meta = @loc.LocFastMeta::build(
    timescale=90000UL,
    timestamp=123UL,
    marking=marking.to_bytes()[:],
    audio_level=b'\x85',
  )
  assert_true(meta.is_discardable())
  assert_true(meta.base_layer_sync())
  assert_eq(meta.temporal_id(), b'\x02')
  assert_eq(meta.layer_id(), Some(b'\x01'))
  assert_eq(meta.tl0_pic_idx(), Some(b'\x07'))
  assert_true(meta.voice_activity())
  assert_eq(meta.audio_level_dbov(), b'\x05')
  let b = Buffer()
  @loc.encode_loc_properties(
    b,
    meta,
    configs={
      video_config: b"\x01\x64"[:],
      audio_config: b""[:],
      codec_string: b"avc1.64001f"[:],
    },
    extra=[IntPair(0x3CUL, 4UL)],
  )
  let raw = b.to_bytes()
  assert_eq(@loc.parse_loc_properties(raw[:]), meta)
  let cfg = @loc.extract_loc_configs(raw[:])
  assert_eq(cfg.video_config, b"\x01\x64"[:])
  assert_eq(cfg.codec_string, b"avc1.64001f"[:])
  assert_eq(cfg.audio_config.length(), 0)
  // Unknown odd property 0x7B (non-minimal two-byte vi64 80 7B) is skipped.
  let m2 = @loc.parse_loc_properties(hex("807B 02 AAAA")[:]) catch {
    _ => fail("unknown property must be skipped")
  }
  assert_false(m2.has_audio_level())
}

///|
test "LOC rejects malformed and duplicate properties" {
  let bad = fn(h : String) -> Bool {
    try {
      ignore(@loc.parse_loc_properties(hex(h)[:]))
      false
    } catch {
      _ => true
    }
  }
  // Frame marking of 5 bytes.
  assert_true(bad("09 05 0102030405"))
  // Duplicate TIMESTAMP (delta 0).
  assert_true(bad("10 01 00 02"))
  // AUDIO_LEVEL above 8 bits (256 = 81 00 in vi64).
  assert_true(bad("0C 8100"))
  // Truncated value.
  assert_true(bad("09 03 01"))
  // Type overflow is rejected.
  // Five even deltas of 2^62-2 (9-byte vi64 FF 3FFFFFFFFFFFFFFE) exceed 2^64-1 on the fifth type.
  assert_true(
    bad(
      "FF3FFFFFFFFFFFFFFE 00 FF3FFFFFFFFFFFFFFE 00 FF3FFFFFFFFFFFFFFE 00 FF3FFFFFFFFFFFFFFE 00 FF3FFFFFFFFFFFFFFE 00",
    ),
  )
  assert_false(
    bad(
      "FF3FFFFFFFFFFFFFFE 00 FF3FFFFFFFFFFFFFFE 00 FF3FFFFFFFFFFFFFFE 00 FF3FFFFFFFFFFFFFFE 00",
    ),
  )
}

///|
test "extract_loc_configs borrows both blocks and resumes outer delta decoding" {
  // A sliced property block starts with TIMESCALE, then immutable AUDIO_CONFIG.
  // The outer VIDEO_CONFIG delta is relative to 0x0B, not the inner 0x0F.
  let data = hex("FF 08 01 03 04 0F 02 4142 02 01 56 04 03 617663 FF")
  let cfg = @loc.extract_loc_configs(data[1:data.length() - 1])
  assert_eq(cfg.audio_config, b"AB"[:])
  assert_eq(cfg.video_config, b"V"[:])
  assert_eq(cfg.codec_string, b"avc"[:])
  assert_true(physical_equal(cfg.audio_config.data(), data))
  assert_true(physical_equal(cfg.video_config.data(), data))
  assert_true(physical_equal(cfg.codec_string.data(), data))
}

///|
test "extract_loc_configs handles empty and final immutable blocks" {
  let empty = @loc.extract_loc_configs(hex("0B 00 04 01 41")[:])
  assert_eq(empty.audio_config, b"A"[:])
  let last = @loc.extract_loc_configs(hex("0B 03 11 01 43")[:])
  assert_eq(last.codec_string, b"C"[:])
  assert_true(last.video_config.is_empty())
  assert_true(last.audio_config.is_empty())
}

///|
fn config_error(h : String) -> String raise {
  ignore(@loc.extract_loc_configs(hex(h)[:])) catch {
    @loc.LocError(why) => return why
  }
  fail("accepted malformed LOC configuration: " + h)
}

///|
test "extract_loc_configs rejects duplicates including empty properties across blocks" {
  assert_eq(
    config_error("0D 02 0164 00 02 0164"),
    "duplicate LOC Video Config property",
  )
  assert_eq(
    config_error("0B 02 0D 00 02 01 56"),
    "duplicate LOC Video Config property",
  )
  assert_eq(
    config_error("0B 02 0F 00 04 01 41"),
    "duplicate LOC Audio Config property",
  )
  assert_eq(
    config_error("0B 02 11 00 06 01 43"),
    "duplicate LOC Codec String property",
  )
  assert_eq(config_error("0B 00 00 00"), "duplicate IMMUTABLE_PROPERTIES")
  assert_eq(config_error("0B 02 0B 00"), "nested IMMUTABLE_PROPERTIES")
}

///|
test "extract_loc_configs bounds truncated fields to their own property block" {
  // Outer bytes following the block cannot complete a short inner value.
  assert_eq(
    config_error("0B 03 0F 02 41 02 01 56"),
    "truncated length-prefixed field",
  )
  assert_eq(
    config_error("0B 03 0F 01 41 02 02 56"),
    "truncated length-prefixed field",
  )
  assert_eq(config_error("0B 01 80 04 01 41"), "truncated varint")
}

///|
test "LOC parser penetrates IMMUTABLE_PROPERTIES (0x0B) and rejects nested/duplicate 0x0B" {
  // Build inner immutable KVP block containing VIDEO_FRAME_MARKING (0x09, keyframe S=1 E=1 I=1)
  // + AUDIO_LEVEL (0x0C = 0x8A: voice=true, 10 -dBov) + VIDEO_CONFIG (0x0D = 0x0164).
  let inner_buf = Buffer(capacity=32)
  @wire.encode_kvps(inner_buf, [
    BytesPair(@loc.prop_video_frame_marking, b"\xE0"),
    IntPair(@loc.prop_audio_level, 0x8AUL),
    BytesPair(@loc.prop_video_config, b"\x01\x64"),
  ])
  let outer_buf = Buffer(capacity=64)
  @wire.encode_kvps(outer_buf, [
    IntPair(@loc.prop_timescale, 90_000UL),
    BytesPair(@loc.prop_immutable_properties, inner_buf.to_bytes()),
    IntPair(@loc.prop_timestamp, 180_000UL),
  ])
  let props = outer_buf.to_bytes()
  let meta = @loc.parse_loc_properties(props[:])
  assert_true(meta.is_independent())
  assert_true(meta.has_audio_level())
  assert_true(meta.voice_activity())
  assert_eq(meta.audio_level_dbov(), b'\x0A')
  assert_eq(meta.timestamp_us(), Some(2_000_000UL))
  let cfgs = @loc.extract_loc_configs(props[:])
  assert_eq(cfgs.video_config.to_owned(), b"\x01\x64")

  // Default timescale when TIMESCALE is omitted is 1_000_000 Hz (LOC-05 §2.3.1).
  let ts_only = @loc.LocFastMeta::build(timestamp=1_234_567UL)
  assert_eq(ts_only.timestamp_us(), Some(1_234_567UL))
  assert_eq(
    ts_only.timestamp_us(default_timescale=48_000UL),
    Some(25_720_145UL),
  )

  // Nested 0x0B inside 0x0B MUST fail.
  let nested_inner = Buffer(capacity=16)
  @wire.encode_kvps(nested_inner, [
    BytesPair(@loc.prop_immutable_properties, b""),
  ])
  let nested_outer = Buffer(capacity=32)
  @wire.encode_kvps(nested_outer, [
    BytesPair(@loc.prop_immutable_properties, nested_inner.to_bytes()),
  ])
  let nested_err = try {
    ignore(@loc.parse_loc_properties(nested_outer.to_bytes()[:]))
    false
  } catch {
    _ => true
  }
  assert_true(nested_err)

  // Duplicate LOC property split across outer and 0x0B MUST fail.
  let dup_outer = Buffer(capacity=64)
  @wire.encode_kvps(dup_outer, [
    BytesPair(@loc.prop_immutable_properties, inner_buf.to_bytes()),
    IntPair(@loc.prop_audio_level, 0x80UL),
  ])
  let dup_err = try {
    ignore(@loc.parse_loc_properties(dup_outer.to_bytes()[:]))
    false
  } catch {
    _ => true
  }
  assert_true(dup_err)

  // Large `timescale` / `timestamp` MUST NOT wrap unsigned multiplication in `timestamp_us()`.
  let big_meta = try! @loc.LocFastMeta::build(
    timescale=1_000_000_000_000_000UL,
    timestamp=500_000_000_000_000UL,
  )
  assert_eq(big_meta.timestamp_us(), Some(500_000UL))
  let huge_sec = try! @loc.LocFastMeta::build(
    timescale=1UL,
    timestamp=0xFFFF_FFFF_FFFF_FFFFUL,
  )
  assert_eq(huge_sec.timestamp_us(), Some(0xFFFF_FFFF_FFFF_FFFFUL))
}
