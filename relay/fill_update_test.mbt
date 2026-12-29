///|
test "FILL uses the effective subscription after an update, rejects stale request ids and preserves explicit overrides" {
  let relay = @relay.RelayEngine::new()
  let origin = relay.add_peer().unwrap()
  let viewer = relay.add_peer().unwrap()
  let track = mk_track([b"live", b"fill"], b"video")
  ignore(
    relay
    .register_publisher(origin, track, 2UL, kind=Video, cache_mode=Windowed)
    .unwrap(),
  )
  let none : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_none,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  let relative = {
    ..none,
    filter_type: @wire.loc_filter_relative_start,
    start_group: 1UL,
  }
  let read = fn(
    id : UInt64,
    params : Array[@wire.MessageParam],
    descending : Bool,
  ) -> Array[UInt64] raise {
    let buf = Buffer()
    guard relay.handle_fetch(
        viewer,
        id,
        track,
        none,
        params~,
        inherit_sub_req_id=Some(2UL),
        buf,
      )
      is ServedFromCache(objects_written~, ..) else {
      fail("unexpected cache miss")
    }
    if objects_written == 0 {
      return []
    }
    let data = buf.to_bytes()
    guard @wire.parse_uni_stream_header(data[:]) is Some((FetchStream(got), n)) else {
      fail("missing FILL header")
    }
    assert_eq(got, id)
    let ids = []
    @wire.FetchReader::new(id, descending~).feed(data[n:], true, ch => {
      if ch.status == @wire.obj_status_normal {
        ids.push(ch.group_id)
      }
    })
    assert_eq(ids.length(), objects_written)
    ids
  }
  assert_true(
    relay.subscribe(viewer, 2UL, track, params=mk_sub_params(filter=relative))
    is Ok(..),
  )
  assert_eq(read(2UL, [], true), [])
  for gid in [4UL, 5UL, 6UL] {
    ignore(
      relay.on_object_chunk(
        origin,
        mk_chunk(2UL, gid, 0UL, 0UL, b"", b"video"),
        gid,
      ),
    )
    relay.on_subgroup_finished(origin, 2UL, gid, true)
  }
  assert_eq(read(4UL, [], true), [6UL])
  assert_true(
    relay.update_subscription(viewer, 2UL, [
      { ptype: @wire.param_paused, value: U8(b'\x01'), },
    ]),
  )
  assert_eq(read(6UL, [], true), [])
  let last_two = { ..relative, start_group: 2UL, }
  assert_true(
    relay.update_subscription(viewer, 2UL, [
      { ptype: @wire.param_paused, value: U8(b'\x00'), },
      { ptype: @wire.param_location_filter, value: LocFilter(last_two), },
    ]),
  )
  assert_eq(read(8UL, [], true), [6UL, 5UL])
  assert_eq(
    read(
      10UL,
      [
        { ptype: @wire.param_location_filter, value: LocFilter(none), },
        { ptype: @wire.param_group_order, value: U8(b'\x01'), },
      ],
      false,
    ),
    [4UL, 5UL, 6UL],
  )
  assert_eq(read(12UL, [], true), [6UL, 5UL])
  assert_true(relay.unsubscribe(viewer, 2UL))
  assert_true(
    relay.handle_fetch(
      viewer,
      14UL,
      track,
      none,
      inherit_sub_req_id=Some(2UL),
      Buffer(),
    )
    is Error(code~, ..) &&
    code == @wire.req_err_does_not_exist,
  )
}
