///|
test "cached L2 objects keep their age across clock origins and fail closed on skew" {
  assert_eq(replay_arrival(10_000UL, 10_099UL, 500UL, 100UL), Some(401UL))
  assert_eq(replay_arrival(10_000UL, 10_100UL, 500UL, 100UL), None)
  assert_eq(replay_arrival(10_000UL, 10_200UL, 500UL, 100UL), None)
  assert_eq(replay_arrival(10_000UL, 9_999UL, 500UL, 100UL), None)
  assert_eq(replay_arrival(10_000UL, 10_099UL, 10UL, 100UL), None)
  assert_eq(replay_arrival(10_000UL, 10_000UL, 1UL, 0UL), None)
  assert_eq(loop_cache_limit([]), None)
  assert_eq(
    loop_cache_limit([IntPair(@wire.prop_max_cache_duration, 0UL)]),
    Some(0UL),
  )
}

///|
test "an invalid sibling ACK must not discard a cache restriction" {
  assert_eq(decode_sibling_properties(b""), Some([]))
  assert_eq(
    decode_sibling_properties(b"\x04\x00"),
    Some([IntPair(@wire.prop_max_cache_duration, 0UL)]),
  )
  assert_eq(decode_sibling_properties(b"\x04"), None)
  assert_eq(decode_sibling_properties(b"\x04\x01\x01\x03a"), None)
  assert_eq(decode_sibling_properties(b"\x04\x01\x00\x02"), None)
}

///|
test "final cleanup retires exactly the L2 aliases held during GOAWAY" {
  let rt = fetch_test_worker(b'\x00')
  let first = repair_test_track
  let second = { ..first, name: b"other", }
  let sfu_track = { ..first, name: b"local", }
  assert_true(
    rt.relay.register_publisher(rt.loop_pub_peer, first, 42UL) is Some(_),
  )
  assert_true(
    rt.relay.register_publisher(rt.loop_pub_peer, second, 43UL) is Some(_),
  )
  assert_true(
    rt.relay.register_publisher(rt.sfu_pub_peer, sfu_track, 42UL) is Some(_),
  )
  rt.shutdown_l2_aliases.push(42UL)
  rt.shutdown_l2_aliases.push(43UL)
  assert_true(rt.relay.is_publisher_bound(first))
  rt.release_shutdown_aliases()
  assert_false(rt.relay.is_publisher_bound(first))
  assert_false(rt.relay.is_publisher_bound(second))
  assert_eq(rt.shutdown_l2_aliases.length(), 0)
  rt.release_shutdown_aliases()
  assert_true(rt.relay.is_publisher_bound(sfu_track))
}
