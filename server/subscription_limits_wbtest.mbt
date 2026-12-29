///|
fn viewer_auth_params() -> Array[@wire.MessageParam] raise {
  let claims = build_jwt_claims(
    subject="viewer",
    jti="limit-fixture",
    root="room/test",
    sub_prefixes=["*"],
    generation=1L,
    exp_sec=@async.now() / 1000L + 3600L,
  )
  let raw = sign_hs256_jwt(claims, b"session-local-test-fixture-32bytes"[:])
  let token = @wire.encode_auth_token(
    UseValue(token_type=0UL, token_value=@cluster.string_to_utf8_bytes(raw)),
  )
  [{ ptype: @wire.param_authorization_token, value: LenBytes(token), }]
}

///|
test "QUIC request updates recheck a revoked credential and drop only the affected subscription" {
  let rt = session_test_worker(b'\x00')
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=4)
  let sub = RepairTestPeer::new(rt.relay, cert, auth=rt.auth)
  let owner = rt.relay.add_peer().unwrap()
  let track = repair_test_track
  let tid = rt.relay.register_publisher(owner, track, 3UL).unwrap()
  let prefix = track.track_ns
  let unauthorized : Array[@wire.ControlMsg] = [
    PublishNamespace(request_id=0UL, prefix~, params=[]),
    SubscribeNamespace(request_id=4UL, prefix~, params=[]),
    SubscribeTracks(request_id=8UL, prefix~, params=[]),
    TrackStatus(request_id=12UL, track~, params=[]),
  ]
  for i, msg in unauthorized {
    let result = sub.exchange_control(
      rt.relay,
      i.to_uint64() * 4UL,
      msg,
      100000L + i.to_int64() * 20000L,
    )
    assert_true(result is [RequestError(..)])
  }
  assert_true(sub.pc.req_streams.is_empty())
  let result = sub.exchange_control(
    rt.relay,
    16UL,
    Subscribe(request_id=16UL, track~, params=viewer_auth_params()),
    200000L,
  )
  assert_true(result is [SubscribeOk(..)])
  assert_eq(rt.relay.track_subscriber_count(tid), 1)
  assert_eq(sub.pc.stream_grants.length(), 1)
  rt.auth.revoke_jti("limit-fixture")
  let update = sub.exchange_control(
    rt.relay,
    16UL,
    RequestUpdate(request_id=20UL, params=[]),
    220000L,
  )
  assert_true(
    update is [RequestError(..), PublishDone(status_code~, ..)] &&
    status_code == @wire.pub_done_update_failed,
  )
  assert_true(sub.pc.req_streams.is_empty())
  assert_true(sub.pc.stream_grants.is_empty())
  assert_eq(rt.relay.track_subscriber_count(tid), 0)
  assert_true(rt.relay.is_publisher_bound(track))
  assert_false(sub.pc.closed)
}

///|
async test "QMUX request updates retire the stream and authorization after revocation" {
  let rt = session_test_worker(b'\x00')
  let track = repair_test_track
  let owner = rt.relay.add_peer().unwrap()
  let tid = rt.relay.register_publisher(owner, track, 3UL).unwrap()
  let viewer = QmuxTestSocket::new()
  @async.with_task_group(group => {
    let peer = viewer.open(rt, new_mirror_ctx(), group)
    viewer.request(
      Subscribe(request_id=0UL, track~, params=viewer_auth_params()),
    )
    assert_true(viewer.response() is SubscribeOk(..))
    assert_eq(rt.relay.track_subscriber_count(tid), 1)
    rt.auth.revoke_jti("limit-fixture")
    viewer.request(RequestUpdate(request_id=4UL, params=[]))
    assert_true(viewer.response() is RequestError(..))
    assert_true(
      viewer.response() is PublishDone(status_code~, ..) &&
      status_code == @wire.pub_done_update_failed,
    )
    assert_true(peer.stream_grants.is_empty())
    assert_true(peer.req_streams.is_empty())
    assert_eq(rt.relay.track_subscriber_count(tid), 0)
    viewer.finish()
  })
}

///|
test "QUIC rolls back a subscriber when streams or upstream credit are exhausted" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for mode in ["full", "upstream", "duplicate", "closed"] {
    let relay = @relay.RelayEngine::new()
    let owner = RepairTestPeer::new(relay, cert, credit=0UL)
    let viewer = RepairTestPeer::new(relay, cert)
    let track = repair_test_track
    if mode == "upstream" {
      assert_true(
        relay.publish_namespace(owner.pc.peer_id, track.track_ns, _ => ()),
      )
    } else {
      ignore(relay.register_publisher(owner.pc.peer_id, track, 3UL).unwrap())
    }
    if mode == "full" {
      for i in 0..<max_req_streams_per_conn {
        viewer.pc.req_streams.push(
          (i.to_uint64() * 4UL + 1UL, SubSubscribe(i.to_uint64() + 1UL)),
        )
      }
    }
    if mode == "closed" {
      // A locally closed lane cannot carry the acknowledgement.
      assert_true(
        viewer.pc.execute_subscribe_once(
          viewer.sess,
          relay,
          0UL,
          0UL,
          track,
          [],
          true,
          100000L,
          _ => false,
          _ => None,
          _ => None,
        ),
      )
      assert_true(viewer.pc.req_streams.is_empty())
    } else if mode == "duplicate" {
      assert_true(relay.subscribe(viewer.pc.peer_id, 0UL, track) is Ok(..))
      viewer.request_live(relay, [owner, viewer], 100UL, [])
      assert_true(viewer.pc.closed)
      assert_eq(relay.subscription_track(viewer.pc.peer_id, 0UL), Some(track))
      continue
    } else {
      let result = viewer.exchange_control(
        relay,
        0UL,
        Subscribe(request_id=0UL, track~, params=[]),
        100000L,
        others=[owner],
      )
      assert_true(
        result is [RequestError(error_code~, ..)] &&
        error_code == @wire.req_err_excessive_load,
        msg=mode,
      )
      assert_false(viewer.pc.closed)
    }
    assert_true(relay.subscription_track(viewer.pc.peer_id, 0UL) is None)
    assert_true(owner.pc.upstream_pulls.is_empty())
  }
}

///|
test "QUIC fill updates use their own request id and reject an invalid filter without retaining media" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let owner = relay.add_peer().unwrap()
  let track = repair_test_track
  let tid = relay.register_publisher(owner, track, 3UL).unwrap()
  ignore(relay.on_object_chunk(owner, repair_test_chunk(), 40UL))
  let viewer = RepairTestPeer::new(relay, cert)
  let first = viewer.exchange_control(
    relay,
    0UL,
    Subscribe(request_id=0UL, track~, params=[]),
    100000L,
  )
  assert_true(first is [SubscribeOk(..)])
  let params : Array[@wire.MessageParam] = [
    {
      ptype: @wire.param_fill_parameters,
      value: Nested([repair_test_params()[0]]),
    },
  ]
  let fill = viewer.exchange_control(
    relay,
    0UL,
    RequestUpdate(request_id=4UL, params~),
    120000L,
  )
  assert_true(fill is [RequestOk(..)])
  let bytes = viewer.client.read(3UL)
  assert_true(
    @wire.parse_uni_stream_header(bytes[:]) is Some((FetchStream(4UL), _)),
  )
  let ptype = @wire.param_subgroup_filter
  let data = @wire.encode_range_filter({
    param_type: ptype,
    set_id: b'\x00',
    property_type: None,
    is_remove: false,
    ranges: Array::makei(17, i => {
      let n = i.to_uint64() * 2UL
      { start: n, end_inclusive: n, }
    }),
  })
  let rejected = viewer.exchange_control(
    relay,
    0UL,
    RequestUpdate(request_id=8UL, params=[{ ptype, value: LenBytes(data), }]),
    140000L,
  )
  assert_true(
    rejected is [RequestError(error_code~, ..), PublishDone(status_code~, ..)] &&
    error_code == @wire.req_err_invalid_filter &&
    status_code == @wire.pub_done_update_failed,
  )
  assert_eq(relay.track_subscriber_count(tid), 0)
  assert_true(viewer.pc.req_streams.is_empty())
  assert_false(viewer.pc.closed)
}

///|
test "rendezvous capacity is bounded and implicit misses preserve DOES_NOT_EXIST" {
  let moqt = @session.MoqtSession::new(Server)
  let pending = []
  for i in 0..<(max_rendezvous_per_conn + 1) {
    let id = i.to_uint64() * 4UL
    assert_true(
      hold_subscription(
        moqt,
        pending,
        id,
        id,
        repair_test_track,
        [],
        10UL,
        true,
      ),
    )
  }
  assert_eq(pending.length(), max_rendezvous_per_conn)
  assert_eq(pending[0].timeout_code(), @wire.req_err_does_not_exist)
  assert_false(
    hold_subscription(moqt, [], 0UL, 0UL, repair_test_track, [], 10UL, false),
  )
}
