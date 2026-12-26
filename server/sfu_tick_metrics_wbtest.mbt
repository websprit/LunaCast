///|
test "SFU tick metrics skip repeated driver wakes inside the interval" {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      allow_unauthenticated=true,
      server_mode=Sfu,
    ),
  )
  let ctx = new_mirror_ctx()
  for now_us in [0L, 0L, 555L, 99_999L, 100_000L, 100_000L, 199_999L] {
    rt.tick_worker_controllers(ctx, now_us)
  }
  assert_eq(rt.sfu_tick_hist.count, 2UL)
}

///|
test "L2 worker metrics accept legacy frames and export SFU tick overruns by slot" {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(allow_unauthenticated=true),
  )
  rt.observe_sub_setup_ms(6UL)
  rt.observe_upstream_setup_ms(350UL)
  rt.observe_first_frame_ms(19UL)
  rt.observe_sfu_tick_us(1L)
  rt.observe_sfu_tick_us(100_000L)
  rt.observe_sfu_tick_us(100_001L)
  let snapshot = rt.capture_local_metrics_snapshot(90UL)
  let frame = encode_worker_metrics_snapshot({
    ..snapshot,
    worker_slot: b'\x01',
  })
  assert_eq(frame.length(), 472)
  for size in [0, 311, 313, 391, 393, 471] {
    assert_true(decode_worker_metrics_snapshot(frame[:size], 100UL) is None)
  }
  rt.ingest_sibling_metrics_snapshot(b'\x01', frame[:312], 100UL)
  let old = rt.sibling_metrics[b'\x01']
  assert_eq(old.sub_setup_hist.sum_ms, 6UL)
  assert_eq(old.first_frame_hist.sum_ms, 19UL)
  assert_eq(old.first_frame_hist.count, 1UL)
  assert_eq(old.sfu_tick_hist.count, 0UL)
  assert_eq(old.upstream_setup_hist.count, 0UL)
  let v2 = decode_worker_metrics_snapshot(frame[:392], 101UL).unwrap()
  assert_eq(v2.sfu_tick_hist.count, 3UL)
  assert_eq(v2.upstream_setup_hist.count, 0UL)
  rt.ingest_sibling_metrics_snapshot(b'\x01', frame[:], 200UL)
  rt.observe_sfu_tick_us(200_000L)
  let out = render_prometheus_metrics(rt, now_ms=210UL)
  let prefix = "lunacast_sfu_tick_duration_ms"
  let labels = "node_id=\"1\",worker_slot=\"1\""
  assert_true(
    out.contains("lunacast_upstream_setup_duration_ms_sum{\{labels}} 350\n"),
  )
  assert_true(
    out.contains("lunacast_subscribe_setup_duration_ms_sum{\{labels}} 6\n"),
  )
  assert_true(out.contains("\{prefix}_bucket{\{labels},le=\"100\"} 2\n"))
  assert_true(out.contains("\{prefix}_sum{\{labels}} 202\n"))
  assert_true(out.contains("\{prefix}_count{\{labels}} 3\n"))
  assert_true(out.contains("lunacast_sfu_tick_overruns_total{\{labels}} 1\n"))
  assert_true(
    out.contains(
      "lunacast_sfu_tick_overruns_total{node_id=\"1\",worker_slot=\"0\"} 2\n",
    ),
  )
}
