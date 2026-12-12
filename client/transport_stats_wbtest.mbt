///|
async test "PTO events survive ACK progress and repeated timer polls" {
  let client = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
  )
  defer client.close()
  // Drive the actual application-data recovery state at exact timer
  // boundaries. No packets are sent to the loopback socket.
  let sender = client.quic.sender
  sender.queue_control(Ping)
  guard sender.poll_send(1_000L) is Some((pn, _)) else {
    fail("missing ack-eliciting packet")
  }
  let deadline = sender.recovery.pto_deadline().unwrap()
  client.tick_transport(deadline - 1L)
  assert_eq(client.transport_stats().pto_events_total, 0L)
  client.tick_transport(deadline)
  client.tick_transport(deadline)
  assert_eq(client.transport_stats().pto_events_total, 1L)
  assert_eq(client.transport_stats().pto_count, 1)
  sender.on_ack(
    Ack(largest=pn.reinterpret_as_uint64(), delay=0UL, first_range=0UL, ranges=[]),
    deadline + 1L,
  )
  assert_eq(client.transport_stats().pto_count, 0)
  assert_eq(client.transport_stats().pto_events_total, 1L)
}

///|
test "receive batches yield to a paced transmission at its deadline" {
  assert_eq(recv_wait_ms(8, None, 42_000L), 8)
  assert_eq(recv_wait_ms(8, Some(42_300L), 42_000L), 1)
  assert_eq(recv_wait_ms(8, Some(43_300L), 42_000L), 2)
  assert_eq(recv_wait_ms(1, Some(43_300L), 42_000L), 1)
  assert_eq(recv_wait_ms(1, Some(42_300L), 42_300L), 0)
  assert_eq(recv_wait_ms(1, Some(42_300L), 43_000L), 0)
}
