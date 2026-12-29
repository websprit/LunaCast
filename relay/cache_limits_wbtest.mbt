///|
fn relay_test_object(
  group : UInt64,
  oid : UInt64,
  track~ : TrackId = relay_test_track(0),
  sg~ : UInt64 = 0UL,
  now~ : UInt64 = 1UL,
  data~ : Bytes = b"v",
) -> FastObjectRef {
  {
    track_id: track,
    delivery: Subgroup,
    group_id: group,
    subgroup_id: sg,
    object_id: oid,
    priority: 128,
    default_priority: false,
    status: @wire.obj_status_normal,
    subgroup_first_object: oid == 0UL,
    subgroup_end_of_group: false,
    meta: @loc.LocFastMeta::empty(),
    raw_props: b""[:],
    payload_len: data.length(),
    offset: 0,
    payload: data[:],
    arrival_ms: now,
  }
}

///|
test "cache reassembly refunds superseded, evicted and aborted pieces once" {
  let budget = GlobalCacheBudget::new(4096L)
  let id = relay_test_track(0)
  let c = TrackCache::new(id, Windowed, 2048, 8, budget)
  assert_eq(c.track_id(), id)
  let first = { ..relay_test_object(1UL, 0UL), payload_len: 200, }
  assert_false(c.insert({ ..first, payload_len: 4096, }))
  assert_eq(budget.oversize_skipped(), 1UL)
  assert_false(c.insert(first))
  let cost = c.bytes_used()
  assert_false(c.insert(first))
  assert_eq(c.bytes_used(), cost)
  for i in 1..<=max_streaming_cache_slots {
    assert_false(c.insert({ ..first, subgroup_id: i.to_uint64(), }))
  }
  assert_eq(c.inflight.length(), max_streaming_cache_slots)
  assert_eq(c.inflight[0].subgroup_id, 1UL)
  assert_eq(c.bytes_used(), cost * max_streaming_cache_slots.to_int64())
  c.abort_subgroup(1UL, 2UL)
  assert_eq(
    budget.total_bytes(),
    cost * (max_streaming_cache_slots - 1).to_int64(),
  )
  assert_false(c.insert({ ..first, subgroup_id: 1UL, offset: 3, }))
  assert_eq(budget.oversize_skipped(), 2UL)
  c.clear()
  assert_eq(c.bytes_used(), 0L)
  assert_eq(budget.total_bytes(), 0L)
  assert_eq(c.inflight.length(), 0)
}

///|
test "failed continuation or an intervening complete object releases its inflight slot" {
  let budget = GlobalCacheBudget::new(500L)
  let c = TrackCache::new(relay_test_track(0), Windowed, 200, 0, budget)
  let first = { ..relay_test_object(1UL, 0UL), payload_len: 12, }
  assert_false(c.insert(first))
  assert_false(c.insert({ ..first, object_id: 1UL, }))
  assert_eq(c.inflight.length(), 2)
  assert_false(c.insert({ ..first, offset: 1, payload: b"12345678901"[:], }))
  assert_eq(c.inflight.length(), 1)
  assert_eq(budget.oversize_skipped(), 1UL)
  assert_true(c.insert(relay_test_object(1UL, 0UL)))
  assert_false(c.insert({ ..first, offset: 1, object_id: 1UL, }))
  assert_eq(c.inflight.length(), 0)
  assert_eq(c.bytes_used(), cached_object_overhead_bytes.to_int64() + 1L)
  assert_false(c.insert(relay_test_object(1UL, 1UL)))
  assert_eq(c.query_range(ResolvedRange::all(), false, _ => ()), 1)
}

///|
test "shared LRU can evict a partial object but cannot split a protected current group" {
  let a = relay_test_track(0)
  let b = relay_test_track(1)
  for mode in [KeyframeOnly, Windowed] {
    let budget = GlobalCacheBudget::new(140L)
    let one = TrackCache::new(a, mode, 512, 10, budget)
    let two = TrackCache::new(b, mode, 512, 10, budget)
    budget.register(one)
    assert_eq(budget.registered_tracks(), 2)
    assert_false(
      one.insert({ ..relay_test_object(1UL, 0UL), payload_len: 12, }),
    )
    assert_true(two.insert(relay_test_object(2UL, 0UL, track=b)))
    assert_eq(one.bytes_used(), 0L)
    assert_eq(two.bytes_used(), budget.total_bytes())
    assert_false(
      two.insert({ ..relay_test_object(2UL, 1UL, track=b), payload_len: 3, }),
    )
    assert_eq(budget.oversize_skipped(), 1UL)
    assert_false(budget.make_room(two, 141L))
    assert_true(one.insert(relay_test_object(3UL, 0UL)))
    assert_eq(budget.evicted_objects(), 1UL)
    two.clear_and_unregister()
    one.clear_and_unregister()
    assert_eq(budget.total_bytes(), 0L)
    assert_eq(budget.registered_tracks(), 0)
  }
}

///|
test "ring growth, keyframe invalidation and terminal object status follow the retained groups" {
  let ring = GroupRing::new()
  assert_true(ring.pop_front() is None)
  ring.insert_at(0, GroupBucket::new(2UL))
  assert_eq(ring.pop_front().unwrap().group_id, 2UL)
  let budget = GlobalCacheBudget::new(4096L)
  let c = TrackCache::new(relay_test_track(0), Windowed, 4096, 8, budget)
  assert_false(c.evict_oldest_group())
  assert_true(c.insert(relay_test_object(0UL, 0UL)))
  assert_true(c.insert(relay_test_object(1UL, 1UL)))
  assert_eq(c.latest_keyframe_group(), Some(0UL))
  assert_true(c.evict_oldest_group())
  assert_false(c.has_keyframe())
  assert_true(c.insert(relay_test_object(2UL, 0UL)))
  c.recompute_latest_keyframe()
  assert_eq(c.latest_keyframe_group(), Some(2UL))
  let end = {
    ..relay_test_object(2UL, 1UL),
    status: @wire.obj_status_end_of_track,
  }
  assert_false(c.insert(end))
  assert_true(c.is_group_complete(2UL))
  assert_true(c.groups.get(1).ended_track)
  c.clear()
  c.sync_lru_membership()
  assert_false(c.in_lru)
  c.clear_and_unregister()
  c.sync_lru_membership()
  budget.lru_detach(-1)
  budget.lru_push_mru(0)
  assert_eq(budget.registered_tracks(), 0)
}

///|
fn cache_fetch_statuses(
  c : TrackCache,
  filter : @wire.LocationFilter,
  descending : Bool,
  now~ : UInt64 = 0UL,
) -> Array[UInt64] raise {
  let b = Buffer()
  ignore(c.encode_fetch_stream(2UL, filter, descending, b, now_ms=now))
  let wire = b.to_bytes()
  guard @wire.parse_uni_stream_header(wire[:]) is Some((FetchStream(2UL), off)) else {
    fail("expected FETCH stream")
  }
  let statuses : Array[UInt64] = []
  @wire.FetchReader::new(2UL, descending~).feed(wire[off:], true, ch => {
    statuses.push(ch.status)
  })
  statuses
}

///|
test "bounded cache scans and FETCH preserve expired holes between fresh objects" {
  let c = TrackCache::new(
    relay_test_track(0),
    Windowed,
    4096,
    8,
    GlobalCacheBudget::new(4096L),
  )
  for g in [1UL, 2UL, 3UL] {
    assert_true(c.insert(relay_test_object(g, 0UL, now=10UL)))
    assert_true(c.insert(relay_test_object(g, 1UL, now=20UL)))
  }
  let window = bounded_filter(@wire.loc_filter_absolute_group_end, 2UL, 0UL)
  let rr = resolve_location_filter(window, c.largest_obj()).unwrap()
  assert_eq(c.query_range(rr, false, _ => ()), 2)
  c.set_max_cache_duration_ms(15UL)
  for descending in [false, true] {
    assert_eq(cache_fetch_statuses(c, window, descending, now=30UL), [
      @wire.fetch_end_of_unknown_range, @wire.obj_status_normal,
    ])
  }
  for
    invalid in [
      bounded_filter(@wire.loc_filter_absolute_group_end, 4UL, 0UL),
      bounded_filter(@wire.loc_filter_absolute_range, 0xffffffffffffffffUL, 1UL),
    ] {
    let b = Buffer()
    let code = try {
      ignore(c.encode_fetch_stream(0UL, invalid, false, b))
      None
    } catch {
      WireError(e, _) => Some(e)
    }
    assert_eq(code, Some(@wire.req_err_invalid_range))
    assert_eq(b.length(), 0)
  }
}

///|
test "FETCH covers the top group number and emits a gap for an evicted prefix" {
  let c = TrackCache::new(
    relay_test_track(0),
    Windowed,
    1024,
    8,
    GlobalCacheBudget::new(1024L),
  )
  assert_true(c.insert(relay_test_object(0UL, 0UL)))
  assert_true(c.insert(relay_test_object(1UL, 0UL)))
  assert_true(c.evict_oldest_group())
  let all = bounded_filter(@wire.loc_filter_none, 0UL, 0UL)
  assert_true(
    cache_fetch_statuses(c, all, true).contains(
      @wire.fetch_end_of_unknown_range,
    ),
  )
  c.clear()
  let top = 0xffffffffffffffffUL
  assert_true(c.insert(relay_test_object(top, 0UL)))
  assert_eq(
    cache_fetch_statuses(
      c,
      bounded_filter(@wire.loc_filter_absolute_start, top, 0UL),
      false,
    ),
    [@wire.obj_status_normal],
  )
}
