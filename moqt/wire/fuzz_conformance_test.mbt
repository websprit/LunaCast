///|
/// Deterministic generative fuzz & wire conformance suite for `moqt/wire` (`draft-23`).
/// Runs identically on Native and Wasm-GC targets using a fixed-seed SplitMix64 PRNG.

///|
fn wire_prng_next(state : Ref[UInt64]) -> UInt64 {
  state.val = state.val + 0x9E37_79B9_7F4A_7C15UL
  let mut z = state.val
  z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9UL
  z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EBUL
  z ^ (z >> 31)
}

///|
fn wire_rand_bytes(state : Ref[UInt64], len : Int32) -> Bytes {
  let out : FixedArray[Byte] = FixedArray::make(len, b'\x00')
  for i = 0; i < len; i = i + 1 {
    out[i] = (wire_prng_next(state) & 0xFFUL).to_byte()
  }
  Bytes::from_array(out)
}

///|
fn mutate_bytes(state : Ref[UInt64], src : Bytes, flips : Int32) -> Bytes {
  if src.is_empty() {
    return src
  }
  let out : FixedArray[Byte] = FixedArray::make(src.length(), b'\x00')
  for i = 0; i < src.length(); i = i + 1 {
    out[i] = src[i]
  }
  for _f = 0; _f < flips; _f = _f + 1 {
    let idx = (wire_prng_next(state) % src.length().to_uint64()).to_int()
    let bit = (1U << (wire_prng_next(state) % 8UL).to_int()).to_byte()
    out[idx] = out[idx] ^ bit
  }
  Bytes::from_array(out)
}

///|
test "fuzz_wire_control_messages" {
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"alpha", b"alice"], },
    name: b"video-720p",
  }
  let corpus : Array[@wire.ControlMsg] = [
    @wire.ControlMsg::Setup([
      @wire.KeyValuePair::IntPair(
        @wire.setup_opt_max_auth_token_cache_size, 4096UL,
      ),
      @wire.KeyValuePair::BytesPair(
        @wire.setup_opt_moqt_implementation, b"lunacast-fuzz",
      ),
    ]),
    @wire.ControlMsg::Goaway(
      new_session_uri=b"https://edge2.example.com/moq",
      timeout_ms=15_000UL,
    ),
    @wire.ControlMsg::Subscribe(request_id=0UL, track=tr, params=[
      { ptype: @wire.param_subscriber_priority, value: @wire.U8(b'\x80'), },
      {
        ptype: @wire.param_group_order,
        value: @wire.U8(@wire.group_order_ascending),
      },
      { ptype: @wire.param_new_group_request, value: @wire.VarInt(0UL), },
    ]),
    @wire.ControlMsg::SubscribeOk(
      track_alias=7UL,
      params=[
        {
          ptype: @wire.param_largest_object,
          value: @wire.Loc({ group: 42UL, object: 5UL, }),
        },
      ],
      track_properties=[
        @wire.KeyValuePair::IntPair(@wire.prop_max_cache_duration, 10_000UL),
      ],
    ),
    @wire.ControlMsg::Publish(
      request_id=2UL,
      track=tr,
      track_alias=11UL,
      params=[],
      track_properties=[],
    ),
    @wire.ControlMsg::PublishDone(
      status_code=@wire.pub_done_track_ended,
      stream_count=9UL,
      reason=b"done",
    ),
    @wire.ControlMsg::Fetch(request_id=4UL, track=tr, params=[
      {
        ptype: @wire.param_location_filter,
        value: @wire.LocFilter({
          filter_type: @wire.loc_filter_absolute_range,
          start_group: 1UL,
          start_object: 0UL,
          end_group_delta: 4UL,
          end_object: 0UL,
        }),
      },
    ]),
    @wire.ControlMsg::TrackStatus(request_id=6UL, track=tr, params=[]),
    @wire.ControlMsg::PublishNamespace(request_id=8UL, prefix=tr.track_ns, params=[]),
    @wire.ControlMsg::SubscribeNamespace(
      request_id=10UL,
      prefix={ parts: [b"room", b"alpha"], },
      params=[],
    ),
    @wire.ControlMsg::RequestUpdate(request_id=12UL, params=[
      { ptype: @wire.param_paused, value: @wire.U8(b'\x01'), },
    ]),
    @wire.ControlMsg::RequestOk(params=[], track_properties=[]),
    @wire.ControlMsg::RequestError(
      error_code=@wire.req_err_unauthorized,
      retry_interval_ms=0UL,
      reason=b"denied",
      details=[],
    ),
  ]

  // Roundtrip + full byte-by-byte truncation prefix check on every corpus message.
  let encoded_corpus : Array[Bytes] = []
  for msg in corpus {
    let wire = try! @wire.encode_control_msg(msg)
    encoded_corpus.push(wire)
    let (decoded, consumed) = (try! @wire.decode_control_msg(wire[:])).unwrap()
    assert_eq(consumed, wire.length())
    assert_eq(decoded, msg)
    for cut = 0; cut < wire.length(); cut = cut + 1 {
      let res = Some(@wire.decode_control_msg(wire[:cut])) catch { _ => None }
      assert_true(res is None || res is Some(None))
    }
  }

  // 1,200 deterministic single/multi-bit mutations + pure random inputs MUST never panic.
  let rng = Ref(0x55AA_1234_9876_FEDCUL)
  for iter = 0; iter < 1_200; iter = iter + 1 {
    let sample = if iter % 3 == 0 {
      let len = (wire_prng_next(rng) % 96UL).to_int()
      wire_rand_bytes(rng, len)
    } else {
      let base = encoded_corpus[iter % encoded_corpus.length()]
      let flips = 1 + (wire_prng_next(rng) % 4UL).to_int()
      mutate_bytes(rng, base, flips)
    }
    ignore(Some(@wire.decode_control_msg(sample[:])) catch { _ => None })
  }
}

///|
test "fuzz_wire_subgroup_fetch_datagram_kvp_and_varint" {
  // 1. VarInt canonical boundaries + out-of-range check.
  let varint_edges : Array[UInt64] = [
    0UL, 1UL, 63UL, 64UL, 16_383UL, 16_384UL, 1_073_741_823UL, 1_073_741_824UL, @wire.max_varint,
  ]
  for v in varint_edges {
    let b = Buffer(capacity=8)
    @wire.write_varint(b, v)
    let raw = b.to_bytes()
    assert_eq(raw.length(), @wire.varint_size(v))
    let (dv, used) = @wire.decode_varint(raw[:]).unwrap()
    assert_eq(dv, v)
    assert_eq(used, raw.length())
  }
  // Non-minimal 2-byte MOQT prefix-varint encoding of 0 (`0x80 0x00`) decodes cleanly.
  let (non_min, nused) = @wire.decode_varint(b"\x80\x00"[:]).unwrap()
  assert_eq(non_min, 0UL)
  assert_eq(nused, 2)
  // Truncated 9-byte prefix-varint (`0xFF ...`) MUST return None rather than panic.
  assert_eq(@wire.decode_varint(b"\xFF\x01\x02"[:]), None)

  // 2. Oversized namespace (> 32 fields or > 4096 bytes) and reserved dot namespace checks.
  let too_many_parts : Array[Bytes] = Array::make(33, b"x")
  let bad_ns_msg = @wire.ControlMsg::PublishNamespace(
    request_id=0UL,
    prefix={ parts: too_many_parts, },
    params=[],
  )
  assert_true(
    (Some(@wire.encode_control_msg(bad_ns_msg)) catch { _ => None }) is None,
  )
  let huge_part = Bytes::make(4097, b'a')
  let huge_ns_msg = @wire.ControlMsg::PublishNamespace(
    request_id=0UL,
    prefix={ parts: [huge_part], },
    params=[],
  )
  assert_true(
    (Some(@wire.encode_control_msg(huge_ns_msg)) catch { _ => None }) is None,
  )
  assert_true(@wire.is_reserved_dot_namespace({ parts: [b"."], }))

  // 3. Subgroup header + Fetch header + Datagram roundtrip and 1,200 deterministic mutations.
  let sg_hdr : @wire.SubgroupHeader = {
    has_properties: true,
    subgroup_id_mode: @wire.Explicit,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 19UL,
    group_id: 100UL,
    subgroup_id: 3UL,
    priority: b'\x40',
  }
  let sg_buf = Buffer(capacity=32)
  @wire.encode_subgroup_header(sg_buf, sg_hdr)
  let sg_wire = sg_buf.to_bytes()
  let (parsed_uni, sg_len) = (try! @wire.parse_uni_stream_header(sg_wire[:])).unwrap()
  assert_eq(sg_len, sg_wire.length())
  assert_eq(parsed_uni, @wire.UniStreamHeader::Subgroup(sg_hdr))

  let fetch_buf = Buffer(capacity=16)
  @wire.encode_fetch_header(fetch_buf, 77UL)
  let fetch_wire = fetch_buf.to_bytes()
  let (parsed_f, flen) = (try! @wire.parse_uni_stream_header(fetch_wire[:])).unwrap()
  assert_eq(flen, fetch_wire.length())
  assert_eq(parsed_f, @wire.UniStreamHeader::FetchStream(77UL))

  let dg_buf = Buffer(capacity=64)
  try! @wire.encode_object_datagram(dg_buf, {
    track_alias: 5UL,
    group_id: 12UL,
    object_id: 0UL,
    priority: Some(b'\x20'),
    end_of_group: true,
    status: None,
    properties: b""[:],
    payload: b"hello-dg"[:],
  })
  let dg_wire = dg_buf.to_bytes()
  let dg_chunk = (try! @wire.parse_object_datagram(dg_wire[:])).unwrap()
  assert_eq(dg_chunk.track_alias, 5UL)
  assert_eq(dg_chunk.group_id, 12UL)
  assert_eq(dg_chunk.data.to_owned(), b"hello-dg")

  // Valid KVP sequence roundtrip.
  let kv_buf = Buffer(capacity=32)
  try! @wire.encode_kvps(kv_buf, [
    @wire.IntPair(0x08UL, 90_000UL),
    @wire.BytesPair(0x0DUL, b"\x01\x02\x03"),
    @wire.IntPair(0x10UL, 123_456UL),
  ])
  let kv_wire = kv_buf.to_bytes()
  let mut kv_count = 0
  try! @wire.each_kvp(kv_wire[:], @wire.err_malformed_key_value, fn(
    _k,
    _iv,
    _bv,
  ) {
    kv_count += 1
  })
  assert_eq(kv_count, 3)

  // Deterministic mutation fuzz across uni-stream headers, datagrams, KVPs, and auth tokens.
  let rng = Ref(0xDEAD_BEEF_CAFE_BABEUL)
  let seeds = [sg_wire, fetch_wire, dg_wire, kv_wire]
  for iter = 0; iter < 1_200; iter = iter + 1 {
    let raw = if iter % 4 == 0 {
      wire_rand_bytes(rng, (wire_prng_next(rng) % 64UL).to_int())
    } else {
      let base = seeds[iter % seeds.length()]
      mutate_bytes(rng, base, 1 + (wire_prng_next(rng) % 3UL).to_int())
    }
    ignore(Some(@wire.parse_uni_stream_header(raw[:])) catch { _ => None })
    ignore(Some(@wire.parse_object_datagram(raw[:])) catch { _ => None })
    ignore(Some(@wire.decode_auth_token(raw[:])) catch { _ => None })
    ignore(
      Some(
        @wire.each_kvp(raw[:], @wire.err_malformed_key_value, fn(_k, _iv, _bv) {
          ()
        }),
      ) catch {
        _ => None
      },
    )
    ignore(@wire.decode_varint(raw[:]))
  }
}
