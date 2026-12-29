///|
/// Deliver actual encrypted datagrams out of order. A publisher abandons
/// a unidirectional stream before its first STREAM reaches the receiver.
fn reset_before_stream(separate_wake : Bool) -> Unit raise {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=1)
  let p = RepairTestPeer::new(@relay.RelayEngine::new(), cert)
  let sess = p.endpoint.conn(p.endpoint.conn_ids()[0]).unwrap()
  let addr = @socket.Addr::parse("127.0.0.1:9000")
  let wall = @async.now() / 1000L
  ignore(p.sess.take_events())
  let sid = p.client.open_uni()
  assert_eq(sid, 2UL)
  p.client.write(sid, b"test")
  let delayed = p.client.poll_out(30_000L)
  assert_false(delayed.is_empty())
  p.client.sender.abandon(sid, 7UL)
  for packet in p.client.poll_out(35_000L) {
    p.endpoint.recv(packet, addr, 36_000L, wall~)
  }
  if separate_wake {
    assert_true(p.sess.take_events() is [Reset(2UL, 7UL)])
    assert_eq(sess.streams.uni_closed, 1UL)
  }
  for packet in delayed {
    p.endpoint.recv(packet, addr, 37_000L, wall~)
  }
  let events = p.sess.take_events()
  if separate_wake {
    assert_true(events.is_empty())
    assert_eq(sess.streams.charged, 0UL)
  } else {
    assert_true(events is [Reset(2UL, 7UL)])
    assert_eq(sess.streams.charged, 4UL)
  }
  assert_false(sess.streams.contains(sid))
  assert_eq(sess.streams.uni_closed, 1UL)
  assert_eq(sess.streams.connection.consumed(), sess.streams.charged)
  let other = p.client.open_uni()
  p.client.write(other, b"next", fin=true)
  for packet in p.client.poll_out(45_000L) {
    p.endpoint.recv(packet, addr, 46_000L, wall~)
  }
  assert_true(p.sess.take_events() is [Readable(6UL, b"next", true)])
}

///|
test "publisher reset and delayed data in the same driver batch" {
  reset_before_stream(false)
}

///|
test "publisher reset before a later driver batch of delayed data" {
  reset_before_stream(true)
}

///|
/// One unrelated stream still has unread bytes. An already accounted
/// RESET (including its missing prefix) must not grant their credit.
test "reset with a gap preserves byte credit for other streams" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=1)
  let p = RepairTestPeer::new(@relay.RelayEngine::new(), cert)
  let sess = p.endpoint.conn(p.endpoint.conn_ids()[0]).unwrap()
  let addr = @socket.Addr::parse("127.0.0.1:9000")
  let wall = @async.now() / 1000L
  ignore(p.sess.take_events())
  let sid = p.client.open_uni()
  p.client.write(sid, b"head")
  let delayed = p.client.poll_out(30_000L)
  assert_false(delayed.is_empty())
  p.client.write(sid, b"body")
  for packet in p.client.poll_out(35_000L) {
    p.endpoint.recv(packet, addr, 36_000L, wall~)
  }
  ignore(p.sess.take_events())
  let streams = sess.streams
  assert_eq(streams.window(sid).received, 8UL)
  assert_eq(streams.connection.consumed(), 0UL)
  streams.accept(6UL, 0UL, b"other", fin=true)
  p.client.sender.abandon(sid, 7UL)
  for packet in p.client.poll_out(40_000L) {
    p.endpoint.recv(packet, addr, 41_000L, wall~)
  }
  assert_true(p.sess.take_events() is [Reset(2UL, 7UL)])
  assert_eq(streams.uni_closed, 1UL)
  assert_eq(streams.charged, 13UL)
  assert_eq(streams.connection.consumed(), 8UL)
  for packet in delayed {
    p.endpoint.recv(packet, addr, 42_000L, wall~)
  }
  assert_true(p.sess.take_events().is_empty())
  assert_eq(sess.read(6UL), b"other")
  assert_eq(streams.connection.consumed(), streams.charged)
}
