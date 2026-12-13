///|
test "media diagnostics only identify synthetic video tracks" {
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"netem", b"sender1"], },
    name: b"video-720p-sframe",
  }
  assert_eq(benchmark_video_source(track), 1)
  assert_eq(benchmark_video_source({ ..track, name: b"audio", }), 0)
  for
    (parts, expected) in [
      ([b"room", b"netem", b"sender2"], 2),
      ([b"room", b"netem", b"sender3"], 0),
      ([b"room", b"user", b"sender1"], 0),
      ([b"room", b"netem", b"sender1", b"other"], 0),
      ([b"netem", b"sender1"], 0),
    ] {
    assert_eq(
      benchmark_video_source({ ..track, track_ns: { parts, }, }),
      expected,
    )
  }
}

///|
test "media transfer accounting isolates connections, ignores FIN, retires ambiguous streams" {
  let a = MediaTrace::new()
  let b = MediaTrace::new()
  assert_true(a.begin_stream(15UL, 1, 8UL, 2UL))
  assert_true(b.begin_stream(15UL, 2, 8UL, 2UL))
  let tx = a.streams[15UL]
  tx.record(0, false, 499UL)
  tx.record(200, false, 500UL)
  tx.record(20, false, 501UL)
  tx.record(200, true, 560UL)
  tx.record(20, true, 590UL)
  tx.record(0, true, 620UL)
  assert_eq(tx.first_ms, 500UL)
  assert_eq(tx.last_ms, 590UL)
  assert_eq(tx.new_bytes, 220UL)
  assert_eq(tx.repeat_bytes, 220UL)
  assert_eq(tx.repeats, 2UL)
  assert_eq(b.streams[15UL].first_ms, 0UL)
  // Additional objects may reuse a subgroup stream. Avoid attributing
  // earlier retransmissions to a later object that shares the same SID.
  assert_false(a.begin_stream(15UL, 1, 8UL, 3UL))
  assert_false(a.begin_stream(15UL, 1, 8UL, 4UL))
  assert_true(a.retire(15UL) is None)
  a.finish(15UL, true)
  assert_eq(a.streams.length(), 0)
  assert_eq(b.streams.length(), 1)
  assert_true(b.retire(15UL) is Some({ source: 2, .. }))
  assert_true(b.retire(15UL) is None)
  assert_eq(b.streams.length(), 0)
}
