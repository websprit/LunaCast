///|
test "netem command options retain endpoints, clamp percentages and ignore malformed numbers" {
  assert_eq(parse_int_or("2000000001", 19), 19)
  assert_eq(clamp_i32(-1, 0, 50), 0)
  let cfg = parse_args(
    [
      "netem", "--listen=127.0.0.1:9000", "--upstream=127.0.0.1:9001", "--self-test",
      "--seed=123", "--seed=", "--seed=bad", "--loss-pct=65", "--rtt-ms=", "--jitter-ms=900",
      "--reorder-pct=3x",
    ][:],
  )
  assert_eq(cfg.listen, "127.0.0.1:9000")
  assert_eq(cfg.upstream, "127.0.0.1:9001")
  assert_true(cfg.self_test)
  assert_eq(cfg.seed, 123UL)
  assert_eq(cfg.loss_pct, 50)
  assert_eq(cfg.rtt_ms, 0)
  assert_eq(cfg.jitter_ms, 500)
  assert_eq(cfg.reorder_pct, 0)
  let rng = Ref(cfg.seed)
  let mut zeros = 0
  for _ in 0..<100 {
    if decide_impairment(cfg, rng) is Some(delay) {
      assert_true(delay >= 0 && delay <= 500)
      if delay == 0 {
        zeros += 1
      }
    }
  }
  assert_true(zeros > 0)
  run_self_test()
}

///|
async test "netem requires an upstream address before allocating a listener" {
  let why = try {
    run_proxy(parse_args(["netem"][:]))
    ""
  } catch {
    e => e.to_string()
  }
  assert_true(why.contains("--upstream="))
}
