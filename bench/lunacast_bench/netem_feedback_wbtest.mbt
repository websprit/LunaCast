///|
test "single-process tail counts received samples at and above one second" {
  assert_eq(scheduled_tail([]), (0.0, 0))
  assert_eq(scheduled_tail([1.0, 999.999]), (999.999, 0))
  assert_eq(scheduled_tail([1200.5, 1000.0, 900.0, 1000.0]), (1200.5, 3))
}

///|
test "blocked pump time belongs to one gate even when multiple limits bind" {
  let stalls = ShardStalls::new()
  for
    (mode, span, ms) in [
      (Fixed(5UL), 5UL, 0.25),
      (Span, 5UL, 0.5),
      (Auto, 24UL, 1.0),
      (Auto, 5UL, 2.0),
    ] {
    stalls.record(mode, span~, queue_blocked=true, bytes_blocked=true, ms)
  }
  stalls.record(Bytes, span=5UL, queue_blocked=false, bytes_blocked=true, 4.0)
  stalls.record(Auto, span=5UL, queue_blocked=false, bytes_blocked=false, 8.0)
  assert_eq(stalls.summary(), {
    "span": 1.75,
    "queued": 2,
    "bytes": 4,
    "streams": 8,
  })
}

///|
test "missing publisher samples are unavailable instead of zero or non-finite means" {
  let report = NetemFeedback::new().report(min_rtt_us=None, pto_total=5L)
  guard report is Object(row) else { fail("invalid report") }
  assert_eq(row["samples"], 0)
  for
    key in [
      "publish_lag_p99_ms", "queue_limit_mean", "byte_limit_mean", "cwnd_bytes_mean",
      "in_flight_bytes_mean", "pacing_mbps_mean", "srtt_ms_mean", "min_rtt_ms", "pto_events",
    ] {
    assert_eq(row[key], Json::null())
  }
  assert_eq(@json.parse(report.stringify()), report)
}

///|
test "publisher summary uses per-frame means, sampled RTT and PTO delta" {
  let feedback = NetemFeedback::new()
  feedback.count = 3
  feedback.queue_limit_sum = 90.0
  feedback.byte_limit_sum = 360.0
  feedback.cwnd = 270L
  feedback.in_flight = 240L
  feedback.rate = 4.5
  feedback.sampled = 2
  feedback.srtt = 121_000L
  feedback.initial_pto = 5L
  for lag in [9.0, 0.0, 4.0] {
    feedback.publish_lag_ms.push(lag)
  }
  feedback.worst_peer_p99_ms = 500.0
  let report = feedback.report(min_rtt_us=Some(38_000L), pto_total=7L)
  guard report is Object(row) else { fail("invalid report") }
  assert_eq(row["samples"], 3)
  assert_eq(row["publish_lag_p99_ms"], 4)
  assert_eq(row["worst_subscriber_p99_ms"], 500)
  assert_eq(row["queue_limit_mean"], 30)
  assert_eq(row["byte_limit_mean"], 120)
  assert_eq(row["cwnd_bytes_mean"], 90)
  assert_eq(row["in_flight_bytes_mean"], 80)
  assert_eq(row["pacing_mbps_mean"], 12)
  assert_eq(row["srtt_ms_mean"], 60.5)
  assert_eq(row["min_rtt_ms"], 38)
  assert_eq(row["pto_events"], 2)
  let shard = feedback.report(
    min_rtt_us=None,
    pto_total=7L,
    stalls=ShardStalls::new(),
  )
  guard shard is Object(fields) else { fail("invalid publisher report") }
  assert_eq(fields.get("publish_lag_p99_ms"), None)
  assert_eq(fields.get("worst_subscriber_p99_ms"), None)
  assert_eq(fields["admission_wait_ms"], {
    "queued": 0,
    "bytes": 0,
    "streams": 0,
    "span": 0,
  })
}
