///|
/// The same requests run through both transports, from setup to FIN. In
/// particular a rejected property must not reserve the track alias.
fn metadata_requests() -> Array[@wire.ControlMsg] {
  let track = repair_test_track
  [
    TrackStatus(request_id=0UL, track~, params=[]),
    Publish(request_id=4UL, track~, track_alias=1UL, params=[], track_properties=[
      IntPair(0x4000UL, 7UL),
      IntPair(0x4000UL, 8UL),
      BytesPair(0x4001UL, b"unknown"),
      BytesPair(0x401DUL, b"grease"),
    ]),
    Publish(request_id=8UL, track~, track_alias=1UL, params=[], track_properties=[
      IntPair(@wire.prop_max_cache_duration, 10000UL),
    ]),
    TrackStatus(request_id=12UL, track~, params=[]),
    TrackStatus(request_id=16UL, track~, params=[
      { ptype: @wire.param_include_properties, value: U8(b'\x00'), },
    ]),
  ]
}

///|
fn metadata_object() -> Bytes raise {
  let dg = Buffer()
  @wire.encode_datagram_raw(
    dg,
    1UL,
    17UL,
    5UL,
    false,
    b'\x40',
    true,
    false,
    0UL,
    b""[:],
    b"media"[:],
  )
  dg.to_bytes()
}

///|
fn check_metadata_response(idx : Int32, msg : @wire.ControlMsg) -> Unit raise {
  match (idx, msg) {
    (0, RequestError(error_code~, ..)) =>
      assert_eq(error_code, @wire.req_err_does_not_exist)
    (1, RequestError(error_code~, details~, ..)) => {
      assert_eq(error_code, @wire.req_err_unsupported_extension)
      assert_eq(details, [
        IntPair(@wire.err_detail_unsupported_property, 0x4000UL),
        IntPair(@wire.err_detail_unsupported_property, 0x4001UL),
      ])
    }
    (2, RequestOk(..)) => ()
    (3, RequestOk(params~, track_properties~)) => {
      assert_true(params.is_empty())
      assert_eq(track_properties, [
        IntPair(@wire.prop_max_cache_duration, 10000UL),
      ])
    }
    (4, RequestOk(params~, track_properties~)) => {
      assert_true(track_properties.is_empty())
      assert_eq(params, [
        {
          ptype: @wire.param_largest_object,
          value: Loc({ group: 17UL, object: 5UL, }),
        },
      ])
    }
    _ => fail("unexpected response for request \{idx}")
  }
}

///|
async test "QMUX reports publication errors, optional properties and the latest location" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let socket = QmuxTestSocket::new()
  @async.with_task_group(group => {
    let server = group.spawn(() => {
      handle_ws_qmux_session_core(rt, ctx, socket.adapter())
    })
    socket.expect_setup()
    for i, msg in metadata_requests() {
      if i == 4 {
        socket.send(Datagram(data=metadata_object()))
      }
      let sid = i.to_uint64() * 4UL
      socket.request(msg, sid~)
      check_metadata_response(i, socket.response(sid~))
      assert_eq(rt.relay.is_publisher_bound(repair_test_track), i >= 2)
    }
    socket.send(ResetStream(stream_id=8UL, code=@wire.reset_cancelled))
    assert_true(socket.next() is ResetStream(stream_id=8UL, ..))
    assert_false(rt.relay.is_publisher_bound(repair_test_track))
    socket.send(Close(code=0UL, reason=b""))
    server.wait()
  })
  assert_eq(rt.relay.external_peer_count(), 0)
}

///|
test "WebTransport reports publication errors, optional properties and the latest location" {
  let wt = WtBridge::new()
  let client = wt.peer.client
  assert_eq(wt.connect(0UL), @http3.response("200", [], b""))
  wt.setup(0UL)
  let header = @webtransport_h3.encode_bidi_stream_header(0UL)
  for i, msg in metadata_requests() {
    if i == 4 {
      assert_true(
        client.send_datagram(
          @webtransport_h3.encode_datagram(0UL, metadata_object()[:]),
        ),
      )
      wt.exchange()
      assert_eq(wt.objects, [(17UL, b"media")])
    }
    let sid = (i + 1).to_uint64() * 4UL
    client.write(sid, header + @wire.encode_control_msg(msg))
    wt.exchange()
    guard @wire.decode_control_msg(client.read(sid)[:]) is Some((reply, _)) else {
      fail("missing WebTransport response for request \{i}")
    }
    check_metadata_response(i, reply)
    assert_eq(wt.relay.is_publisher_bound(repair_test_track), i >= 2)
  }
  client.write(
    12UL,
    @wire.encode_control_msg(
      PublishDone(
        status_code=@wire.pub_done_track_ended,
        stream_count=0UL,
        reason=b"",
      ),
    ),
    fin=true,
  )
  wt.exchange()
  assert_false(wt.relay.is_publisher_bound(repair_test_track))
  assert_false(wt.peer.pc.closed)
}

///|
async test "QMUX namespace watches replay the snapshot, follow FIN and stop on reset" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let source = QmuxTestSocket::new()
  let viewer = QmuxTestSocket::new()
  let prefix : @wire.TrackNamespace = { parts: [b"room", b"test"], }
  let announced = repair_test_track.track_ns
  let suffix : @wire.TrackNamespace = { parts: [b"source"], }
  @async.with_task_group(group => {
    let publisher = group.spawn(() => {
      handle_ws_qmux_session_core(rt, ctx, source.adapter())
    })
    let watcher = group.spawn(() => {
      handle_ws_qmux_session_core(rt, ctx, viewer.adapter())
    })
    source.expect_setup()
    viewer.expect_setup()
    for sid in [0UL, 4UL] {
      source.request(
        PublishNamespace(request_id=sid, prefix=announced, params=[]),
        sid~,
      )
      assert_true(source.response(sid~) is RequestOk(..))
      if sid == 0UL {
        viewer.request(SubscribeNamespace(request_id=0UL, prefix~, params=[]))
        assert_true(viewer.response() is RequestOk(..))
      }
      assert_eq(viewer.response(), Namespace(suffix~, params=[]))
      assert_eq(rt.relay.list_announced_namespaces(prefix~), [announced])
      source.send(StreamData(stream_id=sid, fin=true, data=b""))
      assert_true(
        source.next() is StreamData(stream_id~, fin=true, data~) &&
        stream_id == sid &&
        data.is_empty(),
      )
      assert_eq(viewer.response(), NamespaceDone(suffix~))
      assert_true(rt.relay.list_announced_namespaces(prefix~).is_empty())
    }
    viewer.send(ResetStream(stream_id=0UL, code=@wire.reset_cancelled))
    assert_true(viewer.next() is ResetStream(stream_id=0UL, ..))
    source.request(
      PublishNamespace(request_id=8UL, prefix=announced, params=[]),
      sid=8UL,
    )
    assert_true(source.response(sid=8UL) is RequestOk(..))
    // This round trip must not have a stale NAMESPACE queued ahead of it.
    viewer.request(
      TrackStatus(request_id=4UL, track=repair_test_track, params=[]),
      sid=4UL,
    )
    check_metadata_response(0, viewer.response(sid=4UL))
    source.send(Close(code=0UL, reason=b""))
    viewer.send(Close(code=0UL, reason=b""))
    publisher.wait()
    watcher.wait()
  })
  assert_true(rt.relay.list_announced_namespaces(prefix~).is_empty())
  assert_true(rt.ws_peers.is_empty())
}

///|
async test "QMUX pause, resume and a filter over budget retire only the failed subscription" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let source = QmuxTestSocket::new()
  let viewer = QmuxTestSocket::new()
  let track = repair_test_track
  @async.with_task_group(group => {
    let publisher = group.spawn(() => {
      handle_ws_qmux_session_core(rt, ctx, source.adapter())
    })
    let subscriber = group.spawn(() => {
      handle_ws_qmux_session_core(rt, ctx, viewer.adapter())
    })
    source.expect_setup()
    viewer.expect_setup()
    source.request(
      Publish(request_id=0UL, track~, track_alias=1UL, params=[], track_properties=[]),
    )
    assert_true(source.response() is RequestOk(..))
    viewer.request(
      Publish(request_id=0UL, track~, track_alias=1UL, params=[], track_properties=[]),
    )
    assert_true(
      viewer.response() is RequestError(error_code~, ..) &&
      error_code == @wire.req_err_unavailable,
    )
    viewer.request(Subscribe(request_id=4UL, track~, params=[]), sid=4UL)
    assert_true(viewer.response(sid=4UL) is SubscribeOk(..))
    assert_eq(rt.relay.active_unpaused_subscribers(track), 1)
    for (id, paused, expected) in [(8UL, b'\x01', 0), (12UL, b'\x00', 1)] {
      viewer.request(
        RequestUpdate(request_id=id, params=[
          { ptype: @wire.param_paused, value: U8(paused), },
        ]),
        sid=4UL,
      )
      assert_true(viewer.response(sid=4UL) is RequestOk(..))
      assert_eq(rt.relay.active_unpaused_subscribers(track), expected)
    }
    let ranges : Array[@wire.FilterRange] = Array::makei(17, i => {
      let n = i.to_uint64() * 2UL
      { start: n, end_inclusive: n, }
    })
    let ptype = @wire.param_subgroup_filter
    let invalid = @wire.encode_range_filter({
      param_type: ptype,
      set_id: b'\x00',
      property_type: None,
      ranges,
      is_remove: false,
    })
    viewer.request(
      RequestUpdate(request_id=16UL, params=[
        { ptype, value: LenBytes(invalid), },
      ]),
      sid=4UL,
    )
    assert_true(
      viewer.response(sid=4UL) is RequestError(error_code~, ..) &&
      error_code == @wire.req_err_invalid_filter,
    )
    assert_true(
      viewer.response(sid=4UL) is PublishDone(status_code~, ..) &&
      status_code == @wire.pub_done_update_failed,
    )
    assert_eq(rt.relay.active_unpaused_subscribers(track), 0)
    assert_true(rt.relay.is_publisher_bound(track))
    viewer.request(Subscribe(request_id=20UL, track~, params=[]), sid=8UL)
    assert_true(viewer.response(sid=8UL) is SubscribeOk(..))
    viewer.send(ResetStream(stream_id=8UL, code=@wire.reset_cancelled))
    assert_true(viewer.next() is ResetStream(stream_id=8UL, ..))
    assert_eq(rt.relay.active_unpaused_subscribers(track), 0)
    viewer.send(Close(code=0UL, reason=b""))
    subscriber.wait()
    source.send(Close(code=0UL, reason=b""))
    publisher.wait()
  })
  assert_eq(rt.relay.external_peer_count(), 0)
}
