///|
fn connected_sdk(token~ : Bytes = b"") -> LunaClient raise {
  let c = LunaClient::new(auth_jwt=token)
  let setup = @session.MoqtSession::new(Server).build_setup()
  c.on_uni_data(3UL, setup[:], false)
  assert_eq(c.take_events(), [Connected])
  c
}

///|
fn sdk_bind(c : LunaClient, alias_id : UInt64) -> UInt64 raise {
  guard c.subscribe_track(abi_track) is Some(sid) else {
    fail("subscription failed")
  }
  c.on_bidi_data(
    sid,
    @wire.encode_control_msg(
      SubscribeOk(track_alias=alias_id, params=[], track_properties=[]),
    )[:],
    false,
  )
  assert_eq(c.take_events(), [
    SubscribeAccepted(stream_id=sid, track_alias=alias_id),
  ])
  ignore(c.take_actions())
  sid
}

///|
fn sdk_header(alias_id : UInt64) -> Bytes {
  let b = Buffer()
  @wire.encode_subgroup_header(b, {
    has_properties: false,
    subgroup_id_mode: Zero,
    end_of_group: false,
    default_priority: true,
    first_object: false,
    track_alias: alias_id,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: 0,
  })
  b.to_bytes()
}

///|
test "pre-accept media honors the byte cap across chunk boundaries and drains discarded FIN or RESET" {
  let c = connected_sdk()
  assert_eq(c.subscribe_track(abi_track, paused=true), Some(0UL))
  ignore(c.take_actions())
  let hdr = sdk_header(5UL)
  let full = hdr + Bytes::make(max_early_uni_stream_bytes - hdr.length(), 0)
  c.on_uni_data(7UL, hdr[:], false)
  c.on_uni_data(7UL, full[hdr.length():], false)
  assert_eq(c.early_uni[0].2.length(), max_early_uni_stream_bytes)
  c.on_uni_data(7UL, b"x"[:], false)
  c.on_uni_data(11UL, (full + b"x")[:], false)
  assert_eq(c.take_actions(), [
    StopSending(stream_id=7UL, code=@wire.reset_excessive_load),
    StopSending(stream_id=11UL, code=@wire.reset_excessive_load),
  ])
  c.mark_discarded_early_sid(7UL)
  assert_eq(c.discarded_early_sids, [7UL, 11UL])
  c.on_uni_data(11UL, b""[:], true)
  c.on_stream_reset(7UL)
  assert_eq(c.discarded_early_sids.length(), 0)
  assert_eq(c.early_uni.length(), 0)
}

///|
test "early stream FIFO eviction and unresolved subscriptions bound retained IDs" {
  let c = connected_sdk()
  assert_eq(c.subscribe_track(abi_track), Some(0UL))
  ignore(c.take_actions())
  let hdr = sdk_header(42UL)
  for i in 0..<50 {
    c.on_uni_data(7UL + 4UL * i.to_uint64(), hdr[:], false)
  }
  assert_eq(c.early_uni.length(), max_early_uni_streams)
  assert_eq(c.discarded_early_sids.length(), 32)
  assert_eq(c.discarded_early_sids[0], 15UL)
  let dropped = c.take_actions()
  assert_eq(dropped.length(), 50 - max_early_uni_streams)
  assert_eq(
    dropped[0],
    StopSending(stream_id=7UL, code=@wire.reset_excessive_load),
  )
  c.on_stream_reset(203UL)
  assert_eq(c.early_uni.length(), max_early_uni_streams - 1)
  c.on_bidi_data(
    0UL,
    @wire.encode_control_msg(
      SubscribeOk(track_alias=43UL, params=[], track_properties=[]),
    )[:],
    false,
  )
  assert_eq(c.early_uni.length(), 0)
  assert_eq(c.take_actions().length(), max_early_uni_streams - 1)
  assert_eq(c.active_data_streams(), 0)
}

///|
test "alias cleanup isolates pending media and retires an in-progress live subgroup on unsubscribe" {
  let c = connected_sdk()
  let sub = sdk_bind(c, 7UL)
  let sender = LunaClient::new()
  let packet = sender.publish_loc_frame(
    7UL,
    1UL,
    0UL,
    b"frame"[:],
    timestamp_us=1UL,
  )
  c.on_uni_data(7UL, packet[:packet.length() - 2], false)
  assert_eq(c.rx_partial_buffered_bytes(), 3)
  assert_eq(c.active_data_streams(), 1)
  assert_true(c.unsubscribe_track(sub))
  assert_eq(c.rx_partial_buffered_bytes(), 0)
  assert_eq(c.active_data_streams(), 0)
  assert_true(
    c
    .take_actions()
    .contains(StopSending(stream_id=7UL, code=@wire.reset_cancelled)),
  )
  assert_eq(c.subscribe_track(abi_track), Some(4UL))
  c.on_uni_data(11UL, sdk_header(1UL)[:], false)
  c.on_uni_data(15UL, sdk_header(2UL)[:], false)
  c.on_uni_data(19UL, sdk_header(2UL)[:], true)
  c.reclaim_sub_alias_streams(2UL)
  assert_eq(c.early_uni.length(), 1)
  assert_eq(c.early_uni[0].0, 11UL)
  assert_true(
    c
    .take_actions()
    .contains(StopSending(stream_id=15UL, code=@wire.reset_cancelled)),
  )
  assert_eq(c.discarded_early_sids, [15UL, 19UL])
}

///|
fn sample_chunk() -> @wire.ObjectChunk {
  {
    delivery: Subgroup,
    track_alias: 2UL,
    request_id: 0UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    object_id: 1UL,
    priority: 0,
    default_priority: true,
    end_of_group: false,
    status: @wire.obj_status_normal,
    properties: b""[:],
    payload_len: 3,
    offset: 0,
    data: b"ab"[:],
  }
}

///|
test "chunk reassembly ignores status-only objects and drops invalid alias, size and length" {
  let c = connected_sdk()
  ignore(sdk_bind(c, 2UL))
  let first = sample_chunk()
  c.ingest_chunk(7UL, { ..first, status: 1UL, }, 0L)
  c.ingest_chunk(
    7UL,
    { ..first, payload_len: max_client_object_bytes + 1, },
    0L,
  )
  assert_eq(c.rx_partial_buffered_bytes(), 0)
  c.ingest_chunk(7UL, first, 0L)
  assert_eq(c.rx_partial_buffered_bytes(), 2)
  c.ingest_chunk(7UL, { ..first, offset: 2, }, 0L)
  assert_eq(c.rx_partial_buffered_bytes(), 0)
  c.ingest_chunk(7UL, first, 0L)
  c.ingest_chunk(7UL, { ..first, track_alias: 99UL, offset: 2, }, 0L)
  assert_eq(c.rx_partial_buffered_bytes(), 0)
  c.ingest_chunk(11UL, { ..first, delivery: Fetch, }, 0L)
  assert_eq(c.take_events().length(), 0)
}

///|
test "UTF-8 track components handle NUL, supplementary characters and malformed sequences" {
  let sb = StringBuilder()
  append_utf8_segment(sb, b"\x00\xc3\xa9\xe4\xbc\x9a\xf0\x9f\x8e\xa4")
  assert_eq(sb.to_string(), "é会🎤")
  for
    (raw, expected) in [
      (b"\xc0\x80", "�"),
      (b"\xc3x", "�x"),
      (b"\xe1xy", "�xy"),
      (b"\xf0xyz", "�xyz"),
      (b"\xf4\x90\x80\x80", "�"),
      (b"\xff", "�"),
    ] {
    let out = StringBuilder()
    append_utf8_segment(out, raw)
    assert_eq(out.to_string(), expected)
  }
}
