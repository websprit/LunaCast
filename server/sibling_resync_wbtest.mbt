///|
async test "worker replacement invalidates an in-flight replay and resends the live room and namespace to the new endpoint" {
  let cfg = lifecycle_config().with_overrides(workers=2, worker_slot=b'\x01')
  let sender = WorkerRuntime::new(cfg)
  defer sender.close_l2_ctrl_conns()
  let receiver = WorkerRuntime::new(cfg.with_overrides(worker_slot=b'\x00'))
  let publisher = session_test_peer(sender)
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"test", b"alice"], },
    name: b"video-360p",
  }
  publisher.published_tracks.push(tr)
  publisher.req_streams.push((4UL, PubTrack(tr, 1UL)))
  ignore(sender.relay.register_publisher(publisher.peer_id, tr, 1UL).unwrap())
  sender.on_sfu_track_published(publisher.peer_id, tr, 1_000_000L)
  sender.local_published_ns[lease_key(tr.track_ns)] = tr.track_ns
  assert_true(sender.has_remaining_local_ns(tr.track_ns))
  let catalog = @msf.room_catalog_track(b"test")
  // Only worker zero publishes the synthesized catalog.
  assert_false(sender.has_remaining_local_ns(catalog.track_ns))
  assert_true(extract_ns_suffix(catalog.track_ns, tr.track_ns) is None)
  let ctx = new_mirror_ctx()
  let old = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer old.close()
  let replacement = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer replacement.close()
  let slot = b'\x00'
  let current = replacement.addr.to_string()
  sender.register_sibling_loop(slot, old.addr.to_string())
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        let (conn, _) = old.accept()
        defer conn.close()
        sender.register_sibling_loop(slot, current)
        let peer = @cascade.perform_loop_server_handshake(
          conn,
          slot,
          effective_l2_secret(cfg)[:],
        )
        assert_eq(peer, b'\x01')
        assert_true(conn.read_some() is None)
      })
      sender.resync_one_sibling(ctx)
    })
    assert_eq(sender.pending_sibling_resync.get(slot), Some(current))
    assert_false(sender.l2_ctrl_locks.contains(old.addr.to_string()))
    assert_true(sender.l2_ctrl_conns.is_empty())
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        let (conn, _) = replacement.accept()
        receiver.handle_l2_loop_conn(new_mirror_ctx(), conn, _ => ())
      })
      sender.resync_one_sibling(ctx)
      assert_true(sender.pending_sibling_resync.is_empty())
      assert_true(sender.l2_ctrl_conns.contains(current))
      sender.close_l2_ctrl_conns()
    })
    assert_true(receiver.has_any_sibling_ns(tr.track_ns))
    assert_true(receiver.has_remaining_local_ns(catalog.track_ns))
    assert_eq(receiver.rooms.resolve_participant_tracks("test", "alice", ""), [
      tr,
    ])
    receiver.register_sibling_loop(b'\x01', old.addr.to_string())
    receiver.register_sibling_loop(b'\x01', current)
    assert_false(receiver.has_any_sibling_ns(tr.track_ns))
    assert_false(
      receiver.has_room_source(RoomTrackKey::from_track(tr).unwrap()),
    )
  })
}

///|
async test "unused, reserved and malformed sibling destinations do not start a control channel" {
  let rt = fetch_test_worker(b'\x00')
  defer rt.close_l2_ctrl_conns()
  rt.sibling_loops.push((b'\x00', "127.0.0.1:1"))
  rt.sibling_loops.push((b'\xff', "127.0.0.1:2"))
  rt.sibling_loops.push((b'\x01', ""))
  rt.broadcast_to_siblings(@cascade.loop_op_ping, b""[:])
  rt.send_owner_snapshot()
  rt.send_l2_ctrl_frame("", @cascade.loop_op_ping, 0U, b""[:])
  assert_true(rt.l2_ctrl_locks.is_empty())
  assert_false(rt.write_l2_ctrl_frames("invalid", b""))
  assert_true(rt.l2_ctrl_locks["invalid"].retry_us > 0L)
  assert_true(rt.l2_ctrl_conns.is_empty())
}

///|
async test "namespace watchers on QUIC and QMUX see one active namespace while either directory or sibling owns it" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let viewer = RepairTestPeer::new(rt.relay, cert)
  viewer.attach_worker(rt)
  let ns = repair_test_track.track_ns
  let prefix : @wire.TrackNamespace = { parts: [b"room", b"test"], }
  let subscribe = @wire.SubscribeNamespace(request_id=0UL, prefix~, params=[])
  let initial = viewer.exchange_control(rt.relay, 0UL, subscribe, 50000L)
  assert_true(initial is [RequestOk(..)])
  let socket = QmuxTestSocket::new()
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let ws = socket.open(rt, ctx, group)
      // Worker routes survive a handoff from a QUIC namespace publisher
      // to a QMUX track publisher, even though neither owns both resources.
      viewer.pc.published_prefixes.push(ns)
      assert_true(rt.has_remaining_local_ns(ns))
      ws.published_tracks.push(repair_test_track)
      viewer.pc.published_prefixes.clear()
      assert_true(rt.has_remaining_local_ns(ns))
      ws.published_tracks.clear()
      assert_false(rt.has_remaining_local_ns(ns))
      socket.request(subscribe)
      assert_true(socket.response() is RequestOk(..))
      rt.record_sibling_ns(ns, b'\x01')
      rt.fanout_external_ns_event(ctx, ns, true, 60000L)
      rt.fanout_external_ns_event(ctx, ns, false, 61000L)
      (ws.wake_rx_fn)()
      assert_true(
        viewer.control_replies(0UL, 80000L)
        is [Namespace(suffix={ parts: [b"source"], }, ..)],
      )
      assert_true(
        socket.response() is Namespace(suffix={ parts: [b"source"], }, ..),
      )
      publish_lifecycle_origin(ctx.dir, ns, node=2)
      rt.remove_sibling_ns(ns, b'\x01')
      rt.fanout_external_ns_event(ctx, ns, false, 90000L)
      assert_true(viewer.control_replies(0UL, 100000L).is_empty())
      ctx.dir.withdraw_route(ns, 2)
      rt.fanout_external_ns_event(ctx, ns, false, 110000L)
      (ws.wake_rx_fn)()
      assert_true(
        viewer.control_replies(0UL, 120000L)
        is [NamespaceDone(suffix={ parts: [b"source"], })],
      )
      assert_true(
        socket.response() is NamespaceDone(suffix={ parts: [b"source"], }),
      )
      socket.finish()
    })
  })
}

///|
test "sibling subscriptions can share a mesh publisher and only cancel the last waiter" {
  let rt = fetch_test_worker(b'\x00')
  let tr = repair_test_track
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let peer = RepairTestPeer::new(rt.relay, cert, mesh=true)
  peer.attach_worker(rt)
  assert_true(rt.relay.publish_namespace(peer.pc.peer_id, tr.track_ns, _ => ()))
  assert_true(rt.subscribe_sibling(tr, 1UL, 10000L) is Ok(Some(_)))
  let tid = rt.relay.find_track(tr).unwrap()
  let first = peer.pc.upstream_pulls[0]
  guard rt.find_inflight_pull_by_track(tid) is Some((conn, sid)) else {
    fail("mesh publisher missing from lookup")
  }
  assert_true(physical_equal(conn, peer.pc))
  assert_eq(sid, first.srv_bsid)
  assert_true(rt.subscribe_sibling(tr, 2UL, 11000L) is Ok(Some(_)))
  assert_eq(first.waiters.length(), 2)
  rt.release_sibling_subscription(1UL, 12000L)
  assert_eq(peer.pc.upstream_pulls.length(), 1)
  rt.release_sibling_subscription(2UL, 13000L)
  assert_true(peer.pc.upstream_pulls.is_empty())
  assert_true(rt.find_inflight_pull_by_track(tid) is None)
}
