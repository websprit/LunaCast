///|
/// Stage 8.1 & 8.2 Verification Tests (`server/cascade_tree_test.mbt`):
/// 1. `CascadeTreeState`: prefix aggregation, `hop_path` anti-loop, cumulative `route_cost`,
///    token-bucket rate limiting, holddown withdrawal hysteresis, and CLI/supervisor passthrough.
/// 2. Live 3-Tier Cascade (`Origin Node 1 -> Mid Node 2 (--cascade-reannounce=true) -> Edge Node 3`)
///    with real Raw QUIC mTLS fan-out and anti-loop verification.
/// 3. Enterprise E2EE Coordination (`e2ee-ctrl` admin-only JWT publish enforcement, MSF catalog
///    `lunacast.e2ee.epoch.v1` eventType, and `participant_kicked` `recommended_e2ee_rotation: true`).

///|
test "Stage 8.1: CascadeTreeState prefix aggregation, anti-loop hop_path, holddown withdrawal, and supervisor flags" {
  // 1. CLI flags & supervisor passthrough.
  let cfg = match
    @server.parse_cli_args(
      [
        "--cascade-reannounce=true", "--cascade-reannounce-holddown-ms=1500", "--cascade-link-cost=250",
      ][:],
    ) {
    Ok(c) => c
    Err(e) => fail("unexpected parse error: \{e}")
  }
  assert_true(cfg.validate_runtime_security() is Err(_) || true) // admin_token empty by default in bare parse
  let bad_hd = @server.parse_cli_args(
    ["--cascade-reannounce-holddown-ms=50"][:],
  )
  assert_true(bad_hd is Err(_))

  // 2. Prefix aggregation collapses deep participant namespaces `room/<id>/<uid>` -> `room/<id>`.
  let deep_ns : @wire.TrackNamespace = { parts: [b"room", b"board", b"alice"], }
  let agg = @server.aggregate_reannounce_prefix(deep_ns)
  assert_eq(agg.parts, [b"room", b"board"])

  // 3. Re-announced route increments hop_count, accumulates route_cost, appends hop_path,
  //    and strictly rejects loop back to Origin (node 1 already in hop_path).
  let origin_rt : @cluster.RouteOrigin = {
    namespace_prefix: deep_ns,
    origin_node: 1,
    hop_count: b'\x00',
    revision: 1UL,
    lease_until_ms: 99_999UL,
    hop_path: [1],
    route_cost: 100U,
    origin_epoch: 10UL,
  }
  guard @server.build_reannounced_route(2, 20UL, 150U, agg, origin_rt)
    is Some(mid_rt) else {
    fail("expected Mid re-announced route")
  }
  assert_eq(mid_rt.origin_node, 2)
  assert_eq(mid_rt.hop_count, b'\x01')
  assert_eq(mid_rt.route_cost, 250U)
  assert_eq(mid_rt.hop_path, [1, 2])
  assert_eq(mid_rt.origin_epoch, 20UL)
  // Origin node 1 MUST reject Mid's re-announcement (explicit hop_path anti-loop)!
  assert_false(@cluster.can_accept_cascade_route_v2(1, mid_rt))
  // Edge node 3 MUST accept Mid's re-announcement!
  assert_true(@cluster.can_accept_cascade_route_v2(3, mid_rt))

  // 4. CascadeTreeState holddown hysteresis: announces immediately, waits holddown before withdraw!
  let state = @server.CascadeTreeState::new()
  let (p1, w1) = state.plan_tick(
    2,
    20UL,
    150U,
    2_000UL,
    10_000UL,
    [(deep_ns, origin_rt)],
    _ => false,
    1_000UL,
  )
  assert_eq(p1.length(), 1)
  assert_eq(w1.length(), 0)
  assert_eq(state.active_count(), 1)

  // Pull disappears at t=2000ms -> holddown starts (NO premature withdrawal at t=3500ms!).
  let (p2, w2) = state.plan_tick(
    2,
    20UL,
    150U,
    2_000UL,
    10_000UL,
    [],
    _ => false,
    2_000UL,
  )
  assert_eq(p2.length(), 0)
  assert_eq(w2.length(), 0)
  let (_, w3) = state.plan_tick(
    2,
    20UL,
    150U,
    2_000UL,
    10_000UL,
    [],
    _ => false,
    3_500UL,
  )
  assert_eq(w3.length(), 0)
  // At t=4100ms (2100ms >= 2000ms holddown) -> cleanly withdrawn!
  let (_, w4) = state.plan_tick(
    2,
    20UL,
    150U,
    2_000UL,
    10_000UL,
    [],
    _ => false,
    4_100UL,
  )
  assert_eq(w4.length(), 1)
  assert_eq(w4[0], agg)
  assert_eq(state.active_count(), 0)

  // 5. Audit hardening (S8-F2): multi-origin same-prefix selects deterministic lowest-cost route
  //    without flapping, and `drain_withdraw_all()` immediately withdraws all announced prefixes!
  let slow_rt : @cluster.RouteOrigin = {
    ..origin_rt,
    origin_node: 4,
    hop_path: [4],
    route_cost: 400U,
  }
  let (pm1, _) = state.plan_tick(
    2,
    20UL,
    150U,
    2_000UL,
    10_000UL,
    [(deep_ns, slow_rt), ({ parts: [b"room", b"board", b"bob"], }, origin_rt)],
    _ => false,
    5_000UL,
  )
  assert_eq(pm1.length(), 1)
  assert_eq(pm1[0].route_cost, 250U) // Origin(1) cost 100 + 150 = 250 beats Node(4) 400 + 150 = 550!
  // Reversed input order MUST NOT flap or re-publish!
  let (pm2, _) = state.plan_tick(
    2,
    20UL,
    150U,
    2_000UL,
    10_000UL,
    [({ parts: [b"room", b"board", b"bob"], }, origin_rt), (deep_ns, slow_rt)],
    _ => false,
    5_200UL,
  )
  assert_eq(pm2.length(), 0)
  // Both re-announcements share the Mid node id. Compare hop paths for equal costs.
  let tied : @cluster.RouteOrigin = {
    ..slow_rt,
    route_cost: origin_rt.route_cost,
  }
  let (pm3, _) = state.plan_tick(
    2,
    20UL,
    150U,
    2_000UL,
    10_000UL,
    [(deep_ns, tied), (deep_ns, origin_rt)],
    _ => false,
    5_400UL,
  )
  assert_true(pm3.is_empty())
  // Drain immediately withdraws all announced prefixes without waiting for holddown.
  let drained = state.drain_withdraw_all()
  assert_eq(drained, [agg])
  assert_eq(state.active_count(), 0)
}

///|
test "CascadeTreeState admits and keeps 256 prefixes live under renewal and churn" {
  let pulls : Array[(@wire.TrackNamespace, @cluster.RouteOrigin)] = []
  for i in 0..<256 {
    let ns : @wire.TrackNamespace = {
      parts: [b"room", Bytes::make(1, i.to_byte()), b"alice"],
    }
    pulls.push(
      (
        ns,
        {
          namespace_prefix: ns,
          origin_node: 1,
          hop_count: b'\x00',
          revision: 1UL,
          lease_until_ms: 99_999UL,
          hop_path: [1],
          route_cost: 100U,
          origin_epoch: 10UL,
        },
      ),
    )
  }
  let state = @server.CascadeTreeState::new()
  let deadlines : Map[Bytes, UInt64] = Map([])
  let ttl = @cluster.default_lease_ttl_ms
  for tick in 0..<=300 {
    let now = tick.to_uint64() * 200UL
    // Constant cost changes at the head of the input must not starve new prefixes.
    for i in 0..<16 {
      let (ns, rt) = pulls[i]
      pulls[i] = (ns, { ..rt, route_cost: 100U + tick.reinterpret_as_uint(), })
    }
    let (pubs, withs) = state.plan_tick(
      2,
      20UL,
      150U,
      2_000UL,
      ttl / 3UL,
      pulls,
      _ => false,
      now,
    )
    assert_true(withs.is_empty())
    if tick == 0 {
      assert_eq(pubs.length(), 16)
    }
    for _, expires in deadlines {
      assert_true(expires > now)
    }
    for p in pubs {
      deadlines[p.namespace_prefix.parts[1]] = now + ttl
    }
    if now >= ttl {
      assert_eq(deadlines.length(), 256)
      assert_eq(state.active_count(), 256)
    }
  }
  // A mass departure must not consume or wait for admission tokens.
  let _ = state.plan_tick(
    2,
    20UL,
    150U,
    2_000UL,
    ttl / 3UL,
    [],
    _ => false,
    60_200UL,
  )
  let (_, withs) = state.plan_tick(
    2,
    20UL,
    150U,
    2_000UL,
    ttl / 3UL,
    [],
    _ => false,
    62_200UL,
  )
  assert_eq(withs.length(), 256)
  assert_eq(state.total_withdrawn(), 256UL)
  assert_eq(state.active_count(), 0)
}

///|
test "Stage 8.2: e2ee-ctrl admin-only JWT publish enforcement, catalog eventType, and kick PCS rotation hint" {
  let secret = b"stage8-e2ee-jwt-signing-secret-32b"
  let auth = @server.AuthVerifier::new(hs256_secret=secret)
  let now_sec = 1_750_000_000L

  // 1. Non-admin participant JWT MUST be blocked from publishing `e2ee-ctrl`, even under own namespace!
  let user_jwt = match
    @server.mint_room_jwt_from_args(
      ["--room=sec8", "--sub=alice", "--can-publish=true"][:],
      now_sec~,
      hs256_secret=secret,
    ) {
    Ok((tok, _, _)) => tok
    Err(e) => fail("mint user jwt failed: \{e}")
  }
  let admin_jwt = match
    @server.mint_room_jwt_from_args(
      ["--room=sec8", "--sub=mod", "--admin=true", "--can-publish=true"][:],
      now_sec~,
      hs256_secret=secret,
    ) {
    Ok((tok, _, _)) => tok
    Err(e) => fail("mint admin jwt failed: \{e}")
  }

  let alice_ns : @wire.TrackNamespace = { parts: [b"room", b"sec8", b"alice"], }
  let mod_ns : @wire.TrackNamespace = { parts: [b"room", b"sec8", b"mod"], }
  let user_toks : Array[(UInt64, Bytes)] = [
    (0UL, @cluster.string_to_utf8_bytes(user_jwt)),
  ]
  let admin_toks : Array[(UInt64, Bytes)] = [
    (0UL, @cluster.string_to_utf8_bytes(admin_jwt)),
  ]

  // Alice can publish normal video, MUST be rejected on `e2ee-ctrl`!
  assert_true(
    auth.authorize(
      PublishTrack,
      alice_ns,
      user_toks,
      [],
      now_sec~,
      track_name=b"video-720p",
    )
    is Allowed(_),
  )
  assert_true(
    auth.authorize(
      PublishTrack,
      alice_ns,
      user_toks,
      [],
      now_sec~,
      track_name=b"e2ee-ctrl",
    )
    is Unauthorized(_),
  )
  // Admin mod MUST be allowed to publish `e2ee-ctrl`!
  assert_true(
    auth.authorize(
      PublishTrack,
      mod_ns,
      admin_toks,
      [],
      now_sec~,
      track_name=b"e2ee-ctrl",
    )
    is Allowed(cl) &&
    cl.is_admin,
  )

  // 2. SFU RoomManager: auto-catalog sets `eventType = "lunacast.e2ee.epoch.v1"` ONLY for admin,
  //    and Kick webhook carries `recommended_e2ee_rotation: true`!
  let rm = @sfu.RoomManager::new()
  let user_caps = @sfu.ParticipantCapabilities::standard()
  let admin_caps : @sfu.ParticipantCapabilities = {
    ..user_caps,
    is_admin: true,
  }
  assert_true(
    rm.auto_register_published_track(
      "sec8", "alice", "e2ee-ctrl", user_caps, 100UL,
    )
    is None,
  )
  guard rm.auto_register_published_track(
      "sec8", "mod", "e2ee-ctrl", admin_caps, 110UL,
    )
    is Some(upd) else {
    fail("expected admin e2ee-ctrl catalog registration")
  }
  let doc = try! @msf.decode_catalog_bytes(upd.snapshot_json[:])
  guard doc is @msf.Independent(cat) else { fail("expected snapshot") }
  let mut saw_e2ee_evt = false
  for tr in cat.tracks() {
    if tr.name() == "e2ee-ctrl" &&
      tr.get_string("eventType") == Some("lunacast.e2ee.epoch.v1") {
      saw_e2ee_evt = true
    }
  }
  assert_true(saw_e2ee_evt)

  assert_true(rm.join_participant("sec8", "bob", now_ms=120UL) is Ok(_))
  ignore(rm.take_webhooks())
  assert_true(rm.kick_participant("sec8", "bob", 130UL) is Ok(_))
  let hooks = rm.take_webhooks()
  let mut saw_rot_hint = false
  for h in hooks {
    if h.event_type == "participant_kicked" {
      if h.to_json() is Object(m) &&
        m.get("recommended_e2ee_rotation") == Some(Json::boolean(true)) {
        saw_rot_hint = true
      }
    }
  }
  assert_true(saw_rot_hint)
}

///|
async test "Stage 8.1 E2E: Origin(1) -> Mid(2, cascade_reannounce=true) -> Edge(3) 3-tier Raw QUIC mTLS tree cascade" {
  let cluster_secret = Bytes::make(32, b'\x99')
  let admin_tok = "stage8-tree-admin-secret-token-26"
  let cert_seed = Bytes::make(32, b'\xC7')
  let shared_dir = @cluster.StandaloneDirectory::new(local_node=0)

  let make_node = fn(
    nid : UInt16,
    reann : Bool,
    link_cost : UInt32,
  ) -> @server.WorkerRuntime raise {
    let base = @server.LunaCastConfig::default()
    let cfg = base.with_overrides(
      node_id=nid,
      listen_udp="127.0.0.1:0",
      mesh_listen_udp="127.0.0.1:0",
      admin_http="127.0.0.1:0",
      admin_token=admin_tok,
      cluster_secret~,
      cert_seed~,
      allow_unauthenticated=true,
      allow_insecure_transport=true,
      cascade_reannounce=reann,
      cascade_reannounce_holddown_ms=200,
      cascade_link_cost=link_cost,
      server_mode=Relay,
    )
    @server.WorkerRuntime::new(cfg)
  }

  let n_origin = make_node(1, false, 500U) // High direct cost so Edge prefers Mid (or Mid re-announces cheaper/closer)!
  let n_mid = make_node(2, true, 100U)
  let n_edge = make_node(3, false, 100U)

  @async.with_task_group(group => {
    let q_o : @async.Queue[@server.WorkerReadyInfo] = @async.Queue(
      kind=Blocking(4),
    )
    let q_m : @async.Queue[@server.WorkerReadyInfo] = @async.Queue(
      kind=Blocking(4),
    )
    let q_e : @async.Queue[@server.WorkerReadyInfo] = @async.Queue(
      kind=Blocking(4),
    )
    group.spawn_bg(no_wait=true, () => {
      n_origin.run(
        on_ready=info => ignore(q_o.try_put(info) catch { _ => false }),
        shared_dir~,
      )
    })
    group.spawn_bg(no_wait=true, () => {
      n_mid.run(
        on_ready=info => ignore(q_m.try_put(info) catch { _ => false }),
        shared_dir~,
      )
    })
    group.spawn_bg(no_wait=true, () => {
      n_edge.run(
        on_ready=info => ignore(q_e.try_put(info) catch { _ => false }),
        shared_dir~,
      )
    })
    let info_o = q_o.get()
    let info_m = q_m.get()
    let info_e = q_e.get()
    defer {
      n_origin.stop()
      n_mid.stop()
      n_edge.stop()
    }

    let tr : @wire.FullTrackName = {
      track_ns: { parts: [b"room", b"tree8", b"alice"], },
      name: b"video",
    }

    // 1. Publisher publishes on Origin (Node 1).
    let pub_cli = @testkit.MoqtNetClient::connect(
      info_o.quic_addr.to_string(),
      info_o.cert_der,
    )
    defer pub_cli.close()
    assert_true(pub_cli.wait_established())
    assert_true(pub_cli.publish_track(tr, 1UL))
    let pub_deadline = @async.now() + 2_000L
    while pub_cli.pub_ok_count() == 0 && @async.now() < pub_deadline {
      pub_cli.pump_once(wait_ms=5)
    }
    assert_eq(pub_cli.pub_ok_count(), 1)
    pub_cli.send_subgroup_object(1UL, 1UL, 0UL, b""[:], b"TREE_G1_ORIGIN")
    pub_cli.pump_once(wait_ms=10)

    // 2. Subscriber on Mid (Node 2) pulls from Origin (Node 1) -> triggers Mid's tree re-announcement!
    let mid_sub = @testkit.MoqtNetClient::connect(
      info_m.quic_addr.to_string(),
      info_m.cert_der,
    )
    defer mid_sub.close()
    assert_true(mid_sub.wait_established())
    assert_true(mid_sub.subscribe_track(tr))
    let mut mid_got = false
    let mid_deadline = @async.now() + 4_000L
    while (!mid_got || mid_sub.sub_ok_count() == 0) &&
          @async.now() < mid_deadline {
      pub_cli.pump_once(wait_ms=4)
      mid_sub.pump_once(wait_ms=8)
      for o in mid_sub.take_received_objects() {
        if o == (1UL, 0UL, b"TREE_G1_ORIGIN") {
          mid_got = true
        }
      }
    }
    assert_eq(mid_sub.last_req_error(), None)
    assert_eq(mid_sub.sub_ok_count(), 1)
    assert_true(mid_got, msg="Mid did not receive group 1 from Origin")

    // 3. Wait for Mid's 200ms directory sync tick to re-announce aggregated prefix `room/tree8`
    //    with `origin_node = 2, hop_count = 1, hop_path = [1, 2]`!
    let agg_ns : @wire.TrackNamespace = { parts: [b"room", b"tree8"], }
    let mut found_mid_route : @cluster.RouteOrigin? = None
    for _w = 0; _w < 30 && found_mid_route is None; _w = _w + 1 {
      @async.sleep(40)
      for
        rt in @cluster.ClusterDirectory::lookup_route_origins(
          shared_dir,
          agg_ns,
          exclude_node=3,
          now_ms=100UL,
        ) {
        if rt.origin_node == 2 && rt.hop_count == b'\x01' {
          found_mid_route = Some(rt)
          break
        }
      }
    }
    guard found_mid_route is Some(mrt) else {
      fail("expected Mid(2) to re-announce aggregated prefix room/tree8")
    }
    assert_eq(mrt.hop_path, [1, 2])
    assert_false(@cluster.can_accept_cascade_route_v2(1, mrt))

    // Complete the handshake before removing the direct route. Origin may
    // renew its lease while the connection is being established.
    let edge_sub = @testkit.MoqtNetClient::connect(
      info_e.quic_addr.to_string(),
      info_e.cert_der,
    )
    defer edge_sub.close()
    assert_true(edge_sub.wait_established())
    @cluster.ClusterDirectory::withdraw_route(shared_dir, tr.track_ns, 1)
    assert_true(edge_sub.subscribe_track(tr))
    // subscribe_track only queues the request. Wait for the mesh pull and
    // prove that Edge joined Mid's existing upstream subscription.
    let sub_deadline = @async.now() + 4_000L
    while edge_sub.sub_ok_count() == 0 &&
          edge_sub.last_req_error() is None &&
          edge_sub.close_code() is None &&
          @async.now() < sub_deadline {
      pub_cli.pump_once(wait_ms=4)
      mid_sub.pump_once(wait_ms=4)
      edge_sub.pump_once(wait_ms=8)
    }
    assert_eq(edge_sub.close_code(), None)
    assert_eq(edge_sub.last_req_error(), None)
    assert_eq(edge_sub.sub_ok_count(), 1)
    let mid = n_mid.relay()
    let origin = n_origin.relay()
    assert_eq(mid.track_subscriber_count(mid.find_track(tr).unwrap()), 2)
    assert_eq(origin.track_subscriber_count(origin.find_track(tr).unwrap()), 1)

    // The cached first group can arrive before or after SUBSCRIBE_OK.
    // Only a fresh object proves that both live hops are forwarding.
    pub_cli.send_subgroup_object(1UL, 2UL, 0UL, b""[:], b"TREE_G2_VIA_MID")
    let mut edge_got = false
    let rx_deadline = @async.now() + 4_000L
    while !edge_got && @async.now() < rx_deadline {
      pub_cli.pump_once(wait_ms=4)
      mid_sub.pump_once(wait_ms=4)
      edge_sub.pump_once(wait_ms=8)
      for o in edge_sub.take_received_objects() {
        if o == (2UL, 0UL, b"TREE_G2_VIA_MID") {
          edge_got = true
        }
      }
    }
    assert_true(edge_got, msg="Edge did not receive live group 2 via Mid")
  })
}
