///|
test "TTL retains lower-id late arrival" {
  let budget = @relay.GlobalCacheBudget::new(4096L)
  let tid : @relay.TrackId = { key: { idx: 1, gen: 1U, }, }
  let c = @relay.TrackCache::new(tid, Windowed, 4096, 64, budget)
  c.set_max_cache_duration_ms(500UL)
  assert_true(c.insert(mk_fast_obj(tid, 1UL, 1UL, 1UL, b"", b"first", 100UL)))
  assert_true(c.insert(mk_fast_obj(tid, 1UL, 0UL, 0UL, b"", b"key", 450UL)))
  assert_false(c.is_object_expired(450UL, 650UL))
  assert_true(c.is_object_expired(100UL, 650UL))
  let oids : Array[UInt64] = []
  ignore(
    c.each_latest_keyframe_group(o => oids.push(o.object_id), now_ms=650UL),
  )
  assert_eq(oids, [0UL])
  assert_eq(c.purge_expired_groups(951UL), 1)
  assert_eq(budget.total_bytes(), 0L)
}

///|
test "rejected duplicate should not evict another track" {
  let b = @relay.GlobalCacheBudget::new(2300L)
  let a : @relay.TrackId = { key: { idx: 1, gen: 1U, }, }
  let z : @relay.TrackId = { key: { idx: 2, gen: 1U, }, }
  let c1 = @relay.TrackCache::new(a, Windowed, 4096, 64, b)
  let c2 = @relay.TrackCache::new(z, Windowed, 4096, 64, b)
  let x = mk_fast_obj(a, 1UL, 0UL, 0UL, b"", make_payload(1000, b'\x01'), 1UL)
  let y = mk_fast_obj(z, 1UL, 0UL, 0UL, b"", make_payload(1000, b'\x02'), 2UL)
  assert_true(c1.insert(x))
  assert_true(c2.insert(y))
  assert_eq(c1.group_count(), 1)
  let before = b.total_bytes()
  assert_false(c2.insert(y))
  assert_false(c2.insert({ ..y, payload_len: 1100, }))
  assert_eq(b.total_bytes(), before)
  assert_eq(b.evicted_groups(), 0UL)
  assert_eq(c1.group_count(), 1)
}

///|
test "a full group and duplicate preserve budget and LRU order on rejected writes" {
  let budget = @relay.GlobalCacheBudget::new(2300L)
  let a : @relay.TrackId = { key: { idx: 1, gen: 1U, }, }
  let b : @relay.TrackId = { key: { idx: 2, gen: 1U, }, }
  let c : @relay.TrackId = { key: { idx: 3, gen: 1U, }, }
  let first = @relay.TrackCache::new(a, Windowed, 4096, 64, budget)
  let full = @relay.TrackCache::new(b, Windowed, 4096, 1, budget)
  let incoming = @relay.TrackCache::new(c, Windowed, 4096, 64, budget)
  let data = make_payload(1000, b'\x01')
  let obj = mk_fast_obj(a, 1UL, 0UL, 0UL, b"", data, 1UL)
  assert_true(first.insert(obj))
  assert_true(full.insert(mk_fast_obj(b, 1UL, 0UL, 0UL, b"", data, 2UL)))
  let used = budget.total_bytes()
  assert_false(full.insert(mk_fast_obj(b, 1UL, 0UL, 1UL, b"", data, 3UL)))
  assert_false(first.insert(obj))
  assert_eq(budget.total_bytes(), used)
  assert_eq(budget.evicted_groups(), 0UL)
  assert_true(incoming.insert(mk_fast_obj(c, 1UL, 0UL, 0UL, b"", data, 4UL)))
  assert_eq(first.group_count(), 0)
  assert_eq(full.group_count(), 1)
  assert_eq(budget.evicted_groups(), 1UL)
  assert_eq(budget.total_bytes(), used)
}

///|
test "FETCH with only a cached suffix requests the entire range upstream" {
  let rt = @relay.RelayEngine::new()
  let publisher = rt.add_peer().unwrap()
  let viewer = rt.add_peer().unwrap()
  let track = mk_track([b"vod", b"session"], b"video")
  ignore(
    rt
    .register_publisher(publisher, track, 1UL, kind=Video, track_properties=[
      @wire.IntPair(@wire.prop_max_cache_duration, 500UL),
    ])
    .unwrap(),
  )
  ignore(
    rt.on_object_chunk(
      publisher,
      mk_chunk(1UL, 3UL, 0UL, 0UL, b"", b"third"),
      10UL,
    ),
  )
  let filter : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_absolute_group_end,
    start_group: 2UL,
    start_object: 0UL,
    end_group_delta: 1UL,
    end_object: 0UL,
  }
  let buf = Buffer()
  assert_true(
    rt.handle_fetch(viewer, 2UL, track, filter, now_ms=11UL, buf)
    is CacheMiss(upstream_peer~, ..) &&
    upstream_peer == publisher,
  )
  assert_eq(buf.length(), 0)
  ignore(
    rt.on_object_chunk(
      publisher,
      mk_chunk(1UL, 2UL, 0UL, 0UL, b"", b"second"),
      20UL,
    ),
  )
  assert_true(
    rt.handle_fetch(viewer, 4UL, track, filter, now_ms=21UL, buf)
    is ServedFromCache(objects_written=2, ..),
  )
  buf.reset()
  assert_true(
    rt.handle_fetch(viewer, 6UL, track, filter, now_ms=600UL, buf)
    is ServedFromCache(objects_written=0, ..),
  )
}

///|
test "interleaved FirstObjectId subgroup metadata remains stream-local" {
  let rt = @relay.RelayEngine::new()
  let up = rt.add_peer().unwrap()
  let down = rt.add_peer().unwrap()
  let tr = mk_track([b"room", b"test", b"alice"], b"video")
  ignore(rt.register_publisher(up, tr, 2UL, kind=Video).unwrap())
  assert_true(rt.subscribe(down, 10UL, tr) is Ok(..))
  let h : @wire.SubgroupHeader = {
    has_properties: true,
    subgroup_id_mode: @wire.FirstObjectId,
    end_of_group: false,
    default_priority: false,
    first_object: true,
    track_alias: 2UL,
    group_id: 5UL,
    subgroup_id: 0UL,
    priority: b'\x80',
  }
  rt.on_subgroup_header(up, h)
  rt.on_subgroup_header(up, { ..h, end_of_group: true, })
  assert_eq(
    rt.on_object_chunk(up, mk_chunk(2UL, 5UL, 7UL, 7UL, b"", b"seven"), 50UL),
    1,
  )
  guard rt.poll_peer_next(down, 50UL)
    is SendSubgroupObject(prefix~, payload~, ..) else {
    fail("expected data")
  }
  let raw = join_wire_piece(prefix, payload)
  let (hdr, _) = @wire.parse_uni_stream_header(raw[:]).unwrap()
  guard hdr is @wire.Subgroup(sg) else { fail("expected header") }
  assert_eq(sg.subgroup_id, 7UL)
  assert_false(sg.end_of_group)

  // Resolve tagged streams in reverse order, cancelling a third header
  // before it has received any payload.
  let h2 = { ..h, group_id: 6UL, }
  rt.on_subgroup_header(up, h2, stream_id=6UL)
  rt.on_subgroup_header(up, { ..h2, end_of_group: true, }, stream_id=10UL)
  rt.on_subgroup_header(up, h2, stream_id=14UL)
  rt.on_upstream_stream_reset(up, 2UL, 6UL, 0UL, stream_id=14UL)
  let flags : Array[Bool] = []
  for (sid, oid) in [(10UL, 8UL), (6UL, 7UL)] {
    ignore(
      rt.on_object_chunk(
        up,
        mk_chunk(2UL, 6UL, oid, oid, b"", b"frame"),
        51UL,
        stream_id=sid,
        on_ingested=(_, obj) => flags.push(obj.subgroup_end_of_group),
      ),
    )
    rt.on_subgroup_finished(
      up,
      2UL,
      6UL,
      sid == 10UL,
      subgroup_id=oid,
      stream_id=sid,
    )
  }
  assert_eq(flags, [true, false])
}
