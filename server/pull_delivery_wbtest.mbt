///|
test "QUIC direct PUBLISH and namespace pull deliver updates and terminal signals on the right stream" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let track = repair_test_track
  for mode in ["direct", "pull", "goaway"] {
    let relay = @relay.RelayEngine::new()
    let origin = RepairTestPeer::new(relay, cert)
    let viewer = RepairTestPeer::new(relay, cert)
    let peers = [origin, viewer]
    let find = p => repair_test_find(peers, p)
    let pulled = mode != "direct"
    let sid = if pulled { 1UL } else { 0UL }
    let lp : @wire.MessageParam = {
      ptype: @wire.param_largest_object,
      value: Loc({ group: 18UL, object: 10UL, }),
    }
    let expires : @wire.MessageParam = {
      ptype: @wire.param_expires,
      value: VarInt(10000UL),
    }
    if pulled {
      let ack = origin.exchange_control(
        relay,
        0UL,
        PublishNamespace(request_id=0UL, prefix=track.track_ns, params=[]),
        50000L,
      )
      assert_true(ack is [RequestOk(..)])
      assert_true(
        viewer
        .exchange_control(
          relay,
          0UL,
          Subscribe(request_id=0UL, track~, params=[]),
          80000L,
          others=[origin],
        )
        .is_empty(),
      )
      let request = origin.control_replies(sid, 90000L)
      assert_true(request is [Subscribe(request_id=1UL, ..)])
      assert_eq(origin.pc.upstream_pulls.length(), 1)
      let pull = origin.pc.upstream_pulls[0]
      let mut shared = false
      dispatch_upstream_action(
        SubscribeUpstream(
          peer=origin.pc.peer_id,
          track_id=pull.track_id,
          track~,
          filter=pull.filter,
        ),
        95000L,
        95UL,
        find,
        relay,
        ws_peers=Map([]),
        on_opened_pull=other => shared = physical_equal(pull, other),
      )
      assert_true(shared)
      assert_eq(origin.pc.upstream_pulls.length(), 1)
      let res = origin.exchange_control(
        relay,
        sid,
        SubscribeOk(track_alias=3UL, params=[expires, lp], track_properties=[]),
        100000L,
        others=[viewer],
      )
      assert_true(res.is_empty())
      let sub = viewer.control_replies(0UL, 110000L)
      guard sub is [SubscribeOk(params~, ..)] else {
        fail("missing downstream SUBSCRIBE_OK")
      }
      assert_true(params.contains(lp) && params.contains(expires))
      assert_eq(relay.query_track_status(track), Some(Some((18UL, 10UL))))
      assert_true(origin.pc.upstream_pulls.is_empty())
    } else {
      assert_true(
        origin.exchange_control(
          relay,
          0UL,
          Publish(request_id=0UL, track~, track_alias=3UL, params=[], track_properties=[]),
          50000L,
        )
        is [RequestOk(..)],
      )
      assert_true(
        viewer.exchange_control(
          relay,
          0UL,
          Subscribe(request_id=0UL, track~, params=[]),
          80000L,
          others=[origin],
        )
        is [SubscribeOk(..)],
      )
    }
    let tid = relay.find_track(track).unwrap()
    assert_eq(relay.track_subscriber_count(tid), 1)
    assert_true(relay.is_publisher_bound(track))
    let update : @wire.MessageParam = {
      ptype: @wire.param_new_group_request,
      value: VarInt(20UL),
    }
    dispatch_upstream_action(
      RequestNewGroupUpstream(
        peer=origin.pc.peer_id,
        track_id=tid,
        track~,
        requested_group=20UL,
      ),
      130000L,
      130UL,
      find,
      relay,
      ws_peers=Map([]),
    )
    let received = origin.control_replies(sid, 131000L)
    assert_true(
      received is [RequestUpdate(params=[p], ..)] && p == update,
      msg=mode,
    )
    ignore(
      origin.exchange_control(
        relay,
        sid,
        RequestOk(params=[], track_properties=[]),
        140000L,
        others=[viewer],
      ),
    )
    let pause : @wire.MessageParam = {
      ptype: @wire.param_paused,
      value: U8(b'\x01'),
    }
    let notify = @wire.ControlMsg::PublishStateNotify(params=[pause])
    ignore(
      origin.exchange_control(relay, sid, notify, 150000L, others=[viewer]),
    )
    assert_true(relay.is_upstream_paused(tid))
    assert_eq(viewer.control_replies(0UL, 161000L), [notify])
    let end = if mode == "goaway" {
      @wire.ControlMsg::Goaway(new_session_uri=b"", timeout_ms=1UL)
    } else {
      @wire.ControlMsg::PublishDone(
        status_code=@wire.pub_done_track_ended,
        stream_count=0UL,
        reason=b"retired",
      )
    }
    ignore(
      origin.exchange_control(
        relay,
        sid,
        end,
        180000L,
        others=[viewer],
        fin=mode != "goaway",
      ),
    )
    let reply = viewer.control_replies(0UL, 191000L)
    guard reply is [PublishDone(status_code~, reason~, ..)] else {
      fail("lost terminal notice for \{mode}")
    }
    if mode == "goaway" {
      assert_eq(status_code, @wire.pub_done_going_away)
    } else {
      assert_eq(status_code, @wire.pub_done_track_ended)
      assert_eq(reason, b"retired")
    }
    assert_true(origin.pc.find_req_stream(sid) is None)
    assert_false(relay.is_publisher_bound(track))
    assert_false(relay.has_active_subs(track))
    assert_false(viewer.pc.closed || origin.pc.closed)
  }
}

///|
test "pull failure after SUBSCRIBE_OK removes waiters and leaves a concurrent local owner intact" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for reason in ["extension", "conflict", "limit"] {
    let relay = @relay.RelayEngine::new()
    let origin = RepairTestPeer::new(relay, cert)
    let viewer = RepairTestPeer::new(relay, cert)
    let peers = [origin, viewer]
    let track = repair_test_track
    let samples = []
    assert_true(
      relay.publish_namespace(origin.pc.peer_id, track.track_ns, _ => ()),
    )
    assert_true(
      viewer
      .exchange_control(
        relay,
        0UL,
        Subscribe(request_id=0UL, track~, params=[]),
        50000L,
        others=[origin],
      )
      .is_empty(),
    )
    let pull = origin.pc.upstream_pulls[0]
    let props : Array[@wire.KeyValuePair] = []
    if reason == "extension" {
      props.push(IntPair(0x4000UL, 77UL))
    } else if reason == "conflict" {
      let other = relay.add_peer().unwrap()
      ignore(relay.register_publisher(other, track, 4UL, kind=Video).unwrap())
    } else {
      for i in 0..<max_req_streams_per_conn {
        origin.pc.req_streams.push(
          (4UL * i.to_uint64(), SubSubscribe(2UL * i.to_uint64())),
        )
      }
    }
    let ok = @wire.encode_control_msg(
      SubscribeOk(track_alias=3UL, params=[], track_properties=props),
    )
    origin.pc.moqt.on_bidi_stream_data(pull.srv_bsid, ok[:], false)
    origin.pull_dispatch(relay, peers, 120UL, samples)
    assert_true(samples.is_empty(), msg=reason)
    assert_true(origin.pc.upstream_pulls.is_empty())
    assert_true(relay.subscription_track(viewer.pc.peer_id, 0UL) is None)
    assert_eq(relay.is_publisher_bound(track), reason == "conflict")
    let response = viewer.control_replies(0UL, 150000L)
    guard response is [RequestError(error_code~, ..)] else {
      fail("missing error for \{reason}")
    }
    assert_eq(
      error_code,
      if reason == "extension" {
        @wire.req_err_unsupported_extension
      } else {
        @wire.req_err_excessive_load
      },
    )
  }
}
