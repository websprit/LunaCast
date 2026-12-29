///|
test "closing a track watch removes its live children and leaves an independent subscription alone" {
  let relay = @relay.RelayEngine::new()
  let src = relay.add_peer().unwrap()
  let dst = relay.add_peer().unwrap()
  let track = mk_track([b"room", b"demo"], b"video")
  let other = { ..track, name: b"audio", }
  let first = relay.register_publisher(src, track, 1UL).unwrap()
  let mut spawned = None
  let collect = fn(dc : @relay.DownstreamControl) {
    if dc is InitiatePublish(sub_req_id~, ..) {
      spawned = Some(sub_req_id)
    }
  }
  assert_true(
    relay.subscribe_tracks(dst, 0UL, track.track_ns, on_downstream=collect)
    is Ok(..),
  )
  let child = spawned.unwrap()
  assert_true(relay.unsubscribe(dst, child))
  // The numeric id can be used by an unrelated local binding after teardown.
  assert_true(relay.subscribe(dst, child, track) is Ok(..))
  let second = relay
    .register_publisher(src, other, 2UL, on_downstream=collect)
    .unwrap()
  assert_true(spawned != Some(child))
  assert_eq(relay.track_subscriber_count(first), 1)
  assert_eq(relay.track_subscriber_count(second), 1)
  assert_true(relay.unsubscribe_tracks(dst, 0UL))
  assert_eq(relay.subscription_track(dst, child), Some(track))
  assert_eq(relay.track_subscriber_count(first), 1)
  assert_eq(relay.track_subscriber_count(second), 0)
}
