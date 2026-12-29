///|
async test "rendezvous worker election deduplicates pulls and rolls back unavailable queues" {
  let ctx = new_mirror_ctx()
  let tr = repair_test_track
  let rw = @cluster.select_rendezvous_worker(tr, b'\x02')
  let other = if rw == b'\x00' { b'\x01' } else { b'\x00' }
  let cfg = lifecycle_config().with_overrides(workers=2, worker_slot=other)
  publish_lifecycle_origin(ctx.dir, tr.track_ns)
  let follower = WorkerRuntime::new(cfg)
  follower.register_sibling_loop(rw, "127.0.0.1:10002")
  assert_false(follower.handle_sub_miss(ctx, tr, from_sibling=true))
  assert_true(follower.handle_sub_miss(ctx, tr))
  assert_true(follower.handle_sub_miss(ctx, tr))
  assert_false(follower.handle_sub_miss(ctx, tr, from_sibling=true))
  guard follower.pending_loop_reqs.try_get() is Some((slot, id, track)) else {
    fail("missing L2 request")
  }
  assert_eq((slot, track), (rw, tr))
  assert_eq(follower.loop_pulls.release(tr), Some((rw, id)))
  assert_true(follower.pending_loop_reqs.try_get() is None)
  assert_true(follower.mesh_commands.try_get() is None)
  assert_eq(follower.cascade_upstream_pulls_total, 1UL)
  follower.pending_loop_reqs.close()
  assert_false(follower.handle_sub_miss(ctx, tr))
  assert_false(follower.loop_pulls.has_track(tr))
  follower.record_sibling_ns(tr.track_ns, rw)
  assert_false(follower.handle_sub_miss(ctx, tr))
  assert_false(follower.loop_pulls.has_track(tr))
  let primary = WorkerRuntime::new(cfg.with_overrides(worker_slot=rw))
  primary.mesh_commands.close()
  assert_false(primary.handle_sub_miss(ctx, tr, from_sibling=true))
  assert_eq(primary.active_cascade_pull_count(), 0)
  assert_eq(primary.cascade_upstream_pulls_total, 0UL)
}

///|
async test "mesh failover abandons a failed origin, retains consumers and withdraws on drain" {
  let ctx = new_mirror_ctx()
  let rt = WorkerRuntime::new(
    lifecycle_config().with_overrides(cascade_reannounce=true),
  )
  let tr = repair_test_track
  let key = @relay.encode_track_key(tr)
  publish_lifecycle_origin(ctx.dir, tr.track_ns)
  publish_lifecycle_origin(ctx.dir, tr.track_ns, node=3, cost=200U)
  assert_true(rt.handle_sub_miss(ctx, tr))
  assert_true(rt.handle_sub_miss(ctx, tr))
  guard rt.mesh_commands.try_get() is Some(StartPull(first, _, _)) else {
    fail("missing primary pull")
  }
  assert_eq(first.origin_node, 2)
  assert_true(rt.mesh_commands.try_get() is None)
  rt.fail_or_failover_l3_pull(ctx, first, @wire.req_err_unavailable, b"busy")
  guard rt.mesh_commands.try_get() is Some(StartPull(next, _, _)) else {
    fail("missing fallback pull")
  }
  assert_eq(next.origin_node, 3)
  rt.fail_or_failover_l3_pull(
    ctx, first, @wire.req_err_unavailable, b"late error",
  )
  assert_true(rt.is_current_mesh_pull(next))
  assert_eq(rt.active_l3_pulls[key].origin_node, 3)
  assert_true(rt.l3_origin_penalty_until_ms.contains(2))
  rt.tick_cascade_tree_reannounce(ctx, 100UL)
  assert_eq(rt.cascade_tree.active_count(), 1)
  assert_eq(rt.cascade_tree.total_announced(), 1UL)
  rt.draining = true
  rt.tick_cascade_tree_reannounce(ctx, 101UL)
  assert_eq(rt.cascade_tree.active_count(), 0)
  assert_eq(rt.cascade_tree.total_withdrawn(), 1UL)
  let sink = add_test_sink(rt)
  rt.reap_idle_cascade_pulls(500UL)
  assert_true(rt.active_l3_pulls.contains(key))
  sink.finish(0UL)
  let mesh = ActivePeerConn::new(
    rt.relay.add_peer().unwrap(),
    ws_peers=rt.ws_peers,
    auth=rt.auth,
    is_mesh=true,
  )
  mesh.pending_rendezvous.push({
    track: tr,
    stream_id: 0UL,
    request_id: 0UL,
    params: [],
    created_ms: 1UL,
    deadline_ms: 5000UL,
    explicit_wait: true,
    is_cascade_wait: true,
    retry_ms: 0UL,
  })
  rt.mesh_conns[b"mesh"] = mesh
  rt.reap_idle_cascade_pulls(600UL)
  assert_true(rt.active_l3_pulls.contains(key))
  mesh.closed = true
  rt.reap_idle_cascade_pulls(700UL)
  assert_false(rt.active_l3_pulls.contains(key))
  assert_true(
    rt.mesh_commands.try_get() is Some(StopPull(done)) &&
    physical_equal(done, next),
  )
}

///|
async test "saturated mesh unsubscribe queue retries instead of orphaning a live pull" {
  let ctx = new_mirror_ctx()
  let rt = {
    ..WorkerRuntime::new(lifecycle_config()),
    mesh_commands: @async.Queue(kind=Blocking(1)),
  }
  let tr = repair_test_track
  publish_lifecycle_origin(ctx.dir, tr.track_ns)
  assert_true(rt.handle_sub_miss(ctx, tr))
  // Leave the initial request in the only queue slot.
  rt.reap_idle_cascade_pulls(1000UL)
  guard rt.mesh_commands.try_get() is Some(StartPull(queued, _, _)) else {
    fail("lost start")
  }
  assert_true(rt.is_current_mesh_pull(queued))
  rt.reap_idle_cascade_pulls(1100UL)
  assert_true(
    rt.mesh_commands.try_get() is Some(StopPull(done)) &&
    physical_equal(queued, done),
  )
  assert_eq(rt.active_cascade_pull_count(), 0)
}

///|
async test "failed mesh setup drains its queue and falls back only while a candidate remains" {
  let ctx = new_mirror_ctx()
  let rt = WorkerRuntime::new(lifecycle_config())
  let tr = repair_test_track
  publish_lifecycle_origin(ctx.dir, tr.track_ns)
  publish_lifecycle_origin(ctx.dir, tr.track_ns, node=3, cost=200U)
  assert_true(rt.handle_sub_miss(ctx, tr))
  guard rt.mesh_commands.try_get() is Some(cmd) && cmd is StartPull(first, _, _) else {
    fail("missing startup")
  }
  let node = first.origin_node
  let nq : @async.Queue[MeshCommand] = @async.Queue(kind=Blocking(1))
  let origins = Map([(node, nq)])
  assert_true(nq.try_put(cmd))
  rt.mesh_commands.close()
  rt.run_l3_mesh_origin_worker(ctx, node, "invalid", b'\x01', nq, origins, [])
  assert_true(origins.is_empty())
  assert_true((nq.try_get() catch { _ => None }) is None)
  assert_eq(rt.active_cascade_pull_count(), 0)
  assert_true(rt.l3_origin_penalty_until_ms.contains(node))
  rt.mark_l3_origin_penalized(0, 10UL)
  assert_false(rt.l3_origin_penalty_until_ms.contains(0))
  for i in 1..<=(max_l3_origin_penalties + 1) {
    rt.mark_l3_origin_penalized(i.to_uint16(), 20UL)
  }
  assert_true(rt.l3_origin_penalty_until_ms.length() <= max_l3_origin_penalties)
  assert_true(
    rt.l3_origin_penalty_until_ms.contains(
      (max_l3_origin_penalties + 1).to_uint16(),
    ),
  )
}

///|
test "cascade prefix election saturates link cost and rejects paths that cannot append the next hop" {
  let ns = repair_test_track.track_ns
  let rt : @cluster.RouteOrigin = {
    namespace_prefix: ns,
    origin_node: 2,
    hop_count: b'\x00',
    revision: 1UL,
    lease_until_ms: 0UL,
    hop_path: [2],
    route_cost: 0xfffffff0U,
    origin_epoch: 1UL,
  }
  let build = fn(route : @cluster.RouteOrigin) {
    build_reannounced_route(1, 1UL, 128U, ns, route, max_hops=b'\x02')
  }
  let candidate = build(rt).unwrap()
  assert_eq(candidate.route_cost, 0xffffffffU)
  assert_eq(candidate.hop_path, [2, 1])
  assert_true(build({ ..rt, hop_path: [1, 2], }) is None)
  assert_true(build({ ..rt, hop_count: b'\x01', }) is None)
  assert_true(build({ ..rt, hop_path: [4, 2], }) is None)
  assert_true(is_better_reannounce_route(rt, { ..rt, hop_count: b'\x01', }))
  let longer = { ..candidate, hop_path: [2, 1, 4], }
  assert_true(is_better_reannounce_route(candidate, longer))
  assert_false(is_better_reannounce_route(longer, candidate))
  let plan = CascadeTreeState::new().plan_tick(
    1,
    1UL,
    128U,
    0UL,
    1000UL,
    [(ns, { ..rt, origin_node: 1, }), (ns, rt), (ns, rt)],
    _ => false,
    1UL,
  )
  assert_eq(plan.0.length(), 1)
}
