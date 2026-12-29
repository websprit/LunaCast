///|
test "reset-only streams replenish QUIC credit once and reject stale data" {
  let (client, _, _, _, _) = new_driver_pair()
  let streams = client.streams
  let initial = streams.limit(bidi=false)
  assert_eq(initial, 16UL)
  // The peer cannot retire a future stream to manufacture new credit.
  @driver.reset_client_uni_stream(client, initial * 4UL + 3UL)
  assert_eq(streams.uni_closed, 0UL)
  for i in 0..<8 {
    let sid = i.to_uint64() * 4UL + 3UL
    @driver.reset_client_uni_stream(client, sid)
    @driver.reset_client_uni_stream(client, sid)
    streams.accept(sid, 0UL, b"late", fin=true)
  }
  assert_eq(streams.count(), 0)
  assert_eq(streams.uni_closed, 8UL)
  assert_eq(streams.limit(bidi=false), 24UL)
  assert_eq(streams.charged, 0UL)
  streams.accept(initial * 4UL + 3UL, 0UL, b"next", fin=true)
  assert_eq(client.read(initial * 4UL + 3UL), b"next")
}

///|
test "reset credits the unread span, preserves bidirectional streams and grants MAX_DATA" {
  let (client, _, _, _, _) = new_driver_pair()
  let streams = client.streams
  let initial = streams.connection.limit()
  let size = streams.size
  assert_true(size > 1UL)
  let mut total = 0UL
  let mut sid = 3UL
  let count = ((initial / 2UL + size - 1UL) / size).to_int()
  for _ in 0..<count {
    streams.accept(sid, 0UL, b"a", fin=false)
    assert_eq(client.read(sid), b"a")
    streams.accept(sid, size - 1UL, b"b", fin=true)
    @driver.reset_client_uni_stream(client, sid)
    @driver.release_client_stream(client, sid)
    total += size
    assert_eq(streams.connection.consumed(), total)
    assert_eq(streams.charged, total)
    sid += 4UL
  }
  assert_true(streams.connection.limit() > initial)
  assert_eq(streams.count(), 0)
  streams.accept(1UL, 0UL, b"response", fin=true)
  @driver.reset_client_uni_stream(client, 1UL)
  assert_eq(client.read(1UL), b"response")
}
