///|
test "one-shot publishing keeps a spare stream for large frames, limits small frames and backs off on PTO" {
  let sample : TransportStats = {
    rtt_sampled: true,
    smoothed_rtt_us: 30_000L,
    min_rtt_us: 30_000L,
    latest_rtt_us: 30_000L,
    rtt_var_us: 1500L,
    cwnd_bytes: 12_000L,
    bytes_in_flight: 8_000L,
    packets_in_flight: 7,
    pto_us: 46_000L,
    pto_count: 0,
    pto_events_total: 0L,
    pacing_bytes_per_us: 0.32,
  }
  assert_eq(sample.publish_window(25_000), 2UL)
  assert_eq(sample.publish_window(2000), 6UL)
  assert_eq(sample.publish_window(128), 24UL)
  assert_eq(sample.publish_window(0), 24UL)
  assert_eq(sample.publish_reserve(), 1600UL)
  let fast = { ..sample, pacing_bytes_per_us: 20.0, }
  assert_eq(fast.publish_reserve(), 3000UL)
  let inflated = {
    ..sample,
    smoothed_rtt_us: 90_000L,
    pacing_bytes_per_us: 0.11,
  }
  assert_eq(inflated.publish_window(2000), 3UL)
  let probing = { ..sample, pto_count: 1, }
  assert_eq(probing.publish_window(128), 1UL)
  assert_eq(probing.publish_reserve(), 0UL)
  assert_eq(probing.stream_slots(128, 12_000UL), 1UL)
  assert_eq(sample.publish_window(128), 24UL)
}

///|
async test "one-shot credit removes acknowledged holes without losing the oldest stream" {
  let client = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true, quic_cc=Bbr),
  )
  defer client.close()
  assert_eq(client.quic_cc(), Bbr)
  let sender = client.quic.sender
  sender.sched.on_params(data=16_384UL, bidi=16_384UL, uni=16_384UL)
  for i in 0..<2 {
    client.send_subgroup_object(7UL, i.to_uint64(), 0UL, b""[:], b"A"[:])
    assert_true(sender.poll_send(1_000L) is Some(_))
  }
  let before = client.publish_credit(25_000)
  assert_eq(before.span, 2UL)
  assert_eq(before.active, 2UL)
  assert_eq(before.pending_bytes, 14UL)
  assert_false(before.ready)
  sender.on_ack(Ack(largest=1UL, delay=0UL, first_range=0UL, ranges=[]), 2_000L)
  let after = client.publish_credit(25_000)
  assert_eq(after.span, 2UL)
  assert_eq(after.active, 1UL)
  assert_eq(after.pending_bytes, 7UL)
  assert_true(after.ready)
  assert_false(client.publish_credit(25_000, use_bytes=false).ready)
  sender.on_ack(Ack(largest=0UL, delay=0UL, first_range=0UL, ranges=[]), 3_000L)
  let drained = client.publish_credit(25_000)
  assert_eq(drained.span, 0UL)
  assert_eq(drained.pending_bytes, 0UL)
  assert_true(drained.ready)
}

///|
async test "large queued frame holds back small frames until byte credit returns" {
  let client = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
  )
  defer client.close()
  assert_eq(client.quic_cc(), NewReno)
  client.send_subgroup_object(7UL, 0UL, 0UL, b""[:], Bytes::make(30_000, 1)[:])
  // NewReno retains the sequence-span policy. Force the byte policy to
  // compare the same sender state without changing the controller.
  assert_true(client.publish_credit(5).ready)
  let blocked = client.publish_credit(5, use_bytes=true)
  assert_eq(blocked.active, 1UL)
  assert_true(blocked.pending_bytes > blocked.byte_limit)
  assert_false(blocked.ready)
  // A caller bypassing the gate must not create an unbounded scan.
  for i in 1..<32 {
    client.send_subgroup_object(7UL, i.to_uint64(), 0UL, b""[:], b"b"[:])
  }
  let full = client.publish_credit(5, use_bytes=true)
  assert_eq(full.span, 32UL)
  assert_eq(full.active, 24UL)
  assert_false(full.ready)
}

///|
async test "bytes dispatched for the first time leave the local queue before their ACK" {
  let client = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
  )
  defer client.close()
  let sender = client.quic.sender
  sender.sched.on_params(data=16_384UL, bidi=16_384UL, uni=16_384UL)
  client.send_subgroup_object(7UL, 0UL, 0UL, b""[:], Bytes::make(5000, 1)[:])
  let queued = client.publish_credit(5000, use_bytes=true)
  // The controller has a 12,800-byte initial window and a 3,200-byte
  // unpaced reserve. Keep four object slots plus one for ACK turnaround.
  assert_eq(queued.byte_limit, 16_000UL)
  assert_eq(queued.stream_limit, 5UL)
  assert_eq(queued.queued_bytes, queued.pending_bytes)
  assert_true(queued.pending_bytes < queued.byte_limit)
  assert_true(queued.queued_bytes > queued.queue_limit)
  assert_false(queued.ready)
  while sender.poll_send(1_000L) is Some(_) {
    ()
  }
  let dispatched = client.publish_credit(5000, use_bytes=true)
  assert_eq(dispatched.queued_bytes, 0UL)
  assert_eq(dispatched.pending_bytes, queued.pending_bytes)
  assert_true(dispatched.ready)
}

///|
test "BBR releases bounded stream credit for nearly settled media objects" {
  let s : TransportStats = {
    rtt_sampled: true,
    smoothed_rtt_us: 60_000L,
    min_rtt_us: 47_000L,
    latest_rtt_us: 63_000L,
    rtt_var_us: 8000L,
    cwnd_bytes: 140_000L,
    bytes_in_flight: 94_000L,
    packets_in_flight: 80,
    pto_us: 117_000L,
    pto_count: 0,
    pto_events_total: 0L,
    pacing_bytes_per_us: 1.7,
  }
  let budget = s.cwnd_bytes.reinterpret_as_uint64() + s.publish_reserve()
  assert_eq(s.stream_slots(25000, budget), 7UL)
  assert_eq(s.stream_slots(25000, budget, tails=2UL), 9UL)
  assert_eq(s.stream_slots(25000, budget, tails=20UL), 10UL)
  assert_eq(s.stream_slots(25000, 25000UL, tails=4UL), 2UL)
  assert_eq(s.stream_slots(1200, budget, tails=3UL), 24UL)
  let pto = { ..s, pto_count: 1, }
  assert_eq(pto.stream_slots(25000, budget, tails=8UL), 1UL)
  let cold = { ..s, rtt_sampled: false, }
  assert_eq(cold.stream_slots(25000, budget, tails=2UL), 7UL)
}
