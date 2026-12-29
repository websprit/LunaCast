///|
let start_at_origin : @wire.LocationFilter = {
  filter_type: @wire.loc_filter_absolute_start,
  start_group: 0UL,
  start_object: 0UL,
  end_group_delta: 0UL,
  end_object: 0UL,
}

///|
test "QUIC releases an unencodable pull without consuming a request ID or installing a waiter" {
  let rt = fetch_test_worker(b'\x00')
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let peer = RepairTestPeer::new(rt.relay, cert)
  let endpoint = peer.pc.pull_endpoint(peer.sess, 50000L)
  let tid = @relay.TrackId::invalid()
  let invalid = { ..repair_test_track, name: b"", }
  let rid = peer.pc.moqt.next_request_id()
  assert_true(endpoint.start_pull(tid, invalid, start_at_origin, 50UL) is None)
  assert_true(peer.pc.upstream_pulls.is_empty())
  assert_eq(peer.pc.moqt.next_request_id(), rid)
  let extra = endpoint
    .start_pull(tid, repair_test_track, start_at_origin, 51UL, additional=true)
    .unwrap()
  assert_false(
    add_pull_waiter(extra, {
      peer: rt.relay.add_peer().unwrap(),
      stream: 0UL,
      request: 0UL,
      tx_alias: 1UL,
      include_props: false,
      started_ms: 52UL,
      sibling: None,
      retry: None,
    }),
  )
  assert_true(extra.waiters.is_empty())
  assert_eq(peer.pc.upstream_pulls.length(), 1)
  peer.pc.closed = true
  assert_true(
    endpoint.start_pull(tid, repair_test_track, start_at_origin, 53UL) is None,
  )
  assert_eq(peer.pc.upstream_pulls.length(), 1)
}

///|
test "publisher retries are bounded by both the route budget and the original deadline" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for expired in [false, true] {
    let relay = @relay.RelayEngine::new()
    let owner = RepairTestPeer::new(relay, cert)
    let viewer = RepairTestPeer::new(relay, cert)
    let ns = repair_test_track.track_ns
    let peers = [owner, viewer]
    assert_true(relay.publish_namespace(owner.pc.peer_id, ns, _ => ()))
    viewer.request_live(relay, peers, 40UL, [])
    let pull = owner.pc.upstream_pulls[0]
    // Each announcement belongs to a peer that has no live transport.
    for _ in 0..<max_pull_candidates {
      assert_true(
        relay.publish_namespace(relay.add_peer().unwrap(), ns, _ => ()),
      )
    }
    let now = pull.deadline_ms.reinterpret_as_int64() * 1000L
    let find = fn(p) { repair_test_find(peers, p) }
    let mut lookups = 0
    pull.ask_publishers(
      relay,
      if expired {
        now
      } else {
        now - 1000L
      },
      p => {
        lookups += 1
        find(p)
      },
      {},
    )
    if expired {
      assert_eq(lookups, 0)
      assert_eq(pull.routes.tried.length(), 1)
    } else {
      assert_eq(lookups, max_pull_candidates - 1)
      assert_eq(pull.routes.tried.length(), max_pull_candidates)
      assert_eq(pull.routes.refusal, @wire.req_err_excessive_load)
    }
    assert_eq(pull.routes.active.length(), 1)
    assert_eq(pull.waiters.length(), 1)
    assert_eq(pull.routes.primary, owner.pc.peer_id)
  }
}

///|
async test "QMUX keeps the primary pull when a parallel publisher refuses the request" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let track = repair_test_track
  let a = QmuxTestSocket::new()
  let b = QmuxTestSocket::new()
  let viewer = QmuxTestSocket::new()
  @async.with_task_group(group => {
    let first = a.open(rt, ctx, group)
    let announce = @wire.PublishNamespace(
      request_id=0UL,
      prefix=track.track_ns,
      params=[],
    )
    a.request(announce)
    assert_true(a.response() is RequestOk(..))
    let sub = viewer.open(rt, ctx, group)
    viewer.request(
      Subscribe(request_id=0UL, track~, params=[
        {
          ptype: @wire.param_location_filter,
          value: LocFilter(start_at_origin),
        },
      ]),
    )
    guard a.response(sid=1UL) is Subscribe(params~, ..) else {
      fail("expected primary pull")
    }
    assert_true(
      params is [{ value: LocFilter(f), .. }] &&
      f.filter_type == @wire.loc_filter_none,
    )
    let pull = first.upstream_pulls[0]
    assert_eq(pull.filter, start_at_origin)
    let second = b.open(rt, ctx, group)
    b.request(announce)
    assert_true(b.response() is RequestOk(..))
    let find = fn(p : @relay.PeerId) { rt.find_conn_by_peer(p) }
    let started_us = pull.started_ms.reinterpret_as_int64() * 1000L
    pull.ask_publishers(rt.relay, started_us, find, rt.ws_peers)
    assert_true(b.response(sid=1UL) is Subscribe(..))
    assert_eq(pull.routes.active.length(), 2)
    assert_false(
      pull.retry(
        second.peer_id,
        rt.ws_peers,
        rt.relay,
        started_us,
        find,
        silent=true,
      ),
    )
    b.request(
      RequestError(
        error_code=@wire.req_err_unavailable,
        retry_interval_ms=0UL,
        reason=b"busy",
        details=[],
      ),
      sid=1UL,
    )
    @async.with_timeout(2000, () => {
      while !second.upstream_pulls.is_empty() {
        @async.sleep(1)
      }
    })
    assert_eq(pull.routes.active.length(), 1)
    assert_eq(pull.routes.primary, first.peer_id)
    assert_eq(pull.waiters.length(), 1)
    a.request(
      SubscribeOk(track_alias=3UL, params=[], track_properties=[]),
      sid=1UL,
    )
    assert_true(viewer.response() is SubscribeOk(..))
    assert_eq(rt.relay.subscription_track(sub.peer_id, 0UL), Some(track))
    viewer.finish()
    a.finish()
    b.finish()
  })
  assert_eq(rt.relay.external_peer_count(), 0)
}

///|
async test "QMUX pull rejection leaves no pending entry or out-of-range stream ID" {
  let rt = fetch_test_worker(b'\x00')
  let socket = QmuxTestSocket::new()
  @async.with_task_group(group => {
    let peer = socket.open(rt, new_mirror_ctx(), group)
    let endpoint = peer.pull_endpoint()
    let tid = @relay.TrackId::invalid()
    let invalid = { ..repair_test_track, name: b"", }
    assert_true(endpoint.start_pull(tid, invalid, start_at_origin, 1UL) is None)
    assert_true(peer.upstream_pulls.is_empty())
    peer.next_srv_bidi = 0x4000_0000_0000_0001UL
    assert_true(
      endpoint.start_pull(tid, repair_test_track, start_at_origin, 2UL) is None,
    )
    assert_true(peer.upstream_pulls.is_empty())
    assert_eq(peer.next_srv_bidi, 0x4000_0000_0000_0001UL)
    socket.finish()
  })
}
