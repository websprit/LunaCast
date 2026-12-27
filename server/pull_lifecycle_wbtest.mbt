///|
fn RepairTestPeer::submit_subscription(
  viewer : RepairTestPeer,
  owner : RepairTestPeer,
  relay : @relay.RelayEngine,
  body : Bytes,
  samples : Array[UInt64],
) -> Unit raise {
  viewer.client.write(0UL, body, fin=false)
  for pkt in viewer.client.poll_out(90000L) {
    viewer.endpoint.recv(
      pkt,
      @socket.Addr::parse("127.0.0.1:9000"),
      91000L,
      wall=@async.now() / 1000L,
    )
  }
  viewer.pc.transport_bound = true
  viewer.pc.on_quic_session_wake(
    viewer.sess,
    1U.to_uint16(),
    relay,
    100000L,
    find_conn_by_peer=p => repair_test_find([owner, viewer], p),
    on_sub_ok_ms=ms => samples.push(ms),
  )
}

///|
fn RepairTestPeer::read_subscription_reply(
  viewer : RepairTestPeer,
  now : Int64,
) -> Bytes raise {
  while viewer.endpoint.poll_out(now) is Some((pkt, _)) {
    viewer.client.recv(pkt, now)
  }
  viewer.client.read(0UL)
}

///|
test "paused request cannot be acknowledged before upstream establishment" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let owner = RepairTestPeer::new(relay, cert)
  let viewer = RepairTestPeer::new(relay, cert)
  let samples = []
  assert_true(
    relay.publish_namespace(owner.pc.peer_id, repair_test_track.track_ns, _ => {
      ()
    }),
  )
  let body = @wire.encode_control_msg(
    Subscribe(request_id=0UL, track=repair_test_track, params=[
      { ptype: @wire.param_paused, value: U8(b'\x01'), },
    ]),
  )
  viewer.submit_subscription(owner, relay, body, samples)
  let ack = !viewer.read_subscription_reply(102000L).is_empty()
  let n = owner.pc.upstream_pulls.length()
  let bound = relay.is_publisher_bound(repair_test_track)
  assert_true(!ack && n == 1 && !bound && samples.is_empty())
  let sid = owner.pc.upstream_pulls[0].srv_bsid
  let response = @wire.encode_control_msg(
    SubscribeOk(track_alias=9UL, params=[], track_properties=[]),
  )
  owner.pc.moqt.on_bidi_stream_data(sid, response[:], false)
  owner.pull_dispatch(relay, [owner, viewer], 125UL, samples)
  assert_true(relay.is_publisher_bound(repair_test_track))
  assert_eq(samples, [25UL])
  let wire = viewer.read_subscription_reply(127000L)
  assert_true(@wire.decode_control_msg(wire[:]) is Some((SubscribeOk(..), _)))
  assert_eq(relay.active_unpaused_subscribers(repair_test_track), 0)
  assert_true(
    relay.update_subscription(viewer.pc.peer_id, 0UL, [
      { ptype: @wire.param_paused, value: U8(b'\x00'), },
    ]),
  )
  assert_eq(relay.active_unpaused_subscribers(repair_test_track), 1)
  assert_true(owner.pc.upstream_pulls.is_empty())
}

///|
test "announcement arriving after first upstream is established also receives a subscription" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let a = RepairTestPeer::new(relay, cert)
  let b = RepairTestPeer::new(relay, cert)
  let viewer = RepairTestPeer::new(relay, cert)
  let peers = [a, b, viewer]
  let samples = []
  let tr = repair_test_track
  assert_true(relay.publish_namespace(a.pc.peer_id, tr.track_ns, _ => ()))
  viewer.request_live(relay, peers, 100UL, samples)
  assert_eq(a.pc.upstream_pulls.length(), 1)
  let sid = a.pc.upstream_pulls[0].srv_bsid
  let response = @wire.encode_control_msg(
    SubscribeOk(track_alias=7UL, params=[], track_properties=[]),
  )
  a.pc.moqt.on_bidi_stream_data(sid, response[:], false)
  a.pull_dispatch(relay, peers, 150UL, samples)
  assert_true(relay.is_publisher_bound(tr))
  assert_eq(samples, [50UL])
  let announcement = @wire.encode_control_msg(
    PublishNamespace(request_id=0UL, prefix=tr.track_ns, params=[]),
  )
  b.pc.moqt.on_bidi_stream_data(0UL, announcement[:], false)
  b.pull_dispatch(relay, peers, 200UL, samples)
  let sends = b.pc.moqt.take_actions()
  let ack = sends.any(action => {
    action is WriteStream(0UL, data, _) &&
    @wire.decode_control_msg(data[:]) is Some((RequestOk(..), _))
  })
  let new_req = sends.any(action => {
    action is WriteStream(_, data, _) &&
    @wire.decode_control_msg(data[:]) is Some((Subscribe(..), _))
  })
  assert_true(ack && new_req && b.pc.upstream_pulls.length() == 1)
  let bid = b.pc.upstream_pulls[0].srv_bsid
  b.pc
  .pull_endpoint(b.sess, 210_000L)
  .match_announcement(relay, tr.track_ns, 210UL)
  assert_eq(b.pc.upstream_pulls.length(), 1)
  b.pc.moqt.on_bidi_stream_data(bid, response[:], false)
  b.pull_dispatch(relay, peers, 220UL, samples)
  assert_true(b.pc.upstream_pulls.is_empty())
  assert_true(a.pc.req_streams.any(r => r.1 is UpstreamSub(_, _, _)))
  assert_false(b.pc.req_streams.any(r => r.1 is UpstreamSub(_, _, _)))
  assert_true(relay.is_publisher_bound(tr))
  assert_eq(samples, [50UL])
  for t in [350UL, 1000UL, 1900UL, 3200UL] {
    for peer in peers {
      peer.pc.tick_rendezvous(
        peer.sess,
        relay,
        t.reinterpret_as_int64() * 1000L,
        find_conn_by_peer=p => repair_test_find(peers, p),
      )
    }
  }
  assert_true(b.pc.upstream_pulls.is_empty())
}

///|
test "explicit rendezvous timeout when an L2 lookup remains in flight" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let result : Array[UInt64] = []
  for l2 in [false, true] {
    let relay = @relay.RelayEngine::new()
    let viewer = RepairTestPeer::new(relay, cert)
    let params : Array[@wire.MessageParam] = [
      { ptype: @wire.param_rendezvous_timeout, value: VarInt(120UL), },
    ]
    let body = @wire.encode_control_msg(
      Subscribe(request_id=0UL, track=repair_test_track, params~),
    )
    viewer.client.write(0UL, body, fin=false)
    for pkt in viewer.client.poll_out(30_000L) {
      viewer.endpoint.recv(
        pkt,
        @socket.Addr::parse("127.0.0.1:9000"),
        31_000L,
        wall=@async.now() / 1000L,
      )
    }
    for ev in viewer.sess.take_events() {
      if ev is @driver.PeerEvent::Readable(0UL, data, fin) {
        viewer.pc.moqt.on_bidi_stream_data(0UL, data[:], fin)
      }
    }
    assert_true(
      viewer.pc.moqt
      .take_events()
      .any(ev => ev is RequestReceived(stream_id=0UL, ..)),
    )
    ignore(
      viewer.pc.execute_subscribe_once(
        viewer.sess,
        relay,
        0UL,
        0UL,
        repair_test_track,
        params,
        true,
        40000L,
        _ => l2,
        _ => None,
        _ => None,
      ),
    )
    assert_eq(viewer.pc.pending_rendezvous.length(), 1)
    viewer.pc.tick_rendezvous(viewer.sess, relay, 159_000L, on_local_sub_miss=_ =>
      l2)
    assert_eq(viewer.pc.pending_rendezvous.length(), 1)
    viewer.pc.tick_rendezvous(viewer.sess, relay, 160_000L, on_local_sub_miss=_ =>
      l2)
    assert_eq(viewer.pc.pending_rendezvous.length(), 0)
    while viewer.endpoint.poll_out(180_000L) is Some((pkt, _)) {
      viewer.client.recv(pkt, 180_000L)
    }
    let data = viewer.client.read(0UL)
    guard @wire.decode_control_msg(data[:])
      is Some((RequestError(error_code~, ..), _)) else {
      fail("missing wire response")
    }
    result.push(error_code)
  }
  assert_eq(result, [@wire.req_err_timeout, @wire.req_err_timeout])
}

///|
test "a negative response from a live publisher does not consume the remaining rendezvous window" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let a = RepairTestPeer::new(relay, cert)
  let viewer = RepairTestPeer::new(relay, cert)
  let peers = [a, viewer]
  let ns = repair_test_track.track_ns
  assert_true(relay.publish_namespace(a.pc.peer_id, ns, _ => ()))
  let request = @wire.encode_control_msg(
    Subscribe(request_id=0UL, track=repair_test_track, params=[
      { ptype: @wire.param_rendezvous_timeout, value: VarInt(4000UL), },
    ]),
  )
  viewer.pc.moqt.on_bidi_stream_data(0UL, request[:], false)
  viewer.pull_dispatch(relay, peers, 100UL, [])
  let sid = a.pc.upstream_pulls[0].srv_bsid
  let miss = @wire.encode_control_msg(
    RequestError(
      error_code=@wire.req_err_does_not_exist,
      retry_interval_ms=0UL,
      reason=b"missing",
      details=[],
    ),
  )
  a.pc.moqt.on_bidi_stream_data(sid, miss[:], true)
  a.pull_dispatch(relay, peers, 200UL, [])
  assert_eq(viewer.pc.pending_rendezvous.length(), 1)
  let pending = viewer.pc.pending_rendezvous[0]
  assert_eq(pending.deadline_ms, 4100UL)
  assert_false(pending.ready(relay, viewer.pc.peer_id, 400UL, _ => false))
  assert_true(a.pc.upstream_pulls.is_empty())
  assert_true(relay.subscription_track(viewer.pc.peer_id, 0UL) is None)
}

///|
/// The upstream response and group zero can be coalesced in the same driver
/// wake. The authenticated alias must be installed before delivering data.
test "first object and upstream response in the same QUIC wake" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let a = RepairTestPeer::new(relay, cert)
  let b = RepairTestPeer::new(relay, cert)
  let peers = [a, b]
  let tr = repair_test_track
  assert_true(relay.publish_namespace(a.pc.peer_id, tr.track_ns, _ => ()))
  b.request_live(relay, peers, 40UL, [])
  let sid = a.pc.upstream_pulls[0].srv_bsid
  while a.endpoint.poll_out(44000L) is Some((pkt, _)) {
    a.client.recv(pkt, 44000L)
  }
  let ok = @wire.encode_control_msg(
    SubscribeOk(track_alias=9UL, params=[], track_properties=[]),
  )
  let data = Buffer()
  let writer = @wire.SubgroupWriter::new({
    has_properties: false,
    subgroup_id_mode: Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 9UL,
    group_id: 0UL,
    subgroup_id: 0UL,
    priority: b'\x40',
  })
  writer.write_header(data)
  writer.write_object(data, 0UL, b""[:], b"head"[:])
  a.client.write(sid, ok, fin=false)
  a.client.write(6UL, data.to_bytes(), fin=true)
  for pkt in a.client.poll_out(50000L) {
    a.endpoint.recv(
      pkt,
      @socket.Addr::parse("127.0.0.1:9000"),
      51000L,
      wall=@async.now() / 1000L,
    )
  }
  a.pc.transport_bound = true
  let seen = []
  a.pc.on_quic_session_wake(
    a.sess,
    1U.to_uint16(),
    relay,
    53000L,
    on_object_ingested=(_, o) => seen.push(o.payload.to_owned()),
    find_conn_by_peer=p => repair_test_find(peers, p),
  )
  assert_true(relay.is_publisher_bound(tr))
  assert_eq(seen, [b"head"])
}

///|
test "shared pull observes each viewer deadline including an ACK on the boundary" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for tick in [false, true] {
    let relay = @relay.RelayEngine::new()
    let owner = RepairTestPeer::new(relay, cert)
    let short = RepairTestPeer::new(relay, cert)
    let long = RepairTestPeer::new(relay, cert)
    let peers = [owner, short, long]
    let samples = []
    let tr = repair_test_track
    assert_true(relay.publish_namespace(owner.pc.peer_id, tr.track_ns, _ => ()))
    for (viewer, timeout) in [(short, 120UL), (long, 800UL)] {
      let req = @wire.encode_control_msg(
        Subscribe(request_id=0UL, track=tr, params=[
          { ptype: @wire.param_rendezvous_timeout, value: VarInt(timeout), },
        ]),
      )
      viewer.pc.moqt.on_bidi_stream_data(0UL, req[:], false)
      viewer.pull_dispatch(relay, peers, 100UL, samples)
    }
    assert_eq(owner.pc.upstream_pulls.length(), 1)
    assert_eq(owner.pc.upstream_pulls[0].waiters.length(), 2)
    if tick {
      owner.pc.tick_upstream_pulls(owner.sess, relay, 220_000L, p => {
        repair_test_find(peers, p)
      })
    }
    let sid = owner.pc.upstream_pulls[0].srv_bsid
    let response = @wire.encode_control_msg(
      SubscribeOk(track_alias=7UL, params=[], track_properties=[]),
    )
    owner.pc.moqt.on_bidi_stream_data(sid, response[:], false)
    owner.pull_dispatch(relay, peers, 220UL, samples)
    assert_eq(samples, [120UL])
    assert_true(short.pc.req_streams.is_empty())
    assert_true(relay.subscription_track(short.pc.peer_id, 0UL) is None)
    assert_true(relay.subscription_track(long.pc.peer_id, 0UL) == Some(tr))
    assert_true(relay.is_publisher_bound(tr))
  }
}

///|
test "local peer cleanup during shutdown cannot race GOAWAY in either direction" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for source_left in [true, false] {
    for stopping in [false, true] {
      let (rt, source, sid) = live_sibling_pull_fixture(cert)
      let viewer = RepairTestPeer::new(rt.relay, cert)
      let track = repair_test_track
      rt.peer_to_cid[viewer.pc.peer_id] = b"viewer"
      rt.conns[b"viewer"] = viewer.pc
      rt.sess_refs[b"viewer"] = viewer.sess
      let body = @wire.encode_control_msg(
        Subscribe(request_id=0UL, track~, params=[]),
      )
      viewer.submit_subscription(source, rt.relay, body, [])
      let ack = viewer.read_subscription_reply(102000L)
      assert_true(
        @wire.decode_control_msg(ack[:]) is Some((SubscribeOk(..), _)),
      )
      rt.release_sibling_subscription(8UL, 110000L)
      let before = source.pc.moqt.open_request_streams()
      assert_true(before > 0)
      assert_true(rt.relay.is_publisher_bound(track))
      if stopping {
        rt.stop()
      }
      assert_eq(rt.trigger_local_goaway("", 120000L), 2)
      let gone = if source_left { source.pc } else { viewer.pc }
      rt.peer_to_cid.remove(gone.peer_id)
      rt.cleanup_dead_peer(new_mirror_ctx(), gone, 130000L)
      assert_true(rt.relay.peer_stats(gone.peer_id) is None)
      assert_false(rt.relay.is_publisher_bound(track))
      if source_left {
        let message = viewer.read_subscription_reply(132000L)
        if stopping {
          assert_true(message.is_empty())
        } else {
          assert_true(
            @wire.decode_control_msg(message[:]) is Some((PublishDone(..), _)),
          )
        }
      } else {
        assert_false(source.pc.req_streams.any(entry => entry.0 == sid))
        assert_eq(
          source.pc.moqt.open_request_streams(),
          if stopping {
            before
          } else {
            before - 1
          },
        )
      }
    }
  }
}

///|
test "last viewer timeout immediately releases all pending candidates" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let a = RepairTestPeer::new(relay, cert)
  let b = RepairTestPeer::new(relay, cert)
  let viewer = RepairTestPeer::new(relay, cert)
  let peers = [a, b, viewer]
  let tr = repair_test_track
  for peer in [a, b] {
    assert_true(relay.publish_namespace(peer.pc.peer_id, tr.track_ns, _ => ()))
  }
  let req = @wire.encode_control_msg(
    Subscribe(request_id=0UL, track=tr, params=[
      { ptype: @wire.param_rendezvous_timeout, value: VarInt(120UL), },
    ]),
  )
  viewer.pc.moqt.on_bidi_stream_data(0UL, req[:], false)
  viewer.pull_dispatch(relay, peers, 100UL, [])
  for owner in [a, b] {
    assert_eq(owner.pc.upstream_pulls.length(), 1)
  }
  for owner in [a, b] {
    owner.pc.tick_upstream_pulls(owner.sess, relay, 220_000L, p => {
      repair_test_find(peers, p)
    })
  }
  assert_true(viewer.pc.req_streams.is_empty())
  assert_true(viewer.pc.pending_rendezvous.is_empty())
  for owner in [a, b] {
    assert_true(owner.pc.upstream_pulls.is_empty())
  }
  assert_true(relay.subscription_track(viewer.pc.peer_id, 0UL) is None)
}

///|
test "L2 announcement matches preserve slot generation and reject malformed addresses" {
  let peer : @relay.PeerId = { key: { idx: 73, gen: 0xFFFFFFFFU, }, }
  let body = announcement_body(peer, b"track")
  guard decode_announcement(73U, body[:]) is Some((id, track)) else {
    fail("missing owner")
  }
  assert_eq(id, peer)
  assert_eq(track.to_owned(), b"track")
  assert_true(decode_announcement(0x80000000U, body[:]) is None)
  assert_true(decode_announcement(73U, b"\x00"[:]) is None)
  let excessive = Buffer()
  @wire.write_varint(excessive, 0x100000000UL)
  excessive.write_byte(b'\x00')
  assert_true(decode_announcement(73U, excessive.to_bytes()[:]) is None)
}

///|
test "an upstream connection loss ends its L2 sinks even without PUBLISH_DONE" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for replaced in [false, true] {
    let rt = fetch_test_worker(b'\x01')
    let source = RepairTestPeer::new(rt.relay, cert)
    let pc = source.pc
    let owner = pc.peer_id
    rt.peer_to_cid[owner] = b"source"
    rt.conns[b"source"] = pc
    rt.sess_refs[b"source"] = source.sess
    let track = repair_test_track
    assert_true(rt.relay.publish_namespace(owner, track.track_ns, _ => ()))
    let reply = rt.subscribe_sibling(track, 1UL, 10000L).unwrap().unwrap()
    let sid = pc.upstream_pulls[0].srv_bsid
    let raw = @wire.encode_control_msg(
      SubscribeOk(track_alias=5UL, params=[], track_properties=[]),
    )
    pc.moqt.on_bidi_stream_data(sid, raw[:], false)
    source.pull_dispatch(rt.relay, [source], 18UL, [])
    assert_true(reply.try_get() is Some(Ok(_)))
    assert_true(pc.req_streams.any(entry => entry.1 is UpstreamSub(_, _, 5UL)))
    assert_true(pc.published_tracks.is_empty())
    let sink : SiblingSubSink = {
      peer_slot: b'\x02',
      track_slot: 1U,
      tx_queue: @async.Queue(kind=Blocking(4)),
      queued_frames: 1,
      active: true,
      final_status: None,
    }
    assert_true(sink.tx_queue.try_put(b"last object"))
    rt.sibling_sinks[@relay.encode_track_key(track)] = [sink]
    rt.sibling_sink_count = 1
    if replaced {
      let next = rt.relay.add_peer().unwrap()
      assert_true(rt.relay.register_publisher(next, track, 8UL) is Some(_))
    }
    rt.peer_to_cid.remove(owner)
    rt.cleanup_dead_peer(new_mirror_ctx(), pc, 100_000L)
    assert_eq(rt.relay.is_publisher_bound(track), replaced)
    assert_eq(sink.active, replaced)
    assert_eq(sink.tx_queue.try_get(), Some(b"last object"))
    if replaced {
      assert_eq(sink.final_status, None)
      assert_eq(sink.tx_queue.try_get(), None)
    } else {
      assert_eq(sink.final_status, Some(@wire.pub_done_going_away))
      assert_eq(sink.tx_queue.try_get(), Some(b""))
      assert_eq(sink.tx_queue.try_get(), None)
    }
  }
}
