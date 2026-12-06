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
test "extract_loc_configs rejects duplicate config attributes (0x0D / 0x0F / 0x11)" {
  // Duplicate VIDEO_CONFIG (0x0D followed by delta 0 -> second 0x0D) MUST raise WireError.
  let dup_vcfg = hex("0D 02 0164 00 02 0164")
  let failed = try {
    ignore(@loc.extract_loc_configs(dup_vcfg[:]))
    false
  } catch {
    _ => true
  }
  assert_true(failed)
}
