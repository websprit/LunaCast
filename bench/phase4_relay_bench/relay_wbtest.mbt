///|
test "phase 4 fanout accounts for every delivery with and without a full session" {
  run_latency_bench(32, 4, 1025)
  for mode in ["rss-base", "rss-relay-1000", "rss-stack-1000"] {
    assert_eq(run_relay_bench(["bench", mode], rss_peers=4), 0)
  }
}

///|
test "latency mode checks the peer budget before allocating any viewers" {
  assert_eq(run_relay_bench(["bench"], rounds=2), 0)
  assert_eq(run_relay_bench(["bench", "latency", "3"], rounds=4), 0)
  for
    args in [
      ["bench", "unknown"],
      ["bench", "latency", "0"],
      ["bench", "latency", "16384"],
      ["bench", "latency", "1", "junk"],
    ] {
    assert_eq(run_relay_bench(args, rounds=2), 2)
  }
}

///|
test "phase 4 simulated groups and wall-clock churn respect cache and teardown invariants" {
  let stats = run_soak_frames(320)
  assert_eq(stats.active_tracks, 80)
  assert_eq(stats.total_objects_in, 320UL)
  assert_eq(stats.total_objects_fanned_out, 320UL)
  assert_eq(run_relay_bench(["bench", "soak"], frames=80), 0)
  assert_eq(run_relay_bench(["bench", "soak-wallclock", "1"]), 0)
}

///|
test "phase 4 positive integer flags reject junk, zero, negatives and overflow" {
  for bad in ["", "0", "-1", "42s", "2147483648"] {
    assert_eq(parse_pos_int(bad, 17), 17)
  }
  assert_eq(parse_pos_int("0004", 17), 4)
  assert_eq(parse_pos_int("2147483647", 17), 2147483647)
}
