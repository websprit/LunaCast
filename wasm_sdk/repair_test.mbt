///|
let repair_track : @wire.FullTrackName = {
  track_ns: { parts: [b"room", b"netem", b"alice"], },
  name: b"video-720p-sframe",
}

///|
fn repair_client(publisher~ : Bool = false) -> @wasm_sdk.LunaClient raise {
  let cli = @wasm_sdk.LunaClient::new(auth_jwt=b"demo-jwt")
  cli.on_uni_data(3UL, @wire.encode_control_msg(Setup([]))[:], false)
  assert_eq(cli.take_events(), [Connected])
  let (sid, reply) : (UInt64, @wire.ControlMsg) = if publisher {
    (
      cli.publish_track(repair_track, 7UL).unwrap(),
      RequestOk(params=[], track_properties=[]),
    )
  } else {
    (
      cli.subscribe_track(repair_track).unwrap(),
      SubscribeOk(track_alias=0UL, params=[], track_properties=[]),
    )
  }
  assert_eq(sid, 0UL)
  ignore(cli.take_actions())
  cli.on_bidi_data(sid, @wire.encode_control_msg(reply)[:], false)
  ignore(cli.take_events())
  cli
}

///|
fn repair_request(
  rid : UInt64,
  oid : UInt64,
  end_oid? : UInt64,
  track~ : @wire.FullTrackName = repair_track,
) -> Bytes raise {
  @wire.encode_control_msg(
    Fetch(request_id=rid, track~, params=[
      {
        ptype: @wire.param_location_filter,
        value: LocFilter({
          filter_type: @wire.loc_filter_absolute_range,
          start_group: 42UL,
          start_object: oid,
          end_group_delta: 0UL,
          end_object: end_oid.unwrap_or(oid),
        }),
      },
    ]),
  )
}

///|
fn repair_wire(
  rid : UInt64,
  payload : Bytes,
  oid~ : UInt64 = 5UL,
  key~ : Bool = false,
  extra~ : Bool = false,
) -> Bytes raise {
  let buf = Buffer()
  @wire.encode_fetch_header(buf, rid)
  let w = @wire.FetchWriter::new()
  let props = Buffer()
  let mark = Bytes::from_array([@loc.frame_marking_byte0(independent=key)])
  @loc.encode_loc_properties(
    props,
    @loc.LocFastMeta::build(
      timescale=1_000_000UL,
      timestamp=407877472UL,
      marking=mark[:],
    ),
  )
  for i in 0..<(if extra { 2 } else { 1 }) {
    let id = oid + i.to_uint64()
    w.write_object(
      buf,
      42UL,
      Some(id),
      id,
      b'\x80',
      props.to_bytes()[:],
      payload[:],
    )
  }
  buf.to_bytes()
}

///|
test "exact delta repair is authenticated as a request and never feeds live alias zero" {
  for early in [true, false] {
    let cli = repair_client()
    let sid = cli.request_repair(repair_track, 42UL, 5UL).unwrap()
    guard cli.take_actions() is [WriteStream(stream_id~, data~, fin=true)] else {
      fail("FETCH did not finish the requester half")
    }
    assert_eq(stream_id, sid)
    let srv = @session.MoqtSession::new(Server)
    srv.on_uni_stream_data(2UL, @wire.encode_control_msg(Setup([]))[:], false, _ => {
      ()
    })
    // The synthetic setup did not offer an auth alias cache.
    srv.on_bidi_stream_data(sid, data[:], true)
    guard srv.take_events()
      is [
        SetupComplete(_),
        RequestReceived(msg=Fetch(request_id~, track~, params~), ..),
      ] else {
      fail("invalid FETCH")
    }
    assert_eq(track, repair_track)
    assert_eq(srv.stream_auth_tokens(sid), [(0UL, b"demo-jwt")])
    assert_eq(
      @wire.find_param(params, @wire.param_location_filter),
      Some(
        LocFilter({
          filter_type: @wire.loc_filter_absolute_range,
          start_group: 42UL,
          start_object: 5UL,
          end_group_delta: 0UL,
          end_object: 5UL,
        }),
      ),
    )
    assert_eq(
      @wire.find_param(params, @wire.param_fill_timeout),
      Some(VarInt(500UL)),
    )
    let payload = Bytes::make(1_015, b'P')
    let bytes = repair_wire(request_id, payload)
    let ok = @wire.encode_control_msg(RequestOk(params=[], track_properties=[]))
    if !early {
      cli.on_bidi_data(sid, ok[:], true)
    }
    let before = cli.clock_offset_us()
    // Fragment the header, LOC properties and payload separately.
    for i in 0..<bytes.length() {
      cli.on_uni_data(7UL, bytes[i:i + 1], false)
    }
    assert_eq(cli.take_events(), [])
    cli.on_uni_data(7UL, b""[:], true)
    if early {
      assert_eq(cli.take_events(), [])
      cli.on_bidi_data(sid, ok[:], true)
    }
    assert_eq(cli.clock_offset_us(), before)
    assert_eq(cli.take_events(), [
      RepairFrame(
        stream_id=sid,
        track=repair_track,
        group_id=42UL,
        object_id=5UL,
        timestamp_us=407877472L,
        payload~,
      ),
    ])
    assert_eq(cli.active_data_streams(), 0)
    assert_false(cli.cancel_repair(sid))
    cli.on_uni_data(11UL, bytes[:], true)
    assert_eq(cli.take_events(), [])
  }
}

///|
test "repair is bounded per subscription and refuses stale, wrong or oversized responses" {
  let cli = repair_client()
  assert_eq(cli.request_repair(repair_track, 42UL, 0UL), None)
  assert_eq(
    cli.request_repair({ ..repair_track, name: b"other", }, 42UL, 1UL),
    None,
  )
  assert_false(cli.cancel_repair(0UL))
  let pending = []
  for id in 1..<=8 {
    pending.push(
      cli.request_repair(repair_track, 42UL, id.to_uint64()).unwrap(),
    )
  }
  assert_eq(cli.request_repair(repair_track, 42UL, 9UL), None)
  assert_true(cli.cancel_repair(pending[1]))
  assert_eq(cli.request_repair(repair_track, 42UL, 1UL), None)
  assert_true(cli.unsubscribe_track(0UL))
  for sid in pending {
    assert_false(cli.cancel_repair(sid))
  }
  for
    bytes in [
      repair_wire(2UL, b"wrong", oid=6UL),
      repair_wire(2UL, b"key", key=true),
      repair_wire(2UL, b"extra", extra=true),
      repair_wire(2UL, Bytes::make(16_385, b'P')),
      repair_wire(2UL, b""),
    ] {
    let sub = repair_client()
    let sid = sub.request_repair(repair_track, 42UL, 5UL).unwrap()
    sub.on_bidi_data(
      sid,
      @wire.encode_control_msg(RequestOk(params=[], track_properties=[]))[:],
      true,
    )
    sub.on_uni_data(7UL, bytes[:], true)
    assert_eq(sub.take_events(), [])
    assert_false(sub.cancel_repair(sid))
    assert_eq(sub.active_data_streams(), 0)
  }
}

///|
test "repair cancellation, reset and request rejection clear independent FETCH streams" {
  let ok = @wire.encode_control_msg(RequestOk(params=[], track_properties=[]))
  let bytes = repair_wire(2UL, b"payload")
  for split in [2, bytes.length() - 1, bytes.length()] {
    for cancel in [false, true] {
      let sub = repair_client()
      let sid = sub.request_repair(repair_track, 42UL, 5UL).unwrap()
      sub.on_bidi_data(sid, ok[:], true)
      sub.on_uni_data(7UL, bytes[:split], false)
      assert_eq(sub.active_data_streams(), 1)
      if cancel {
        assert_true(sub.cancel_repair(sid))
        assert_true(
          sub
          .take_actions()
          .contains(StopSending(stream_id=7UL, code=@wire.reset_cancelled)),
        )
        sub.on_uni_data(7UL, bytes[split:], true)
      } else {
        sub.on_stream_reset(7UL)
      }
      assert_eq(sub.active_data_streams(), 0)
      assert_eq(sub.take_events(), [])
      assert_false(sub.cancel_repair(sid))
      assert_true(sub.request_repair(repair_track, 42UL, 5UL) is Some(_))
    }
  }
  let sub = repair_client()
  let sid = sub.request_repair(repair_track, 42UL, 5UL).unwrap()
  sub.on_uni_data(7UL, bytes[:], true)
  sub.on_bidi_data(
    sid,
    @wire.encode_control_msg(
      RequestError(error_code=1UL, retry_interval_ms=0UL, reason=b"no", details=[]),
    )[:],
    true,
  )
  assert_eq(sub.take_events(), [
    RequestRejected(stream_id=sid, code=1UL, reason=b"no"),
  ])
  assert_false(sub.cancel_repair(sid))
  let another = sub.request_repair(repair_track, 42UL, 5UL).unwrap()
  sub.on_bidi_data(another, ok[:], true)
  assert_true(sub.cancel_repair(another))
  sub.on_uni_data(11UL, repair_wire(4UL, b"late")[:], true)
  assert_eq(sub.take_events(), [])
}

///|
test "publisher limits unanswered repairs and restores capacity after a response" {
  let cli = repair_client(publisher=true)
  for i in 0..<8 {
    let n = i.to_uint64()
    let sid = n * 4UL + 1UL
    cli.on_bidi_data(sid, repair_request(n * 2UL + 1UL, n + 1UL)[:], true)
    assert_true(
      cli.take_events() is [RepairRequested(stream_id~, ..)] && stream_id == sid,
    )
  }
  assert_true(cli.take_actions().is_empty())
  cli.on_bidi_data(33UL, repair_request(17UL, 9UL)[:], true)
  assert_true(cli.take_events().is_empty())
  guard cli.take_actions() is [WriteStream(stream_id=33UL, data~, fin=true)] else {
    fail("overloaded repair should end with an error")
  }
  assert_true(
    @wire.decode_control_msg(data[:])
    is Some((RequestError(error_code~, ..), _)) &&
    error_code == @wire.req_err_excessive_load,
  )
  assert_false(cli.respond_repair(33UL, 0UL, b"late"[:]))
  assert_true(cli.respond_repair(1UL, 0UL, b"first"[:]))
  cli.on_bidi_data(37UL, repair_request(19UL, 9UL)[:], true)
  assert_true(cli.take_events() is [RepairRequested(stream_id=37UL, ..)])
}

///|
test "publisher responds only to one delta object of a live publication" {
  let pub_cli = repair_client(publisher=true)
  for
    i, bad in [
      repair_request(1UL, 0UL),
      repair_request(3UL, 2UL, end_oid=9UL),
      repair_request(5UL, 5UL, track={ ..repair_track, name: b"other", }),
    ] {
    let sid = 1UL + i.to_uint64() * 4UL
    pub_cli.on_bidi_data(sid, bad[:], true)
    assert_eq(pub_cli.take_events(), [])
    assert_true(pub_cli.take_actions() is [WriteStream(fin=true, ..)])
    assert_false(pub_cli.respond_repair(sid, 0UL, b"P"[:]))
  }
  pub_cli.on_bidi_data(13UL, repair_request(7UL, 5UL)[:], true)
  assert_eq(pub_cli.take_events(), [
    RepairRequested(
      stream_id=13UL,
      track=repair_track,
      group_id=42UL,
      object_id=5UL,
    ),
  ])
  assert_true(pub_cli.respond_repair(13UL, 407877472UL, b"ciphertext"[:]))
  assert_false(pub_cli.respond_repair(13UL, 407877472UL, b"ciphertext"[:]))
  guard pub_cli.take_actions()
    is [
      WriteStream(stream_id=13UL, fin=true, ..),
      OpenUniDataStream(data~, fin=true),
    ] else {
    fail("expected FETCH data after REQUEST_OK")
  }
  guard @wire.parse_uni_stream_header(data[:])
    is Some((FetchStream(7UL), offset)) else {
    fail("invalid FETCH header")
  }
  let chunks = []
  @wire.FetchReader::new(7UL).feed(data[offset:], true, ch => chunks.push(ch))
  assert_eq(chunks.length(), 1)
  assert_eq(chunks[0].data.to_owned(), b"ciphertext")
  assert_eq(chunks[0].group_id, 42UL)
  assert_eq(chunks[0].object_id, 5UL)
  assert_eq(chunks[0].subgroup_id, 5UL)
  assert_eq(
    @loc.parse_loc_properties(chunks[0].properties).timestamp_us(),
    Some(407877472UL),
  )
  pub_cli.on_bidi_data(17UL, repair_request(9UL, 5UL)[:], true)
  assert_true(pub_cli.respond_repair(17UL, 0UL, b""[:]))
  assert_true(pub_cli.take_actions() is [WriteStream(fin=true, ..)])
  pub_cli.on_bidi_data(21UL, repair_request(11UL, 5UL)[:], true)
  assert_true(pub_cli.unpublish_track(0UL))
  assert_false(pub_cli.respond_repair(21UL, 0UL, b"stale"[:]))
}
