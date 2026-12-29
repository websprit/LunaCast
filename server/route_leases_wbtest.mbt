///|
test "origin leases retain ownership until the last publisher and confirmed deletion" {
  let state = RouteLeases::new()
  let ns : @wire.TrackNamespace = { parts: [b"room", b"x"], }
  let k = lease_key(ns)
  state.reconcile([ns], [ns])
  assert_eq(state.due(1UL).length(), 1)
  let e = state.entries[k]
  e.attempted = true
  state.complete(k, e, 1UL, false)
  assert_eq(state.lease_stats(2UL), (1, 0, 0, 1UL))
  state.reconcile([], [ns])
  assert_true(state.due(200UL).is_empty())
  assert_eq(state.due(201UL).length(), 1)
  state.complete(k, e, 201UL, true)
  assert_eq(state.lease_stats(202UL), (0, 1, 0, 1UL))
  assert_true(state.due(3533UL).is_empty())
  assert_eq(state.due(3534UL).length(), 1)
  state.complete(k, e, 3534UL, false)
  assert_eq(state.lease_stats(10201UL), (0, 0, 1, 2UL))
  state.reconcile([], [])
  assert_false(e.wanted)
  state.complete(k, e, 10202UL, false)
  assert_true(state.owns(ns))
  // A returning owner supersedes a failed withdrawal.
  state.reconcile([ns], [])
  assert_true(e.wanted)
  assert_eq(state.due(10203UL).length(), 1)
  state.complete(k, e, 10203UL, true)
  state.reconcile([], [])
  state.complete(k, e, 10204UL, true)
  assert_false(state.owns(ns))
  assert_eq(state.lease_stats(10205UL), (0, 0, 0, 3UL))
}

///|
test "256 live origin leases survive 30 virtual minutes with intermittent write errors" {
  let leases = RouteLeases::new()
  let namespaces : Array[@wire.TrackNamespace] = Array::makei(256, i => {
    parts: [b"room", Bytes::make(1, i.to_byte())],
  })
  leases.reconcile(namespaces, [])
  for tick in 0..<=9000 {
    let now = tick.to_uint64() * 200UL
    for (key, e) in leases.due(now) {
      e.attempted = true
      leases.complete(key, e, now, tick % 19 != 17)
    }
    let (_, live, expired, _) = leases.lease_stats(now)
    assert_eq(live, 256)
    assert_eq(expired, 0)
  }
  assert_true(leases.failures > 0UL)
}

///|
test "L2 ownership snapshot ignores interrupted and malformed batches" {
  let ns : Array[@wire.TrackNamespace] = Array::makei(40, i => {
    parts: [b"room", Bytes::make(2048, i.to_byte())],
  })
  let chunks = owner_chunks(ns, [(ns[2], 7)])
  assert_eq(chunks.length(), 2)
  let recv = SiblingPulls::new(1UL)
  assert_true(recv.receive(0x80000001U, chunks[1][:]) is None)
  assert_true(recv.receive(0U, chunks[0][:]) is None)
  assert_true(recv.receive(0x80000001U, b"bad"[:]) is None)
  assert_true(recv.receive(0x80000001U, chunks[1][:]) is None)
  assert_true(recv.receive(0U, chunks[0][:]) is None)
  let result = recv.receive(0x80000001U, chunks[1][:]).unwrap()
  assert_eq(result.length(), 41)
  assert_eq(result[40], (ns[2], 7))
}

///|
test "a bad owner snapshot cannot replace routes or contaminate the next snapshot" {
  let leader = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      workers=2,
      allow_unauthenticated=true,
      cluster_secret=Bytes::make(32, b'\x54'),
    ),
  )
  let ctx = new_mirror_ctx()
  let slot = b'\x01'
  let ns : @wire.TrackNamespace = { parts: [b"live"], }
  let next : @wire.TrackNamespace = { parts: [b"new"], }
  let reserved : @wire.TrackNamespace = { parts: [b"lunacast", b"v1"], }
  let current = owner_chunks([ns, reserved], [])[0]
  leader.receive_owner_snapshot(ctx, slot, 0x80000000U, current[:], 10UL)
  assert_true(leader.has_any_sibling_ns(ns))
  assert_false(leader.has_any_sibling_ns(reserved))
  let pending = owner_chunks([next], [])[0]
  for
    bad in [
      b"\x00\x00\x10\x45", // declared length exceeds the namespace limit
       b"\x00\x00\x00\x02\x00", // truncated body
       b"\x00\x00\x00\x04\x00\x00\x01_", // empty namespace
    ] {
    leader.receive_owner_snapshot(ctx, slot, 0U, pending[:], 11UL)
    leader.receive_owner_snapshot(ctx, slot, 0x80000001U, bad[:], 12UL)
    assert_true(leader.has_any_sibling_ns(ns))
    assert_false(leader.has_any_sibling_ns(next))
    assert_eq(leader.sibling_pulls[slot].seen_ms, 10UL)
  }
  leader.receive_owner_snapshot(ctx, slot, 0x80000000U, b""[:], 13UL)
  assert_false(leader.has_any_sibling_ns(ns))
  assert_false(leader.has_any_sibling_ns(next))
}

///|
test "ownership frame lengths and the pull budget cannot truncate a valid local publication" {
  let ns : @wire.TrackNamespace = { parts: [b"live"], }
  let large : @wire.TrackNamespace = { parts: [Bytes::make(4160, b'x')], }
  let pulls = Array::make(@cluster.default_max_routes + 1, (ns, (9 : UInt16)))
  let chunks = owner_chunks([large, { parts: [], }, ns], pulls)
  let rx = SiblingPulls::new(1UL)
  for i, raw in chunks {
    assert_true(raw.length() <= 65535)
    let seq = i.reinterpret_as_uint()
    if i + 1 < chunks.length() {
      assert_true(rx.receive(seq, raw[:]) is None)
    } else {
      let entries = rx.receive(seq | 0x80000000U, raw[:]).unwrap()
      assert_eq(entries.length(), @cluster.default_max_routes + 1)
      assert_eq(entries[0], (ns, 0))
      assert_eq(entries[@cluster.default_max_routes], (ns, 9))
    }
  }
}

///|
async test "worker zero owns sibling routes and aggregates sibling L3 pulls until expiry" {
  let cfg = LunaCastConfig::default().with_overrides(
    workers=2,
    node_id=1,
    cluster_secret=Bytes::make(32, b'\x55'),
    cascade_reannounce=true,
    allow_unauthenticated=true,
  )
  let leader = WorkerRuntime::new(cfg)
  let sibling = WorkerRuntime::new(cfg.with_overrides(worker_slot=b'\x01'))
  defer sibling.close_l2_ctrl_conns()
  let ctx = new_mirror_ctx()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  sibling.register_sibling_loop(b'\x00', listener.addr.to_string())
  let published : @wire.TrackNamespace = { parts: [b"room", b"local", b"x"], }
  let remote : @wire.TrackNamespace = { parts: [b"room", b"other", b"y"], }
  // Force the ownership table across a 16-bit L2 frame boundary.
  for i in 0..<36 {
    let other : @wire.TrackNamespace = {
      parts: [b"lunacast", Bytes::make(2048, i.to_byte())],
    }
    sibling.local_published_ns[lease_key(other)] = other
  }
  sibling.local_published_ns[lease_key(published)] = published
  sibling.active_l3_pulls[b"pull"] = {
    track: { track_ns: remote, name: b"camera", },
    origin_node: 9,
    opened_ms: 0UL,
    candidates: [],
    next_cand_idx: 0,
    saw_frame: false,
  }
  assert_true(
    ctx.dir.publish_route(
      {
        namespace_prefix: remote,
        origin_node: 9,
        hop_path: [9],
        hop_count: b'\x00',
        route_cost: 1U,
        origin_epoch: 1UL,
        revision: 1UL,
        lease_until_ms: 0UL,
      },
      ttl_ms=30000UL,
      now_ms=0UL,
    ),
  )
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      leader.run_l2_loop_server(ctx, listener, _ => ())
    })
    sibling.send_owner_snapshot()
    for _ in 0..<200 {
      if leader.has_any_sibling_ns(published) {
        break
      }
      @async.sleep(5)
    }
    assert_true(leader.has_any_sibling_ns(published))
    leader.sync_route_leases(ctx, 0UL)
    assert_eq(
      ctx.dir
      .lookup_route_origins(published, exclude_node=9, now_ms=1UL)
      .length(),
      1,
    )
    assert_eq(leader.collect_cascade_pulls(ctx, 1UL).length(), 1)
    leader.tick_cascade_tree_reannounce(ctx, 1UL)
    assert_eq(
      ctx.dir.lookup_route_origins(remote, exclude_node=9, now_ms=1UL).length(),
      1,
    )
    let stats = render_prometheus_metrics(leader, now_ms=2UL)
    assert_true(stats.contains("kind=\"origin\",state=\"live\"} 1"))
    assert_true(stats.contains("kind=\"cascade\",state=\"live\"} 1"))
    let deadline = leader.sibling_pulls[b'\x01'].seen_ms +
      @cluster.default_lease_ttl_ms
    leader.expire_sibling_owners(ctx, deadline)
    assert_false(leader.has_any_sibling_ns(published))
    assert_true(leader.collect_cascade_pulls(ctx, deadline).is_empty())
    leader.sync_route_leases(ctx, deadline)
    assert_false(leader.route_leases.owns(published))
    assert_true(
      ctx.dir
      .lookup_route_origins(published, exclude_node=9, now_ms=1UL)
      .is_empty(),
    )
  })
}

///|
test "an overdue renewal precedes a burst larger than the write budget" {
  let leases = RouteLeases::new()
  let ns : @wire.TrackNamespace = { parts: [b"room", b"old"], }
  leases.reconcile([ns], [], now_ms=100UL)
  let (key, e) = leases.due(100UL)[0]
  e.attempted = true
  leases.complete(key, e, 100UL, true)
  let burst : Array[@wire.TrackNamespace] = Array::makei(256, i => {
    parts: [b"room", Bytes::make(1, i.to_byte())],
  })
  leases.reconcile([ns], burst, now_ms=3500UL)
  assert_eq(leases.due(3500UL)[0].0, key)
}

///|
test "ownership snapshots retain publications beyond 4096 and deduplicate sibling slots" {
  let leader = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      workers=3,
      allow_unauthenticated=true,
      cluster_secret=Bytes::make(32, b'\x55'),
    ),
  )
  let ctx = new_mirror_ctx()
  let ns : Array[@wire.TrackNamespace] = Array::makei(5000, i => {
    parts: [b"room", @cluster.string_to_utf8_bytes(i.to_string())],
  })
  let chunks = owner_chunks(ns, [])
  for i, chunk in chunks {
    let flags = if i + 1 == chunks.length() { 0x80000000U } else { 0U }
    leader.receive_owner_snapshot(
      ctx,
      b'\x01',
      i.reinterpret_as_uint() | flags,
      chunk[:],
      123UL,
    )
  }
  assert_eq(leader.sibling_ns_owners.length(), 5000)
  leader.record_sibling_ns(ns[4999], b'\x02', now_ms=800UL)
  leader.expire_sibling_owners(ctx, 10123UL)
  assert_eq(leader.sibling_ns_owners.length(), 1)
  assert_eq(leader.find_sibling_owner(ns[4999]), Some(b'\x02'))
}

///|
async test "delayed L2 notifications cannot restore a withdrawn namespace or remove a live one" {
  let cfg = LunaCastConfig::default().with_overrides(
    workers=2,
    cluster_secret=Bytes::make(32, b'\x77'),
    allow_unauthenticated=true,
  )
  let sender = WorkerRuntime::new(cfg)
  defer sender.close_l2_ctrl_conns()
  let receiver = WorkerRuntime::new(cfg.with_overrides(worker_slot=b'\x01'))
  let src = new_mirror_ctx()
  let dst = new_mirror_ctx()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  sender.register_sibling_loop(b'\x01', listener.addr.to_string())
  let gone : @wire.TrackNamespace = { parts: [b"room", b"gone"], }
  let live : @wire.TrackNamespace = { parts: [b"room", b"live"], }
  let final_ns : @wire.TrackNamespace = { parts: [b"room", b"last"], }
  sender.local_published_ns[lease_key(live)] = live
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      receiver.run_l2_loop_server(dst, listener, _ => ())
    })
    assert_true(src.pending_ns_announces.try_put((gone, None)))
    assert_true(src.pending_ns_announces.try_put((live, None)))
    assert_true(src.pending_ns_withdraws.try_put(live))
    sender.drain_l2_changes(src)
    // A final message on the same authenticated stream acts as a barrier.
    sender.local_published_ns[lease_key(final_ns)] = final_ns
    assert_true(src.pending_ns_announces.try_put((final_ns, None)))
    sender.drain_l2_changes(src)
    for _ in 0..<200 {
      if receiver.has_any_sibling_ns(final_ns) {
        break
      }
      @async.sleep(5)
    }
    assert_true(receiver.has_any_sibling_ns(final_ns))
    assert_true(receiver.has_any_sibling_ns(live))
    assert_false(receiver.has_any_sibling_ns(gone))
  })
}
