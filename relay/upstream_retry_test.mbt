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
  assert_false(relay.retry_pending_pull(tid, first, [], _ => true))
  assert_true(relay.is_publisher_bound(track))
}
