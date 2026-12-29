///|
/// Drive an established connection through the QUIC endpoint. Both the
/// request and the reply go through the actual MOQT stream parser.
fn RepairTestPeer::exchange_control(
  self : RepairTestPeer,
  relay : @relay.RelayEngine,
  sid : UInt64,
  msg : @wire.ControlMsg,
  now : Int64,
  others~ : Array[RepairTestPeer] = [],
  fin~ : Bool = false,
) -> Array[@wire.ControlMsg] raise {
  let wire = @wire.encode_control_msg(msg)
  self.client.write(sid, wire, fin~)
  for packet in self.client.poll_out(now) {
    self.endpoint.recv(
      packet,
      @socket.Addr::parse("127.0.0.1:9000"),
      now + 1000L,
      wall=@async.now() / 1000L,
    )
  }
  self.pc.transport_bound = true
  let peers = [self] + others
  self.pc.on_quic_session_wake(self.sess, 1, relay, now + 2000L, find_conn_by_peer=p => {
    repair_test_find(peers, p)
  })
  self.control_replies(sid, now + 3000L)
}

///|
fn RepairTestPeer::control_replies(
  self : RepairTestPeer,
  sid : UInt64,
  now : Int64,
) -> Array[@wire.ControlMsg] raise {
  while self.endpoint.poll_out(now) is Some((pkt, _)) {
    self.client.recv(pkt, now)
  }
  let bytes = self.client.read(sid)
  let result = []
  let mut offset = 0
  while offset < bytes.length() {
    guard @wire.decode_control_msg(bytes[offset:]) is Some((msg, n)) && n > 0 else {
      fail("invalid control stream \{sid} at \{offset}")
    }
    offset += n
    result.push(msg)
  }
  result
}

///|
test "mesh SETUP requires a distinct node and an admissible hop count" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let options = [
    [],
    @cascade.build_mesh_setup_options(1, b'\x00'),
    @cascade.build_mesh_setup_options(2, b'\xff'),
    @cascade.build_mesh_setup_options(2, b'\x00'),
  ]
  for i, extra_options in options {
    let relay = @relay.RelayEngine::new()
    let peer = RepairTestPeer::new(relay, cert, mesh=true, bind_setup=false)
    ignore(peer.pc.moqt.build_setup())
    let setup = @session.MoqtSession::new(Client).build_setup(extra_options~)
    peer.pc.moqt.on_uni_stream_data(2UL, setup[:], false, _ => ())
    peer.dispatch(relay, [peer])
    assert_eq(peer.pc.closed, i != 3)
  }
}

///|
test "a deferred SUBSCRIBE_TRACKS child preserves priority or rolls back if the viewer is no longer ready" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let track = repair_test_track
  let prefix : @wire.TrackNamespace = { parts: [b"room", b"test"], }
  let priority : @wire.MessageParam = {
    ptype: @wire.param_subscriber_priority,
    value: U8(b'\x11'),
  }
  for mode in ["ready", "full", "retired", "gone", "draining"] {
    let relay = @relay.RelayEngine::new()
    let viewer = RepairTestPeer::new(relay, cert)
    let parent = viewer.exchange_control(
      relay,
      0UL,
      SubscribeTracks(request_id=0UL, prefix~, params=[priority]),
      100000L,
    )
    assert_true(parent is [RequestOk(..)])
    let pending = []
    let tid = relay
      .register_publisher(relay.add_peer().unwrap(), track, 3UL, on_downstream=dc => {
        pending.push(dc)
      })
      .unwrap()
    assert_eq(pending.length(), 1)
    assert_eq(relay.track_subscriber_count(tid), 1)
    match mode {
      "full" =>
        for i in 1..<max_req_streams_per_conn {
          viewer.pc.req_streams.push(
            (i.to_uint64() * 4UL, SubSubscribe(i.to_uint64())),
          )
        }
      "retired" => ignore(viewer.pc.remove_req_stream(0UL))
      "draining" => {
        let go = @wire.encode_control_msg(
          Goaway(new_session_uri=b"", timeout_ms=2000UL),
        )
        viewer.pc.moqt.on_uni_stream_data(2UL, go[:], false, _ => ())
        assert_true(viewer.pc.moqt.peer_goaway_received())
      }
      _ => ()
    }
    let peers = if mode == "gone" { [] } else { [viewer] }
    deliver_downstream_ctrl_to_peer(
      pending[0],
      110000L,
      p => repair_test_find(peers, p),
      relay,
    )
    if mode == "ready" {
      guard viewer.control_replies(1UL, 120000L) is [Publish(params~, ..)] else {
        fail("missing delayed publication")
      }
      assert_true(params.contains(priority))
      assert_eq(relay.track_subscriber_count(tid), 1)
    } else {
      assert_eq(relay.track_subscriber_count(tid), 0, msg=mode)
      if mode == "full" || mode == "draining" {
        assert_true(
          viewer.control_replies(0UL, 120000L) is [PublishSkipped(..)],
        )
      }
    }
  }
}

///|
test "SUBSCRIBE_TRACKS acknowledges the parent, publishes or skips a bound child and reclaims subscriptions" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let track = repair_test_track
  let prefix : @wire.TrackNamespace = { parts: [b"room", b"test"], }
  for credit in [8UL, 0UL] {
    let relay = @relay.RelayEngine::new()
    let owner = relay.add_peer().unwrap()
    let tid = relay.register_publisher(owner, track, 3UL).unwrap()
    ignore(relay.on_object_chunk(owner, repair_test_chunk(), 50UL))
    let viewer = RepairTestPeer::new(relay, cert, credit~)
    let reply = viewer.exchange_control(
      relay,
      0UL,
      SubscribeTracks(request_id=0UL, prefix~, params=[]),
      100000L,
    )
    assert_true(viewer.pc.find_req_stream(0UL) is Some(SubTracks(0UL, _, _)))
    if credit > 0UL {
      assert_true(reply is [RequestOk(..)])
      guard viewer.control_replies(1UL, 110000L)
        is [Publish(track=bound, params~, ..)] else {
        fail("missing child PUBLISH")
      }
      assert_eq(bound, track)
      assert_true(params.any(p => p.ptype == @wire.param_subscribe_tracks_id))
      assert_true(params.any(p => p.ptype == @wire.param_largest_object))
      assert_eq(relay.track_subscriber_count(tid), 1)
    } else {
      guard reply is [RequestOk(..), PublishSkipped(suffix~, name~)] else {
        fail("missing PUBLISH_SKIPPED")
      }
      assert_eq(suffix.parts, [b"source"])
      assert_eq(name, track.name)
      assert_eq(relay.track_subscriber_count(tid), 0)
    }
    viewer.pc.moqt.on_stream_reset(0UL)
    viewer.dispatch(relay, [viewer], us=130000L)
    assert_true(viewer.pc.find_req_stream(0UL) is None)
    assert_true(
      viewer.pc.req_streams.is_empty(),
      msg="child streams left after parent reset",
    )
    assert_eq(relay.track_subscriber_count(tid), 0)
  }
}

///|
test "QUIC namespace watch replays existing announcements and follows another publisher" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let viewer = RepairTestPeer::new(relay, cert)
  let owner = RepairTestPeer::new(relay, cert)
  let prefix : @wire.TrackNamespace = { parts: [b"room", b"test"], }
  let ns = repair_test_track.track_ns
  assert_true(relay.publish_namespace(owner.pc.peer_id, ns, _ => ()))
  let initial = viewer.exchange_control(
    relay,
    0UL,
    SubscribeNamespace(request_id=0UL, prefix~, params=[]),
    100000L,
  )
  assert_true(
    initial is [RequestOk(..), Namespace(suffix={ parts: [b"source"], }, ..)],
  )
  let extra : @wire.TrackNamespace = { parts: [b"room", b"test", b"other"], }
  let added = owner.exchange_control(
    relay,
    0UL,
    PublishNamespace(request_id=0UL, prefix=extra, params=[]),
    120000L,
    others=[viewer],
  )
  assert_true(added is [RequestOk(..)])
  assert_true(
    viewer.control_replies(0UL, 130000L)
    is [Namespace(suffix={ parts: [b"other"], }, ..)],
  )
  let wrong = owner.exchange_control(
    relay,
    0UL,
    RequestUpdate(request_id=4UL, params=[]),
    140000L,
  )
  assert_true(
    wrong is [RequestError(error_code~, ..)] &&
    error_code == @wire.req_err_not_supported,
  )
  owner.pc.moqt.on_stream_reset(0UL)
  owner.dispatch(relay, [viewer, owner], us=160000L)
  assert_true(
    viewer.control_replies(0UL, 170000L)
    is [NamespaceDone(suffix={ parts: [b"other"], })],
  )
  assert_true(owner.pc.published_prefixes.is_empty())
}

///|
test "QUIC publication and namespace limits leave only the admitted bindings" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let track = repair_test_track
  let other = { ..track, name: b"other", }
  for full in [false, true] {
    let config = {
      ..@relay.RelayConfig::default(),
      max_published_tracks_per_peer: 1,
      max_namespaces_per_peer: 1,
    }
    let relay = @relay.RelayEngine::new(config~)
    let peer = RepairTestPeer::new(relay, cert)
    let first = peer.exchange_control(
      relay,
      0UL,
      Publish(request_id=0UL, track~, track_alias=2UL, params=[], track_properties=[]),
      100000L,
    )
    assert_true(first is [RequestOk(..)])
    let ns = peer.exchange_control(
      relay,
      4UL,
      PublishNamespace(request_id=4UL, prefix=track.track_ns, params=[]),
      120000L,
    )
    assert_true(ns is [RequestOk(..)])
    if full {
      // A peer can also own server-initiated streams outside the inbound stream limit.
      for i in 2..<max_req_streams_per_conn {
        peer.pc.req_streams.push(
          (i.to_uint64() * 4UL + 1UL, SubSubscribe(i.to_uint64())),
        )
      }
    }
    let prefix : @wire.TrackNamespace = { parts: [b"abc"], }
    let requests : Array[@wire.ControlMsg] = [
      Publish(request_id=8UL, track=other, track_alias=3UL, params=[], track_properties=[]),
      PublishNamespace(request_id=12UL, prefix~, params=[]),
      SubscribeNamespace(request_id=16UL, prefix~, params=[]),
      SubscribeTracks(request_id=20UL, prefix~, params=[]),
    ]
    for i, request in requests {
      let reply = peer.exchange_control(
        relay,
        8UL + i.to_uint64() * 4UL,
        request,
        140000L + i.to_int64() * 20000L,
      )
      assert_true(reply is [RequestError(..)], msg="expected rejection \{i}")
    }
    assert_false(relay.is_publisher_bound(other))
    assert_eq(peer.pc.published_tracks, [track])
    assert_eq(peer.pc.published_prefixes, [track.track_ns])
    assert_false(peer.pc.closed)
  }
}
