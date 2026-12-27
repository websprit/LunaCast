///|
test "L2 replay preserves original arrival and excludes expired keyframes at the boundary" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let track = mk_track([b"test", b"expiry"], b"video")
  let props : Array[@wire.KeyValuePair] = [
    IntPair(@wire.prop_max_cache_duration, 500UL),
  ]
  ignore(
    relay
    .register_publisher(
      publisher,
      track,
      1UL,
      kind=Video,
      track_properties=props,
    )
    .unwrap(),
  )
  let header = Buffer()
  try! @wire.encode_kvps(header, [
    BytesPair(@loc.prop_video_frame_marking, b"\xE0"),
  ])
  ignore(
    relay.on_object_chunk(
      publisher,
      mk_chunk(1UL, 1UL, 0UL, 0UL, header.to_bytes(), b"expired"),
      1000UL,
    ),
  )
  assert_eq(relay.for_each_cached_keyframe(track, _ => ()), 0)
  let arrivals = []
  let recent = relay.for_each_cached_keyframe(track, now_ms=1499UL, obj => {
    arrivals.push(obj.arrival_ms)
  })
  let at_limit = relay.for_each_cached_keyframe(track, now_ms=1500UL, _ => ())
  let after_limit = relay.for_each_cached_keyframe(track, now_ms=1501UL, _ => ())
  assert_eq((recent, at_limit, after_limit), (1, 0, 0))
  assert_eq(arrivals, [1000UL])
}

///|
test "finite data captures start at the first buffered group, live joins use the latest group" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let track = mk_track([b"files"], b"part")
  let props : Array[@wire.KeyValuePair] = [
    IntPair(@wire.prop_max_cache_duration, 5000UL),
    BytesPair(0x3C01UL, b"lunacast/data"),
  ]
  let tid = relay
    .register_publisher(publisher, track, 1UL, track_properties=props)
    .unwrap()
  for id in 1..<4 {
    ignore(
      relay.on_object_chunk(
        publisher,
        mk_chunk(1UL, id.to_uint64(), 0UL, 0UL, b"", b"x"),
        1000UL + id.to_uint64(),
      ),
    )
    relay.on_subgroup_finished(
      publisher,
      1UL,
      id.to_uint64(),
      true,
      now_ms=1005UL,
    )
  }
  let prefix : Array[(UInt64, Bool)] = []
  ignore(
    relay.for_each_cached_keyframe(track, now_ms=1100UL, data_history=true, obj => {
      prefix.push((obj.group_id, obj.subgroup_end_of_group))
    }),
  )
  assert_eq(prefix, [(1UL, true), (2UL, true), (3UL, true)])
  let live = relay.add_peer().unwrap()
  let file = relay.add_peer().unwrap()
  let start : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_absolute_start,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  assert_true(
    relay.subscribe(live, 0UL, track, now_ms=1100UL)
    is Ok(late_join_objects=1, ..),
  )
  assert_true(
    relay.subscribe(
      file,
      0UL,
      track,
      now_ms=1100UL,
      params=mk_sub_params(order=Ascending, filter=start),
    )
    is Ok(late_join_objects=3, ..),
  )
  assert_true(
    relay.track_stats(tid) is Some({ kind: Data, cache_groups: 3, .. }),
  )
  let old = relay.add_peer().unwrap()
  assert_true(
    relay.subscribe(
      old,
      0UL,
      track,
      now_ms=6003UL,
      params=mk_sub_params(order=Ascending, filter=start),
    )
    is Ok(late_join_objects=0, ..),
  )
}

///|
test "a fresh object does not renew an expired sibling in the same data group" {
  for limit in [None, Some(0UL), Some(100UL)] {
    let relay = @relay.RelayEngine::new()
    let pub_id = relay.add_peer().unwrap()
    let tr = mk_track([b"file"], b"segment")
    let props = [@wire.lunacast_data_track]
    if limit is Some(ttl) {
      props.push(IntPair(@wire.prop_max_cache_duration, ttl))
    }
    ignore(
      relay
      .register_publisher(
        pub_id,
        tr,
        9UL,
        kind=Data,
        cache_mode=Windowed,
        track_properties=props,
      )
      .unwrap(),
    )
    for id in [0UL, 1UL] {
      ignore(
        relay.on_object_chunk(
          pub_id,
          mk_chunk(9UL, 4UL, 0UL, id, b"", b"x"),
          1000UL + 90UL * id,
        ),
      )
    }
    let snapshot = fn(now : UInt64) {
      let ids = []
      ignore(
        relay.for_each_cached_keyframe(tr, now_ms=now, data_history=true, obj => {
          ids.push(obj.object_id)
        }),
      )
      ids
    }
    match limit {
      None => assert_eq(snapshot(999999UL), [0UL, 1UL])
      Some(0UL) => assert_eq(snapshot(1091UL), [])
      Some(_) => {
        assert_eq(snapshot(1099UL), [0UL, 1UL])
        assert_eq(snapshot(1100UL), [1UL])
        assert_eq(snapshot(1101UL), [1UL])
        assert_eq(snapshot(1190UL), [])
      }
    }
  }
}
