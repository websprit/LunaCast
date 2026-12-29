///|
async test "QMUX refuses new requests at capacity and accepts a retry on the same socket" {
  let rt = fetch_test_worker(b'\x00')
  let socket = QmuxTestSocket::new()
  let track = repair_test_track
  let prefix = track.track_ns
  @async.with_task_group(group => {
    let wp = socket.open(rt, new_mirror_ctx(), group)
    for i in 0..<max_req_streams_per_conn {
      let sid = 64UL + i.to_uint64() * 4UL
      wp.req_streams.push((sid, SubSubscribe(sid)))
    }
    let messages : Array[@wire.ControlMsg] = [
      Publish(request_id=0UL, track~, track_alias=2UL, params=[], track_properties=[]),
      PublishNamespace(request_id=4UL, prefix~, params=[]),
      SubscribeNamespace(request_id=8UL, prefix~, params=[]),
    ]
    for i, msg in messages {
      let sid = i.to_uint64() * 4UL
      socket.request(msg, sid~)
      guard socket.response(sid~) is RequestError(error_code~, ..) else {
        fail("overloaded peer accepted another request")
      }
      assert_eq(error_code, @wire.req_err_excessive_load)
    }
    assert_false(rt.relay.is_publisher_bound(track))
    assert_true(wp.published_prefixes.is_empty())
    assert_eq(wp.req_streams.length(), max_req_streams_per_conn)
    wp.req_streams.clear()
    socket.request(
      SubscribeTracks(request_id=12UL, prefix~, params=[]),
      sid=12UL,
    )
    assert_true(
      socket.response(sid=12UL) is RequestError(error_code~, ..) &&
      error_code == @wire.req_err_not_supported,
    )
    socket.request(
      PublishNamespace(request_id=16UL, prefix~, params=[]),
      sid=16UL,
    )
    assert_true(socket.response(sid=16UL) is RequestOk(..))
    assert_eq(wp.published_prefixes, [prefix])
    socket.finish()
  })
  assert_true(rt.ws_peers.is_empty())
  assert_eq(rt.relay.external_peer_count(), 0)
}

///|
async test "a QMUX viewer retries a transient cascade miss and receives a terminal refusal once" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let socket = QmuxTestSocket::new()
  let track = repair_test_track
  @async.with_task_group(group => {
    let wp = socket.open(rt, ctx, group)
    socket.request(
      Subscribe(request_id=0UL, track~, params=[
        { ptype: @wire.param_rendezvous_timeout, value: VarInt(5000UL), },
      ]),
    )
    @async.with_timeout(3000, () => {
      while wp.pending_rendezvous.is_empty() {
        @async.sleep(2)
      }
    })
    let wait = wp.pending_rendezvous[0]
    wait.is_cascade_wait = true
    rt.fail_all_cascade_waits(
      ctx,
      track,
      @wire.req_err_unavailable,
      b"offline",
      l2_refusal=false,
    )
    assert_false(wait.is_cascade_wait)
    assert_true(wait.retry_ms > 0UL)
    rt.new_subscription_source(track.track_ns)
    assert_eq(wait.retry_ms, 0UL)
    wait.is_cascade_wait = true
    rt.fail_all_cascade_waits(ctx, track, @wire.req_err_unauthorized, b"denied")
    assert_true(wp.pending_rendezvous.is_empty())
    guard socket.response() is RequestError(error_code~, reason~, ..) else {
      fail("missing final refusal")
    }
    assert_eq(error_code, @wire.req_err_unauthorized)
    assert_eq(reason, b"denied")
    assert_false(rt.has_cascade_consumers(track))
    socket.request(TrackStatus(request_id=4UL, track~, params=[]), sid=4UL)
    assert_true(
      socket.response(sid=4UL) is RequestError(error_code~, ..) &&
      error_code == @wire.req_err_does_not_exist,
    )
    socket.finish()
  })
}
