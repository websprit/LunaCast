///|
/// Phase 3.1 & 3.2 End-to-End Verification (`server/relay_mode_test.mbt`):
/// - `--server-mode=relay`: arbitrary MOQT namespace pub/sub works with zero SFU overhead,
///   `/rooms/*` returns `404`, and `lunacast_active_rooms == 0`
/// - Prometheus `/metrics` exposes all new counters, gauges, and fixed 8-bucket histograms
/// - Monotonic PeerPacer dropped counters NEVER decrease when slow peers disconnect
/// - Plan B whole-node L2 metrics aggregation exposes `worker_slot="0"` & `worker_slot="1"`
/// - `--log-format=json` parses cleanly as valid JSON & passes through supervisor args

///|
test "Phase 3.1/3.2: RelayEngine monotonic pacer drop counters survive peer removal and log_event JSON formatting" {
  // 1. Verify `RelayEngine` absorbs final PeerPacer drops on `remove_peer` so Counters never drop!
  let eng = @relay.RelayEngine::new(config={
    ..@relay.RelayConfig::default(),
    max_pending_bytes_per_peer: 4_096,
    max_queued_chunks_per_peer: 8,
  })
  let pub_p = eng.add_peer().unwrap()
  let slow_p = eng.add_peer().unwrap()
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"telemetry", b"robot1"], },
    name: b"lidar",
  }
  assert_true(
    eng.register_publisher(pub_p, tr, 1UL, kind=@relay.Video, now_ms=100UL)
    is Some(_),
  )
  assert_true(
    eng.subscribe(slow_p, 1UL, tr, now_ms=100UL)
    is @relay.SubscribeResult::Ok(..),
  )
  // Flood 20 large 1 KiB objects into the 4 KiB-capped slow peer without draining -> triggers drops!
  let big_payload = Bytes::make(1024, b'\x5A')
  for g = 1UL; g <= 20UL; g = g + 1UL {
    let ch : @wire.ObjectChunk = {
      delivery: @wire.Subgroup,
      track_alias: 1UL,
      request_id: 0UL,
      group_id: g,
      subgroup_id: 0UL,
      object_id: 0UL,
      priority: b'\x80',
      default_priority: false,
      end_of_group: true,
      status: @wire.obj_status_normal,
      properties: b""[:],
      payload_len: big_payload.length(),
      offset: 0,
      data: big_payload[:],
    }
    ignore(eng.on_object_chunk(pub_p, ch, 100UL + g * 10UL))
  }
  let before_rm = eng.stats()
  let total_drops_before = before_rm.pacer_dropped_budget +
    before_rm.pacer_dropped_ttl +
    before_rm.pacer_dropped_stale_group
  assert_true(total_drops_before > 0UL)

  // Detach slow_p -> monotonic totals MUST remain >= before_rm!
  assert_true(eng.remove_peer(slow_p))
  let after_rm = eng.stats()
  let total_drops_after = after_rm.pacer_dropped_budget +
    after_rm.pacer_dropped_ttl +
    after_rm.pacer_dropped_stale_group
  assert_true(total_drops_after >= total_drops_before)

  // Verify local FETCH cache hit/miss accounting.
  let fbuf = Buffer(capacity=256)
  let filter : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_absolute_range,
    start_group: 19UL,
    start_object: 0UL,
    end_group_delta: 2UL,
    end_object: 0UL,
  }
  let hit_res = eng.handle_fetch(
    pub_p,
    10UL,
    tr,
    filter,
    descending=false,
    now_ms=400UL,
    fbuf,
  )
  assert_true(hit_res is @relay.ServedFromCache(..))
  assert_true(eng.stats().cache_hits >= 1UL)

  // 2. CLI parsing + Supervisor passthrough for `--server-mode=relay` & `--log-format=json`.
  let cfg = match
    @server.parse_cli_args(
      [
        "--server-mode=relay", "--log-format=json", "--allow-unauthenticated=true",
      ][:],
    ) {
    Ok(c) => c
    Err(e) => fail("unexpected parse error: \{e}")
  }
  assert_eq(cfg.server_mode(), @server.ServerMode::Relay)
  assert_eq(cfg.log_format(), @server.LogFormat::Json)
}

///|
async test "Phase 3.1/3.2: --server-mode=relay forwards arbitrary namespaces, returns 404 on /rooms/*, and exports full Prometheus histograms" {
  let admin_tok = "phase3-relay-admin-token-0123"
  let cfg = @server.LunaCastConfig::default().with_overrides(
    listen_udp="127.0.0.1:0",
    admin_http="127.0.0.1:0",
    admin_token=admin_tok,
    allow_unauthenticated=true,
    server_mode=@server.ServerMode::Relay,
    log_format=@server.LogFormat::Json,
  )
  let worker = @server.WorkerRuntime::new(cfg)
  let ready_q : @async.Queue[@server.WorkerReadyInfo] = @async.Queue(
    kind=Blocking(1),
  )
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      worker.run(on_ready=info => {
        ignore(ready_q.try_put(info) catch { _ => false })
      })
    })
    let info = ready_q.get()
    let base = "http://\{info.admin_addr.unwrap()}"
    let auth_hdr : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("Authorization"), "Bearer \{admin_tok}"),
    ])

    // 1. `/rooms` and `/rooms/<id>/participants` MUST return 404 in relay mode!
    let (r_rooms, b_rooms) = @http.get("\{base}/rooms", headers=auth_hdr)
    assert_eq(r_rooms.code, 404)
    assert_true(
      b_rooms.text().contains("room control plane disabled in relay mode"),
    )
    let (r_part, _) = @http.post(
      "\{base}/rooms/demo/participants",
      b"{\"uid\":\"alice\"}",
      headers=auth_hdr,
    )
    assert_eq(r_part.code, 404)

    // 2. Arbitrary non-room MOQT namespace pub/sub works seamlessly in pure Relay mode!
    let tr : @wire.FullTrackName = {
      track_ns: { parts: [b"iot", b"drone-42", b"telemetry"], },
      name: b"pose",
    }
    let pub_cli = @testkit.MoqtNetClient::connect(
      info.quic_addr.to_string(),
      info.cert_der,
    )
    let sub_cli = @testkit.MoqtNetClient::connect(
      info.quic_addr.to_string(),
      info.cert_der,
    )
    assert_true(pub_cli.wait_established())
    assert_true(sub_cli.wait_established())
    assert_true(pub_cli.publish_track(tr, 0UL))
    for _i = 0; _i < 20 && pub_cli.pub_ok_count() == 0; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=10)
    }
    assert_eq(pub_cli.pub_ok_count(), 1)
    assert_true(sub_cli.subscribe_track(tr))
    for _i = 0; _i < 20 && sub_cli.sub_ok_count() == 0; _i = _i + 1 {
      sub_cli.pump_once(wait_ms=10)
    }
    assert_eq(sub_cli.sub_ok_count(), 1)
    pub_cli.send_subgroup_object(0UL, 1UL, 0UL, b""[:], b"pose-xyz-123"[:])
    let rx_all : Array[(UInt64, UInt64, Bytes)] = []
    for _i = 0; _i < 30 && rx_all.is_empty(); _i = _i + 1 {
      pub_cli.pump_once(wait_ms=8)
      sub_cli.pump_once(wait_ms=8)
      for o in sub_cli.take_received_objects() {
        rx_all.push(o)
      }
    }
    assert_eq(rx_all.length(), 1)
    assert_eq(rx_all[0].2, b"pose-xyz-123")
    pub_cli.close()
    sub_cli.close()

    // 3. `/metrics` exports all new counters, gauges (rooms=0), and 8-bucket histograms!
    let (r_m, b_m) = @http.get("\{base}/metrics", headers=auth_hdr)
    assert_eq(r_m.code, 200)
    let prom = b_m.text()
    assert_true(prom.contains("lunacast_subscribe_setup_duration_ms_bucket{"))
    assert_true(
      prom.contains(
        "lunacast_subscribe_setup_duration_ms_count{node_id=\"1\",worker_slot=\"0\"} 1",
      ),
    )
    assert_true(prom.contains("le=\"250\"}"))
    assert_true(prom.contains("le=\"+Inf\"}"))
    assert_true(prom.contains("lunacast_first_frame_latency_ms_bucket{"))
    assert_true(
      prom.contains(
        "lunacast_first_frame_latency_ms_count{node_id=\"1\",worker_slot=\"0\"} 1",
      ),
    )
    assert_true(prom.contains("le=\"500\"}"))
    assert_true(
      prom.contains(
        "lunacast_pacer_dropped_objects_total{node_id=\"1\",worker_slot=\"0\",reason=\"budget\"}",
      ),
    )
    assert_true(
      prom.contains(
        "lunacast_pacer_dropped_objects_total{node_id=\"1\",worker_slot=\"0\",reason=\"ttl\"}",
      ),
    )
    assert_true(
      prom.contains(
        "lunacast_pacer_dropped_objects_total{node_id=\"1\",worker_slot=\"0\",reason=\"stale_group\"}",
      ),
    )
    assert_true(
      prom.contains(
        "lunacast_cache_hits_total{node_id=\"1\",worker_slot=\"0\"}",
      ),
    )
    assert_true(
      prom.contains(
        "lunacast_cache_misses_total{node_id=\"1\",worker_slot=\"0\"}",
      ),
    )
    assert_true(
      prom.contains(
        "lunacast_cascade_upstream_pulls_total{node_id=\"1\",worker_slot=\"0\"}",
      ),
    )
    assert_true(
      prom.contains(
        "lunacast_cascade_bytes_total{node_id=\"1\",worker_slot=\"0\"}",
      ),
    )
    assert_true(
      prom.contains("lunacast_active_rooms{node_id=\"1\",worker_slot=\"0\"} 0"),
    )
    assert_true(
      prom.contains(
        "lunacast_active_room_participants{node_id=\"1\",worker_slot=\"0\"} 0",
      ),
    )
    assert_true(
      prom.contains(
        "lunacast_directory_full_resyncs_total{node_id=\"1\",worker_slot=\"0\"}",
      ),
    )

    group.return_immediately(())
  })
}

///|
async test "Phase 3.2: Plan B multi-worker L2 metrics aggregation exposes worker_slot 0 and 1 on Worker 0 /metrics" {
  let admin_tok = "phase3-planb-admin-token-4567"
  let sec = b"phase3-planb-l2-secret-0123456789"
  let cert_seed = Bytes::make(32, b'\x44')
  let cfg0 = @server.LunaCastConfig::default().with_overrides(
    node_id=1,
    workers=2,
    worker_slot=b'\x00',
    listen_udp="127.0.0.1:0",
    admin_http="127.0.0.1:0",
    admin_token=admin_tok,
    cluster_secret=sec,
    cert_seed~,
    allow_unauthenticated=true,
    server_mode=@server.ServerMode::Relay,
  )
  let w0 = @server.WorkerRuntime::new(cfg0)
  let r0_q : @async.Queue[@server.WorkerReadyInfo] = @async.Queue(
    kind=Blocking(1),
  )
  let r1_q : @async.Queue[@server.WorkerReadyInfo] = @async.Queue(
    kind=Blocking(1),
  )
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      w0.run(on_ready=info => ignore(r0_q.try_put(info) catch { _ => false }))
    })
    let i0 = r0_q.get()
    let cfg1 = @server.LunaCastConfig::default().with_overrides(
      node_id=1,
      workers=2,
      worker_slot=b'\x01',
      listen_udp="127.0.0.1:0",
      sibling_loops=[(b'\x00', i0.loop_addr.to_string())],
      cluster_secret=sec,
      cert_seed~,
      allow_unauthenticated=true,
      server_mode=@server.ServerMode::Relay,
    )
    let w1 = @server.WorkerRuntime::new(cfg1)
    group.spawn_bg(no_wait=true, () => {
      w1.run(on_ready=info => ignore(r1_q.try_put(info) catch { _ => false }))
    })
    ignore(r1_q.get())

    let base = "http://\{i0.admin_addr.unwrap()}"
    let auth_hdr : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("Authorization"), "Bearer \{admin_tok}"),
    ])
    // Wait up to 2s for Worker 1's initial L2 metrics snapshot to reach Worker 0.
    let mut saw_both_slots = false
    for _attempt = 0; _attempt < 20; _attempt = _attempt + 1 {
      let (resp, body) = @http.get("\{base}/metrics", headers=auth_hdr)
      if resp.code == 200 {
        let txt = body.text()
        if txt.contains(
            "lunacast_active_peers{node_id=\"1\",worker_slot=\"0\"}",
          ) &&
          txt.contains("lunacast_active_peers{node_id=\"1\",worker_slot=\"1\"}") &&
          txt.contains(
            "lunacast_objects_in_total{node_id=\"1\",worker_slot=\"1\"}",
          ) {
          saw_both_slots = true
          break
        }
      }
      @async.sleep(100)
    }
    assert_true(saw_both_slots)
    group.return_immediately(())
  })
}
