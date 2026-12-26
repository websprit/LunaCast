///|
test "pending pull reselects only an eligible owner and cancels its replacement" {
  let relay = @relay.RelayEngine::new()
  let old = relay.add_peer().unwrap()
  let fresh = relay.add_peer().unwrap()
  let viewer = relay.add_peer().unwrap()
  let other = relay.add_peer().unwrap()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"alice"], },
    name: b"video",
  }
  for p in [old, viewer, fresh] {
    assert_true(relay.publish_namespace(p, track.track_ns, _ => ()))
  }
  assert_true(relay.publish_namespace(other, { parts: [b"other"], }, _ => ()))
  guard relay.subscribe(viewer, 0UL, track) is Ok(track_id=tid, ..) else {
    fail("missing initial pull")
  }
  assert_eq(relay.pending_pull_publishers(tid), [old, fresh])
  let seen = []
  assert_false(
    relay.retry_pending_pull(tid, old, [], p => {
      seen.push(p)
      false
    }),
  )
  assert_eq(seen, [fresh])
  assert_false(relay.retry_pending_pull(tid, old, [fresh], _ => true))
  assert_true(relay.retry_pending_pull(tid, old, [], p => p == fresh))
  assert_false(relay.retry_pending_pull(tid, old, [], _ => true))
  let actions = []
  assert_true(relay.unsubscribe(viewer, 0UL, on_upstream=a => actions.push(a)))
  assert_eq(actions, [
    @relay.UnsubscribeUpstream(peer=fresh, track_id=tid, track~),
  ])
  assert_false(relay.retry_pending_pull(tid, fresh, [], _ => true))
}

///|
test "a bound publisher cannot be displaced by a delayed retry" {
  let relay = @relay.RelayEngine::new()
  let first = relay.add_peer().unwrap()
  let second = relay.add_peer().unwrap()
  let viewer = relay.add_peer().unwrap()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"stream"], },
    name: b"audio",
  }
  for p in [first, second] {
    assert_true(relay.publish_namespace(p, track.track_ns, _ => ()))
  }
  assert_true(relay.subscribe(viewer, 0UL, track) is Ok(..))
  let tid = relay.register_publisher(first, track, 4UL).unwrap()
  assert_true(relay.pending_pull_publishers(tid).is_empty())
  assert_false(relay.retry_pending_pull(tid, first, [], _ => true))
  assert_true(relay.is_publisher_bound(track))
}

///|
test "internal control references keep the source without queuing duplicate media" {
  let relay = @relay.RelayEngine::new()
  assert_true(relay.add_peer(control_only=true) is None)
  let owner = relay.add_peer().unwrap()
  let sink = relay.add_peer(is_internal=true, control_only=true).unwrap()
  let viewer = relay.add_peer().unwrap()
  let track = mk_track([b"loop"], b"video")
  ignore(relay.register_publisher(owner, track, 0UL, kind=Video).unwrap())
  assert_true(relay.subscribe(sink, 1UL, track) is Ok(..))
  let props = mk_loc_video_props(90000UL, true, false, b'\x00')
  let keyframe = mk_chunk(0UL, 1UL, 0UL, 0UL, props, b"keyframe")
  assert_eq(relay.on_object_chunk(owner, keyframe, 2UL), 0)
  assert_true(
    relay.subscribe(sink, 2UL, track, now_ms=3UL) is Ok(late_join_objects=0, ..),
  )
  assert_true(
    relay.subscribe(viewer, 3UL, track, now_ms=3UL)
    is Ok(late_join_objects=1, ..),
  )
  let delta = mk_chunk(0UL, 1UL, 0UL, 1UL, b"", b"delta")
  assert_eq(relay.on_object_chunk(owner, delta, 4UL), 1)
  assert_eq(relay.peer_stats(sink).unwrap().queued_bytes, 0)
  assert_true(relay.poll_peer_next(sink, 4UL) is Idle)
  assert_true(relay.peer_stats(viewer).unwrap().queued_bytes > 0)
  assert_true(relay.unsubscribe(sink, 1UL))
  assert_true(relay.unsubscribe(sink, 2UL))
  assert_true(relay.subscription_track(viewer, 3UL) is Some(_))
}
