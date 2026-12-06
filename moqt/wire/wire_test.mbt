///|
/// Hex string (spaces ignored) to bytes.
fn hex(s : String) -> Bytes {
  let buf = Buffer()
  let mut hi = -1
  for ch in s {
    let c = ch.to_int()
    let v = if c >= 48 && c <= 57 {
      c - 48
    } else if c >= 97 && c <= 102 {
      c - 87
    } else if c >= 65 && c <= 70 {
      c - 55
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
/// Run `f`; return the WireError code, or 0xFFFF_FFFF when it succeeded.
fn[T] err_code(f : () -> T raise @wire.WireError) -> UInt64 {
  try {
    ignore(f())
    0xFFFF_FFFFUL
  } catch {
    WireError(c, _) => c
  }
}

///|
fn enc(msg : @wire.ControlMsg) -> Bytes raise @wire.WireError {
  @wire.encode_control_msg(msg)
}

///|
fn dec(b : Bytes) -> @wire.ControlMsg raise @wire.WireError {
  match @wire.decode_control_msg(b[:]) {
    Some((m, used)) => {
      assert_eq(used, b.length()) catch {
        _ => raise @wire.WireError(0UL, "length mismatch")
      }
      m
    }
    None => raise @wire.WireError(0UL, "incomplete")
  }
}

///|
fn track(ns : Array[Bytes], name : Bytes) -> @wire.FullTrackName {
  { track_ns: { parts: ns, }, name, }
}

///|
test "control messages match draft-23 byte layouts" {
  // SETUP (§9.1): type 0x2F00 = AF 00 in draft-23 §8.1 vi64; options are delta-coded KVPs.
  let setup = enc(Setup([IntPair(@wire.setup_opt_max_request_updates, 8UL)]))
  assert_eq(setup, hex("AF00 02 08 08"))
  assert_eq(dec(setup), Setup([IntPair(0x08UL, 8UL)]))

  // SUBSCRIBE (§9.6) with SUBSCRIBER_PRIORITY (uint8) and GROUP_ORDER (uint8) parameters.
  let sub : @wire.ControlMsg = Subscribe(
    request_id=0UL,
    track=track([b"a"], b"v"),
    params=[
      { ptype: @wire.param_group_order, value: U8(b'\x01'), },
      { ptype: @wire.param_subscriber_priority, value: U8(b'\x80'), },
    ],
  )
  let sub_bytes = enc(sub)
  // Parameters are sorted: 0x20 (delta 0x20) then 0x22 (delta 0x02).
  assert_eq(sub_bytes, hex("03 0B 00 01 01 61 01 76 02 20 80 02 01"))
  match dec(sub_bytes) {
    Subscribe(params~, ..) => {
      assert_eq(params[0].ptype, 0x20UL)
      assert_eq(params[1].ptype, 0x22UL)
    }
    _ => fail("expected SUBSCRIBE")
  }

  // SUBSCRIBE_OK (§9.7): Track Alias, Number of Parameters, Track Properties (no count).
  let sok = enc(
    SubscribeOk(track_alias=7UL, params=[], track_properties=[
      IntPair(0x0EUL, 128UL),
    ]),
  )
  assert_eq(sok, hex("04 05 07 00 0E 8080"))

  // SUBSCRIBE_NAMESPACE is 0x50 (single-byte vi64 50 in draft-23 §8.1).
  let sn = enc(
    SubscribeNamespace(request_id=2UL, prefix={ parts: [b"x"], }, params=[]),
  )
  assert_eq(sn, hex("50 05 02 01 01 78 00"))

  // REQUEST_ERROR (§9.4): code, retry interval, reason phrase, details.
  let re = enc(
    RequestError(
      error_code=@wire.req_err_going_away,
      retry_interval_ms=0UL,
      reason=b"",
      details=[],
    ),
  )
  assert_eq(re, hex("05 03 06 00 00"))

  // LOCATION_FILTER (§9.19.9) type 2 = absolute start {5, 0}.
  let fetch = enc(
    Fetch(request_id=4UL, track=track([b"a"], b"v"), params=[
      {
        ptype: @wire.param_location_filter,
        value: LocFilter({
          filter_type: 2UL,
          start_group: 5UL,
          start_object: 0UL,
          end_group_delta: 0UL,
          end_object: 0UL,
        }),
      },
    ]),
  )
  assert_eq(fetch, hex("16 0B 04 01 01 61 01 76 01 21 02 05 00"))

  // GOAWAY (§9.2).
  let ga = enc(Goaway(new_session_uri=b"u", timeout_ms=5UL))
  assert_eq(ga, hex("10 03 01 75 05"))
}

///|
test "control message validation errors carry draft-23 codes" {
  // Unknown message type (former MAX_REQUEST_ID 0x15 no longer exists in draft-23).
  assert_eq(
    err_code(fn() raise @wire.WireError { dec(hex("15 01 00")) }),
    @wire.err_unexpected_message,
  )
  // Unknown parameter 0x7E in SUBSCRIBE.
  assert_eq(
    err_code(fn() raise @wire.WireError {
      dec(hex("03 09 00 01 01 61 01 76 01 7E 00"))
    }),
    @wire.err_invalid_parameter,
  )
  // Parameter not allowed in this message: EXPIRES (0x08) in SUBSCRIBE.
  assert_eq(
    err_code(fn() raise @wire.WireError {
      dec(hex("03 09 00 01 01 61 01 76 01 08 00"))
    }),
    @wire.err_invalid_parameter,
  )
  // Duplicate parameter (delta 0 after SUBSCRIBER_PRIORITY).
  assert_eq(
    err_code(fn() raise @wire.WireError {
      dec(hex("03 0B 00 01 01 61 01 76 02 20 01 00 02"))
    }),
    @wire.err_invalid_parameter,
  )
  // GROUP_ORDER value 3 is invalid.
  assert_eq(
    err_code(fn() raise @wire.WireError {
      dec(hex("03 09 00 01 01 61 01 76 01 22 03"))
    }),
    @wire.err_invalid_parameter,
  )
  // Empty track name.
  assert_eq(
    err_code(fn() raise @wire.WireError { dec(hex("03 06 00 01 01 61 00 00")) }),
    @wire.err_protocol_violation,
  )
  // Empty namespace field.
  assert_eq(
    err_code(fn() raise @wire.WireError { dec(hex("03 06 00 01 00 01 76 00")) }),
    @wire.err_invalid_track_namespace,
  )
  // 33 namespace fields.
  assert_eq(
    err_code(fn() raise @wire.WireError { dec(hex("03 04 00 21 01 61")) }),
    @wire.err_invalid_track_namespace,
  )
  // Trailing byte after a complete body.
  assert_eq(
    err_code(fn() raise @wire.WireError { dec(hex("10 03 00 05 00")) }),
    @wire.err_malformed_message,
  )
  // Truncated body (Length larger than the fields).
  assert_eq(
    err_code(fn() raise @wire.WireError { dec(hex("10 01 05")) }),
    @wire.err_malformed_message,
  )
  // REDIRECT error without a REDIRECT detail.
  assert_eq(
    err_code(fn() raise @wire.WireError { dec(hex("05 03 34 00 00")) }),
    @wire.err_malformed_message,
  )
  // Reason phrase above 1024 bytes on encode.
  assert_eq(
    err_code(fn() raise @wire.WireError {
      enc(
        PublishDone(
          status_code=0UL,
          stream_count=0UL,
          reason=Bytes::make(1025, b'a'),
        ),
      )
    }),
    @wire.err_field_length_exceeded,
  )
  // Full 64-bit values up to 2^64-1 round-trip cleanly via 9-byte draft-23 §8.1 vi64,
  // and Table 4 canonical + non-minimal vectors decode to exact values.
  let max_ga = enc(
    Goaway(new_session_uri=b"", timeout_ms=0xFFFF_FFFF_FFFF_FFFFUL),
  )
  assert_eq(
    dec(max_ga),
    Goaway(new_session_uri=b"", timeout_ms=0xFFFF_FFFF_FFFF_FFFFUL),
  )
  assert_eq(@wire.decode_varint(hex("25")[:]), Some((37UL, 1)))
  assert_eq(@wire.decode_varint(hex("8025")[:]), Some((37UL, 2)))
  assert_eq(@wire.decode_varint(hex("BBBD")[:]), Some((15293UL, 2)))
  assert_eq(@wire.decode_varint(hex("ED7F3E7D")[:]), Some((226442877UL, 4)))
  assert_eq(
    @wire.decode_varint(hex("FAA1A0E403D8")[:]),
    Some((2893212287960UL, 6)),
  )
  assert_eq(
    @wire.decode_varint(hex("FC8998ABC66BC0")[:]),
    Some((151288809941952UL, 7)),
  )
  assert_eq(
    @wire.decode_varint(hex("FEFA318FA8E3CA11")[:]),
    Some((70423237261249041UL, 8)),
  )
  assert_eq(
    @wire.decode_varint(hex("FFFFFFFFFFFFFFFFFF")[:]),
    Some((0xFFFF_FFFF_FFFF_FFFFUL, 9)),
  )
  // Declared body above MAX_CONTROL_MESSAGE_SIZE (65536 = C1 00 00) fails before the body arrives.
  assert_eq(
    err_code(fn() raise @wire.WireError {
      @wire.decode_control_msg(hex("03 C1 00 00")[:])
    }),
    @wire.err_field_length_exceeded,
  )
}

///|
test "control reader handles one-byte splits and FIN inside a message" {
  let a = enc(Setup([BytesPair(0x07UL, b"x")]))
  let b = enc(Goaway(new_session_uri=b"", timeout_ms=1UL))
  let all = Buffer()
  all.write_bytesview(a[:])
  all.write_bytesview(b[:])
  let raw = all.to_bytes()
  let r = @wire.ControlReader::new()
  let got : Array[@wire.ControlMsg] = []
  for i = 0; i < raw.length(); i = i + 1 {
    r.feed(raw[i:i + 1], false, fn(m) { got.push(m) })
  }
  assert_eq(got, [
    Setup([BytesPair(0x07UL, b"x")]),
    Goaway(new_session_uri=b"", timeout_ms=1UL),
  ])
  assert_eq(r.buffered(), 0)
  let r2 = @wire.ControlReader::new()
  assert_eq(
    err_code(fn() raise @wire.WireError { r2.feed(a[0:2], true, fn(_m) { () }) }),
    @wire.err_malformed_message,
  )
}

///|
test "OBJECT_DATAGRAM uses ZERO_OBJECT_ID and DEFAULT_PRIORITY per §11.2.1" {
  // Object ID 0 => ZERO_OBJECT_ID (0x04) set, field omitted; default priority => 0x08.
  let b0 = Buffer()
  @wire.encode_object_datagram(b0, {
    track_alias: 1UL,
    group_id: 2UL,
    object_id: 0UL,
    priority: None,
    end_of_group: false,
    status: None,
    properties: b""[:],
    payload: b"hi"[:],
  })
  assert_eq(b0.to_bytes(), hex("0C 01 02 6869"))
  // Object ID 5 => field present, explicit priority.
  let b1 = Buffer()
  @wire.encode_object_datagram(b1, {
    track_alias: 1UL,
    group_id: 2UL,
    object_id: 5UL,
    priority: Some(b'\x80'),
    end_of_group: true,
    status: None,
    properties: b""[:],
    payload: b"hi"[:],
  })
  assert_eq(b1.to_bytes(), hex("02 01 02 05 80 6869"))
  match @wire.parse_object_datagram(hex("0C 01 02 6869")[:]) {
    Some(o) => {
      assert_eq(o.object_id, 0UL)
      assert_eq(o.default_priority, true)
      assert_eq(o.data, b"hi"[:])
    }
    None => fail("expected object")
  }
  match @wire.parse_object_datagram(hex("02 01 02 05 80 6869")[:]) {
    Some(o) => {
      assert_eq(o.object_id, 5UL)
      assert_eq(o.priority, b'\x80')
    }
    None => fail("expected object")
  }
  // Status datagram: STATUS bit, End of Track.
  match @wire.parse_object_datagram(hex("2C 01 02 04")[:]) {
    Some(o) => assert_eq(o.status, @wire.obj_status_end_of_track)
    None => fail("expected status object")
  }
  // Padding datagram 0x132B3E29 (5-byte vi64 F0 132B3E29) is discarded.
  assert_eq(@wire.parse_object_datagram(hex("F0 132B3E29 0000")[:]), None)
  let pe = fn(h : String) {
    err_code(fn() raise @wire.WireError {
      @wire.parse_object_datagram(hex(h)[:])
    })
  }
  assert_eq(pe("10 01 02 05 80"), @wire.err_invalid_stream_header)
  assert_eq(pe("40 01 02 05 80"), @wire.err_invalid_stream_header)
  assert_eq(pe("22 01 02 05 80 03"), @wire.err_invalid_stream_header)
  assert_eq(pe("0D 01 02 00"), @wire.err_malformed_object)
  assert_eq(pe("2C 01 02 07"), @wire.err_invalid_object_status)
  assert_eq(pe("2D 01 02 02 08 01 03"), @wire.err_invalid_object_status)
  assert_eq(pe("00 01"), @wire.err_malformed_object)
}

///|
test "unidirectional stream types per §6.4.1" {
  match @wire.parse_uni_stream_header(hex("18 07 01 80")[:]) {
    Some((Subgroup(h), used)) => {
      assert_eq(used, 4)
      assert_eq(h.track_alias, 7UL)
      assert_eq(h.group_id, 1UL)
      assert_eq(h.end_of_group, true)
      assert_eq(h.priority, b'\x80')
      assert_eq(h.subgroup_id_mode, Zero)
    }
    _ => fail("expected subgroup header")
  }
  // FIRST_OBJECT (0x40) is a defined bit in draft-23 (0x74 fits in 1-byte vi64).
  match @wire.parse_uni_stream_header(hex("74 07 01 09")[:]) {
    Some((Subgroup(h), _)) => {
      assert_eq(h.first_object, true)
      assert_eq(h.default_priority, true)
      assert_eq(h.subgroup_id_mode, Explicit)
      assert_eq(h.subgroup_id, 9UL)
    }
    _ => fail("expected subgroup header with FIRST_OBJECT")
  }
  assert_eq(
    @wire.parse_uni_stream_header(hex("05 0C")[:]),
    Some((FetchStream(12UL), 2)),
  )
  assert_eq(
    @wire.parse_uni_stream_header(hex("AF00 02")[:]),
    Some((ControlStream, 0)),
  )
  assert_eq(
    @wire.parse_uni_stream_header(hex("F0 132B3E28")[:]),
    Some((PaddingStream, 5)),
  )
  assert_eq(@wire.parse_uni_stream_header(hex("AF")[:]), None)
  let he = fn(h : String) {
    err_code(fn() raise @wire.WireError {
      @wire.parse_uni_stream_header(hex(h)[:])
    })
  }
  assert_eq(he("16 07 01"), @wire.err_invalid_stream_header)
  assert_eq(he("20 07 01"), @wire.err_invalid_stream_header)
  assert_eq(he("8080 07 01"), @wire.err_invalid_stream_header)
}

///|
fn subgroup_hdr(track_alias : UInt64, props : Bool) -> @wire.SubgroupHeader {
  {
    has_properties: props,
    subgroup_id_mode: Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x80',
  }
}

///|
/// Collect (object_id, properties, payload, status) by joining chunks.
fn collect(
  chunks : Array[@wire.ObjectChunk],
) -> Array[(UInt64, Bytes, Bytes, UInt64)] {
  let out : Array[(UInt64, Bytes, Bytes, UInt64)] = []
  let mut props = b""
  let cur = Buffer()
  for c in chunks {
    if c.is_first() {
      props = c.properties.to_owned()
      cur.reset()
    }
    cur.write_bytesview(c.data)
    if c.is_last() {
      out.push((c.object_id, props, cur.to_bytes(), c.status))
    }
  }
  out
}

///|
test "subgroup objects decode identically for any chunking" {
  let hdr = subgroup_hdr(7UL, true)
  let w = @wire.SubgroupWriter::new(hdr)
  let body = Buffer()
  w.write_object(body, 0UL, hex("0C 05")[:], b"ab"[:])
  w.write_object(body, 1UL, b""[:], b"c"[:])
  w.write_object(
    body,
    5UL,
    b""[:],
    b""[:],
    status=@wire.obj_status_end_of_group,
  )
  // §11.3.1: delta 0, props len 2, payload len 2; delta 0, props 0, len 1; delta 3, len 0, status 3.
  assert_eq(body.to_bytes(), hex("00 02 0C05 02 6162 00 00 01 63 03 00 00 03"))
  let raw = body.to_bytes()
  let expect = [
    (0UL, hex("0C 05"), b"ab", 0UL),
    (1UL, b"", b"c", 0UL),
    (5UL, b"", b"", 3UL),
  ]
  for step = 1; step <= raw.length(); step = step + 1 {
    let r = @wire.SubgroupReader::new(hdr)
    let chunks : Array[@wire.ObjectChunk] = []
    let mut off = 0
    while off < raw.length() {
      let end = if off + step < raw.length() {
        off + step
      } else {
        raw.length()
      }
      r.feed(raw[off:end], false, fn(c) { chunks.push(c) })
      off = end
    }
    // FIN arrives in a separate empty chunk.
    r.feed(b""[:], true, fn(c) { chunks.push(c) })
    assert_eq(collect(chunks), expect)
    assert_eq(r.last_object_id(), Some(5UL))
  }
}

///|
test "subgroup reader memory stays bounded regardless of declared payload size" {
  let hdr = subgroup_hdr(1UL, false)
  let r = @wire.SubgroupReader::new(hdr)
  // Object header declaring a 16 MiB payload (4-byte vi64 E1 00 00 00) followed by 3 payload bytes.
  let mut delivered = 0
  r.feed(hex("00 E1000000 414243")[:], false, fn(c) {
    delivered += c.data.length()
  })
  assert_eq(delivered, 3)
  assert_eq(r.buffered(), 0)
  // A straddling header buffers only header bytes.
  let r2 = @wire.SubgroupReader::new(subgroup_hdr(1UL, true))
  r2.feed(hex("00 8800")[:], false, fn(_c) { () })
  assert_eq(
    r2.buffered() <=
    @wire.object_header_limit(@wire.default_max_object_properties),
    true,
  )
  // Declared properties above the local limit (4097 = 90 01 > 4096) fail immediately.
  let r3 = @wire.SubgroupReader::new(subgroup_hdr(1UL, true))
  assert_eq(
    err_code(fn() raise @wire.WireError {
      r3.feed(hex("00 9001")[:], false, fn(_c) { () })
    }),
    @wire.err_field_length_exceeded,
  )
}

///|
test "subgroup reader errors: truncation, object status, Object ID overflow" {
  let hdr = subgroup_hdr(1UL, false)
  let r = @wire.SubgroupReader::new(hdr)
  assert_eq(
    err_code(fn() raise @wire.WireError {
      r.feed(hex("00 05 6162")[:], true, fn(_c) { () })
    }),
    @wire.err_truncated_object,
  )
  let r2 = @wire.SubgroupReader::new(hdr)
  assert_eq(
    err_code(fn() raise @wire.WireError {
      r2.feed(hex("00 00 07")[:], false, fn(_c) { () })
    }),
    @wire.err_invalid_object_status,
  )
  // IDs: 2^62-1, 2^63-1, 2^63+2^62-1, 2^64-1, then overflow (9-byte vi64 FF 3FFFFFFFFFFFFFFF).
  let r3 = @wire.SubgroupReader::new(hdr)
  let m = "FF3FFFFFFFFFFFFFFF 01 61"
  let ids : Array[UInt64] = []
  r3.feed(hex(m + m + m + m)[:], false, fn(c) { ids.push(c.object_id) })
  assert_eq(ids, [
    0x3FFF_FFFF_FFFF_FFFFUL, 0x7FFF_FFFF_FFFF_FFFFUL, 0xBFFF_FFFF_FFFF_FFFFUL, 0xFFFF_FFFF_FFFF_FFFFUL,
  ])
  assert_eq(
    err_code(fn() raise @wire.WireError {
      r3.feed(hex("00 01 61")[:], false, fn(_c) { () })
    }),
    @wire.err_delta_encoding_overflow,
  )
  // SUBGROUP_ID_MODE 0b01: Subgroup ID is the first Object ID.
  let r4 = @wire.SubgroupReader::new({ ..hdr, subgroup_id_mode: FirstObjectId, })
  let sgs : Array[UInt64] = []
  r4.feed(hex("09 01 61 00 01 62")[:], false, fn(c) { sgs.push(c.subgroup_id) })
  assert_eq(sgs, [9UL, 9UL])
}

///|
test "fetch stream Serialization Flags follow §11.4.1" {
  let w = @wire.FetchWriter::new()
  let b = Buffer()
  w.write_object(b, 3UL, Some(0UL), 7UL, b'\x40', b""[:], b"x"[:])
  w.write_object(b, 3UL, Some(0UL), 8UL, b'\x40', b""[:], b"y"[:])
  w.write_object(b, 5UL, Some(1UL), 0UL, b'\x40', b""[:], b"z"[:])
  w.write_object(b, 5UL, Some(1UL), 4UL, b'\x40', b""[:], b"w"[:])
  w.write_end(b, false)
  // first: 0x1C = GROUP|OBJECT|PRIORITY; next: same group, id+1 => flags 0;
  // new group: GROUP|OBJECT|subgroup+1 (0x0E), group delta 5-3-1=1, absolute object 0;
  // same group, id 4 = prior(0) + delta(2) + 2 => flags 0x05 (prior subgroup | object delta);
  // End of Group = 0x80.
  assert_eq(
    b.to_bytes(),
    hex("1C 03 07 40 01 78  00 01 79  0E 01 00 01 7A  05 02 01 77  8080"),
  )
  let r = @wire.FetchReader::new(9UL)
  let seen : Array[(UInt64, UInt64, UInt64, UInt64)] = []
  let raw = b.to_bytes()
  for i = 0; i < raw.length(); i = i + 1 {
    r.feed(raw[i:i + 1], i == raw.length() - 1, fn(c) {
      if c.is_last() {
        seen.push((c.group_id, c.subgroup_id, c.object_id, c.status))
      }
    })
  }
  assert_eq(seen, [
    (3UL, 0UL, 7UL, 0UL),
    (3UL, 0UL, 8UL, 0UL),
    (5UL, 1UL, 0UL, 0UL),
    (5UL, 1UL, 4UL, 0UL),
    (5UL, 0UL, 4UL, @wire.fetch_end_of_group),
  ])
  // First object must carry Group and Object ID.
  let r2 = @wire.FetchReader::new(1UL)
  assert_eq(
    err_code(fn() raise @wire.WireError {
      r2.feed(hex("10 40 01 78")[:], false, fn(_c) { () })
    }),
    @wire.err_malformed_object,
  )
  // Unknown indicator >= 128.
  let r3 = @wire.FetchReader::new(1UL)
  assert_eq(
    err_code(fn() raise @wire.WireError {
      r3.feed(hex("8082")[:], false, fn(_c) { () })
    }),
    @wire.err_malformed_object,
  )
  // Descending group order: Group ID = prior - (delta + 1).
  let wd = @wire.FetchWriter::new(descending=true)
  let bd = Buffer()
  wd.write_object(bd, 9UL, Some(0UL), 0UL, b'\x01', b""[:], b"a"[:])
  wd.write_object(bd, 6UL, Some(0UL), 0UL, b'\x01', b""[:], b"b"[:])
  let rd = @wire.FetchReader::new(1UL, descending=true)
  let groups : Array[UInt64] = []
  rd.feed(bd.to_bytes()[:], true, fn(c) { groups.push(c.group_id) })
  assert_eq(groups, [9UL, 6UL])
  // End of Non-Existent Range as first entry: absolute IDs.
  let rr = @wire.FetchReader::new(1UL)
  let marks : Array[(UInt64, UInt64, UInt64)] = []
  rr.feed(hex("808C 02 05")[:], true, fn(c) {
    marks.push((c.group_id, c.object_id, c.status))
  })
  assert_eq(marks, [(2UL, 5UL, @wire.fetch_end_of_nonexistent_range)])
}

///|
/// Deterministic xorshift PRNG for fuzzing.
fn next_rand(s : Ref[UInt64]) -> UInt64 {
  let mut x = s.val
  x = x ^ (x << 13)
  x = x ^ (x >> 7)
  x = x ^ (x << 17)
  s.val = x
  x
}

///|
let known_codes : Array[UInt64] = [
  @wire.err_internal_error, @wire.err_protocol_violation, @wire.err_malformed_key_value,
  @wire.err_invalid_stream_header, @wire.err_malformed_object, @wire.err_invalid_object_status,
  @wire.err_truncated_object, @wire.err_malformed_message, @wire.err_invalid_track_namespace,
  @wire.err_unexpected_message, @wire.err_invalid_parameter, @wire.err_delta_encoding_overflow,
  @wire.err_field_length_exceeded,
]

///|
test "fuzz: mutated valid inputs never panic and fail with defined codes" {
  let seeds : Array[Bytes] = [
    hex("03 0B 00 01 01 61 01 76 02 20 80 02 01"),
    hex("04 05 07 00 0E 8080"),
    hex("16 0B 04 01 01 61 01 76 01 21 02 05 00"),
    hex("AF00 02 08 08"),
    hex("05 03 06 00 00"),
    hex("1D 08 00 01 01 61 01 76 07 00"),
  ]
  let data_seeds : Array[Bytes] = [
    hex("18 07 01 80 00 02 6162 00 01 63 03 00 03"),
    hex("19 07 01 80 00 02 0C05 02 6162 00 00 01 63"),
    hex("05 09 1C 03 07 40 01 78 00 01 79 0E 01 00 01 7A 8080"),
    hex("0C 01 02 6869"),
    hex("02 01 02 05 80 6869"),
  ]
  let s = Ref(0x9E37_79B9_7F4A_7C15UL)
  let mut ok = 0
  let mut failed = 0
  for i = 0; i < 100_000; i = i + 1 {
    let control = (i & 1) == 0
    let seed = if control {
      seeds[(next_rand(s) % seeds.length().to_uint64()).to_int()]
    } else {
      data_seeds[(next_rand(s) % data_seeds.length().to_uint64()).to_int()]
    }
    let b = FixedArray::make(seed.length(), b'\x00')
    for j = 0; j < seed.length(); j = j + 1 {
      b[j] = seed[j]
    }
    let flips = (next_rand(s) % 4UL).to_int() + 1
    for _k = 0; _k < flips; _k = _k + 1 {
      let pos = (next_rand(s) % b.length().to_uint64()).to_int()
      b[pos] = (next_rand(s) & 0xFFUL).to_byte()
    }
    let cut = (next_rand(s) % (b.length() + 1).to_uint64()).to_int()
    let input = Bytes::from_array(b[0:cut])
    let code = if control {
      err_code(fn() raise @wire.WireError {
        let r = @wire.ControlReader::new()
        let split = (next_rand(s) % (input.length() + 1).to_uint64()).to_int()
        r.feed(input[0:split], false, fn(_m) { () })
        r.feed(input[split:], true, fn(_m) { () })
      })
    } else {
      err_code(fn() raise @wire.WireError {
        ignore(@wire.parse_object_datagram(input[:]))
        match @wire.parse_uni_stream_header(input[:]) {
          Some((Subgroup(h), used)) => {
            let r = @wire.SubgroupReader::new(h)
            let split = used +
              (next_rand(s) % (input.length() - used + 1).to_uint64()).to_int()
            r.feed(input[used:split], false, fn(_c) { () })
            r.feed(input[split:], true, fn(_c) { () })
          }
          Some((FetchStream(rid), used)) => {
            let r = @wire.FetchReader::new(rid)
            r.feed(input[used:], true, fn(_c) { () })
          }
          _ => ()
        }
      })
    }
    if code == 0xFFFF_FFFFUL {
      ok += 1
    } else {
      failed += 1
      assert_true(known_codes.contains(code))
    }
  }
  // Both outcomes must be exercised for the fuzz run to mean anything.
  assert_true(ok > 1_000)
  assert_true(failed > 1_000)
}

///|
test "regression: payload datagram preserves end_of_group and readers reject trailing objects after EndOfGroup/EndOfTrack" {
  // 1. Payload-carrying OBJECT_DATAGRAM with END_OF_GROUP (0x02) preserves `end_of_group == true`.
  let dg_buf = Buffer()
  @wire.encode_object_datagram(dg_buf, {
    track_alias: 3UL,
    group_id: 9UL,
    object_id: 4UL,
    priority: Some(b'\x40'),
    end_of_group: true,
    status: None,
    properties: b""[:],
    payload: b"last-frame"[:],
  })
  let parsed_dg = @wire.parse_object_datagram(dg_buf.to_bytes()[:]).unwrap()
  assert_true(parsed_dg.end_of_group)
  assert_eq(parsed_dg.data, b"last-frame"[:])

  // 2. SubgroupReader rejects trailing objects after an EndOfGroup status marker.
  let sh : @wire.SubgroupHeader = {
    has_properties: false,
    subgroup_id_mode: Zero,
    end_of_group: false,
    default_priority: false,
    first_object: true,
    track_alias: 1UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x80',
  }
  let sb = Buffer()
  let sw = @wire.SubgroupWriter::new(sh)
  sw.write_object(sb, 0UL, b""[:], b""[:], status=@wire.obj_status_end_of_group)
  sw.write_object(sb, 1UL, b""[:], b"illegal-after-eog"[:])
  let sr = @wire.SubgroupReader::new(sh)
  assert_eq(
    err_code(() => sr.feed(sb.to_bytes()[:], true, _ => ())),
    @wire.err_malformed_object,
  )

  // 3. FetchReader rejects trailing entries after EndOfTrack (0x81).
  let fb = Buffer()
  let fw = @wire.FetchWriter::new()
  fw.write_object(fb, 1UL, Some(0UL), 0UL, b'\x80', b""[:], b"last"[:])
  fw.write_end(fb, true)
  @wire.write_varint(fb, @wire.fetch_end_of_group)
  let fr = @wire.FetchReader::new(0UL, descending=false)
  assert_eq(
    err_code(() => fr.feed(fb.to_bytes()[:], true, _ => ())),
    @wire.err_malformed_object,
  )
}

///|
test "regression: ControlReader::new enforces protocol 65535 floor while with_local_budget enforces tight local caps" {
  let big_name = Bytes::make(200, b'a')
  let msg = try! @wire.encode_control_msg(
    Subscribe(
      request_id=0UL,
      track={ track_ns: { parts: [b"ns"], }, name: big_name, },
      params=[],
    ),
  )
  // `ControlReader::new` lifts sub-65535 inputs up to `min_max_control_message_bytes` (65535).
  let proto_r = @wire.ControlReader::new(max_control_message_size=64)
  let mut decoded = 0
  proto_r.feed(msg[:], false, _ => decoded += 1)
  assert_eq(decoded, 1)

  // `ControlReader::with_local_budget` enforces explicit sub-65535 local parsing budgets.
  let tight_r = @wire.ControlReader::with_local_budget(32)
  assert_eq(
    err_code(() => tight_r.feed(msg[:], false, _ => ())),
    @wire.err_field_length_exceeded,
  )
}

///|
test "regression Batch 2A: malformed Object Properties KVPs, consecutive EndOfGroup, PAUSED>1, and LocFilter overflow" {
  assert_eq(@wire.auth_token_cache_entry_size(-7), 16UL)

  // 1. SubgroupReader & Datagram MUST reject malformed Object Properties KVPs immediately.
  let hdr : @wire.SubgroupHeader = {
    has_properties: true,
    subgroup_id_mode: Zero,
    end_of_group: false,
    default_priority: false,
    first_object: true,
    track_alias: 1UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x80',
  }
  let sr = @wire.SubgroupReader::new(hdr)
  let bad_obj = Buffer()
  @wire.write_varint(bad_obj, 0UL) // delta=0
  // Odd KVP type 1 claiming 50 bytes, but properties slice is only 2 bytes -> truncated KVP!
  @wire.write_varint(bad_obj, 2UL) // props_len=2
  bad_obj.write_byte(b'\x01')
  bad_obj.write_byte(b'\x32')
  @wire.write_varint(bad_obj, 1UL) // payload_len=1
  bad_obj.write_byte(b'x')
  assert_eq(
    err_code(() => sr.feed(bad_obj.to_bytes()[:], true, _ => ())),
    @wire.err_malformed_object,
  )

  // 2. FetchReader MUST reject back-to-back `fetch_end_of_group (0x80)` without intervening object.
  let fb = Buffer()
  let fw = @wire.FetchWriter::new()
  try! fw.write_object(fb, 1UL, Some(0UL), 0UL, b'\x80', b""[:], b"ok"[:])
  try! fw.write_end(fb, false)
  @wire.write_varint(fb, @wire.fetch_end_of_group)
  let fr = @wire.FetchReader::new(0UL)
  assert_eq(
    err_code(() => fr.feed(fb.to_bytes()[:], true, _ => ())),
    @wire.err_malformed_object,
  )

  // 3. `PAUSED > 1`, `NAMESPACE` params, and `LOCATION_FILTER` EndGroup overflow MUST fail.
  assert_eq(
    err_code(() => {
      ignore(
        @wire.encode_control_msg(
          Subscribe(
            request_id=0UL,
            track={ track_ns: { parts: [b"ns"], }, name: b"t", },
            params=[{ ptype: @wire.param_paused, value: U8(b'\x02'), }],
          ),
        ),
      )
    }),
    @wire.err_invalid_parameter,
  )
  assert_eq(
    err_code(() => {
      ignore(
        @wire.encode_control_msg(
          Namespace(suffix={ parts: [b"sub"], }, params=[
            { ptype: @wire.param_subscriber_priority, value: U8(b'\x10'), },
          ]),
        ),
      )
    }),
    @wire.err_invalid_parameter,
  )
  assert_eq(
    err_code(() => {
      ignore(
        @wire.encode_control_msg(
          Fetch(
            request_id=0UL,
            track={ track_ns: { parts: [b"ns"], }, name: b"t", },
            params=[
              {
                ptype: @wire.param_location_filter,
                value: LocFilter({
                  filter_type: @wire.loc_filter_absolute_range,
                  start_group: 10UL,
                  start_object: 0UL,
                  end_group_delta: 0xFFFF_FFFF_FFFF_FFFFUL,
                  end_object: 0UL,
                }),
              },
            ],
          ),
        ),
      )
    }),
    @wire.err_delta_encoding_overflow,
  )
}
