///|
test "FETCH routes an unresolved track or out-of-window start only to a different upstream" {
  let e = RelayEngine::new()
  let src = e.add_peer().unwrap()
  let dst = e.add_peer().unwrap()
  let tr = engine_test_name()
  let buf = Buffer()
  let all = bounded_filter(@wire.loc_filter_none, 0UL, 0UL)
  let reserved = { ..tr, track_ns: { parts: [b"."], }, }
  assert_true(
    e.handle_fetch(dst, 0UL, reserved, all, buf) is Error(code~, ..) &&
    code == @wire.req_err_does_not_exist,
  )
  assert_true(
    e.handle_fetch(PeerId::invalid(), 0UL, tr, all, buf) is Error(code~, ..) &&
    code == @wire.req_err_internal_error,
  )
  for kind in [@wire.loc_filter_relative_start, @wire.loc_filter_next_object] {
    assert_true(
      e.handle_fetch(dst, 0UL, tr, { ..all, filter_type: kind, }, buf)
      is Error(code~, ..) &&
      code == @wire.req_err_invalid_range,
    )
  }
  assert_true(
    e.handle_fetch(
      dst,
      0UL,
      tr,
      all,
      params=[{ ptype: @wire.param_objectid_filter, value: U8(1), }],
      buf,
    )
    is Error(code~, ..) &&
    code == @wire.req_err_invalid_filter,
  )
  assert_eq(e.stats().cache_misses, 0UL)
  assert_true(e.publish_namespace(src, tr.track_ns, _ => ()))
  assert_eq(
    e.handle_fetch(dst, 2UL, tr, all, buf),
    CacheMiss(track_id=TrackId::invalid(), upstream_peer=src),
  )
  let other = engine_test_name(name=b"uncached")
  let live = e
    .register_publisher(src, other, 2UL, kind=Video, cache_mode=Disabled)
    .unwrap()
  assert_eq(
    e.handle_fetch(dst, 4UL, other, all, buf),
    CacheMiss(track_id=live, upstream_peer=src),
  )
  let id = e.register_publisher(src, tr, 1UL, cache_mode=Windowed).unwrap()
  let dg = {
    ..relay_test_object(1UL, 0UL, track=id),
    delivery: @wire.Datagram,
  }
  ignore(e.on_fast_object(dg, 1UL))
  let objects = []
  assert_eq(e.for_each_cached_keyframe(tr, o => objects.push(o)), 1)
  assert_true(objects is [{ delivery: Datagram, group_id: 1UL, .. }])
  let future = bounded_filter(@wire.loc_filter_absolute_start, 9UL, 0UL)
  assert_eq(
    e.handle_fetch(dst, 6UL, tr, future, buf),
    CacheMiss(track_id=id, upstream_peer=src),
  )
  assert_true(
    e.handle_fetch(src, 0UL, tr, future, buf) is Error(code~, ..) &&
    code == @wire.req_err_invalid_range,
  )
  assert_eq(e.stats().cache_misses, 3UL)
  assert_eq(buf.to_bytes(), b"")
}

///|
test "FirstObjectId continuation maps its gap to the original subgroup and ignores stale FIN" {
  let e = RelayEngine::new()
  let src = e.add_peer().unwrap()
  let dst = e.add_peer().unwrap()
  let tr = engine_test_name()
  let tid = e.register_publisher(src, tr, 7UL, cache_mode=Windowed).unwrap()
  assert_true(e.subscribe(dst, 0UL, tr) is Ok(..))
  let h = { ..relay_header(7UL), subgroup_id: 3UL, }
  let obj : @wire.ObjectChunk = {
    delivery: Subgroup,
    track_alias: 7UL,
    request_id: 0UL,
    group_id: 1UL,
    subgroup_id: 3UL,
    object_id: 2UL,
    priority: 128,
    default_priority: true,
    end_of_group: false,
    status: @wire.obj_status_normal,
    properties: b""[:],
    payload_len: 1,
    offset: 0,
    data: b"x"[:],
  }
  e.on_subgroup_header(src, h, stream_id=2UL)
  assert_eq(e.on_object_chunk(src, obj, 1UL, stream_id=2UL), 1)
  guard e.poll_peer_next(dst, 1UL) is SendSubgroupObject(stream_id=first, ..) else {
    fail("first stream")
  }
  let continuation = {
    ..h,
    subgroup_id_mode: @wire.FirstObjectId,
    subgroup_id: 0UL,
    first_object: false,
  }
  e.on_subgroup_header(src, continuation, stream_id=6UL)
  assert_eq(
    e.on_object_chunk(src, { ..obj, object_id: 3UL, }, 2UL, stream_id=6UL),
    1,
  )
  e.on_subgroup_finished(src, 7UL, 1UL, true, subgroup_id=3UL, stream_id=2UL)
  let hub = e.tracks.get(tid.key).unwrap()
  assert_false(hub.cache.is_group_complete(1UL))
  assert_true(
    e.poll_peer_next(dst, 2UL) is ResetStream(stream_id~, ..) &&
    stream_id == first,
  )
  assert_true(
    e.poll_peer_next(dst, 2UL) is SendSubgroupObject(stream_id~, ..) &&
    stream_id != first,
  )
  e.on_subgroup_finished(src, 7UL, 1UL, true, subgroup_id=3UL, stream_id=6UL)
  assert_true(hub.cache.is_group_complete(1UL))
  e.on_subgroup_finished(src, 8UL, 9UL, true)
  e.on_upstream_stream_reset(src, 8UL, 9UL, 0UL)
  assert_false(hub.cache.is_group_complete(9UL))
}

///|
test "muted track index evicts stale names in batches before displacing active entries" {
  let e = RelayEngine::new()
  let src = e.add_peer(is_internal=true).unwrap()
  for i in 0..<4096 {
    let buf = Buffer()
    @wire.write_varint(buf, i.to_uint64())
    let tr = engine_test_name(name=buf.to_bytes())
    if i < 3584 {
      assert_true(
        e.register_publisher(src, tr, i.to_uint64(), cache_mode=Disabled)
        is Some(_),
      )
    }
    e.set_track_muted(tr, true)
  }
  let extra = engine_test_name()
  e.set_track_muted(extra, true)
  assert_eq(e.export_muted_tracks().length(), 3585)
  assert_true(e.is_track_muted(extra))
  assert_true(e.is_track_muted(engine_test_name(name=b"\x00")))
  assert_true(
    e.register_publisher(src, extra, 5000UL, cache_mode=Disabled) is Some(_),
  )
  for i in 3584..<4095 {
    let buf = Buffer()
    @wire.write_varint(buf, i.to_uint64())
    let tr = engine_test_name(name=buf.to_bytes())
    assert_true(
      e.register_publisher(src, tr, i.to_uint64(), cache_mode=Disabled)
      is Some(_),
    )
    e.set_track_muted(tr, true)
  }
  let next = engine_test_name(name=b"next")
  e.set_track_muted(next, true)
  assert_true(e.is_track_muted(next))
  assert_eq(e.export_muted_tracks().length(), 4096)
}
