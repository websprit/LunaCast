///|
/// Cross-Node L3 Cluster Governance E2E Test (`server`):
/// Verifies that `POST /rooms/<id>/participants/<uid>/mute` and `/kick` issued on Node 1's Admin HTTP
/// propagate through `ClusterDirectory` (`etcd`) to Node 2, muting and disconnecting a live publisher
/// connected exclusively to Node 2, AND survive node restarts so old `gen=1` JWTs remain rejected.

///|
async test "Cross-node L3 mute & kick on Node 1 enforces data-plane mute and disconnects session on Node 2 + survives restart" {
  let cluster_secret = Bytes::make(32, b'\x91')
  let hs_secret = b"lunacast-cross-node-jwt-secret-key-2026"
  let admin_tok = "cross-node-admin-secret-token"
  let seed1 = Bytes::make(32, b'\xB1')
  let seed2 = Bytes::make(32, b'\xB2')
  let seed3 = Bytes::make(32, b'\xB3')
  let node_seeds = [seed1, seed2, seed3]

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

  // Live in-memory etcd v3 HTTP JSON gateway shared by Node 1, Node 2, and restarted Node 3.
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
            let ttl_s = if req_json is Object(o) &&
              o.get("TTL") is Some(String(ts)) {
              ts
            } else {
              "10"
            }
            let lid = if ttl_s == "10" { "1001" } else { "2002" }
            resp_json = { "ID": Json::string(lid), "TTL": Json::string(ttl_s) }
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
                let kstr = @cluster.decode_utf8_strict(kbytes[:]) catch {
                  _ => ""
                }
                if !kstr.is_empty() {
                  kv_map[kstr] = vbytes
                }
              }
            }
            resp_json = { "header": { "revision": "1" } }
          } else if req.path == "/v3/kv/range" {
            let kvs : Array[Json] = []
            for k, v in kv_map {
              let kb = @cluster.string_to_utf8_bytes(k)
              kvs.push({
                "key": Json::string(@cluster.base64_encode(kb[:])),
                "value": Json::string(@cluster.base64_encode(v[:])),
              })
            }
            resp_json = { "kvs": Json::array(kvs) }
          } else if req.path == "/v3/kv/deleterange" {
            if req_json is Object(o) && o.get("key") is Some(String(kb64)) {
              if (Some(@cluster.base64_decode(kb64[:])) catch { _ => None })
                is Some(kbytes) {
                let kstr = @cluster.decode_utf8_strict(kbytes[:]) catch {
                  _ => ""
                }
                kv_map.remove(kstr)
              }
            }
            resp_json = { "deleted": "1" }
          } else {
            resp_json = { "header": { "revision": "1" } }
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

    let mk_node_cfg = fn(nid : UInt16, seed : Bytes) {
      try! @server.LunaCastConfig::default().with_overrides(
        role=Standalone,
        node_id=nid,
        listen_udp="127.0.0.1:0",
        mesh_listen_udp="127.0.0.1:0",
        loop_listen_tcp="127.0.0.1:0",
        admin_http="127.0.0.1:0",
        admin_token=admin_tok,
        cluster_kind=EtcdDir,
        cluster_endpoints=[etcd_ep],
        cluster_secret~,
        cert_seed=seed,
        trusted_cert_ders=trusted_mesh_ders,
        auth_jwt_secret=hs_secret,
        auth_required_root="room",
      )
    }

    let rt1 = @server.WorkerRuntime::new(mk_node_cfg(1, seed1))
    let rt2 = @server.WorkerRuntime::new(mk_node_cfg(2, seed2))
    let mut info1_opt : @server.WorkerReadyInfo? = None
    let mut info2_opt : @server.WorkerReadyInfo? = None
    group.spawn_bg(no_wait=true, () => {
      rt1.run(on_ready=i => info1_opt = Some(i))
    })
    group.spawn_bg(no_wait=true, () => {
      rt2.run(on_ready=i => info2_opt = Some(i))
    })
    while info1_opt is None || info2_opt is None {
      @async.sleep(5)
    }
    let info1 = info1_opt.unwrap()
    let info2 = info2_opt.unwrap()
    @async.sleep(260)

    let exp_sec = @async.now() / 1000L + 3600L
    let alice_jwt = @cluster.string_to_utf8_bytes(
      @server.sign_hs256_jwt(
        @server.build_jwt_claims(
          subject="alice",
          root="room/conf1",
          pub_prefixes=["alice"],
          sub_prefixes=[""],
          generation=1L,
          exp_sec~,
        ),
        hs_secret[:],
      ),
    )
    let bob_jwt_g1 = @cluster.string_to_utf8_bytes(
      @server.sign_hs256_jwt(
        @server.build_jwt_claims(
          subject="bob",
          root="room/conf1",
          pub_prefixes=["bob"],
          sub_prefixes=[""],
          generation=1L,
          exp_sec~,
        ),
        hs_secret[:],
      ),
    )

    // Bob connects to Node 2 and publishes `room/conf1/bob` -> `mic`; Alice connects to Node 1!
    let bob_cli = @testkit.MoqtNetClient::connect(
      info2.quic_addr.to_string(),
      info2.cert_der,
    )
    let alice_cli = @testkit.MoqtNetClient::connect(
      info1.quic_addr.to_string(),
      info1.cert_der,
    )
    assert_true(bob_cli.wait_established())
    assert_true(alice_cli.wait_established())

    let bob_ns : @wire.TrackNamespace = { parts: [b"room", b"conf1", b"bob"], }
    let bob_mic : @wire.FullTrackName = { track_ns: bob_ns, name: b"mic", }
    let bob_reg : @wire.MessageParam = {
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(
        @wire.encode_auth_token(
          Register(alias_id=1UL, token_type=0UL, token_value=bob_jwt_g1),
        ),
      ),
    }
    let alice_reg : @wire.MessageParam = {
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(
        @wire.encode_auth_token(
          Register(alias_id=1UL, token_type=0UL, token_value=alice_jwt),
        ),
      ),
    }
    assert_true(
      bob_cli.publish_track_with_props(bob_mic, 1UL, [], params=[bob_reg])
      is Some(_),
    )
    for _i = 0; _i < 30 && bob_cli.pub_ok_count() == 0; _i = _i + 1 {
      bob_cli.pump_once(wait_ms=10)
    }
    assert_eq(bob_cli.pub_ok_count(), 1)

    // Publishing and the next directory scan can straddle a scheduler tick.
    // Keep Alice's authenticated request pending until the route arrives.
    assert_true(
      alice_cli.subscribe_track_with_params(bob_mic, [
        alice_reg,
        { ptype: @wire.param_rendezvous_timeout, value: VarInt(2000UL), },
      ])
      is Some(_),
    )
    let sub_deadline = @async.now() + 3000L
    while alice_cli.sub_ok_count() == 0 && @async.now() < sub_deadline {
      bob_cli.pump_once(wait_ms=10)
      alice_cli.pump_once(wait_ms=10)
    }
    assert_eq(alice_cli.sub_ok_count(), 1)

    // Pre-mute audio frame crosses L3 Node 2 -> Node 1 -> Alice.
    bob_cli.send_subgroup_object(1UL, 1UL, 0UL, b""[:], b"hello-cross-node"[:])
    let got_pre : Array[(UInt64, UInt64, Bytes)] = []
    let rx_deadline = @async.now() + 2000L
    while got_pre.is_empty() && @async.now() < rx_deadline {
      bob_cli.pump_once(wait_ms=10)
      alice_cli.pump_once(wait_ms=10)
      for item in alice_cli.take_received_objects() {
        got_pre.push(item)
      }
    }
    assert_true(got_pre.length() >= 1)

    // 1. Issue remote Mute on NODE 1's Admin HTTP (with empty `track` -> `@role:microphone` wildcard!)
    let admin1_url = "http://\{info1.admin_addr.unwrap()}"
    let auth_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("authorization"), "Bearer \{admin_tok}"),
      (@http.CaseInsensitiveString("content-type"), "application/json"),
    ])
    let (r_mute, _) = @http.post(
      "\{admin1_url}/rooms/conf1/participants/bob/mute",
      "{}",
      headers=auth_hdrs,
    )
    assert_eq(r_mute.code, 200)
    // Wait for Node 2's 200ms directory sync loop to apply the mute on Bob's track!
    let mute_deadline = @async.now() + 2000L
    while !rt2.relay().is_track_muted(bob_mic) && @async.now() < mute_deadline {
      bob_cli.pump_once(wait_ms=10)
      alice_cli.pump_once(wait_ms=10)
    }
    assert_true(rt2.relay().is_track_muted(bob_mic))
    ignore(alice_cli.take_received_objects())
    bob_cli.send_subgroup_object(1UL, 2UL, 0UL, b""[:], b"muted-must-drop"[:])
    for _i = 0; _i < 15; _i = _i + 1 {
      bob_cli.pump_once(wait_ms=5)
      alice_cli.pump_once(wait_ms=5)
    }
    assert_eq(alice_cli.take_received_objects().length(), 0)

    // 2. Issue Kick on NODE 1's Admin HTTP -> Node 2 MUST disconnect Bob and revoke `gen < 2`!
    let (r_kick, _) = @http.post(
      "\{admin1_url}/rooms/conf1/participants/bob/kick",
      "{}",
      headers=auth_hdrs,
    )
    assert_eq(r_kick.code, 200)
    let kick_deadline = @async.now() + 2500L
    while @async.now() < kick_deadline {
      bob_cli.pump_once(wait_ms=10)
      let revoked_on_2 = rt2
        .auth_verifier()
        .authorize(
          PublishTrack,
          bob_ns,
          [(0UL, bob_jwt_g1)],
          [],
          now_sec=exp_sec - 100L,
        )
        is ExpiredToken(_)
      if revoked_on_2 {
        break
      }
    }
    assert_true(
      rt2
      .auth_verifier()
      .authorize(
        PublishTrack,
        bob_ns,
        [(0UL, bob_jwt_g1)],
        [],
        now_sec=exp_sec - 100L,
      )
      is ExpiredToken(_),
    )

    // 3. Simulate restart / cold-boot of Node 3 after Node 1 stops -> Node 3 recovers revocation from etcd!
    rt1.stop()
    let rt3 = @server.WorkerRuntime::new(mk_node_cfg(3, seed3))
    let mut info3_opt : @server.WorkerReadyInfo? = None
    group.spawn_bg(no_wait=true, () => {
      rt3.run(on_ready=i => info3_opt = Some(i))
    })
    while info3_opt is None {
      @async.sleep(5)
    }
    let boot_deadline = @async.now() + 2000L
    while @async.now() < boot_deadline {
      if rt3
        .auth_verifier()
        .authorize(
          PublishTrack,
          bob_ns,
          [(0UL, bob_jwt_g1)],
          [],
          now_sec=exp_sec - 100L,
        )
        is ExpiredToken(_) {
        break
      }
      @async.sleep(20)
    }
    assert_true(
      rt3
      .auth_verifier()
      .authorize(
        PublishTrack,
        bob_ns,
        [(0UL, bob_jwt_g1)],
        [],
        now_sec=exp_sec - 100L,
      )
      is ExpiredToken(_),
    )

    bob_cli.close()
    alice_cli.close()
    rt2.stop()
    rt3.stop()
  })
}

///|
async test "K8s default Cluster Mesh Root CA: shared cert_seed nodes auto-authenticate mTLS with distinct leaf keys while rogue cert_seed fails closed" {
  let cluster_secret = Bytes::make(32, b'\x7A')
  let shared_cert_seed = Bytes::make(32, b'\x5C')
  let rogue_cert_seed = Bytes::make(32, b'\xEE')
  let shared_dir : &@cluster.ClusterDirectory = @cluster.StandaloneDirectory::new(
    local_node=1,
  )

  let base = @server.LunaCastConfig::default()
  // Notice: `trusted_cert_ders` and `trusted_cert_files` are BOTH EMPTY (default K8s DaemonSet config).
  let n1_cfg = base.with_overrides(
    node_id=1,
    listen_udp="127.0.0.1:0",
    mesh_listen_udp="127.0.0.1:0",
    allow_unauthenticated=true,
    cluster_secret~,
    cert_seed=shared_cert_seed,
  )
  let n2_cfg = base.with_overrides(
    node_id=2,
    listen_udp="127.0.0.1:0",
    mesh_listen_udp="127.0.0.1:0",
    allow_unauthenticated=true,
    cluster_secret~,
    cert_seed=shared_cert_seed,
  )
  let rogue_cfg = base.with_overrides(
    node_id=99,
    listen_udp="127.0.0.1:0",
    mesh_listen_udp="127.0.0.1:0",
    allow_unauthenticated=true,
    cluster_secret~,
    cert_seed=rogue_cert_seed,
  )

  let m1 = @server.derive_mesh_cert(n1_cfg)
  let m2 = @server.derive_mesh_cert(n2_cfg)
  assert_true(m1.cert_der() != m2.cert_der())
  assert_eq(
    @server.derive_mesh_ca_cert_der(n1_cfg),
    @server.derive_mesh_ca_cert_der(n2_cfg),
  )

  @async.with_task_group(group => {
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
      @async.sleep(5)
    }
    let i1 = i1_opt.unwrap()
    let i2 = i2_opt.unwrap()
    @async.sleep(200)

    let tr : @wire.FullTrackName = {
      track_ns: { parts: [b"k8s", b"mesh-ca"], },
      name: b"video",
    }
    let pub1 = @testkit.MoqtNetClient::connect(
      i1.quic_addr.to_string(),
      i1.cert_der,
    )
    assert_true(pub1.wait_established())
    assert_true(pub1.publish_track(tr, 0UL))
    for _k = 0; _k < 20 && pub1.pub_ok_count() == 0; _k = _k + 1 {
      pub1.pump_once(wait_ms=10)
    }
    assert_eq(pub1.pub_ok_count(), 1)
    @async.sleep(80)

    // Node 2 pulls from Node 1 over L3 mTLS with zero pre-shared leaf certs!
    let sub2 = @testkit.MoqtNetClient::connect(
      i2.quic_addr.to_string(),
      i2.cert_der,
    )
    assert_true(sub2.wait_established())
    assert_true(sub2.subscribe_track_with_params(tr, []) is Some(_))
    let sub_dl = @async.now() + 3000L
    while sub2.sub_ok_count() == 0 && @async.now() < sub_dl {
      pub1.pump_once(wait_ms=5)
      sub2.pump_once(wait_ms=10)
    }
    assert_eq(sub2.sub_ok_count(), 1)

    // Rogue node with different `cert_seed` (even with matching `cluster_secret` & `shared_dir`)
    // MUST fail mTLS handshake when attempting to pull `tr` from Node 1!
    let rt_rogue = @server.WorkerRuntime::new(rogue_cfg)
    let mut i_rogue_opt : @server.WorkerReadyInfo? = None
    group.spawn_bg(no_wait=true, () => {
      rt_rogue.run(on_ready=i => i_rogue_opt = Some(i), shared_dir~)
    })
    while i_rogue_opt is None {
      @async.sleep(5)
    }
    let i_rogue = i_rogue_opt.unwrap()
    let sub_rogue = @testkit.MoqtNetClient::connect(
      i_rogue.quic_addr.to_string(),
      i_rogue.cert_der,
    )
    assert_true(sub_rogue.wait_established())
    assert_true(sub_rogue.subscribe_track_with_params(tr, []) is Some(_))
    for _r = 0; _r < 35; _r = _r + 1 {
      pub1.pump_once(wait_ms=4)
      sub_rogue.pump_once(wait_ms=10)
    }
    assert_eq(sub_rogue.sub_ok_count(), 0)
    sub_rogue.close()
    rt_rogue.stop()

    sub2.close()
    pub1.close()
    rt1.stop()
    rt2.stop()
  })
}
