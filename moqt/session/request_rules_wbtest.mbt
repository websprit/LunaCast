///|
fn request_fixture() -> @wire.FullTrackName {
  { track_ns: { parts: [b"room"], }, name: b"mic", }
}

///|
test "update parameters depend on the original request type" {
  for
    (kind, allowed, forbidden) in [
      (@wire.msg_fetch, 0x20UL, 0x02UL),
      (@wire.msg_subscribe_namespace, 0x34UL, 0x20UL),
      (@wire.msg_subscribe_tracks, 0x02UL, 0x35UL),
      (@wire.msg_publish_namespace, 0x03UL, 0x34UL),
    ] {
    assert_true(is_update_param_allowed_for_kind(kind, allowed))
    assert_false(is_update_param_allowed_for_kind(kind, forbidden))
  }
  assert_false(is_update_param_allowed_for_kind(@wire.msg_track_status, 0x03UL))
}

///|
test "rejecting a PUBLISH with FILL releases both the track alias and the fetch target" {
  let s = MoqtSession::new(Server)
  s.on_control_msg(Setup([]))
  let params : Array[@wire.MessageParam] = [
    {
      ptype: @wire.param_fill_parameters,
      value: Nested([{ ptype: @wire.param_group_order, value: U8(b'\x02'), }]),
    },
  ]
  let req : @wire.ControlMsg = Publish(
    request_id=0UL,
    track=request_fixture(),
    track_alias=5UL,
    params~,
    track_properties=[],
  )
  s.on_bidi_stream_data(0UL, @wire.encode_control_msg(req)[:], false)
  assert_eq(s.fetch_targets.get(0UL), Some(true))
  assert_true(s.has_rx_track_alias(5UL))
  session_error(@wire.err_duplicate_track_alias, () => {
    s.register_rx_alias(5UL, { ..request_fixture(), name: b"video", })
  })
  assert_true(s.respond_error(0UL, 1UL))
  assert_false(s.has_rx_track_alias(5UL))
  assert_false(s.fetch_targets.contains(0UL))
  ignore(s.take_events())
  s.on_lane_msg(s.lanes[0UL], PublishStateNotify(params=[]))
  assert_eq(s.take_events().length(), 0)
  s.on_stream_reset(0UL)
  assert_eq(s.lanes.length(), 0)
}

///|
test "FILL inherits explicit subscription order across updates and each override is local to one stream" {
  let s = MoqtSession::new(Client)
  s.on_control_msg(Setup([]))
  let desc : @wire.MessageParam = {
    ptype: @wire.param_group_order,
    value: U8(b'\x02'),
  }
  let asc : @wire.MessageParam = {
    ptype: @wire.param_group_order,
    value: U8(b'\x01'),
  }
  let fill : @wire.MessageParam = {
    ptype: @wire.param_fill_parameters,
    value: Nested([]),
  }
  assert_true(
    s.send_request(
      0UL,
      Subscribe(request_id=0UL, track=request_fixture(), params=[desc, fill]),
    ),
  )
  assert_eq(
    s.send_request_update(0UL, [{ ..fill, value: Nested([asc]), }]),
    Some(2UL),
  )
  assert_eq(s.send_request_update(0UL, [fill]), Some(4UL))
  for rid in [2UL, 0UL, 4UL] {
    let descending = rid != 2UL
    let groups = if descending { [9UL, 6UL] } else { [6UL, 9UL] }
    let buf = Buffer()
    @wire.encode_fetch_header(buf, rid)
    let writer = @wire.FetchWriter::new(descending~)
    for gid in groups {
      writer.write_object(
        buf,
        gid,
        Some(0UL),
        0UL,
        b'\x80',
        b""[:],
        b"sample"[:],
      )
    }
    let received = []
    s.on_uni_stream_data(3UL + 2UL * rid, buf.to_bytes()[:], true, ch => {
      received.push(ch.group_id)
    })
    assert_eq(received, groups)
    assert_eq(s.state(), Established)
  }
  assert_true(s.fetch_targets.is_empty())
}

///|
test "excess FETCH consumes only the rejected target and leaves the first stream readable" {
  let s = MoqtSession::new(Client, max_data_streams=1)
  s.on_control_msg(Setup([]))
  for rid in [0UL, 2UL] {
    assert_true(
      s.send_request(
        rid * 2UL,
        Fetch(request_id=rid, track=request_fixture(), params=[]),
      ),
    )
    let b = Buffer()
    @wire.encode_fetch_header(b, rid)
    s.on_uni_stream_data(3UL + rid * 2UL, b.to_bytes()[:], false, _ => ())
  }
  assert_eq(s.data_count, 1)
  assert_eq(s.dropped_streams(), 1UL)
  assert_true(s.uni_get(7UL) is Some({ lane: Discard, .. }))
  s.mark_discard_uni(7UL)
  assert_true(s.uni_get(3UL) is Some({ lane: FetchData(_), .. }))
  assert_true(s.fetch_targets.is_empty())
  s.on_stream_reset(3UL)
  assert_eq(s.data_count, 0)
}

///|
test "requester role violations and duplicate publisher completion" {
  let s = MoqtSession::new(Server)
  let lane = new_lane(0UL, false, 65535)
  let bad = @wire.err_unexpected_message
  lane.kind = @wire.msg_track_status
  session_error(bad, () => {
    s.on_lane_msg(lane, RequestUpdate(request_id=2UL, params=[]))
  })
  session_error(@wire.err_protocol_violation, () => {
    s.on_lane_msg(lane, Goaway(new_session_uri=b"", timeout_ms=0UL))
  })
  lane.kind = @wire.msg_subscribe
  session_error(@wire.err_role_violation, () => {
    s.on_lane_msg(lane, PublishStateNotify(params=[]))
  })
  session_error(bad, () => {
    s.on_lane_msg(lane, RequestOk(params=[], track_properties=[]))
  })
  lane.kind = @wire.msg_publish
  let done : @wire.ControlMsg = PublishDone(
    status_code=0UL,
    stream_count=1UL,
    reason=b"",
  )
  s.on_lane_msg(lane, done)
  session_error(bad, () => s.on_lane_msg(lane, done))
  assert_eq(s.take_events(), [StreamMessage(stream_id=0UL, msg=done)])
}

///|
test "responder rejects misplaced properties, unpaired responses and data after a refusal" {
  let s = MoqtSession::new(Client)
  let lane = new_lane(0UL, true, 65535)
  let bad = @wire.err_unexpected_message
  let ok : @wire.ControlMsg = RequestOk(params=[], track_properties=[])
  lane.kind = @wire.msg_publish
  session_error(@wire.err_invalid_field, () => {
    s.on_lane_msg(
      lane,
      RequestOk(params=[], track_properties=[IntPair(2UL, 0UL)]),
    )
  })
  s.on_lane_msg(
    lane,
    RequestError(error_code=1UL, retry_interval_ms=0UL, reason=b"", details=[]),
  )
  session_error(bad, () => s.on_lane_msg(lane, ok))
  let sub = new_lane(4UL, true, 65535)
  sub.kind = @wire.msg_subscribe
  sub.track = Some(request_fixture())
  session_error(bad, () => s.on_lane_msg(sub, ok))
  s.on_lane_msg(
    sub,
    SubscribeOk(track_alias=9UL, params=[], track_properties=[]),
  )
  session_error(bad, () => s.on_lane_msg(sub, ok))
  session_error(bad, () => s.on_lane_msg(sub, Setup([])))
  let done : @wire.ControlMsg = PublishDone(
    status_code=0UL,
    stream_count=0UL,
    reason=b"",
  )
  s.on_lane_msg(sub, done)
  session_error(bad, () => s.on_lane_msg(sub, done))
  assert_eq(s.take_events().length(), 3)
}
