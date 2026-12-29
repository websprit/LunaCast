///|
test "request ID bitmap advances part of a window without losing newer gaps" {
  let ids = IdWindow::new()
  assert_true(ids.mark(2UL))
  assert_true(ids.mark(5UL))
  assert_true(ids.mark(id_window_bits + 2UL))
  assert_eq(ids.base, 3UL)
  assert_false(ids.mark(2UL))
  assert_false(ids.mark(5UL))
  assert_true(ids.mark(4UL))
  assert_true(ids.mark(3UL))
  assert_eq(ids.base, 6UL)
  assert_false(ids.mark(id_window_bits + 2UL))
}

///|
test "pre-SETUP reset removes all fragments of one request and a rejected lane drains to FIN" {
  let s = MoqtSession::new(Server, max_request_buffer_bytes=4)
  for sid in [0UL, 4UL, 0UL, 4UL] {
    s.on_bidi_stream_data(sid, b"x"[:], false)
  }
  assert_eq(s.distinct_pre_setup_streams(0UL), (2, true))
  s.on_bidi_stream_data(1UL, b"ignored"[:], false)
  s.on_stream_reset(0UL)
  assert_eq(s.pre_setup_bytes, 2)
  assert_eq(s.distinct_pre_setup_streams(0UL), (1, false))
  s.on_bidi_stream_data(4UL, b"overflow"[:], false)
  assert_eq(s.pre_setup_bytes, 0)
  assert_true(s.lanes[4UL].aborted)
  s.on_bidi_stream_data(4UL, b""[:], true)
  assert_false(s.lanes.contains(4UL))
  assert_eq(s.take_actions(), [
    ResetStream(4UL, @wire.reset_excessive_load),
    StopSending(4UL, @wire.reset_excessive_load),
    ReleaseStream(4UL),
  ])
}

///|
test "malformed stream direction, duplicate control stream and immediate control FIN are fatal" {
  let setup = MoqtSession::new(Client).build_setup()
  let duplicate = MoqtSession::new(Server)
  duplicate.on_uni_stream_data(2UL, setup[:], false, _ => ())
  duplicate.on_uni_stream_data(6UL, setup[:], false, _ => ())
  assert_eq(duplicate.state, Closed(@wire.err_unexpected_message))
  let closed = MoqtSession::new(Server)
  closed.on_uni_stream_data(2UL, setup[:], true, _ => ())
  assert_eq(closed.state, Closed(@wire.err_closed_control_stream))
  let wrong = MoqtSession::new(Server)
  wrong.on_uni_stream_data(3UL, setup[:], false, _ => ())
  assert_eq(wrong.state, Closed(@wire.err_protocol_violation))
  let bidi = MoqtSession::new(Server)
  bidi.on_bidi_stream_data(2UL, setup[:], false)
  assert_eq(bidi.state, Closed(@wire.err_protocol_violation))
}

///|
test "discarded streams, partial headers and reset keep stream accounting bounded" {
  let s = MoqtSession::new(Server, max_data_streams=1)
  assert_false(s.stop_data_stream(6UL))
  let padding = option_varint(@wire.stream_type_padding)
  s.on_uni_stream_data(6UL, padding[:], false, _ => ())
  let b = Buffer()
  @wire.encode_subgroup_header(b, {
    has_properties: false,
    subgroup_id_mode: Zero,
    end_of_group: false,
    default_priority: true,
    first_object: false,
    track_alias: 3UL,
    group_id: 0UL,
    subgroup_id: 0UL,
    priority: 0,
  })
  s.on_uni_stream_data(10UL, b.to_bytes()[:], false, _ => ())
  assert_eq(s.dropped_streams(), 2UL)
  assert_eq(s.data_count, 0)
  s.on_stream_reset(6UL)
  assert_true(s.uni_get(6UL) is None)
  for i in 0..<20 {
    let id = 14UL + 4UL * i.to_uint64()
    s.uni_put(id, PendingHeader(b"a"))
    s.uni_put(id, PendingHeader(b"ab"))
    assert_true(s.uni_get(id) is Some({ lane: PendingHeader(b"ab"), .. }))
  }
  assert_eq(s.uni_count, 20)
  session_error(@wire.err_internal_error, () => {
    s.uni_put(94UL, PendingHeader(b"a"))
  })
  s.on_stream_reset(14UL)
  assert_eq(s.uni_count, 19)
  s.uni_put(94UL, PendingHeader(b"a"))
  assert_eq(s.uni_count, 20)
}

///|
test "only the first fatal action survives queue overflow and setup replay stops immediately" {
  let srv = MoqtSession::new(Server, max_pending=1)
  for i in 0..<3 {
    let msg : @wire.ControlMsg = SubscribeNamespace(
      request_id=i.to_uint64() * 2UL,
      prefix={ parts: [b"n"], },
      params=[],
    )
    srv.on_bidi_stream_data(
      i.to_uint64() * 4UL,
      @wire.encode_control_msg(msg)[:],
      false,
    )
  }
  srv.on_control_msg(Setup([]))
  assert_eq(srv.state, Closed(@wire.err_internal_error))
  assert_eq(srv.lanes.length(), 1)
  assert_eq(srv.take_events(), [SetupComplete([])])
  let s = MoqtSession::new(Client, max_pending=1)
  s.act(ReleaseStream(2UL))
  s.act(ReleaseStream(6UL))
  s.act(ReleaseStream(10UL))
  s.fail(@wire.err_protocol_violation, "late")
  s.emit(SetupComplete([]))
  s.on_stop_sending(2UL)
  assert_false(s.stop_data_stream(6UL))
  assert_false(s.finish_stream(0UL))
  assert_eq(s.take_events().length(), 0)
  assert_eq(s.take_actions(), [
    ReleaseStream(2UL),
    CloseSession(@wire.err_internal_error, "action queue overflow"),
  ])
}

///|
test "requests exceeding the active and draining lanes fail closed" {
  let s = MoqtSession::new(
    Server,
    max_request_streams=1,
    buffer_before_setup=false,
  )
  for sid in [0UL, 4UL, 8UL] {
    s.on_bidi_stream_data(sid, b""[:], false)
  }
  assert_eq(s.lanes.length(), 2)
  assert_eq(s.state, Closed(@wire.err_internal_error))
  let lane = s.lanes[0UL]
  s.on_lane_msg(lane, Setup([]))
  s.cleanup_lane(lane)
  s.cleanup_lane(lane)
  assert_eq(s.lanes.length(), 1)
}
