///|
test "live video repair requires a matching active subscription and source" {
  let rt = @relay.RelayEngine::new()
  let pub_peer = rt.add_peer().unwrap()
  let a = rt.add_peer().unwrap()
  let b = rt.add_peer().unwrap()
  let track = mk_track([b"room", b"test", b"publisher"], b"video-720p-sframe")
  let tid = rt.register_publisher(pub_peer, track, 2UL, kind=Video).unwrap()
  let check = () => rt.video_repair_source(a, track, 17UL, 5UL)
  assert_true(check() is None)
  let filter : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_absolute_range,
    start_group: 17UL,
    start_object: 2UL,
    end_group_delta: 0UL,
    end_object: 10UL,
  }
  assert_true(
    rt.subscribe(a, 6UL, track, params=mk_sub_params(filter~)) is Ok(..),
  )
  assert_eq(check(), Some((tid, pub_peer, 6UL)))
  assert_true(rt.video_repair_source(a, track, 17UL, 0UL) is None)
  assert_true(rt.video_repair_source(a, track, 17UL, 1UL) is None)
  assert_true(rt.video_repair_source(a, track, 18UL, 5UL) is None)
  assert_true(rt.video_repair_source(b, track, 17UL, 5UL) is None)
  rt.set_track_muted(track, true)
  assert_true(check() is None)
  rt.set_track_muted(track, false)
  assert_true(rt.set_subscription_congestion_paused(a, 6UL, tid, true))
  assert_true(check() is None)
  assert_true(rt.set_subscription_congestion_paused(a, 6UL, tid, false))
  assert_eq(check(), Some((tid, pub_peer, 6UL)))
  assert_true(
    rt.update_subscription(a, 6UL, [
      { ptype: @wire.param_paused, value: U8(b'\x01'), },
    ]),
  )
  assert_true(check() is None)
  assert_true(rt.unsubscribe(a, 6UL))
  assert_true(rt.subscribe(a, 8UL, track) is Ok(..))
  assert_eq(check(), Some((tid, pub_peer, 8UL)))
  rt.unregister_publisher(pub_peer, 2UL)
  assert_true(check() is None)
}

///|
test "exact repair FETCH of delta 5 returns complete ciphertext and LOC only, never partial or expired data" {
  let rt = @relay.RelayEngine::new()
  let publisher = rt.add_peer().unwrap()
  let viewer = rt.add_peer().unwrap()
  let track = mk_track([b"room", b"test", b"publisher"], b"video-720p-sframe")
  let filter : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_absolute_range,
    start_group: 1UL,
    start_object: 5UL,
    end_group_delta: 0UL,
    end_object: 5UL,
  }
  let params : Array[@wire.MessageParam] = [
    { ptype: @wire.param_location_filter, value: LocFilter(filter), },
    { ptype: @wire.param_fill_timeout, value: VarInt(500UL), },
    { ptype: @wire.param_include_properties, value: U8(b'\x00'), },
  ]
  ignore(
    rt
    .register_publisher(
      publisher,
      track,
      3UL,
      kind=Video,
      cache_mode=KeyframeOnly,
      track_properties=[IntPair(@wire.prop_max_cache_duration, 500UL)],
    )
    .unwrap(),
  )
  assert_true(rt.subscribe(viewer, 4UL, track) is Ok(..))
  let buf = Buffer()
  let fetch = fn(at) {
    buf.reset()
    rt.handle_fetch(viewer, 6UL, track, filter, now_ms=at, params~, buf)
  }
  let props = mk_loc_video_props(10UL, false, false, b'\x00')
  let p5 = mk_chunk(3UL, 1UL, 5UL, 5UL, props, b"prefix")
  let first = { ..p5, payload_len: 12, }
  ignore(rt.on_object_chunk(publisher, first, 100UL))
  ignore(
    rt.on_object_chunk(
      publisher,
      mk_chunk(3UL, 1UL, 6UL, 6UL, props, b"other"),
      110UL,
    ),
  )
  assert_true(
    fetch(112UL) is CacheMiss(upstream_peer~, ..) && upstream_peer == publisher,
  )
  assert_eq(buf.length(), 0)
  ignore(
    rt.on_object_chunk(
      publisher,
      { ..first, offset: 6, properties: b""[:], data: b"suffix"[:], },
      120UL,
    ),
  )
  assert_true(fetch(125UL) is ServedFromCache(objects_written=1, ..))
  let encoded = buf.to_bytes()
  let (_, n) = @wire.parse_uni_stream_header(encoded[:]).unwrap()
  let received = []
  @wire.FetchReader::new(6UL).feed(encoded[n:], true, ch => {
    received.push(
      (ch.group_id, ch.object_id, ch.properties.to_owned(), ch.data.to_owned()),
    )
  })
  assert_eq(received, [(1UL, 5UL, props, b"prefixsuffix")])
  assert_true(fetch(601UL) is ServedFromCache(objects_written=0, ..))
  rt.set_track_muted(track, true)
  assert_true(
    fetch(602UL) is Error(code~, ..) && code == @wire.req_err_unauthorized,
  )
}

///|
test "disabled caches never admit a live repair fast path" {
  let rt = @relay.RelayEngine::new()
  let publisher = rt.add_peer().unwrap()
  let peer = rt.add_peer().unwrap()
  let track = mk_track([b"room", b"private", b"camera"], b"video-720p-sframe")
  let tid = rt
    .register_publisher(publisher, track, 9UL, kind=Video, cache_mode=Disabled)
    .unwrap()
  assert_true(rt.subscribe(peer, 4UL, track) is Ok(..))
  let props = mk_loc_video_props(10UL, false, false, b'\x00')
  ignore(
    rt.on_object_chunk(
      publisher,
      mk_chunk(9UL, 1UL, 5UL, 5UL, props, b"private"),
      100UL,
    ),
  )
  assert_eq(rt.track_cache_bytes(tid), Some(0L))
  assert_true(rt.video_repair_source(peer, track, 1UL, 5UL) is None)
}
