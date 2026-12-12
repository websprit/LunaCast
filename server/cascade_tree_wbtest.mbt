///|
test "CascadeTreeState confirms successful writes and retries failed publications, renewals and drain" {
  let ns : @wire.TrackNamespace = { parts: [b"room", b"foo"], }
  let route : @cluster.RouteOrigin = {
    namespace_prefix: ns,
    origin_node: 1,
    hop_count: b'\x00',
    revision: 1UL,
    lease_until_ms: 99_999UL,
    hop_path: [1],
    route_cost: 100U,
    origin_epoch: 10UL,
  }
  let state = CascadeTreeState::new()
  let tick = fn(now_ms : UInt64, draining : Bool) {
    state.prepare_tick(
      2,
      20UL,
      150U,
      2_000UL,
      @cluster.default_lease_ttl_ms / 3UL,
      [(ns, route)],
      _ => false,
      now_ms,
      draining~,
    )
  }
  let (key, candidate) = tick(100UL, false).publish[0]
  assert_eq(state.lease_stats(100UL), (1, 0, 0, 0UL))
  state.complete_write(key, Some(candidate), 100UL, false)
  assert_eq(state.total_announced(), 0UL)
  assert_eq(state.active_count(), 0)
  assert_true(tick(300UL, false).publish.is_empty())
  assert_eq(tick(700UL, false).publish, [(key, candidate)])
  state.complete_write(key, Some(candidate), 700UL, true)
  assert_eq(state.total_announced(), 1UL)
  assert_eq(state.lease_stats(700UL), (0, 1, 0, 1UL))

  assert_eq(tick(4_100UL, false).publish, [(key, candidate)])
  state.complete_write(key, Some(candidate), 4_100UL, false)
  // An unacknowledged renewal must never extend the lease in our local view.
  assert_eq(state.lease_stats(10_700UL), (0, 0, 1, 2UL))
  assert_eq(tick(10_700UL, false).publish, [(key, candidate)])
  state.complete_write(key, Some(candidate), 10_700UL, true)
  assert_eq(state.lease_stats(10_700UL), (0, 1, 0, 2UL))

  assert_eq(tick(10_900UL, true).withdraw, [(key, ns)])
  state.complete_write(key, None, 10_900UL, false)
  assert_eq(state.total_withdrawn(), 0UL)
  assert_eq(tick(11_100UL, true).withdraw, [(key, ns)])
  state.complete_write(key, None, 11_100UL, true)
  assert_eq(state.total_withdrawn(), 1UL)
  assert_eq(state.lease_stats(11_100UL), (0, 0, 0, 3UL))
  assert_true(tick(11_300UL, true).withdraw.is_empty())
}

///|
test "CascadeTreeState reconciles ambiguous writes, and yields a shared key to a local publisher" {
  let ns : @wire.TrackNamespace = { parts: [b"room", b"board"], }
  let route : @cluster.RouteOrigin = {
    namespace_prefix: ns,
    origin_node: 1,
    hop_count: b'\x00',
    revision: 1UL,
    lease_until_ms: 99_999UL,
    hop_path: [1],
    route_cost: 100U,
    origin_epoch: 10UL,
  }
  let state = CascadeTreeState::new()
  let tick = fn(now_ms : UInt64, active : Bool, owned : Bool) {
    state.prepare_tick(
      2,
      20UL,
      150U,
      200UL,
      @cluster.default_lease_ttl_ms / 3UL,
      if active {
        [(ns, route)]
      } else {
        []
      },
      _ => owned,
      now_ms,
    )
  }
  let (key, candidate) = tick(0UL, true, false).publish[0]
  state.complete_write(key, Some(candidate), 0UL, false)
  assert_true(tick(200UL, false, false).withdraw.is_empty())
  assert_eq(tick(400UL, false, false).withdraw, [(key, ns)])
  state.complete_write(key, None, 400UL, false)
  assert_eq(tick(1_000UL, true, false).publish, [(key, candidate)])
  state.complete_write(key, Some(candidate), 1_000UL, true)
  assert_true(tick(1_200UL, true, true).withdraw.is_empty())
  assert_eq(state.active_count(), 0)
  assert_true(tick(1_400UL, false, true).withdraw.is_empty())
  assert_eq(tick(1_600UL, true, false).publish, [(key, candidate)])
}

///|
test "CascadeTreeState preserves unstarted work after a slow directory pass" {
  let pulls : Array[(@wire.TrackNamespace, @cluster.RouteOrigin)] = []
  for name in [b"a", b"b", b"c"] {
    let ns : @wire.TrackNamespace = { parts: [b"room", name], }
    pulls.push(
      (
        ns,
        {
          namespace_prefix: ns,
          origin_node: 1,
          hop_count: b'\x00',
          revision: 1UL,
          lease_until_ms: 99_999UL,
          hop_path: [1],
          route_cost: 100U,
          origin_epoch: 10UL,
        },
      ),
    )
  }
  let state = CascadeTreeState::new()
  let tick = fn(now_ms : UInt64) {
    state.prepare_tick(2, 20UL, 150U, 200UL, 3_000UL, pulls, _ => false, now_ms)
  }
  let first = tick(0UL)
  assert_eq(first.publish.length(), 3)
  let (a, rt_a) = first.publish[0]
  let (b, rt_b) = first.publish[1]
  let (c, rt_c) = first.publish[2]
  // The first write consumed the full pass and failed. Other entries retain
  // their queue positions even if the next snapshot arrives in reverse order.
  state.complete_write(a, Some(rt_a), 0UL, false)
  pulls.rev_in_place()
  let second = tick(600UL)
  assert_eq(second.publish, [(b, rt_b), (c, rt_c), (a, rt_a)])
  for (key, rt) in second.publish {
    state.complete_write(key, Some(rt), 600UL, true)
  }
  let renewal = tick(3_600UL)
  assert_eq(renewal.renewal_count, 3)
  let (key, rt) = renewal.publish[0]
  state.complete_write(key, Some(rt), 3_600UL, false)
  let retried = tick(4_200UL)
  assert_eq(retried.renewal_count, 3)
  assert_eq(retried.publish[2], (key, rt))
}
