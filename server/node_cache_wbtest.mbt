///|
test "node cache cap is divided exactly and forwarded to every child" {
  let defaults = LunaCastConfig::default()
  assert_eq(defaults.relay_config().global_cache_cap_bytes, 67108864L)
  for (workers, mib) in [(1, 64), (3, 11), (4, 65), (256, 1), (7, 1048576)] {
    let cfg = defaults.with_overrides(workers~, node_cache_mib=mib)
    let mut sum = 0L
    for slot in 0..<workers {
      let child = cfg.with_overrides(worker_slot=slot.to_byte())
      let amount = child.relay_config().global_cache_cap_bytes
      assert_true(amount > 0L)
      sum += amount
      if workers < 10 {
        let args = []
        append_worker_tail_args(cfg, slot, "127.0.0.1:0", args)
        assert_true(args.contains("--node-cache-mib=\{mib}"))
      }
    }
    assert_eq(sum, mib.to_int64() * 1048576L)
  }
  for value in ["-1", "1048577", "1.25", "4294967296"] {
    assert_true(parse_cli_args(["--node-cache-mib=" + value][:]) is Err(_))
  }
  guard parse_cli_args(
      ["--workers=3", "--node-cache-mib=11", "--allow-unauthenticated=true"][:],
    )
    is Ok(parsed) else {
    fail("Valid node cache budget rejected")
  }
  let rt = WorkerRuntime::new(parsed)
  assert_eq(rt.relay.stats().cache_cap_bytes, 3844779L)
  assert_true(
    render_prometheus_metrics(rt, now_ms=1UL).contains(
      "lunacast_cache_cap_bytes{node_id=\"1\",worker_slot=\"0\"} 3844779\n",
    ),
  )
}
