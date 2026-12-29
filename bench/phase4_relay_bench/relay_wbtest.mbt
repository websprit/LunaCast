///|
test "phase 4 fanout accounts for every delivery with and without a full session" {
  run_latency_bench(32, 4, 1025)
  run_rss_probe(0, false)
  run_rss_probe(4, false)
  run_rss_probe(4, true)
}

///|
test "phase 4 simulated groups and wall-clock churn respect cache and teardown invariants" {
  run_soak_frames(320)
  run_soak_wallclock(1)
}

///|
test "phase 4 positive integer flags reject junk, zero, negatives and overflow" {
  for bad in ["", "0", "-1", "42s", "2147483648"] {
    assert_eq(parse_pos_int(bad, 17), 17)
  }
  assert_eq(parse_pos_int("0004", 17), 4)
  assert_eq(parse_pos_int("2147483647", 17), 2147483647)
}
