///|
async test "STOP_SENDING retires only its writer while adjacent media datagrams drain once" {
  for high_throughput in [true, false] {
    let c = subscribed_test_client(high_throughput)
    defer c.close()
    let stopped = c.open_subgroup_stream(8UL, 1UL)
    let live = c.open_subgroup_stream(8UL, 2UL)
    c.quic.events.push(Stopped(stopped, @wire.reset_delivery_timeout))
    for (gid, payload) in [(7UL, b"first"), (8UL, b"second")] {
      let dg = Buffer()
      @wire.encode_datagram_raw(
        dg,
        7UL,
        gid,
        0UL,
        false,
        128,
        true,
        false,
        0UL,
        b""[:],
        payload[:],
      )
      c.quic.datagrams.push(dg.to_bytes())
      c.quic.events.push(Datagram)
    }
    c.pump_once(wait_ms=1)
    assert_false(c.finish_subgroup_stream(stopped))
    assert_true(c.finish_subgroup_stream(live))
    let delivered = c.take_received_objects().map(o => (o.group_id, o.payload))
    assert_eq(delivered, [(7UL, b"first"), (8UL, b"second")])
    assert_true(c.take_received_objects().is_empty())
    assert_eq(c.partial_rx_bytes, 0)
    assert_eq(c.moqt.state(), Established)
  }
}

///|
test "oversized Annex B tails are discarded without losing preceding parameter sets" {
  let splitter = FrameSplitter::new(AnnexB)
  let sps = b"\x00\x00\x01\x67\x64\x00\x29"
  let oversized = b"\x00\x00\x01\x65" +
    Bytes::make(max_splitter_frame_bytes, b'a')
  assert_true(splitter.feed((sps + oversized)[:]).is_empty())
  let tail = splitter.flush()
  assert_eq(tail.length(), 1)
  assert_eq(tail[0].0, sps)
  assert_true(splitter.flush().is_empty())
  let next = b"\x00\x00\x01\x65a"
  assert_true(splitter.feed(next[:]).is_empty())
  assert_eq(splitter.flush(), [(next, true)])
}
