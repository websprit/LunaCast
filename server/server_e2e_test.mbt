///|
/// Phase 5 End-to-End Integration & Gate Verification Tests (`server`):
/// 1. BPF C <-> MoonBit `cid` exact 8-byte hex vector isomorphism (`5b8e5328aabbccdd`) & CLI parser
/// 2. 4-Worker `--dispatch=pure` cluster: L2 32B Loopback TCP cross-worker cascade + live client
///    UDP source-port NAT migration (0 drops) + sibling worker kill isolation (0 blast radius)
/// 3. 3-Node distributed cluster (`StaticGossipDirectory` / `Standalone` + Raw QUIC mTLS mesh):
///    cross-node single-pull cascade + HTTP `/drain` -> MOQT `GOAWAY(new_session_uri)` zero-drop
///    Make-Before-Break hot migration!

///|
fn mk_track(ns : Array[Bytes], name : Bytes) -> @wire.FullTrackName {
  { track_ns: { parts: ns, }, name, }
}

///|
fn mk_kf_props() -> Bytes {
  let b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent=true,
    discardable=false,
    base_layer_sync=true,
    temporal_id=b'\x00',
  )
  let mark = Bytes::from_array([b0])
  let meta = try! @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=0UL,
    marking=mark[:],
  )
  let buf = Buffer(capacity=16)
  try! @loc.encode_loc_properties(buf, meta)
  buf.to_bytes()
}

///|
test "BPF cid_reuseport.c vector matches MoonBit cid bit-for-bit and CLI flags parse cleanly" {
  // Exact vector verified by `make -C bpf selftest`: `5b8e5328aabbccdd`
  let secret = @cid.CidSecret::new(
    0x0123_4567_89AB_CDEFUL,
    config_rotation=b'\x02',
  )
  let cid = try! @cid.try_encode_cid(1, b'\x03', secret, b"\xAA\xBB\xCC\xDD"[:])
  assert_eq(@driver.bytes_to_hex(cid[:]), "5b8e5328aabbccdd")

  let cli_res = @server.parse_cli_args([
    "lunacast", "--role=standalone", "--dispatch=pure", "--node-id=3", "--workers=4",
    "--listen=127.0.0.1:14433", "--cluster=etcd", "--cluster-endpoints=http://127.0.0.1:2379,http://127.0.0.1:22379",
    "--high-throughput",
  ])
  guard cli_res is Ok(cfg) else { fail("CLI parse failed") }
  assert_eq(cfg.node_id(), 3)
  assert_eq(cfg.workers(), 4)
  assert_eq(cfg.dispatch(), Pure)
  assert_eq(cfg.cluster_kind(), EtcdDir)
  assert_eq(cfg.cluster_endpoints().length(), 2)
  assert_true(cfg.high_throughput())
}

///|
async test "4-Worker --dispatch=pure cluster cascades over 32B Loopback TCP, survives client NAT port migration, and isolates worker failure" {
  let cluster_secret = Bytes::make(32, b'\x44')
  let cert_seed = Bytes::make(32, b'\x77')
  let cid_secret = @server.cid_secret_from_cluster_secret(cluster_secret[:])

  // Match the supervisor startup order. The router owns both sockets from
  // the start, so an ephemeral ingress bind cannot reuse a probed return port.
  let router = @cascade.PureCidRouter::new(
    local_node=1,
    secret=cid_secret,
    worker_addrs=Array::make(4, @socket.Addr::parse("127.0.0.1:0")),
    proxy_auth_key=@server.proxy_auth_key_from_cluster_secret(cluster_secret[:]),
  )
  for w in 0..<4 {
    router.set_worker_alive(w.to_byte(), false)
  }
  let mut stop_router = false
  let workers : Array[@server.WorkerRuntime] = Array(capacity=4)
  let worker_loop_addrs : Array[(Byte, String)] = []
  let mut cert_der = b""

  @async.with_task_group(group => {
    let mut router_addrs : (@socket.Addr, @socket.Addr)? = None
    group.spawn_bg(no_wait=true, () => {
      router.run(
        public_bind_addr="127.0.0.1:0",
        return_bind_addr="127.0.0.1:0",
        on_ready=(ingress, ret) => router_addrs = Some((ingress, ret)),
        should_stop=() => stop_router,
      )
    })
    while router_addrs is None {
      @async.sleep(2)
    }
    let (public_addr, return_addr) = router_addrs.unwrap()
    let ingress = public_addr.to_string()
    assert_true(public_addr.port() != return_addr.port())
    for w = 0; w < 4; w = w + 1 {
      let base = @server.LunaCastConfig::default()
      let wcfg = base.with_overrides(
        role=Worker,
        dispatch=Pure,
        node_id=1,
        workers=4,
        worker_slot=w.to_byte(),
        listen_udp="127.0.0.1:0",
        loop_listen_tcp="127.0.0.1:0",
        proxy_return_udp=return_addr.to_string(),
        allow_unauthenticated=true,
        cluster_secret~,
        cert_seed~,
      )
      let rt = @server.WorkerRuntime::new(wcfg)
      cert_der = rt.cert().cert_der()
      workers.push(rt)
      let mut ready_opt : @server.WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => {
        rt.run(on_ready=info => ready_opt = Some(info))
      })
      while ready_opt is None {
        @async.sleep(2)
      }
      let rinfo = ready_opt.unwrap()
      router.update_worker_addr(w.to_byte(), rinfo.quic_addr)
      worker_loop_addrs.push((w.to_byte(), rinfo.loop_addr.to_string()))
    }

    // Cross-register all 4 sibling Loopback TCP addresses.
    for w = 0; w < 4; w = w + 1 {
      for entry in worker_loop_addrs {
        workers[w].register_sibling_loop(entry.0, entry.1)
      }
    }

    // Connect Publisher (lands on Worker 0) and Subscriber (lands on Worker 1 via RR)!
    let pub_cli = @testkit.MoqtNetClient::connect(ingress, cert_der)
    assert_true(pub_cli.wait_established())
    let sub_cli = @testkit.MoqtNetClient::connect(ingress, cert_der)
    assert_true(sub_cli.wait_established())

    let track = mk_track([b"pure4w", b"conf"], b"cam")
    let kf_props = mk_kf_props()
    assert_true(pub_cli.publish_track(track, 0UL))
    let p4_deadline = @async.now() + 2_000L
    while pub_cli.pub_ok_count() == 0 && @async.now() < p4_deadline {
      pub_cli.pump_once(wait_ms=8)
    }
    assert_eq(pub_cli.pub_ok_count(), 1)
    // Wait briefly so Worker 0's `PubNs` LoopFrame reaches Workers 1, 2, 3!
    @async.sleep(60)

    // Push Group 1 Keyframe before subscriber joins, then subscribe on Worker 1!
    pub_cli.send_subgroup_object(0UL, 1UL, 0UL, kf_props[:], b"frame-g1"[:])
    pub_cli.pump_once(wait_ms=8)
    @async.sleep(15)

    assert_true(sub_cli.subscribe_track(track))
    let s4_deadline = @async.now() + 3_000L
    while sub_cli.sub_ok_count() == 0 && @async.now() < s4_deadline {
      sub_cli.pump_once(wait_ms=8)
      pub_cli.pump_once(wait_ms=2)
    }
    assert_eq(sub_cli.sub_ok_count(), 1)
    @async.sleep(30)

    // 1. Migrate BOTH Publisher and Subscriber to brand-new OS UDP source ports mid-call!
    let old_pub_port = pub_cli.local_port()
    let new_pub_port = pub_cli.migrate_udp_socket()
    assert_true(new_pub_port != old_pub_port)

    let old_sub_port = sub_cli.local_port()
    let new_sub_port = sub_cli.migrate_udp_socket()
    assert_true(new_sub_port != old_sub_port)

    // 2. Kill sibling Worker 3 (`workers[3].stop()` + `router.set_worker_alive(3, false)`) ->
    //    Workers 0 & 1 MUST experience 0 disruption!
    workers[3].stop()
    router.set_worker_alive(b'\x03', false)

    // Send Groups 2, 3, 4 across the migrated sockets and verify Subscriber receives them!
    let objs : Array[(UInt64, UInt64, Bytes)] = []
    for g = 2UL; g <= 4UL; g = g + 1UL {
      pub_cli.send_subgroup_object(
        0UL,
        g,
        0UL,
        kf_props[:],
        b"migrated-\{g}"[:],
      )
      let mut got_g = false
      let g_deadline = @async.now() + 2_000L
      while !got_g && @async.now() < g_deadline {
        pub_cli.pump_once(wait_ms=2)
        sub_cli.pump_once(wait_ms=8)
        for item in sub_cli.take_received_objects() {
          objs.push(item)
          if item.0 == g {
            got_g = true
          }
        }
      }
      assert_true(got_g)
    }

    assert_true(objs.length() >= 3)
    assert_true(router.stats().routed_packets > 0UL)

    pub_cli.close()
    sub_cli.close()
    stop_router = true
    for w = 0; w < 4; w = w + 1 {
      workers[w].stop()
    }
  })
}

///|
async test "3-Node cluster cascades over Raw QUIC mTLS (public certs only) and executes authenticated GOAWAY hot migration" {
  let cluster_secret = Bytes::make(32, b'\x88')
  let admin_tok = "super-secret-drain-token-2026"
  let seed1 = Bytes::make(32, b'\xA1')
  let seed2 = Bytes::make(32, b'\xA2')
  let seed3 = Bytes::make(32, b'\xA3')
  let node_seeds = [seed1, seed2, seed3]

  // Pre-derive ONLY public Cluster Mesh Root CA X.509 DERs — NO node ever receives another node's private key or seed!
  let trusted_mesh_ders : Array[Bytes] = []
  for idx = 0; idx < node_seeds.length(); idx = idx + 1 {
    let tmp_base = @server.LunaCastConfig::default()
    let ca_der = @server.derive_mesh_ca_cert_der(
      tmp_base.with_overrides(
        node_id=(idx + 1).to_uint16(),
        cert_seed=node_seeds[idx],
      ),
    )
    trusted_mesh_ders.push(ca_der)
  }

  // Shared live HTTP etcd v3 gateway backing all 3 nodes!
  let kv_map : Map[String, Bytes] = Map([])
  let etcd_srv = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer etcd_srv.close()
  let etcd_ep = "http://127.0.0.1:\{etcd_srv.addr.port()}"

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      etcd_srv.run_forever(
        (req, body_reader, conn) => {
          let req_json = body_reader.read_all().json() catch {
              _ => Json::null()
            }
          let mut resp_json : Json = Json::null()
          if req.path == "/v3/lease/grant" {
            resp_json = { "ID": "1001", "TTL": "10" }
          } else if req.path == "/v3/lease/keepalive" {
            resp_json = { "result": { "ID": "1001", "TTL": "10" } }
          } else if req.path == "/v3/kv/put" {
            if req_json is Object(o) &&
              o.get("key") is Some(String(kb64)) &&
              o.get("value") is Some(String(vb64)) {
              if (Some(
                  (
                    @cluster.base64_decode(kb64[:]),
                    @cluster.base64_decode(vb64[:]),
                  ),
                ) catch {
                  _ => None
                })
                is Some((kbytes, vbytes)) {
                let sb = StringBuilder(capacity=kbytes.length())
                for i = 0; i < kbytes.length(); i = i + 1 {
                  sb.write_char(kbytes[i].to_int().unsafe_to_char())
                }
                kv_map[sb.to_string()] = vbytes
              }
            }
            resp_json = { "header": { "revision": "1" } }
          } else if req.path == "/v3/kv/range" {
            let kvs : Array[Json] = []
            for k, v in kv_map {
              let kb = Buffer(capacity=k.length())
              kb.write_string_utf8(k[:])
              kvs.push({
                "key": Json::string(@cluster.base64_encode(kb.to_bytes()[:])),
                "value": Json::string(@cluster.base64_encode(v[:])),
              })
            }
            resp_json = { "kvs": Json::array(kvs) }
          } else {
            resp_json = { "deleted": "1" }
          }
          let hdrs : Map[@http.CaseInsensitiveString, String] = Map([
            (@http.CaseInsensitiveString("content-type"), "application/json"),
          ])
          conn.send_response(200, "OK", extra_headers=hdrs)
          conn.write(resp_json)
          conn.end_response()
        },
        allow_failure=true,
      )
    })

    let nodes : Array[@server.WorkerRuntime] = []
    let infos : Array[@server.WorkerReadyInfo] = []
    for idx = 0; idx < 3; idx = idx + 1 {
      let nid = (idx + 1).to_uint16()
      let base = @server.LunaCastConfig::default()
      let ncfg = base.with_overrides(
        node_id=nid,
        listen_udp="127.0.0.1:0",
        mesh_listen_udp="127.0.0.1:0",
        admin_http="127.0.0.1:0",
        admin_token=admin_tok,
        allow_unauthenticated=true,
        cluster_kind=EtcdDir,
        cluster_endpoints=[etcd_ep],
        cluster_secret~,
        cert_seed=node_seeds[idx],
        trusted_cert_ders=trusted_mesh_ders,
      )
      let rt = @server.WorkerRuntime::new(ncfg)
      nodes.push(rt)
      let mut r_opt : @server.WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => rt.run(on_ready=i => r_opt = Some(i)))
      while r_opt is None {
        @async.sleep(2)
      }
      infos.push(r_opt.unwrap())
    }

    // Poll until all 3 nodes register into EtcdDirectory and complete one sync cycle!
    let reg_deadline = @async.now() + 3_000L
    while kv_map.length() < 3 && @async.now() < reg_deadline {
      @async.sleep(10)
    }
    assert_true(kv_map.length() >= 3)
    @async.sleep(300)

    let tr = mk_track([b"global", b"stage"], b"video")
    let kf_props = mk_kf_props()

    // Publisher connects to Node 1 and publishes `global/stage/video`!
    let pub1 = @testkit.MoqtNetClient::connect(
      infos[0].quic_addr.to_string(),
      infos[0].cert_der,
    )
    assert_true(pub1.wait_established())
    assert_true(pub1.publish_track(tr, 0UL))
    let pub_deadline = @async.now() + 2_000L
    while pub1.pub_ok_count() == 0 && @async.now() < pub_deadline {
      pub1.pump_once(wait_ms=8)
    }
    assert_eq(pub1.pub_ok_count(), 1)
    pub1.send_subgroup_object(0UL, 1UL, 0UL, kf_props[:], b"n1-g1"[:])
    pub1.pump_once(wait_ms=8)

    // Poll until Node 1's route reaches etcd and Node 2 & Node 3 sync it!
    let rt_deadline = @async.now() + 3_000L
    while kv_map.length() < 4 && @async.now() < rt_deadline {
      pub1.pump_once(wait_ms=2)
      @async.sleep(10)
    }
    assert_true(kv_map.length() >= 4)
    @async.sleep(300)

    // Subscriber connects to Node 2 -> Node 2 pulls from Node 1 over Raw QUIC mTLS!
    let sub_n2 = @testkit.MoqtNetClient::connect(
      infos[1].quic_addr.to_string(),
      infos[1].cert_der,
    )
    assert_true(sub_n2.wait_established())
    assert_true(sub_n2.subscribe_track(tr))
    let n2_sub_deadline = @async.now() + 4_000L
    while sub_n2.sub_ok_count() == 0 && @async.now() < n2_sub_deadline {
      pub1.pump_once(wait_ms=2)
      sub_n2.pump_once(wait_ms=8)
    }
    assert_eq(sub_n2.sub_ok_count(), 1)

    // Push Group 2 on Node 1 and keep pumping both `pub1` and `sub_n2` until delivered!
    @async.sleep(50)
    pub1.send_subgroup_object(0UL, 2UL, 0UL, kf_props[:], b"n1-g2"[:])
    let n2_rx : Array[(UInt64, UInt64, Bytes)] = []
    let n2_rx_deadline = @async.now() + 4_000L
    while n2_rx.is_empty() && @async.now() < n2_rx_deadline {
      pub1.pump_once(wait_ms=2)
      sub_n2.pump_once(wait_ms=8)
      let batch = sub_n2.take_received_objects()
      for b in batch {
        n2_rx.push(b)
      }
    }
    assert_true(!n2_rx.is_empty())

    // Verify Admin HTTP `/drain` security gate:
    // (1) GET /drain -> 405 Method Not Allowed
    let n3_addr_str = infos[2].quic_addr.to_string()
    let n3_uri = "moqt://\{n3_addr_str}"
    let drain_url = "http://\{infos[1].admin_addr.unwrap()}/drain"
    let (get_resp, _) = @http.get(drain_url)
    assert_eq(get_resp.code, 405)
    // (2) POST /drain without Bearer token -> 401 Unauthorized
    let drain_payload : Json = { "new_session_uri": Json::string(n3_uri) }
    let (unauth_resp, _) = @http.post(drain_url, drain_payload)
    assert_eq(unauth_resp.code, 401)
    // (3) POST /drain with valid token but invalid URI scheme -> 400 Bad Request
    let auth_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("authorization"), "Bearer \{admin_tok}"),
    ])
    let bad_uri_payload : Json = {
      "new_session_uri": Json::string("javascript:alert(1)"),
    }
    let (bad_resp, _) = @http.post(
      drain_url,
      bad_uri_payload,
      headers=auth_hdrs,
    )
    assert_eq(bad_resp.code, 400)
    // (4) Authenticated POST /drain with valid `moqt://` URI -> 200 OK & GOAWAY emitted!
    let (dresp, _) = @http.post(drain_url, drain_payload, headers=auth_hdrs)
    assert_eq(dresp.code, 200)

    // Subscriber on Node 2 MUST receive `GOAWAY(new_session_uri == n3_uri)`!
    let ga_deadline = @async.now() + 3_000L
    while sub_n2.goaway_uri() is None && @async.now() < ga_deadline {
      pub1.pump_once(wait_ms=2)
      sub_n2.pump_once(wait_ms=8)
    }
    assert_eq(sub_n2.goaway_uri(), Some(n3_uri))

    // Make-Before-Break: Subscriber connects to Node 3 BEFORE closing `sub_n2`, receives Group 3
    // via Node 3's mTLS cascade from Node 1, and ONLY THEN closes `sub_n2`!
    let sub_n3 = @testkit.MoqtNetClient::connect(n3_addr_str, infos[2].cert_der)
    assert_true(sub_n3.wait_established())
    assert_true(sub_n3.subscribe_track(tr))
    let n3_sub_deadline = @async.now() + 5_000L
    while sub_n3.sub_ok_count() == 0 && @async.now() < n3_sub_deadline {
      pub1.pump_once(wait_ms=2)
      sub_n3.pump_once(wait_ms=8)
    }
    assert_eq(sub_n3.sub_ok_count(), 1)
    @async.sleep(50)
    pub1.send_subgroup_object(0UL, 3UL, 0UL, kf_props[:], b"n1-g3-migrated"[:])

    let mut n3_got_g3 = false
    let n3_rx_deadline = @async.now() + 5_000L
    while !n3_got_g3 && @async.now() < n3_rx_deadline {
      pub1.pump_once(wait_ms=2)
      sub_n3.pump_once(wait_ms=8)
      for item in sub_n3.take_received_objects() {
        if item.0 == 3UL && item.2 == b"n1-g3-migrated" {
          n3_got_g3 = true
        }
      }
    }
    assert_true(n3_got_g3)
    sub_n2.close()
    sub_n3.close()
    pub1.close()

    for nd in nodes {
      nd.stop()
    }
  })
}

///|
async test "RENDEZVOUS_TIMEOUT (§9.19.6): expires with TIMEOUT (0x2), rejects invalid params immediately, and wakes on late publisher" {
  @async.with_task_group(group => {
    let base = @server.LunaCastConfig::default()
    let cfg = base.with_overrides(
      listen_udp="127.0.0.1:0",
      allow_unauthenticated=true,
    )
    let rt = @server.WorkerRuntime::new(cfg)
    let mut r_opt : @server.WorkerReadyInfo? = None
    group.spawn_bg(no_wait=true, () => rt.run(on_ready=i => r_opt = Some(i)))
    while r_opt is None {
      @async.sleep(2)
    }
    let info = r_opt.unwrap()
    let srv_ep = info.quic_addr.to_string()

    // 0. Invalid filter range + long `RENDEZVOUS_TIMEOUT` MUST fail immediately (never hold until TIMEOUT)!
    let sub_bad = @testkit.MoqtNetClient::connect(srv_ep, info.cert_der)
    assert_true(sub_bad.wait_established())
    let missing_bad = mk_track([b"rv", b"badparam"], b"v")
    assert_true(
      sub_bad.subscribe_track_with_params(missing_bad, [
        {
          ptype: @wire.param_rendezvous_timeout,
          value: @wire.VarInt(10_000UL),
        },
        {
          ptype: @wire.param_location_filter,
          value: @wire.LocFilter({
            filter_type: @wire.loc_filter_absolute_range,
            start_group: 10UL,
            start_object: 5UL,
            end_group_delta: 0UL,
            end_object: 1UL, // start_object (5) > end_object (1) in same group -> INVALID_RANGE!
          }),
        },
      ])
      is Some(_),
    )
    for i = 0; i < 15 && sub_bad.last_req_error() is None; i = i + 1 {
      sub_bad.pump_once(wait_ms=8)
    }
    assert_true(
      sub_bad.last_req_error() is Some(c) && c != @wire.req_err_timeout,
    )
    sub_bad.close()

    // 1. Subscribe with `RENDEZVOUS_TIMEOUT = 120ms` to a missing track -> must get `req_err_timeout (0x2)`!
    let sub_to = @testkit.MoqtNetClient::connect(srv_ep, info.cert_der)
    assert_true(sub_to.wait_established())
    let missing = mk_track([b"rv", b"none"], b"absent")
    assert_true(sub_to.subscribe_track(missing, rendezvous_timeout_ms=120UL))
    for i = 0; i < 35 && sub_to.last_req_error() is None; i = i + 1 {
      sub_to.pump_once(wait_ms=10)
    }
    assert_eq(sub_to.last_req_error(), Some(@wire.req_err_timeout))
    sub_to.close()

    // 2. Complete both handshakes first so TLS setup does not spend the
    // subscriber's rendezvous budget. The track must still arrive late.
    let late_tr = mk_track([b"rv", b"live"], b"video")
    let sub_ok = @testkit.MoqtNetClient::connect(srv_ep, info.cert_der)
    defer sub_ok.close()
    assert_true(sub_ok.wait_established())
    let pub_late = @testkit.MoqtNetClient::connect(srv_ep, info.cert_der)
    defer pub_late.close()
    assert_true(pub_late.wait_established())
    assert_true(sub_ok.subscribe_track(late_tr, rendezvous_timeout_ms=1000UL))
    for i = 0; i < 5; i = i + 1 {
      sub_ok.pump_once(wait_ms=10)
    }
    assert_eq(sub_ok.sub_ok_count(), 0)
    assert_eq(sub_ok.last_req_error(), None)

    assert_true(pub_late.publish_track(late_tr, 0UL))
    for i = 0; i < 15 && pub_late.pub_ok_count() == 0; i = i + 1 {
      pub_late.pump_once(wait_ms=8)
    }
    assert_eq(pub_late.pub_ok_count(), 1)
    for i = 0; i < 20 && sub_ok.sub_ok_count() == 0; i = i + 1 {
      sub_ok.pump_once(wait_ms=8)
    }
    assert_eq(sub_ok.sub_ok_count(), 1)

    let kf_props = mk_kf_props()
    pub_late.send_subgroup_object(0UL, 1UL, 0UL, kf_props[:], b"rv-payload"[:])
    pub_late.pump_once(wait_ms=8)
    let mut got_rv = false
    for i = 0; i < 20 && !got_rv; i = i + 1 {
      sub_ok.pump_once(wait_ms=8)
      for item in sub_ok.take_received_objects() {
        if item.2 == b"rv-payload" {
          got_rv = true
        }
      }
    }
    assert_true(got_rv)

    rt.stop()
  })
}

///|
async test "REQUEST_UPDATE returns REQUEST_OK, PUBLISH_NAMESPACE closes cleanly, and task cancel (SIGTERM path) emits GOAWAY" {
  @async.with_task_group(group => {
    let base = @server.LunaCastConfig::default()
    let cfg = base.with_overrides(
      listen_udp="127.0.0.1:0",
      allow_unauthenticated=true,
    )
    let rt = @server.WorkerRuntime::new(cfg)
    let mut r_opt : @server.WorkerReadyInfo? = None
    let srv_task = group.spawn(() => rt.run(on_ready=i => r_opt = Some(i)))
    while r_opt is None {
      @async.sleep(2)
    }
    let info = r_opt.unwrap()
    let srv_ep = info.quic_addr.to_string()

    // 1. Publisher announces track + namespace, then closes PublishNamespace stream cleanly!
    let pub_cli = @testkit.MoqtNetClient::connect(srv_ep, info.cert_der)
    assert_true(pub_cli.wait_established())
    let tr = mk_track([b"upd", b"room"], b"audio")
    assert_true(pub_cli.publish_track(tr, 0UL))
    let ns_bsid = pub_cli
      .publish_namespace({ parts: [b"ns", b"ephemeral"], })
      .unwrap()
    for i = 0; i < 20 && pub_cli.req_ok_count() < 2; i = i + 1 {
      pub_cli.pump_once(wait_ms=8)
    }
    assert_eq(pub_cli.req_ok_count(), 2)
    assert_true(pub_cli.close_request_stream(ns_bsid))
    pub_cli.pump_once(wait_ms=10)
    @async.sleep(15)

    // 2. Subscriber subscribes and sends `REQUEST_UPDATE` -> MUST receive `REQUEST_OK` (never silent drop)!
    let sub_cli = @testkit.MoqtNetClient::connect(srv_ep, info.cert_der)
    assert_true(sub_cli.wait_established())
    let sub_bsid = sub_cli.subscribe_track_with_params(tr, []).unwrap()
    for i = 0; i < 20 && sub_cli.sub_ok_count() == 0; i = i + 1 {
      sub_cli.pump_once(wait_ms=8)
    }
    assert_eq(sub_cli.sub_ok_count(), 1)
    assert_true(
      sub_cli.send_request_update(sub_bsid, [
        { ptype: @wire.param_subscriber_priority, value: @wire.U8(b'\x40'), },
      ]),
    )
    for i = 0; i < 20 && sub_cli.req_ok_count() == 0; i = i + 1 {
      sub_cli.pump_once(wait_ms=8)
    }
    assert_eq(sub_cli.req_ok_count(), 1)

    // 3. Cancel the worker task (exact same path as OS `SIGTERM` global cancellation) ->
    //    `on_shutdown` hook MUST flush `GOAWAY` onto the live UDP socket before exit!
    srv_task.cancel()
    for i = 0; i < 25 && sub_cli.goaway_uri() is None; i = i + 1 {
      sub_cli.pump_once(wait_ms=10)
    }
    assert_true(sub_cli.goaway_uri() is Some(_))

    pub_cli.close()
    sub_cli.close()
  })
}

///|
async test "regression: L2 and L3 cascade pulls reap cleanly to 0 when all downstream subscribers detach" {
  let cluster_secret = Bytes::make(32, b'\x99')
  let seed1 = Bytes::make(32, b'\xB1')
  let seed2 = Bytes::make(32, b'\xB2')
  let base_tmp = @server.LunaCastConfig::default()
  let trusted = [
    @server.derive_mesh_ca_cert_der(
      base_tmp.with_overrides(node_id=1, cert_seed=seed1),
    ),
    @server.derive_mesh_ca_cert_der(
      base_tmp.with_overrides(node_id=2, cert_seed=seed2),
    ),
  ]
  let shared = @cluster.StandaloneDirectory::new(local_node=1)
  let shared_dir : &@cluster.ClusterDirectory = shared

  @async.with_task_group(group => {
    let n1_cfg = base_tmp.with_overrides(
      node_id=1,
      listen_udp="127.0.0.1:0",
      mesh_listen_udp="127.0.0.1:0",
      allow_unauthenticated=true,
      cluster_secret~,
      cert_seed=seed1,
      trusted_cert_ders=trusted,
    )
    let n2_cfg = base_tmp.with_overrides(
      node_id=2,
      listen_udp="127.0.0.1:0",
      mesh_listen_udp="127.0.0.1:0",
      allow_unauthenticated=true,
      cluster_secret~,
      cert_seed=seed2,
      trusted_cert_ders=trusted,
    )
    let rt1 = @server.WorkerRuntime::new(n1_cfg)
    let rt2 = @server.WorkerRuntime::new(n2_cfg)
    let mut i1_opt : @server.WorkerReadyInfo? = None
    let mut i2_opt : @server.WorkerReadyInfo? = None
    group.spawn_bg(no_wait=true, () => {
      rt1.run(on_ready=i => i1_opt = Some(i), shared_dir~)
    })
    group.spawn_bg(no_wait=true, () => {
      rt2.run(on_ready=i => i2_opt = Some(i), shared_dir~)
    })
    while i1_opt is None || i2_opt is None {
      @async.sleep(2)
    }
    let i1 = i1_opt.unwrap()
    let i2 = i2_opt.unwrap()
    @async.sleep(230)

    let tr = mk_track([b"reap", b"l3"], b"cam")
    let kf_props = mk_kf_props()
    let pub1 = @testkit.MoqtNetClient::connect(
      i1.quic_addr.to_string(),
      i1.cert_der,
    )
    assert_true(pub1.wait_established())
    assert_true(pub1.publish_track(tr, 0UL))
    for k = 0; k < 15 && pub1.pub_ok_count() == 0; k = k + 1 {
      pub1.pump_once(wait_ms=8)
    }
    pub1.send_subgroup_object(0UL, 1UL, 0UL, kf_props[:], b"reap-kf"[:])
    pub1.pump_once(wait_ms=8)
    @async.sleep(60)

    let sub2 = @testkit.MoqtNetClient::connect(
      i2.quic_addr.to_string(),
      i2.cert_der,
    )
    assert_true(sub2.wait_established())
    let sub_bsid = sub2.subscribe_track_with_params(tr, []).unwrap()
    let sub2_deadline = @async.now() + 4_000L
    while sub2.sub_ok_count() == 0 && @async.now() < sub2_deadline {
      pub1.pump_once(wait_ms=2)
      sub2.pump_once(wait_ms=8)
    }
    assert_eq(sub2.sub_ok_count(), 1)
    assert_eq(rt2.active_cascade_pull_count(), 1)

    // Cancel the sole subscription on Node 2 -> Node 2 MUST reap its outbound L3 pull back to 0!
    assert_true(sub2.cancel_request_stream(sub_bsid))
    sub2.pump_once(wait_ms=10)
    for _w = 0; _w < 40 && rt2.active_cascade_pull_count() > 0; _w = _w + 1 {
      @async.sleep(15)
    }
    assert_eq(rt2.active_cascade_pull_count(), 0)
    sub2.close()

    pub1.close()
    rt1.stop()
    rt2.stop()
  })
}

///|
async test "regression: supervisor fails closed without firing on_cluster_ready when worker spawn fails" {
  let base = @server.LunaCastConfig::default()
  let cfg = base.with_overrides(
    workers=2,
    listen_udp="127.0.0.1:0",
    allow_unauthenticated=true,
  )
  let mut ready_fired = 0
  let failed = try {
    @server.run_multiprocess_cluster(
      "/nonexistent/lunacast_missing_worker_binary",
      cfg,
      on_cluster_ready=(_, _) => ready_fired += 1,
    )
    false
  } catch {
    _ => true
  }
  assert_true(failed)
  assert_eq(ready_fired, 0)
}

///|
async test "TrackStatus returns LARGEST_OBJECT, cross-node SUBSCRIBE_NAMESPACE discovers/withdraws suffixes, Prometheus /metrics exports, and standalone router forwards" {
  let cluster_secret = Bytes::make(32, b'\x66')
  let seed1 = Bytes::make(32, b'\xC1')
  let seed2 = Bytes::make(32, b'\xC2')
  let base_tmp = @server.LunaCastConfig::default()
  let trusted = [
    @server.derive_mesh_ca_cert_der(
      base_tmp.with_overrides(node_id=1, cert_seed=seed1),
    ),
    @server.derive_mesh_ca_cert_der(
      base_tmp.with_overrides(node_id=2, cert_seed=seed2),
    ),
  ]
  let shared = @cluster.StandaloneDirectory::new(local_node=1)
  let shared_dir : &@cluster.ClusterDirectory = shared

  @async.with_task_group(group => {
    let n1_cfg = base_tmp.with_overrides(
      node_id=1,
      listen_udp="127.0.0.1:0",
      mesh_listen_udp="127.0.0.1:0",
      admin_http="127.0.0.1:0",
      allow_unauthenticated=true,
      cluster_secret~,
      cert_seed=seed1,
      trusted_cert_ders=trusted,
    )
    let n2_cfg = base_tmp.with_overrides(
      node_id=2,
      listen_udp="127.0.0.1:0",
      mesh_listen_udp="127.0.0.1:0",
      allow_unauthenticated=true,
      cluster_secret~,
      cert_seed=seed2,
      trusted_cert_ders=trusted,
    )
    let rt1 = @server.WorkerRuntime::new(n1_cfg)
    let rt2 = @server.WorkerRuntime::new(n2_cfg)
    let mut i1_opt : @server.WorkerReadyInfo? = None
    let mut i2_opt : @server.WorkerReadyInfo? = None
    group.spawn_bg(no_wait=true, () => {
      rt1.run(on_ready=i => i1_opt = Some(i), shared_dir~)
    })
    group.spawn_bg(no_wait=true, () => {
      rt2.run(on_ready=i => i2_opt = Some(i), shared_dir~)
    })
    while i1_opt is None || i2_opt is None {
      @async.sleep(2)
    }
    let i1 = i1_opt.unwrap()
    let i2 = i2_opt.unwrap()
    @async.sleep(230)

    // 1. Publisher on Node 1 publishes `(group=7, object=3)` and `PUBLISH_NAMESPACE(["conf", "r9", "alice"])`.
    let pub1 = @testkit.MoqtNetClient::connect(
      i1.quic_addr.to_string(),
      i1.cert_der,
    )
    assert_true(pub1.wait_established())
    let tr = mk_track([b"conf", b"r9", b"alice"], b"video")
    assert_true(pub1.publish_track(tr, 0UL))
    let ns_bsid = pub1
      .publish_namespace({ parts: [b"conf", b"r9", b"alice"], })
      .unwrap()
    for _k = 0; _k < 20 && pub1.req_ok_count() < 2; _k = _k + 1 {
      pub1.pump_once(wait_ms=8)
    }
    pub1.send_subgroup_object(0UL, 7UL, 3UL, mk_kf_props()[:], b"kf-7-3"[:])
    pub1.pump_once(wait_ms=10)
    @async.sleep(60)

    // 2. `TRACK_STATUS` on Node 1 returns `REQUEST_OK` carrying `LARGEST_OBJECT = (7, 3)`!
    let obs1 = @testkit.MoqtNetClient::connect(
      i1.quic_addr.to_string(),
      i1.cert_der,
    )
    assert_true(obs1.wait_established())
    assert_true(obs1.send_track_status(tr))
    for _k = 0; _k < 20 && obs1.last_ok_largest() is None; _k = _k + 1 {
      obs1.pump_once(wait_ms=8)
    }
    assert_eq(obs1.last_ok_largest(), Some({ group: 7UL, object: 3UL, }))

    // 3. `SUBSCRIBE_NAMESPACE(["conf", "r9"])` on Node 2 discovers remote suffix `["alice"]` immediately,
    //    and receives `NAMESPACE_DONE(["alice"])` when `pub1` closes `PUBLISH_NAMESPACE` & unpublishes!
    let watcher2 = @testkit.MoqtNetClient::connect(
      i2.quic_addr.to_string(),
      i2.cert_der,
    )
    assert_true(watcher2.wait_established())
    assert_true(
      watcher2.subscribe_namespace({ parts: [b"conf", b"r9"], }) is Some(_),
    )
    for _k = 0; _k < 25 && watcher2.ns_announced().is_empty(); _k = _k + 1 {
      watcher2.pump_once(wait_ms=10)
    }
    assert_eq(watcher2.ns_announced(), [{ parts: [b"alice"], }])

    // 4. `GET /metrics` on Node 1 returns Prometheus text format `0.0.4` with live counters!
    let admin_ep = "http://127.0.0.1:\{i1.admin_addr.unwrap().port()}/metrics"
    let (m_resp, m_body) = @http.get(admin_ep)
    assert_eq(m_resp.code, 200)
    let prom_txt = m_body.text()
    assert_true(prom_txt.contains("# TYPE lunacast_objects_in_total counter"))
    assert_true(
      prom_txt.contains(
        "lunacast_objects_in_total{node_id=\"1\",worker_slot=\"0\"} 1",
      ),
    )

    // A delayed directory delta must not repeat the snapshot. The direct
    // track also owns this route until its request is closed.
    assert_true(pub1.cancel_request_stream(ns_bsid))
    assert_true(pub1.cancel_request_stream(0UL))
    for _k = 0; _k < 150 && watcher2.ns_done().is_empty(); _k = _k + 1 {
      pub1.pump_once(wait_ms=2)
      watcher2.pump_once(wait_ms=10)
    }
    assert_eq(watcher2.ns_announced(), [{ parts: [b"alice"], }])
    assert_eq(watcher2.ns_done(), [{ parts: [b"alice"], }])

    // 5. Verify dedicated `--role=router` (`run_standalone_router`) + `--role=worker` split deployment!
    let mut rtr_pub : @socket.Addr? = None
    let mut rtr_ret : @socket.Addr? = None
    // Bind an ephemeral worker port via a worker that connects its proxy return once router binds.
    let split_seed = Bytes::make(32, b'\xD1')
    let split_sec = Bytes::make(32, b'\xE1')
    // Start standalone router pointing at a dedicated worker once worker binds, or start worker after router:
    let probe_u = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
    let w_port = probe_u.addr.port()
    probe_u.close()
    let rtr_cfg = base_tmp.with_overrides(
      role=Router,
      node_id=5,
      listen_udp="127.0.0.1:0",
      worker_addrs=["127.0.0.1:\{w_port}"],
      cluster_secret=split_sec,
      cert_seed=split_seed,
    )
    let rtr_task = group.spawn(() => {
      @server.run_standalone_router(rtr_cfg, on_ready=(pa, ra, _) => {
        rtr_pub = Some(pa)
        rtr_ret = Some(ra)
      })
    })
    while rtr_pub is None || rtr_ret is None {
      @async.sleep(2)
    }
    let w_cfg = base_tmp.with_overrides(
      role=Worker,
      node_id=5,
      worker_slot=b'\x00',
      listen_udp="127.0.0.1:\{w_port}",
      proxy_return_udp=rtr_ret.unwrap().to_string(),
      allow_unauthenticated=true,
      cluster_secret=split_sec,
      cert_seed=split_seed,
    )
    let w_rt = @server.WorkerRuntime::new(w_cfg)
    let mut w_ready : @server.WorkerReadyInfo? = None
    group.spawn_bg(no_wait=true, () => {
      w_rt.run(on_ready=wi => w_ready = Some(wi))
    })
    while w_ready is None {
      @async.sleep(2)
    }
    let split_cli = @testkit.MoqtNetClient::connect(
      rtr_pub.unwrap().to_string(),
      w_ready.unwrap().cert_der,
    )
    assert_true(split_cli.wait_established())
    split_cli.close()
    w_rt.stop()
    rtr_task.cancel()

    pub1.close()
    obs1.close()
    watcher2.close()
    rt1.stop()
    rt2.stop()
  })
}
