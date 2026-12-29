///|
/// Stage B2 Verification Tests (`server`):
/// 1. DX HTTP endpoints (`GET /certificate.sha256`, `GET /announced`, `GET /fetch/<ns>/<track>`)
///    with CORS `*`, plus DNS Rebinding (`Origin` / `Host`) protection on `/metrics` and `/drain`
/// 2. L3 multi-origin ranking (`Healthy > Draining`, `hop_count ASC`, `HRW DESC`) and live
///    automatic failover from a failing primary origin (`origins[0]`) to backup (`origins[1]`)
/// 3. Live cross-transport MOQT `draft-23` fanout: Native QUIC Publisher -> RelayEngine ->
///    WebSocket `QMUX-v1` (`GET /ws`) Subscriber

///|
test "Stage B2: rank_l3_route_origins prefers Healthy over Draining, lower hop_count, then HRW" {
  let track = mk_track([b"stageb2", b"live"], b"cam")
  let nodes : Map[UInt16, @cluster.NodeRecord] = Map([
    (
      2,
      {
        node_id: 2,
        public_uri: "https://n2.example/moq",
        mesh_addr: "127.0.0.1:20002",
        worker_count: b'\x01',
        status: @cluster.Draining,
        revision: 1UL,
        lease_until_ms: 99_999UL,
        node_epoch: 0UL,
      },
    ),
    (
      3,
      {
        node_id: 3,
        public_uri: "https://n3.example/moq",
        mesh_addr: "127.0.0.1:20003",
        worker_count: b'\x01',
        status: @cluster.Healthy,
        revision: 1UL,
        lease_until_ms: 99_999UL,
        node_epoch: 0UL,
      },
    ),
    (
      4,
      {
        node_id: 4,
        public_uri: "https://n4.example/moq",
        mesh_addr: "127.0.0.1:20004",
        worker_count: b'\x01',
        status: @cluster.Healthy,
        revision: 1UL,
        lease_until_ms: 99_999UL,
        node_epoch: 0UL,
      },
    ),
  ])
  let origins : Array[@cluster.RouteOrigin] = [
    {
      namespace_prefix: track.track_ns,
      origin_node: 2,
      hop_count: b'\x00',
      revision: 1UL,
      lease_until_ms: 99_999UL,
      hop_path: [2],
      route_cost: 0U,
      origin_epoch: 0UL,
    },
    {
      namespace_prefix: track.track_ns,
      origin_node: 3,
      hop_count: b'\x02',
      revision: 1UL,
      lease_until_ms: 99_999UL,
      hop_path: [3],
      route_cost: 200U,
      origin_epoch: 0UL,
    },
    {
      namespace_prefix: track.track_ns,
      origin_node: 4,
      hop_count: b'\x01',
      revision: 1UL,
      lease_until_ms: 99_999UL,
      hop_path: [4],
      route_cost: 100U,
      origin_epoch: 0UL,
    },
  ]
  let ranked = @server.rank_l3_route_origins(1, track, origins, nid => {
    nodes.get(nid)
  })
  assert_eq(ranked.length(), 3)
  // Healthy + hop 1 (node 4) MUST beat Healthy + hop 2 (node 3), which MUST beat Draining + hop 0 (node 2)!
  assert_eq(ranked[0].0, 4)
  assert_eq(ranked[1].0, 3)
  assert_eq(ranked[2].0, 2)
}

///|
async test "Stage B2: DX endpoints (/certificate.sha256, /announced, /fetch), DNS Rebinding guard, and QUIC->WS QMUX fanout" {
  let cfg = @server.LunaCastConfig::default().with_overrides(
    role=Standalone,
    listen_udp="127.0.0.1:0",
    loop_listen_tcp="127.0.0.1:0",
    admin_http="127.0.0.1:0",
    admin_token="stage-b2-admin-secret",
    enable_debug_http=true,
    allow_unauthenticated=true,
    cluster_secret=Bytes::make(32, b'\x91'),
    cert_seed=Bytes::make(32, b'\x92'),
  )
  let rt = @server.WorkerRuntime::new(cfg)
  let mut ready_opt : @server.WorkerReadyInfo? = None

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      rt.run(on_ready=info => ready_opt = Some(info))
    })
    while ready_opt is None {
      @async.sleep(2)
    }
    let info = ready_opt.unwrap()
    let admin_ep = info.admin_addr.unwrap().to_string()
    let base_url = "http://\{admin_ep}"

    // 1. Publish a track with cached payload over Native QUIC.
    let pub_cli = @testkit.MoqtNetClient::connect(
      info.quic_addr.to_string(),
      info.cert_der,
    )
    assert_true(pub_cli.wait_established())
    // A setup-only control stream should never count as pending media.
    assert_eq(pub_cli.pending_uni_span(), 0UL)
    let track = mk_track([b"dx", b"demo"], b"catalog")
    let kf_props = mk_kf_props()
    assert_true(pub_cli.publish_track(track, 0UL))
    for _i = 0; _i < 15 && pub_cli.pub_ok_count() == 0; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=6)
    }
    pub_cli.send_subgroup_object(
      0UL,
      1UL,
      0UL,
      kf_props[:],
      b"{\"version\":1,\"tracks\":[]}"[:],
    )
    for _i = 0; _i < 8; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=5)
    }
    @async.sleep(15)

    // 2. Verify `GET /certificate.sha256` with CORS `*`.
    let (r_cert, b_cert) = @http.get("\{base_url}/certificate.sha256")
    assert_eq(r_cert.code, 200)
    assert_eq(
      r_cert.headers.get(
        @http.CaseInsensitiveString("access-control-allow-origin"),
      ),
      Some("*"),
    )
    assert_eq(b_cert.text(), info.cert_sha256_hex)

    let dx_auth_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (
        @http.CaseInsensitiveString("authorization"),
        "Bearer stage-b2-admin-secret",
      ),
    ])
    // 3. Unauthenticated `/announced` & `/fetch` MUST fall back to admin_token -> 401!
    let (r_ann_unauth, _) = @http.get("\{base_url}/announced")
    assert_eq(r_ann_unauth.code, 401)
    let (r_fetch_unauth, _) = @http.get("\{base_url}/fetch/dx/demo/catalog")
    assert_eq(r_fetch_unauth.code, 401)
    // Authenticated `GET /announced` includes `"dx/demo"`.
    let (r_ann, b_ann) = @http.get(
      "\{base_url}/announced",
      headers=dx_auth_hdrs,
    )
    assert_eq(r_ann.code, 200)
    assert_true(b_ann.text().contains("dx/demo"))

    // 4. Authenticated `GET /fetch/dx/demo/catalog` returns the exact cached object bytes & MOQ headers.
    let (r_fetch, b_fetch) = @http.get(
      "\{base_url}/fetch/dx/demo/catalog",
      headers=dx_auth_hdrs,
    )
    assert_eq(r_fetch.code, 200)
    assert_eq(b_fetch.binary(), b"{\"version\":1,\"tracks\":[]}")
    assert_eq(
      r_fetch.headers.get(@http.CaseInsensitiveString("x-moq-group")),
      Some("1"),
    )
    assert_eq(
      r_fetch.headers.get(@http.CaseInsensitiveString("x-moq-object")),
      Some("0"),
    )

    // 5. Verify DNS Rebinding defense rejects cross-site & prefix-spoofed Origin on `/metrics`, `/announced`, `/fetch` with 403!
    let evil_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("origin"), "https://evil.attacker.invalid"),
    ])
    let spoof_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("origin"), "https://localhost.attacker.com"),
    ])
    let (r_evil, _) = @http.get("\{base_url}/metrics", headers=evil_hdrs)
    assert_eq(r_evil.code, 403)
    let (r_spoof, _) = @http.get("\{base_url}/metrics", headers=spoof_hdrs)
    assert_eq(r_spoof.code, 403)
    let (r_evil_ann, _) = @http.get("\{base_url}/announced", headers=evil_hdrs)
    assert_eq(r_evil_ann.code, 403)
    let (r_evil_fetch, _) = @http.get(
      "\{base_url}/fetch/dx/demo/catalog",
      headers=evil_hdrs,
    )
    assert_eq(r_evil_fetch.code, 403)
    // Verify `/livez`, `/readyz`, and minimal `/healthz` (no internal peer/track leak).
    let (r_live, _) = @http.get("\{base_url}/livez")
    assert_eq(r_live.code, 200)
    let (r_ready, _) = @http.get("\{base_url}/readyz")
    assert_eq(r_ready.code, 200)
    let (r_hz, b_hz) = @http.get("\{base_url}/healthz")
    assert_eq(r_hz.code, 200)
    assert_false(b_hz.text().contains("active_peers"))
    // Legitimate loopback request succeeds.
    let (r_ok, b_ok) = @http.get("\{base_url}/metrics")
    assert_eq(r_ok.code, 200)
    assert_true(b_ok.text().contains("lunacast_active_tracks"))

    // 6. Cross-transport E2E: connect WebSocket `QMUX-v1` subscriber (`GET /ws`) and receive
    //    live + late-join objects published by the Native QUIC publisher!
    let ws = @websocket.Conn::connect("ws://\{admin_ep}/ws")
    let ws_moqt = @session.MoqtSession::new(
      Client,
      transport=WebTransport,
      max_request_updates=1UL,
    )
    let flush_ws = async fn() -> Unit {
      for act in ws_moqt.take_actions() {
        if act is @session.WriteStream(sid, b, fin) {
          ws.send_binary(
            @server.encode_qmux_frame(StreamData(stream_id=sid, fin~, data=b))[:],
          )
        }
      }
    }
    let cli_setup = try! ws_moqt.build_setup()
    ws.send_binary(
      @server.encode_qmux_frame(
        StreamData(stream_id=2UL, fin=false, data=cli_setup),
      )[:],
    )
    let mut sub_sent = false
    let mut ws_sub_ok = false
    let mut ws_updates_ok = 0
    let mut published = false
    let requested : Array[UInt64] = []
    let ws_objs : Array[Bytes] = []
    @async.with_task_group(reader => {
      reader.spawn_bg(no_wait=true, () => {
        while !@async.is_being_cancelled() {
          let raw = ws.recv().read_all().binary()
          if @server.decode_qmux_frame(raw[:]) is Some(fr) {
            match fr {
              StreamData(stream_id~, fin~, data~) =>
                if (stream_id & 0x2UL) != 0UL {
                  ws_moqt.on_uni_stream_data(stream_id, data[:], fin, ch => {
                    if ch.status == @wire.obj_status_normal {
                      ws_objs.push(ch.data.to_owned())
                    }
                  })
                } else {
                  ws_moqt.on_bidi_stream_data(stream_id, data[:], fin)
                }
              Datagram(data~) =>
                ws_moqt.on_datagram(data[:], ch => {
                  if ch.status == @wire.obj_status_normal {
                    ws_objs.push(ch.data.to_owned())
                  }
                })
              _ => ()
            }
          }
          for ev in ws_moqt.take_events() {
            match ev {
              @session.SetupComplete(_) if !sub_sent => {
                sub_sent = true
                let rid = ws_moqt.next_request_id()
                assert_true(
                  ws_moqt.send_request(
                    0UL,
                    @wire.ControlMsg::Subscribe(request_id=rid, track~, params=[]),
                  ),
                )
                flush_ws()
              }
              @session.ResponseReceived(
                msg=@wire.ControlMsg::SubscribeOk(..),
                ..
              ) => ws_sub_ok = true
              @session.ResponseReceived(
                stream_id=4UL,
                msg=@wire.ControlMsg::RequestOk(..),
              ) => published = true
              @session.ResponseReceived(
                stream_id=0UL,
                msg=@wire.ControlMsg::RequestOk(..),
              ) => ws_updates_ok += 1
              @session.RequestUpdateReceived(stream_id=4UL, params~, ..) =>
                for p in params {
                  if p.ptype == @wire.param_new_group_request &&
                    p.value is VarInt(group_id) {
                    requested.push(group_id)
                  }
                }
              _ => ()
            }
          }
        }
      })
      let deadline = @async.now() + 4000L
      let pump_until = async fn(done : () -> Bool) -> Unit {
        while !done() && @async.now() < deadline {
          pub_cli.pump_once(wait_ms=5)
        }
      }
      pump_until(() => ws_sub_ok && !ws_objs.is_empty())
      assert_true(ws_sub_ok)
      assert_eq(ws_objs.length(), 1)
      assert_eq(ws_objs[0], b"{\"version\":1,\"tracks\":[]}")

      // 7. Verify unified `ws_qmux` control plane handles `REQUEST_UPDATE(PAUSED=1)` -> `REQUEST_OK`!
      assert_true(
        ws_moqt.send_request_update(0UL, [
          { ptype: @wire.param_paused, value: @wire.U8(b'\x01'), },
        ])
        is Some(_),
      )
      flush_ws()
      pump_until(() => ws_updates_ok == 1)
      assert_eq(ws_updates_ok, 1)

      // 8. Reverse the direction. A QMUX PUBLISH must receive both the initial
      // QUIC subscriber's NEW_GROUP_REQUEST and a later REQUEST_UPDATE.
      let video = mk_track([b"dx", b"demo"], b"video")
      assert_true(
        ws_moqt.send_request(
          4UL,
          @wire.ControlMsg::Publish(
            request_id=ws_moqt.next_request_id(),
            track=video,
            track_alias=1UL,
            params=[],
            track_properties=[IntPair(@wire.prop_dynamic_groups, 1UL)],
          ),
        ),
      )
      flush_ws()
      pump_until(() => published)
      assert_true(published)
      let sid = pub_cli
        .subscribe_track_with_params(video, [
          { ptype: @wire.param_new_group_request, value: VarInt(11UL), },
        ])
        .unwrap()
      pump_until(() => pub_cli.sub_ok_count() > 0 && !requested.is_empty())
      assert_eq(pub_cli.sub_ok_count(), 1)
      assert_eq(requested, [11UL])
      // Keep the publisher's single update credit occupied. The downstream
      // update succeeds, but forwarding group 12 must fail and release dedup.
      let updates : Array[@wire.MessageParam] = [
        { ptype: @wire.param_new_group_request, value: VarInt(12UL), },
      ]
      let before = pub_cli.req_ok_count()
      assert_true(pub_cli.send_request_update(sid, updates))
      pump_until(() => pub_cli.req_ok_count() > before)
      assert_eq(pub_cli.req_ok_count(), before + 1)
      // The stream-0 response fences processing of the earlier stream-4 ACK
      // on this ordered QMUX connection, avoiding a retry based on timing.
      assert_true(ws_moqt.respond_ok(4UL))
      assert_true(
        ws_moqt.send_request_update(0UL, [
          { ptype: @wire.param_paused, value: U8(b'\x00'), },
        ])
        is Some(_),
      )
      flush_ws()
      pump_until(() => ws_updates_ok == 2)
      assert_eq(ws_updates_ok, 2)
      assert_eq(requested, [11UL])
      // Repeating the delivered group must leave the only credit for group 12.
      assert_true(
        pub_cli.send_request_update(sid, [
          { ptype: @wire.param_new_group_request, value: VarInt(11UL), },
        ]),
      )
      assert_true(pub_cli.send_request_update(sid, updates))
      pump_until(() => requested.length() >= 2)
      assert_eq(requested, [11UL, 12UL])
    })

    ws.close()
    pub_cli.close()
    rt.stop()
  })
}

///|
async test "Stage B2: L3 multi-origin pull fails over automatically from primary origin[0] to backup origin[1]" {
  let cluster_secret = Bytes::make(32, b'\x95')
  let seed1 = Bytes::make(32, b'\xA1')
  let seed2 = Bytes::make(32, b'\xA2')
  let seed3 = Bytes::make(32, b'\xA3')
  // Pre-derive public mesh certs for 3 nodes (node 1 = edge, node 2 = empty primary, node 3 = healthy backup).
  let c1 = @server.LunaCastConfig::default().with_overrides(
    node_id=1,
    allow_unauthenticated=true,
    cluster_secret~,
    cert_seed=seed1,
  )
  let c2 = @server.LunaCastConfig::default().with_overrides(
    node_id=2,
    allow_unauthenticated=true,
    cluster_secret~,
    cert_seed=seed2,
  )
  let c3 = @server.LunaCastConfig::default().with_overrides(
    node_id=3,
    allow_unauthenticated=true,
    cluster_secret~,
    cert_seed=seed3,
  )
  let trusted = [
    @server.derive_mesh_ca_cert_der(c1),
    @server.derive_mesh_ca_cert_der(c2),
    @server.derive_mesh_ca_cert_der(c3),
  ]
  let n1 = @server.WorkerRuntime::new(
    c1.with_overrides(
      listen_udp="127.0.0.1:0",
      mesh_listen_udp="127.0.0.1:0",
      loop_listen_tcp="127.0.0.1:0",
      trusted_cert_ders=trusted,
    ),
  )
  let n2 = @server.WorkerRuntime::new(
    c2.with_overrides(
      listen_udp="127.0.0.1:0",
      mesh_listen_udp="127.0.0.1:0",
      loop_listen_tcp="127.0.0.1:0",
      trusted_cert_ders=trusted,
    ),
  )
  let n3 = @server.WorkerRuntime::new(
    c3.with_overrides(
      listen_udp="127.0.0.1:0",
      mesh_listen_udp="127.0.0.1:0",
      loop_listen_tcp="127.0.0.1:0",
      trusted_cert_ders=trusted,
    ),
  )
  let shared_dir : &@cluster.ClusterDirectory = @cluster.StandaloneDirectory::new()
  let mut r1_opt : @server.WorkerReadyInfo? = None
  let mut r2_opt : @server.WorkerReadyInfo? = None
  let mut r3_opt : @server.WorkerReadyInfo? = None

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      n1.run(shared_dir~, on_ready=i => r1_opt = Some(i))
    })
    group.spawn_bg(no_wait=true, () => {
      n2.run(shared_dir~, on_ready=i => r2_opt = Some(i))
    })
    group.spawn_bg(no_wait=true, () => {
      n3.run(shared_dir~, on_ready=i => r3_opt = Some(i))
    })
    while r1_opt is None || r2_opt is None || r3_opt is None {
      @async.sleep(2)
    }
    let r1 = r1_opt.unwrap()
    let r2 = r2_opt.unwrap()
    let r3 = r3_opt.unwrap()
    let now_ms = 1_000UL
    let track = mk_track([b"failover", b"room1"], b"video")

    // Register Node 2 (hop=0, HIGHER priority, but does NOT actually have `track`!) and
    // Node 3 (hop=1, backup origin that DOES have `track`!).
    shared_dir.register_or_renew_node(
      {
        node_id: 2,
        public_uri: "https://n2/moq",
        mesh_addr: r2.mesh_addr.unwrap().to_string(),
        worker_count: b'\x01',
        status: @cluster.Healthy,
        revision: 1UL,
        lease_until_ms: 999_999UL,
        node_epoch: 0UL,
      },
      ttl_ms=600_000UL,
      now_ms~,
    )
    shared_dir.register_or_renew_node(
      {
        node_id: 3,
        public_uri: "https://n3/moq",
        mesh_addr: r3.mesh_addr.unwrap().to_string(),
        worker_count: b'\x01',
        status: @cluster.Healthy,
        revision: 1UL,
        lease_until_ms: 999_999UL,
        node_epoch: 0UL,
      },
      ttl_ms=600_000UL,
      now_ms~,
    )
    ignore(
      shared_dir.publish_route(
        {
          namespace_prefix: track.track_ns,
          origin_node: 2,
          hop_count: b'\x00',
          revision: 1UL,
          lease_until_ms: 999_999UL,
          hop_path: [2],
          route_cost: 100U,
          origin_epoch: 0UL,
        },
        ttl_ms=600_000UL,
        now_ms~,
      ),
    )
    ignore(
      shared_dir.publish_route(
        {
          namespace_prefix: track.track_ns,
          origin_node: 3,
          hop_count: b'\x01',
          revision: 1UL,
          lease_until_ms: 999_999UL,
          hop_path: [3],
          route_cost: 200U,
          origin_epoch: 0UL,
        },
        ttl_ms=600_000UL,
        now_ms~,
      ),
    )

    // Publish actual media ONLY on Node 3!
    let pub3 = @testkit.MoqtNetClient::connect(
      r3.quic_addr.to_string(),
      r3.cert_der,
    )
    assert_true(pub3.wait_established())
    let kf_props = mk_kf_props()
    assert_true(pub3.publish_track(track, 0UL))
    for _i = 0; _i < 15 && pub3.pub_ok_count() == 0; _i = _i + 1 {
      pub3.pump_once(wait_ms=6)
    }
    pub3.send_subgroup_object(0UL, 1UL, 0UL, kf_props[:], b"from-backup-n3"[:])
    for _i = 0; _i < 6; _i = _i + 1 {
      pub3.pump_once(wait_ms=5)
    }
    @async.sleep(15)

    // Subscriber on Node 1 tries Node 2 first (hop=0), gets DOES_NOT_EXIST, and MUST
    // transparently fail over to backup Node 3 (hop=1) and receive `"from-backup-n3"`!
    let sub1 = @testkit.MoqtNetClient::connect(
      r1.quic_addr.to_string(),
      r1.cert_der,
    )
    assert_true(sub1.wait_established())
    assert_true(sub1.subscribe_track(track))
    for _i = 0; _i < 80; _i = _i + 1 {
      sub1.pump_once(wait_ms=10)
      pub3.pump_once(wait_ms=2)
      if sub1.sub_ok_count() > 0 {
        let got = sub1.take_received_objects()
        if !got.is_empty() {
          assert_eq(got[0].2, b"from-backup-n3")
          break
        }
      }
    }
    assert_eq(sub1.sub_ok_count(), 1)

    pub3.close()
    sub1.close()
    n1.stop()
    n2.stop()
    n3.stop()
  })
}
