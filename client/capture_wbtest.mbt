///|
async fn pending_recording() -> MoqtClient {
  let c = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
  )
  let setup = @session.MoqtSession::new(Server).build_setup()
  c.quic.streams.accept(3UL, 0UL, setup, fin=false)
  c.on_readable(3UL)
  c.consume_session_events()
  assert_true(c.is_established())
  assert_true(
    c.subscribe_capture({ track_ns: { parts: [b"cli"], }, name: b"data", }),
  )
  c
}

///|
fn capture_response(c : MoqtClient, streams : UInt64) -> Unit raise {
  let ok = @wire.encode_control_msg(
    SubscribeOk(track_alias=7UL, params=[], track_properties=[]),
  )
  let done = @wire.encode_control_msg(
    PublishDone(
      status_code=@wire.pub_done_track_ended,
      stream_count=streams,
      reason=b"",
    ),
  )
  c.quic.streams.accept(0UL, 0UL, ok + done, fin=true)
  c.on_readable(0UL)
  c.consume_session_events()
}

///|
async test "PUBLISH_DONE and request FIN can precede the last media stream" {
  let c = pending_recording()
  defer c.close()
  capture_response(c, 1UL)
  assert_eq(c.publish_done_count(), 1)
  assert_false(c.capture_drained())
  c.quic.streams.accept(7UL, 0UL, first_object_piece(1, 1), fin=true)
  c.on_readable(7UL)
  c.consume_session_events()
  let objects = c.take_received_objects()
  assert_eq(objects.length(), 1)
  assert_eq(objects[0].payload, b"\x01")
  assert_true(c.capture_drained())
  assert_false(c.moqt.has_rx_track_alias(7UL))
}

///|
async test "a data stream arriving before SUBSCRIBE_OK is replayed exactly once with its track" {
  let c = pending_recording()
  defer c.close()
  c.quic.streams.accept(7UL, 0UL, first_object_piece(5, 1), fin=true)
  c.on_readable(7UL)
  c.on_readable(7UL)
  assert_true(c.take_received_objects().is_empty())
  capture_response(c, 1UL)
  let objects = c.take_received_objects()
  assert_eq(objects.length(), 1)
  assert_eq(objects[0].track.unwrap().name, b"data")
  assert_eq(objects[0].payload, b"\x05")
  assert_true(c.capture_drained())
  assert_eq(c.moqt.dropped_streams(), 0UL)
}

///|
async test "stream counts include empty streams and count a multi-object subgroup once" {
  let c = pending_recording()
  defer c.close()
  capture_response(c, 2UL)
  let header : @wire.SubgroupHeader = {
    has_properties: false,
    subgroup_id_mode: Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 7UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x80',
  }
  let w = @wire.SubgroupWriter::new(header)
  let buf = Buffer()
  w.write_header(buf)
  w.write_object(buf, 0UL, b""[:], b"left"[:])
  w.write_object(buf, 1UL, b""[:], b"right"[:])
  c.quic.streams.accept(7UL, 0UL, buf.to_bytes(), fin=true)
  c.on_readable(7UL)
  c.consume_session_events()
  assert_eq(c.take_received_objects().map(o => o.payload), [b"left", b"right"])
  assert_false(c.capture_drained())
  let empty = Buffer()
  @wire.encode_subgroup_header(empty, { ..header, group_id: 2UL, })
  c.quic.streams.accept(11UL, 0UL, empty.to_bytes(), fin=true)
  c.on_readable(11UL)
  c.consume_session_events()
  assert_true(c.capture_drained())
}

///|
async test "no streams complete immediately while unknown stream count requires an idle deadline" {
  for (count, drained) in [(0UL, true), (0xFFFF_FFFF_FFFF_FFFFUL, false)] {
    let c = pending_recording()
    defer c.close()
    capture_response(c, count)
    assert_eq(c.capture_drained(), drained)
  }
}

///|
async test "a reset ends the stream but does not create a complete object" {
  let c = pending_recording()
  defer c.close()
  capture_response(c, 1UL)
  c.quic.streams.accept(7UL, 0UL, first_object_piece(9, 1024), fin=false)
  c.on_readable(7UL)
  c.moqt.on_stream_reset(7UL, code=@wire.reset_cancelled)
  c.consume_session_events()
  assert_true(c.capture_drained())
  assert_true(c.capture_interrupted())
  assert_true(c.take_received_objects().is_empty())
  assert_eq(c.take_subgroup_resets()[0].code, @wire.reset_cancelled)
}

///|
async test "published stream counts are isolated per request and include empty or aborted subgroups" {
  let c = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
  )
  defer c.close()
  let setup = @session.MoqtSession::new(Server).build_setup()
  c.quic.streams.accept(3UL, 0UL, setup, fin=false)
  c.on_readable(3UL)
  c.consume_session_events()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"cli"], },
    name: b"one",
  }
  let a = c.publish_track_with_props(track, 1UL, []).unwrap()
  let b = c
    .publish_track_with_props({ ..track, name: b"two", }, 2UL, [])
    .unwrap()
  let ok = @wire.encode_control_msg(RequestOk(params=[], track_properties=[]))
  for sid in [a, b] {
    c.quic.streams.accept(sid, 0UL, ok, fin=false)
    c.on_readable(sid)
  }
  c.consume_session_events()
  assert_eq(c.pub_ok_count(), 2)
  assert_eq(c.publication_stream_count(a), 0UL)
  c.send_subgroup_object(1UL, 1UL, 0UL, b""[:], b"one"[:])
  ignore(c.open_subgroup_stream(1UL, 2UL))
  ignore(c.open_subgroup_stream(2UL, 1UL))
  assert_eq(c.publication_stream_count(a), 2UL)
  assert_eq(c.publication_stream_count(b), 1UL)
  assert_true(c.send_publish_done(a))
  assert_eq(c.publication_stream_count(a), 0xFFFF_FFFF_FFFF_FFFFUL)
  assert_eq(c.publication_stream_count(b), 1UL)
  assert_true(c.cancel_request_stream(b))
  assert_true(c.publications.is_empty())
}

///|
async test "response FIN without PUBLISH_DONE is an interrupted capture" {
  let c = pending_recording()
  defer c.close()
  let ok = @wire.encode_control_msg(
    SubscribeOk(track_alias=7UL, params=[], track_properties=[]),
  )
  c.quic.streams.accept(0UL, 0UL, ok, fin=true)
  c.on_readable(0UL)
  c.consume_session_events()
  assert_true(c.capture_interrupted())
  assert_false(c.capture_drained())
  assert_false(c.moqt.has_rx_track_alias(7UL))
}

///|
async test "a reset on the capture request ends the wait for late streams" {
  let c = pending_recording()
  defer c.close()
  let ok = @wire.encode_control_msg(
    SubscribeOk(track_alias=7UL, params=[], track_properties=[]),
  )
  c.quic.streams.accept(0UL, 0UL, ok, fin=false)
  c.on_readable(0UL)
  c.consume_session_events()
  assert_false(c.capture_interrupted())
  c.moqt.on_stream_reset(0UL, code=@wire.reset_cancelled)
  c.consume_session_events()
  assert_true(c.capture_interrupted())
  assert_false(c.capture_drained())
}
