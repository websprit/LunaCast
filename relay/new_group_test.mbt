///|
test "only a failed current NEW_GROUP_REQUEST may release deduplication" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let subscriber = relay.add_peer().unwrap()
  let track = mk_track([b"room", b"feedback"], b"video")
  let props : Array[@wire.KeyValuePair] = [
    IntPair(@wire.prop_dynamic_groups, 1UL),
  ]
  ignore(
    relay.register_publisher(publisher, track, 1UL, track_properties=props),
  )
  assert_true(relay.subscribe(subscriber, 0UL, track) is Ok(..))
  let attempts : Array[@relay.UpstreamAction] = []
  let request = fn(group : UInt64) {
    relay.update_subscription(
      subscriber,
      0UL,
      [{ ptype: @wire.param_new_group_request, value: VarInt(group), }],
      on_upstream=a => attempts.push(a),
    )
  }
  assert_true(request(0UL))
  assert_true(request(0UL))
  assert_eq(attempts.length(), 1)
  relay.reject_new_group(attempts[0])
  assert_true(request(0UL))
  assert_eq(attempts.length(), 2)
  // Same fields, different attempt. Replaying the first failure must be harmless.
  relay.reject_new_group(attempts[0])
  assert_true(request(0UL))
  assert_eq(attempts.length(), 2)
  assert_true(request(4UL))
  relay.reject_new_group(attempts[1])
  assert_true(request(4UL))
  assert_eq(attempts.length(), 3)
  // A new publisher cannot satisfy a request delivered to its predecessor.
  let replacement = relay.add_peer().unwrap()
  ignore(
    relay.register_publisher(replacement, track, 1UL, track_properties=props),
  )
  assert_true(request(4UL))
  assert_eq(attempts.length(), 4)
  assert_true(
    attempts[3] is RequestNewGroupUpstream(peer~, ..) && peer == replacement,
  )
}

///|
test "a rejected higher group preserves the delivered group until progress or handoff" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let subscriber = relay.add_peer().unwrap()
  let track = mk_track([b"room", b"retry"], b"video")
  let props : Array[@wire.KeyValuePair] = [
    IntPair(@wire.prop_dynamic_groups, 1UL),
  ]
  ignore(
    relay.register_publisher(publisher, track, 1UL, track_properties=props),
  )
  assert_true(relay.subscribe(subscriber, 0UL, track) is Ok(..))
  let attempts : Array[@relay.UpstreamAction] = []
  let request = fn(group : UInt64, reject : Bool) {
    relay.update_subscription(
      subscriber,
      0UL,
      [{ ptype: @wire.param_new_group_request, value: VarInt(group), }],
      on_upstream=action => {
        attempts.push(action)
        if reject {
          relay.reject_new_group(action)
        }
      },
    )
  }
  assert_true(request(11UL, false))
  assert_true(request(12UL, true))
  assert_true(request(12UL, true))
  assert_true(request(11UL, false))
  assert_eq(attempts.length(), 3)
  assert_true(request(12UL, false))
  relay.reject_new_group(attempts[2])
  assert_true(request(12UL, false))
  assert_eq(attempts.length(), 4)
  assert_true(request(13UL, true))
  ignore(
    relay.on_object_chunk(
      publisher,
      mk_chunk(1UL, 1UL, 0UL, 0UL, b"", b"frame"),
      10UL,
    ),
  )
  relay.reject_new_group(attempts[4])
  assert_true(request(11UL, false))
  assert_eq(attempts.length(), 6)
  assert_true(request(12UL, true))
  let replacement = relay.add_peer().unwrap()
  ignore(
    relay.register_publisher(replacement, track, 1UL, track_properties=props),
  )
  relay.reject_new_group(attempts[6])
  assert_true(request(11UL, false))
  assert_eq(attempts.length(), 8)
}

///|
test "a live replacement starts a new group space without replaying its predecessor" {
  let relay = @relay.RelayEngine::new()
  let old = relay.add_peer().unwrap()
  let fresh = relay.add_peer().unwrap()
  let watcher = relay.add_peer().unwrap()
  let video = mk_track([b"room", b"handover"], b"video")
  let props : Array[@wire.KeyValuePair] = [
    IntPair(@wire.prop_dynamic_groups, 1UL),
  ]
  let tid = relay
    .register_publisher(old, video, 0UL, track_properties=props)
    .unwrap()
  assert_true(relay.subscribe(watcher, 0UL, video) is Ok(..))
  let meta = mk_loc_video_props(90000UL, true, false, b'\x00')
  ignore(
    relay.on_object_chunk(
      old,
      mk_chunk(0UL, 100UL, 0UL, 0UL, meta, b"old"),
      10UL,
    ),
  )
  relay.record_upstream_largest(tid, 101UL, 0UL)
  // Neither a refused replacement nor another alias of the same publisher
  // may discard the current publication.
  assert_eq(
    relay.register_publisher(fresh, video, 0UL, allow_replace=false),
    None,
  )
  ignore(relay.register_publisher(old, video, 1UL, track_properties=props))
  assert_eq(relay.query_track_status(video), Some(Some((101UL, 0UL))))
  assert_true(relay.track_cache_bytes(tid).unwrap() > 0L)
  assert_eq(
    relay.register_publisher(fresh, video, 0UL, track_properties=props),
    Some(tid),
  )
  assert_eq(relay.query_track_status(video), Some(None))
  assert_eq(relay.track_cache_bytes(tid), Some(0L))
  assert_eq(relay.poll_peer_next(watcher, 12UL), Idle)
  ignore(
    relay.on_object_chunk(
      fresh,
      mk_chunk(0UL, 0UL, 0UL, 0UL, meta, b"fresh"),
      15UL,
    ),
  )
  let requests : Array[UInt64] = []
  for group in [1UL, 0UL] {
    assert_true(
      relay.update_subscription(
        watcher,
        0UL,
        [{ ptype: @wire.param_new_group_request, value: VarInt(group), }],
        on_upstream=action => {
          if action is RequestNewGroupUpstream(requested_group~, ..) {
            requests.push(requested_group)
          }
        },
      ),
    )
  }
  assert_eq(requests, [1UL])
  assert_eq(relay.query_track_status(video), Some(Some((0UL, 0UL))))
  guard relay.poll_peer_next(watcher, 16UL) is SendSubgroupObject(payload~, ..) else {
    fail("expected replacement media")
  }
  assert_eq(payload.to_owned(), b"fresh")
}

///|
test "live replacement cancels staged replay and preserves PUBLISH_DONE stream counts" {
  let relay = @relay.RelayEngine::new()
  let old = relay.add_peer().unwrap()
  let fresh = relay.add_peer().unwrap()
  let watcher = relay.add_peer().unwrap()
  let track = mk_track([b"room", b"handover"], b"large-video")
  ignore(relay.register_publisher(old, track, 0UL))
  let props = mk_loc_video_props(90_000UL, true, false, b'\x00')
  let large = make_payload(180_000, b'\x5C')
  ignore(
    relay.on_object_chunk(
      old,
      mk_chunk(0UL, 80UL, 0UL, 0UL, props, large),
      10UL,
    ),
  )
  guard relay.subscribe(watcher, 0UL, track, now_ms=11UL)
    is Ok(late_join_objects=1, ..) else {
    fail("expected a staged replay")
  }
  guard relay.poll_peer_next(watcher, 12UL)
    is SendSubgroupObject(stream_id=old_stream, ..) else {
    fail("expected first slice")
  }
  ignore(relay.register_publisher(fresh, track, 0UL))
  assert_true(
    relay.poll_peer_next(watcher, 13UL) is ResetStream(stream_id~, ..) &&
    stream_id == old_stream,
  )
  assert_eq(relay.poll_peer_next(watcher, 13UL), Idle)
  assert_eq(relay.peer_stats(watcher).unwrap().queued_bytes, 0)
  ignore(
    relay.on_object_chunk(
      fresh,
      mk_chunk(0UL, 0UL, 0UL, 0UL, props, b"new"),
      14UL,
    ),
  )
  guard relay.poll_peer_next(watcher, 15UL)
    is SendSubgroupObject(stream_id~, payload~, ..) else {
    fail("expected new media")
  }
  assert_true(stream_id != old_stream)
  assert_eq(payload.to_owned(), b"new")
  let counts : Array[UInt64] = []
  relay.unregister_publisher(fresh, 0UL, on_downstream=msg => {
    if msg is PublishDone(stream_count~, ..) {
      counts.push(stream_count)
    }
  })
  assert_eq(counts, [2UL])
}
