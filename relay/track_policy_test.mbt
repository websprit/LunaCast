///|
test "an audio declaration disables caching across publisher changes and relay hops" {
  let rt = @relay.RelayEngine::new()
  let first = rt.add_peer().unwrap()
  let next = rt.add_peer().unwrap()
  let track = mk_track([b"room"], b"speech")
  let tid = rt.register_publisher(first, track, 1UL).unwrap()
  ignore(
    rt.on_object_chunk(first, mk_chunk(1UL, 1UL, 0UL, 0UL, b"", b"first"), 1UL),
  )
  assert_true(rt.track_cache_bytes(tid).unwrap() > 0L)
  let props : Array[@wire.KeyValuePair] = [
    BytesPair(0x3C01UL, b"lunacast/audio"),
    IntPair(@wire.prop_max_cache_duration, 900UL),
  ]
  assert_true(
    rt.register_publisher(
      next,
      track,
      2UL,
      allow_replace=false,
      track_properties=props,
    )
    is None,
  )
  assert_true(rt.track_stats(tid) is Some({ kind: Video, .. }))
  assert_true(rt.track_cache_bytes(tid).unwrap() > 0L)
  assert_eq(
    rt.register_publisher(next, track, 2UL, track_properties=props),
    Some(tid),
  )
  assert_true(rt.track_stats(tid) is Some({ kind: Audio, .. }))
  assert_eq(rt.track_cache_bytes(tid), Some(0L))
  ignore(
    rt.on_object_chunk(next, mk_chunk(2UL, 1UL, 0UL, 0UL, b"", b"live"), 2UL),
  )
  assert_eq(rt.track_cache_bytes(tid), Some(0L))
  let hop = @relay.RelayEngine::new()
  let upstream = hop.add_peer().unwrap()
  let dest = hop
    .register_publisher(
      upstream,
      track,
      3UL,
      track_properties=rt.track_properties(tid),
    )
    .unwrap()
  assert_true(hop.track_stats(dest) is Some({ kind: Audio, .. }))
  ignore(
    hop.on_object_chunk(
      upstream,
      mk_chunk(3UL, 1UL, 0UL, 0UL, b"", b"live"),
      3UL,
    ),
  )
  assert_eq(hop.track_cache_bytes(dest), Some(0L))
  assert_eq(rt.register_publisher(first, track, 4UL), Some(tid))
  ignore(
    rt.on_object_chunk(first, mk_chunk(4UL, 1UL, 0UL, 0UL, b"", b"new"), 4UL),
  )
  assert_true(rt.track_stats(tid) is Some({ kind: Video, .. }))
  assert_true(rt.track_cache_bytes(tid).unwrap() > 0L)
}

///|
test "zero cache duration wins over explicit caching and unrelated app properties" {
  let rt = @relay.RelayEngine::new()
  let publisher = rt.add_peer().unwrap()
  let track = mk_track([b"room"], b"custom")
  let tid = rt
    .register_publisher(publisher, track, 1UL, cache_mode=Windowed, track_properties=[
      IntPair(@wire.prop_max_cache_duration, 0UL),
      BytesPair(0x3C01UL, b"other/audio"),
    ])
    .unwrap()
  ignore(
    rt.on_object_chunk(
      publisher,
      mk_chunk(1UL, 1UL, 0UL, 0UL, b"", b"first"),
      1UL,
    ),
  )
  assert_true(rt.track_stats(tid) is Some({ kind: Video, .. }))
  assert_eq(rt.track_cache_bytes(tid), Some(0L))
}

///|
fn object_policy_props(kv : @wire.KeyValuePair) -> Bytes raise {
  let buf = Buffer()
  @wire.encode_kvps(buf, [IntPair(@loc.prop_timestamp, 1UL), kv])
  buf.to_bytes()
}

///|
test "late audio declaration blocks the very first object and future replay" {
  let rt = @relay.RelayEngine::new()
  let peer = rt.add_peer().unwrap()
  let track = mk_track([b"room"], b"speech")
  let tid = rt
    .register_publisher(peer, track, 1UL, cache_mode=Windowed)
    .unwrap()
  let props = object_policy_props(@wire.lunacast_audio_track)
  ignore(
    rt.on_object_chunk(peer, mk_chunk(1UL, 1UL, 0UL, 0UL, props, b"voice"), 1UL),
  )
  assert_true(rt.track_stats(tid) is Some({ kind: Audio, .. }))
  assert_eq(rt.track_cache_bytes(tid), Some(0L))
  ignore(
    rt.on_object_chunk(peer, mk_chunk(1UL, 2UL, 0UL, 0UL, b"", b"more"), 2UL),
  )
  assert_true(rt.latest_cached_object(track) is None)
}

///|
test "a late restriction invalidates the cache and reaches new downstream relays" {
  let rt = @relay.RelayEngine::new()
  let peer = rt.add_peer().unwrap()
  let track = mk_track([b"room"], b"speech")
  let tid = rt
    .register_publisher(peer, track, 1UL, track_properties=[
      IntPair(@wire.prop_max_cache_duration, 999UL),
    ])
    .unwrap()
  ignore(
    rt.on_object_chunk(peer, mk_chunk(1UL, 1UL, 0UL, 0UL, b"", b"old"), 1UL),
  )
  assert_true(rt.track_cache_bytes(tid).unwrap() > 0L)
  let props = object_policy_props(@wire.lunacast_audio_track)
  ignore(
    rt.on_object_chunk(peer, mk_chunk(1UL, 2UL, 0UL, 0UL, props, b"live"), 2UL),
  )
  assert_true(rt.latest_cached_object(track) is None)
  let advertised = rt.track_properties(tid)
  assert_eq(advertised.length(), 2)
  assert_true(advertised.contains(IntPair(@wire.prop_max_cache_duration, 0UL)))
  assert_true(advertised.contains(@wire.lunacast_audio_track))
  let hop = @relay.RelayEngine::new()
  let downstream = hop
    .register_publisher(
      hop.add_peer().unwrap(),
      track,
      1UL,
      track_properties=advertised,
    )
    .unwrap()
  assert_true(hop.track_stats(downstream) is Some({ kind: Audio, .. }))
}

///|
test "other applications and public audio levels never reclassify a data track" {
  let rt = @relay.RelayEngine::new()
  let peer = rt.add_peer().unwrap()
  let track = mk_track([b"room"], b"speech")
  let tid = rt
    .register_publisher(peer, track, 1UL, kind=Data, cache_mode=Windowed)
    .unwrap()
  let hints : Array[@wire.KeyValuePair] = [
    BytesPair(@wire.lunacast_audio_track.key(), b"other/audio"),
    BytesPair(0x3C03UL, b"lunacast/audio"),
    IntPair(@loc.prop_audio_level, 123UL),
  ]
  for i, hint in hints {
    let props = object_policy_props(hint)
    let g = i.to_uint64() + 1UL
    ignore(
      rt.on_object_chunk(peer, mk_chunk(1UL, g, 0UL, 0UL, props, b"clip"), g),
    )
    assert_true(rt.track_stats(tid) is Some({ kind: Data, .. }))
    assert_true(rt.track_cache_bytes(tid).unwrap() > 0L)
  }
}

///|
test "an audio hint restricts a timeline without changing its routing kind" {
  let rt = @relay.RelayEngine::new()
  let peer = rt.add_peer().unwrap()
  let track = mk_track([b"room"], b"events")
  let tid = rt
    .register_publisher(peer, track, 1UL, kind=Data, cache_mode=Windowed)
    .unwrap()
  let props = object_policy_props(@wire.lunacast_audio_track)
  ignore(
    rt.on_object_chunk(peer, mk_chunk(1UL, 1UL, 0UL, 0UL, props, b"live"), 1UL),
  )
  assert_true(rt.track_stats(tid) is Some({ kind: Data, .. }))
  assert_eq(rt.track_cache_bytes(tid), Some(0L))
}

///|
test "a new publisher can reuse a name after a late audio declaration" {
  let rt = @relay.RelayEngine::new()
  let first = rt.add_peer().unwrap()
  let next = rt.add_peer().unwrap()
  let track = mk_track([b"room"], b"speech")
  let tid = rt.register_publisher(first, track, 1UL).unwrap()
  let props = object_policy_props(@wire.lunacast_audio_track)
  ignore(
    rt.on_object_chunk(first, mk_chunk(1UL, 1UL, 0UL, 0UL, props, b"live"), 1UL),
  )
  assert_eq(
    rt.register_publisher(next, track, 2UL, kind=Data, cache_mode=Windowed),
    Some(tid),
  )
  ignore(
    rt.on_object_chunk(next, mk_chunk(2UL, 1UL, 0UL, 0UL, b"", b"replay"), 2UL),
  )
  assert_true(rt.track_stats(tid) is Some({ kind: Data, .. }))
  assert_true(rt.track_cache_bytes(tid).unwrap() > 0L)
  assert_true(rt.track_properties(tid).is_empty())
}
