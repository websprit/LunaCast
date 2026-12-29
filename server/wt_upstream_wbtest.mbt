///|
test "WT binds an upstream alias before media in the same wake and releases the viewer after a reset" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for reset in [false, true] {
    let wt = WtBridge::new()
    let track = repair_test_track
    let origin = wt.peer
    let viewer = RepairTestPeer::new(wt.relay, cert)
    assert_eq(wt.connect(0UL), @http3.response("200", [], b""))
    wt.setup(0UL)
    let header = @webtransport_h3.encode_bidi_stream_header(0UL)
    let announce = @wire.encode_control_msg(
      PublishNamespace(request_id=0UL, prefix=track.track_ns, params=[]),
    )
    origin.client.write(4UL, header + announce)
    wt.exchange()
    assert_true(
      @wire.decode_control_msg(origin.client.read(4UL)[:])
      is Some((RequestOk(..), _)),
    )
    assert_true(
      viewer
      .exchange_control(
        wt.relay,
        0UL,
        Subscribe(request_id=0UL, track~, params=[]),
        wt.clock,
        others=[origin],
      )
      .is_empty(),
    )
    wt.clock += 5000L
    wt.exchange(others=[viewer])
    let req = origin.client.read(1UL)
    assert_true(req.length() > header.length())
    assert_eq(req[:header.length()].to_owned(), header)
    assert_true(
      @wire.decode_control_msg(req[header.length():])
      is Some((Subscribe(..), _)),
    )
    assert_eq(origin.pc.upstream_pulls.length(), 1)
    let ok = @wire.encode_control_msg(
      SubscribeOk(track_alias=7UL, params=[], track_properties=[]),
    )
    if reset {
      // A stream must have opened its send side before QUIC can reset it.
      origin.client.write(1UL, ok[:1].to_owned())
      wt.exchange(others=[viewer])
      assert_eq(origin.pc.upstream_pulls.length(), 1)
      origin.client.sender.abandon(1UL, @webtransport_h3.wt_app_code_to_h3(0U))
    } else {
      origin.client.write(1UL, ok)
      let dg = Buffer()
      @wire.encode_datagram_raw(
        dg,
        7UL,
        41UL,
        0UL,
        false,
        128,
        true,
        false,
        0UL,
        b""[:],
        b"first"[:],
      )
      assert_true(
        origin.client.send_datagram(
          @webtransport_h3.encode_datagram(0UL, dg.to_bytes()[:]),
        ),
      )
    }
    wt.exchange(others=[viewer])
    let reply = viewer.control_replies(0UL, wt.clock)
    assert_false(origin.pc.closed)
    assert_true(
      origin.pc.upstream_pulls.is_empty(),
      msg="pending after reset=\{reset} reqs=\{origin.pc.moqt.open_request_streams()} replies=\{reply.length()}",
    )
    if reset {
      assert_true(reply is [RequestError(..)])
      assert_true(wt.relay.subscription_track(viewer.pc.peer_id, 0UL) is None)
      assert_true(wt.objects.is_empty())
    } else {
      assert_true(reply is [SubscribeOk(..)])
      assert_true(wt.relay.is_publisher_bound(track))
      assert_eq(wt.objects, [(41UL, b"first")])
    }
  }
}

///|
test "duplicate HTTP/3 control streams and a lost MOQT control stream close the right layer" {
  let h3 = WtBridge::new()
  h3.peer.client.write(6UL, @http3.control([]))
  h3.exchange()
  assert_true(h3.peer.pc.closed)
  let wt = WtBridge::new()
  ignore(wt.connect(0UL))
  wt.setup(0UL)
  wt.peer.client.write(6UL, b"", fin=true)
  wt.exchange()
  assert_true(wt.peer.pc.moqt.state() is Closed(_))
  assert_eq(wt.peer.pc.wt.unwrap().active_session_count(), 0)
  let relay = @relay.RelayEngine::new()
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let raw = RepairTestPeer::new(relay, cert)
  raw.pc.moqt.on_stream_reset(2UL)
  raw.pc.flush_moqt(raw.sess, 60_000L)
  assert_true(raw.pc.moqt.state() is Closed(_))
  assert_false(raw.sess.is_active())
}
