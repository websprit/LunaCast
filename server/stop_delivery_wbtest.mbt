///|
test "STOP_SENDING releases one media slot and disconnect retires the remaining diagnostics" {
  let rt = fetch_test_worker(b'\x00')
  let relay = rt.relay
  let owner = relay.add_peer().unwrap()
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let viewer = RepairTestPeer::new(relay, cert)
  let pc = viewer.pc
  let trace = MediaTrace::new()
  pc.media_trace = Some(trace)
  pc.observe_media(viewer.sess)
  ignore(relay.register_publisher(owner, pump_video, 3UL, kind=Video).unwrap())
  assert_true(relay.subscribe(pc.peer_id, 8UL, pump_video) is Ok(..))
  for gid in [1UL, 2UL] {
    let now = 100UL + gid
    let chunk = pump_chunk(gid, true)
    assert_eq(relay.on_object_chunk(owner, chunk, now), 1)
    pc.pump_media_out(viewer.sess, relay, now)
  }
  assert_eq(pc.out_uni.length(), 2)
  let first = pc.out_uni[0].quic_sid
  let last = pc.out_uni[1].quic_sid
  assert_eq(trace.streams.length(), 2)
  pc.on_peer_stopped(viewer.sess, relay, first, @wire.reset_cancelled, 120000L)
  assert_eq(pc.out_uni.length(), 1)
  assert_eq(pc.out_uni[0].quic_sid, last)
  assert_false(trace.streams.contains(first))
  assert_true(trace.streams.contains(last))
  assert_eq(relay.peer_stats(pc.peer_id).unwrap().active_streams, 1)
  rt.cleanup_dead_peer(new_mirror_ctx(), pc, 130000L)
  assert_true(trace.streams.is_empty())
  assert_true(relay.peer_stats(pc.peer_id) is None)
}

///|
test "pending stops stay bounded and stopping a critical HTTP/3 stream closes the connection" {
  let wt = WtBridge::new()
  let { pc, sess, .. } = wt.peer
  ignore(wt.connect(0UL))
  wt.setup(0UL)
  for i in 1..<(max_req_streams_per_conn + 2) {
    pc.on_peer_stopped(
      sess,
      wt.relay,
      i.to_uint64() * 4UL,
      @wire.reset_cancelled,
      wt.clock,
    )
  }
  assert_eq(pc.stopped_bidi.length(), max_req_streams_per_conn)
  assert_eq(pc.stopped_bidi[0], 8UL)
  pc.on_peer_stopped(sess, wt.relay, 8UL, @wire.reset_cancelled, wt.clock)
  assert_eq(pc.stopped_bidi[0], 8UL)
  assert_false(pc.closed)
  pc.on_peer_stopped(sess, wt.relay, 3UL, @wire.reset_cancelled, wt.clock)
  assert_true(pc.closed)
  assert_false(sess.is_active())
}

///|
async test "only a matching and current publication requests a liveness probe on the QMUX owner" {
  let rt = session_test_worker(b'\x00')
  let claims = session_test_peer(rt).stream_grants[0].claims
  let key : RoomTrackKey = { room: "test", uid: "alice", name: "video-360p", }
  let socket = QmuxTestSocket::new()
  @async.with_task_group(group => {
    let wp = socket.open(rt, new_mirror_ctx(), group)
    wp.req_streams.push((0UL, PubTrack(key.to_track(), 1UL)))
    assert_true(record_grant_in_list(wp.stream_grants, 0UL, claims))
    rt.probe_room_publisher(wp.peer_id, key, 0L, 1000000L)
    assert_false(wp.probe_requested)
    rt.probe_room_publisher(
      wp.peer_id,
      { ..key, room: "another", },
      1L,
      1100000L,
    )
    assert_false(wp.probe_requested)
    rt.probe_room_publisher(wp.peer_id, key, 1L, 1200000L)
    assert_true(wp.probe_requested)
    assert_eq(socket.closed, 0)
    socket.finish()
  })
}

///|
test "a transiently unreachable publisher allows exactly one retry of the same keyframe request" {
  let relay = @relay.RelayEngine::new()
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let publisher = RepairTestPeer::new(relay, cert)
  let viewer = relay.add_peer().unwrap()
  let reply = publisher.exchange_control(
    relay,
    0UL,
    Publish(request_id=0UL, track=pump_video, track_alias=3UL, params=[], track_properties=[
      IntPair(@wire.prop_dynamic_groups, 1UL),
    ]),
    50_000L,
  )
  assert_true(reply is [RequestOk(..)])
  assert_true(relay.subscribe(viewer, 0UL, pump_video) is Ok(..))
  let request : @wire.MessageParam = {
    ptype: @wire.param_new_group_request,
    value: VarInt(11UL),
  }
  let mut attempts = 0
  for online in [false, true, true] {
    assert_true(
      relay.update_subscription(viewer, 0UL, [request], on_upstream=act => {
        attempts += 1
        dispatch_upstream_action(
          act,
          80_000L,
          80UL,
          pid => if online { repair_test_find([publisher], pid) } else { None },
          relay,
          ws_peers=Map([]),
        )
      }),
    )
  }
  assert_eq(attempts, 2)
  assert_true(
    publisher.control_replies(0UL, 90_000L) is [RequestUpdate(params=[p], ..)] &&
    p == request,
  )
}
