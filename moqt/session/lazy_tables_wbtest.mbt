///|
test "a subscriber without incoming media needs no stream or discard tables" {
  let state = MoqtSession::new(Server)
  assert_true(state.uni_get(6UL) is None)
  state.uni_remove(6UL)
  state.clear_discard_uni(6UL)
  assert_eq(state.fast_uni.length(), 0)
  assert_eq(state.discard_ring.length(), 0)
  state.uni_put(6UL, Discard)
  assert_true(state.uni_get(6UL) is Some({ lane: Discard, .. }))
  assert_eq(state.fast_uni.length(), 0)
  state.uni_remove(6UL)
  assert_true(state.uni_get(6UL) is None)
  assert_eq(state.uni_count, 0)
}

///|
test "first incoming media, hash collisions and bounded discard history" {
  let state = MoqtSession::new(Server)
  let a = 6UL
  let b = a + 4UL * fast_uni_slots.to_uint64()
  state.uni_put(a, PendingHeader(b"a"))
  state.uni_put(b, PendingHeader(b"b"))
  assert_eq(state.fast_uni.length(), fast_uni_slots)
  assert_eq(state.discard_ring.length(), 0)
  assert_eq(state.uni_count, 2)
  state.uni_remove(a)
  assert_true(state.uni_get(b) is Some({ lane: PendingHeader(b"b"), .. }))
  state.uni_put(b, Discard)
  assert_eq(state.uni_count, 0)
  for i in 0..<fast_uni_slots {
    state.uni_put(a + i.to_uint64() * 4UL, Discard)
  }
  assert_eq(state.discard_ring.length(), fast_uni_slots)
  assert_true(state.uni_get(b) is None)
  assert_true(state.uni_get(a) is Some({ lane: Discard, .. }))
  state.uni_put(a, PendingHeader(b"again"))
  assert_false(state.is_discard_uni(a))
  assert_eq(state.uni_count, 1)
}

///|
test "ordered request IDs avoid a bitmap until a gap, then preserve the entire window" {
  let ids = IdWindow::new()
  for i in 0..<10000 {
    assert_true(ids.mark(i.to_uint64()))
  }
  assert_false(ids.mark(9999UL))
  assert_eq(ids.bits.length(), 0)
  assert_true(ids.mark(10001UL))
  assert_eq(ids.bits.length(), id_window_words)
  assert_false(ids.mark(10001UL))
  assert_true(ids.mark(10000UL))
  assert_eq(ids.base, 10002UL)
  assert_false(ids.mark(10000UL))
  let ahead = ids.base + 2UL * id_window_bits
  assert_true(ids.mark(ahead))
  assert_false(ids.mark(ahead))
  assert_false(ids.mark(ahead - id_window_bits))
  assert_true(ids.mark(ahead - id_window_bits + 1UL))
  let other = IdWindow::new()
  assert_true(other.mark(ahead))
  assert_false(other.mark(ahead))
  assert_false(other.mark(0UL))
}
