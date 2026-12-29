///|
test "FETCH releases an outstanding proxy if the viewer leaves or a mandatory property is unsupported" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for disconnected in [true, false] {
    let (relay, up, down, fp) = new_forward_fetch(cert)
    let peers = [up, down]
    up.send(relay, peers, fp, complete=false)
    if disconnected {
      assert_true(relay.remove_peer(down.pc.peer_id))
      up.accept(relay, [up], fp)
      assert_true(down.control_replies(0UL, 120000L).is_empty())
    } else {
      let reply = @wire.encode_control_msg(
        RequestOk(params=[], track_properties=[IntPair(0x4000UL, 9UL)]),
      )
      up.pc.moqt.on_bidi_stream_data(fp.srv_bsid, reply[:], true)
      up.dispatch(relay, peers)
      guard down.control_replies(0UL, 120000L)
        is [RequestError(error_code~, details~, ..)] else {
        fail("missing FETCH extension rejection")
      }
      assert_eq(error_code, @wire.req_err_unsupported_extension)
      assert_eq(details, [
        IntPair(@wire.err_detail_unsupported_property, 0x4000UL),
      ])
    }
    assert_true(up.pc.upstream_fetches.is_empty())
    assert_false(fp.responded)
    assert_true(fp.down_uni_sid is None)
    assert_eq(down.sess.buffered(3UL), 0UL)
  }
}

///|
test "interrupted namespace pulls clear waiters before OK and unbind the track after OK" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let track = repair_test_track
  for accepted in [false, true] {
    let relay = @relay.RelayEngine::new()
    let origin = RepairTestPeer::new(relay, cert)
    let viewer = RepairTestPeer::new(relay, cert)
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
    let sid = origin.pc.upstream_pulls[0].srv_bsid
    assert_true(origin.control_replies(sid, 60000L) is [Subscribe(..)])
    if accepted {
      ignore(
        origin.exchange_control(
          relay,
          sid,
          SubscribeOk(track_alias=3UL, params=[], track_properties=[]),
          70000L,
          others=[viewer],
        ),
      )
      assert_true(viewer.control_replies(0UL, 80000L) is [SubscribeOk(..)])
      assert_true(relay.is_publisher_bound(track))
    }
    origin.pc.moqt.on_stream_reset(sid, code=@wire.reset_cancelled)
    origin.dispatch(relay, [origin, viewer], us=100000L)
    assert_true(origin.pc.upstream_pulls.is_empty())
    assert_true(origin.pc.find_req_stream(sid) is None)
    assert_false(relay.is_publisher_bound(track))
    let messages = viewer.control_replies(0UL, 130000L)
    if accepted {
      assert_true(messages is [PublishDone(..)])
    } else {
      assert_true(messages is [RequestError(..)])
    }
    assert_true(relay.subscription_track(viewer.pc.peer_id, 0UL) is None)
  }
}
