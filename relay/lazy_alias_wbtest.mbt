///|
test "subscription-only peers allocate a receive table only for low publisher aliases" {
  let peer = PeerState::new(RelayConfig::default(), true, false)
  let a : TrackId = { key: { idx: 2, gen: 5U, }, }
  let b : TrackId = { key: { idx: 2, gen: 6U, }, }
  let high = fast_rx_alias_slots.to_uint64()
  let low = high - 1UL
  peer.unbind_rx_alias(low)
  assert_false(peer.lookup_rx_track(low).is_valid())
  assert_true(peer.bind_rx_alias(high, a, 1))
  assert_eq(peer.lookup_rx_track(high), a)
  assert_false(peer.bind_rx_alias(low, b, 1))
  assert_eq(peer.rx_alias_fast.length(), 0)
  assert_true(peer.bind_rx_alias(low, a, 2))
  assert_eq(peer.rx_alias_fast.length(), fast_rx_alias_slots)
  assert_true(peer.bind_rx_alias(low, b, 2))
  assert_eq(peer.lookup_rx_track(low), b)
  assert_eq(peer.lookup_rx_track(high), a)
  peer.unbind_rx_alias(low)
  assert_false(peer.lookup_rx_track(low).is_valid())
  assert_eq(peer.lookup_rx_track(high), a)
}
