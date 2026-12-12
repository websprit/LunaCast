///|
/// A genuine protected ACK-only Initial with no TLS key progress.
fn receive_initial_ack(
  client : MoqtClient,
  scid : Bytes,
  at : Int64,
) -> Unit raise {
  let q = client.quic
  ignore(q.poll_out(at))
  let ack = @conn.seal_long(
    Initial,
    1U,
    q.scid,
    scid,
    0L,
    4,
    b"\x02\x00\x00\x00\x00",
    q.initial_rx,
  )
  client.activity.recv(ack, at + 10_000L)
  assert_true(q.seen_server_cid)
  assert_eq(q.server_scid, scid)
}

///|
async test "an echoed original CID can restart only before key progress, once per PTO" {
  let client = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true, quic_cc=Bbr),
  )
  defer client.close()
  let port = client.local_port()
  let mut now = 1000L
  client.recover_initial(now)
  for i in 0..<4 {
    let q = client.quic
    receive_initial_ack(client, q.original_dcid, now)
    now += q.sender.recovery.pto()
    client.recover_initial(now - 1L)
    assert_eq(client.initial_restarts(), i)
    client.recover_initial(now)
    if i < 3 {
      assert_eq(client.initial_restarts(), i + 1)
      assert_true(client.quic.scid != q.scid)
      assert_true(client.quic.original_dcid != q.original_dcid)
      assert_false(client.quic.seen_server_cid)
    } else {
      assert_eq(client.initial_restarts(), 3)
      assert_eq(client.quic.scid, q.scid)
    }
    assert_eq(client.local_port(), port)
    assert_eq(client.quic_cc(), Bbr)
    assert_false(client.setup_sent)
    assert_false(client.is_established())
  }
}

///|
async test "a normal server CID and a closing connection never trigger a restart" {
  for mirrored in [false, true] {
    let client = MoqtClient::connect(
      MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
    )
    defer client.close()
    client.recover_initial(0L)
    let q = client.quic
    let scid = if mirrored { q.original_dcid } else { b"peer" }
    receive_initial_ack(client, scid, 0L)
    if mirrored {
      q.close(1UL, b"terminal", 30_000L)
    }
    client.recover_initial(1_000_000L)
    assert_eq(client.initial_restarts(), 0)
    assert_eq(client.quic.scid, q.scid)
  }
}

///|
async test "control PING probes use new packets, stop on matching response and have a hard cap" {
  let client = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
  )
  defer client.close()
  let sender = client.quic.sender
  sender.queue_control(Ping)
  guard sender.poll_send(0L) is Some((pn, _)) else { fail("no flight") }
  client.watch_control(0UL, 0L)
  client.probe_control(199_999L)
  assert_true(sender.poll_send(199_999L) is None)
  client.finish_control(4UL)
  client.probe_control(200_000L)
  guard sender.poll_send(200_000L) is Some((next, [Ping])) else {
    fail("missing probe")
  }
  assert_true(next > pn)
  client.probe_control(600_000L)
  guard sender.poll_send(600_000L) is Some((last, [Ping])) else {
    fail("missing last probe")
  }
  assert_true(last > next)
  client.probe_control(1_000_000L)
  assert_true(sender.poll_send(1_000_000L) is None)
  assert_true(client.control_probe is None)
  client.watch_control(4UL, 600_000L)
  client.finish_control(4UL)
  client.probe_control(900_000L)
  assert_true(sender.poll_send(900_000L) is None)
  client.watch_control(8UL, 600_000L)
  client.probe_control(5_400_000L)
  assert_true(client.control_probe is None)
}

///|
async test "an ACK of a setup probe repairs the missing stream range without a second request" {
  let client = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
  )
  defer client.close()
  let sender = client.quic.sender
  sender.on_max_data(10_000UL)
  sender.on_max_stream_data(0UL, 10_000UL)
  sender.queue_stream(0UL, b"control")
  client.watch_control(0UL, 0L)
  guard sender.poll_send(0L) is Some((_, original)) else {
    fail("no initial request")
  }
  client.probe_control(200_000L)
  guard sender.poll_send(200_000L) is Some((pn, [Ping])) else {
    fail("no probe")
  }
  sender.on_ack(
    Ack(largest=pn.reinterpret_as_uint64(), delay=0UL, first_range=0UL, ranges=[]),
    260_000L,
  )
  guard sender.poll_send(260_000L) is Some((_, repaired)) else {
    fail("missing stream recovery")
  }
  assert_eq(repaired, original)
  assert_true(sender.poll_send(260_001L) is None)
  assert_eq(client.transport_stats().pto_count, 0)
}
