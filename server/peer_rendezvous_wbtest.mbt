///|
test "worker wakeups resolve local and mesh waiters exactly once or share a namespace pull" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let track = repair_test_track
  let req = @wire.Subscribe(request_id=0UL, track~, params=[
    { ptype: @wire.param_rendezvous_timeout, value: VarInt(1000UL), },
  ])
  for mode in ["bound", "namespace", "closed"] {
    let rt = fetch_test_worker(b'\x00')
    let ctx = new_mirror_ctx()
    let viewers = [
      RepairTestPeer::new(rt.relay, cert),
      RepairTestPeer::new(rt.relay, cert, mesh=true),
    ]
    for peer in viewers {
      peer.attach_worker(rt)
      assert_true(peer.exchange_control(rt.relay, 0UL, req, 98_000L).is_empty())
      assert_eq(peer.pc.pending_rendezvous.length(), 1)
    }
    rt.wake_all_rendezvous(ctx, 170_000L)
    assert_eq(rt.sub_setup_hist.sum_ms, 0UL)
    let owner = RepairTestPeer::new(rt.relay, cert)
    owner.attach_worker(rt)
    if mode == "namespace" {
      assert_true(
        rt.relay.publish_namespace(owner.pc.peer_id, track.track_ns, _ => ()),
      )
    } else {
      if mode == "closed" {
        viewers[1].pc.closed = true
      }
      ignore(rt.relay.register_publisher(owner.pc.peer_id, track, 3UL).unwrap())
    }
    rt.wake_all_rendezvous(ctx, 180_000L)
    rt.wake_all_rendezvous(ctx, 185_000L)
    if mode == "namespace" {
      assert_eq(owner.pc.upstream_pulls.length(), 1)
      let pull = owner.pc.upstream_pulls[0]
      assert_eq(pull.waiters.length(), 2)
      assert_eq(rt.relay.track_subscriber_count(pull.track_id), 2)
      assert_eq(rt.sub_setup_hist.sum_ms, 0UL)
      for peer in viewers {
        assert_true(peer.pc.pending_rendezvous.is_empty())
        assert_true(peer.control_replies(0UL, 190_000L).is_empty())
      }
    } else {
      assert_true(owner.pc.upstream_pulls.is_empty())
      let active = if mode == "closed" { 1 } else { 2 }
      assert_eq(rt.sub_setup_hist.sum_ms, 80UL * active.to_uint64())
      assert_eq(
        rt.relay.track_subscriber_count(rt.relay.find_track(track).unwrap()),
        active,
      )
      for peer in viewers {
        let messages = peer.control_replies(0UL, 190_000L)
        if peer.pc.closed {
          assert_true(messages.is_empty())
        } else {
          assert_true(messages is [SubscribeOk(..)])
          assert_true(peer.pc.pending_rendezvous.is_empty())
        }
      }
    }
  }
}

///|
test "a matching announcement during rendezvous starts a pull before a concrete track exists" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for mode in ["exact", "prefix", "expired", "cancelled", "no wait"] {
    let relay = @relay.RelayEngine::new()
    let owner = RepairTestPeer::new(relay, cert)
    let viewer = RepairTestPeer::new(relay, cert)
    let peers = [owner, viewer]
    let samples = []
    let ns = repair_test_track.track_ns
    let params : Array[@wire.MessageParam] = if mode == "no wait" {
      []
    } else {
      [{ ptype: @wire.param_rendezvous_timeout, value: VarInt(1000UL), }]
    }
    let request = @wire.encode_control_msg(
      Subscribe(request_id=0UL, track=repair_test_track, params~),
    )
    viewer.pc.moqt.on_bidi_stream_data(0UL, request[:], false)
    viewer.pull_dispatch(relay, peers, 100UL, samples)
    let tick = fn(ms : Int64) {
      viewer.pc.tick_rendezvous(viewer.sess, relay, ms * 1000L, find_conn_by_peer=peer => {
        repair_test_find(peers, peer)
      })
    }
    if mode == "no wait" {
      assert_true(viewer.pc.pending_rendezvous.is_empty())
    } else {
      assert_eq(viewer.pc.pending_rendezvous.length(), 1)
    }
    assert_true(
      relay.publish_namespace(
        owner.pc.peer_id,
        { parts: [b"room", b"unrelated"], },
        _ => (),
      ),
    )
    tick(200L)
    assert_true(owner.pc.upstream_pulls.is_empty())
    if mode == "cancelled" {
      viewer.pc.moqt.on_stream_reset(0UL)
      viewer.pull_dispatch(relay, peers, 350UL, samples)
    }
    let prefix : @wire.TrackNamespace = if mode == "prefix" {
      { parts: [b"room", b"test"], }
    } else {
      ns
    }
    assert_true(relay.publish_namespace(owner.pc.peer_id, prefix, _ => ()))
    tick(if mode == "expired" { 1100L } else { 470L })
    assert_true(viewer.pc.pending_rendezvous.is_empty())
    assert_true(samples.is_empty())
    if mode == "exact" || mode == "prefix" {
      assert_eq(owner.pc.upstream_pulls.length(), 1)
      let sid = owner.pc.upstream_pulls[0].srv_bsid
      let response = @wire.encode_control_msg(
        SubscribeOk(track_alias=1UL, params=[], track_properties=[]),
      )
      owner.pc.moqt.on_bidi_stream_data(sid, response[:], false)
      owner.pull_dispatch(relay, peers, 510UL, samples)
      assert_eq(samples, [410UL])
      assert_true(relay.is_publisher_bound(repair_test_track))
    } else {
      assert_true(owner.pc.upstream_pulls.is_empty())
      assert_true(relay.subscription_track(viewer.pc.peer_id, 0UL) is None)
    }
  }
}

///|
/// Exercise the QMUX reader, wakeups and writer with a real MOQT client SETUP.
/// The publisher appears only after the adapter has parked the subscription.
async test "QMUX waits for an announced publisher and retains the explicit deadline on refusal" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for available in [true, false] {
    let rt = fetch_test_worker(b'\x00')
    let ctx = new_mirror_ctx()
    let owner = RepairTestPeer::new(rt.relay, cert)
    rt.peer_to_cid[owner.pc.peer_id] = b"pub"
    rt.conns[b"pub"] = owner.pc
    rt.sess_refs[b"pub"] = owner.sess
    let client = @session.MoqtSession::new(Client, transport=WebTransport)
    let req = @wire.encode_control_msg(
      Subscribe(request_id=0UL, track=repair_test_track, params=[
        { ptype: @wire.param_rendezvous_timeout, value: VarInt(2000UL), },
      ]),
    )
    let q : @async.Queue[WsRxEvent] = @async.Queue(kind=Blocking(8))
    let feed = fn(frame : QmuxFrame) {
      ignore(q.try_put(Frame(encode_qmux_frame(frame))) catch { _ => false })
    }
    feed(StreamData(stream_id=2UL, fin=false, data=client.build_setup()))
    let replies : Array[Bytes] = []
    let adapter : WsTransportAdapter = {
      recv_ev: () => q.get(),
      send_binary: buf => {
        match decode_qmux_frame(buf) {
          Some(StreamData(stream_id=3UL, ..)) =>
            feed(StreamData(stream_id=0UL, fin=false, data=req))
          Some(StreamData(stream_id=0UL, data~, ..)) if !data.is_empty() => {
            replies.push(data)
            feed(ResetStream(stream_id=2UL, code=@wire.reset_cancelled))
          }
          _ => ()
        }
        true
      },
      send_close: (_, _) => (),
      ping: () => true,
      close: () => (),
    }
    let setup_times = []
    @async.with_timeout(3000, () => {
      @async.with_task_group(group => {
        group.spawn_bg(() => handle_ws_qmux_session_core(rt, ctx, adapter))
        while !rt.ws_peers.values().any(w => w.pending_rendezvous.length() == 1) {
          @async.sleep(1)
        }
        assert_true(
          rt.relay.publish_namespace(
            owner.pc.peer_id,
            repair_test_track.track_ns,
            _ => (),
          ),
        )
        while owner.pc.upstream_pulls.is_empty() {
          @async.sleep(1)
        }
        let pull = owner.pc.upstream_pulls[0]
        assert_eq(pull.waiters.length(), 1)
        assert_true(replies.is_empty())
        let reply = @wire.encode_control_msg(
          if available {
            SubscribeOk(track_alias=7UL, params=[], track_properties=[])
          } else {
            RequestError(
              error_code=@wire.req_err_does_not_exist,
              retry_interval_ms=0UL,
              reason=b"absent",
              details=[],
            )
          },
        )
        owner.pc.moqt.on_bidi_stream_data(pull.srv_bsid, reply[:], !available)
        owner.pull_dispatch(
          rt.relay,
          [owner],
          pull.started_ms + 7UL,
          setup_times,
          ws=rt,
        )
      })
    })
    assert_eq(replies.length(), 1)
    if available {
      assert_true(
        @wire.decode_control_msg(replies[0][:]) is Some((SubscribeOk(..), _)),
      )
      assert_eq(setup_times.length(), 1)
    } else {
      assert_true(
        @wire.decode_control_msg(replies[0][:])
        is Some((RequestError(error_code~, ..), _)) &&
        error_code == @wire.req_err_timeout,
      )
      assert_true(setup_times.is_empty())
    }
    assert_true(rt.ws_peers.is_empty())
    assert_true(owner.pc.upstream_pulls.is_empty())
  }
}
