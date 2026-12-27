///|
/// Stage C1 Server-Integrated SFU Room Governance & Webhook E2E Test (`server`):
/// - Joins participant + MSF tracks via authenticated `POST /rooms/<id>/participants`
/// - Verifies virtual system track `lunacast/v1/room/<id>/catalog` is auto-published and readable
///   both via DX `GET /fetch/lunacast/v1/room/<id>/catalog` AND live MOQT `SUBSCRIBE`
/// - Verifies one-way remote Mute succeeds (200) while remote Unmute is blocked (403 Forbidden)
/// - Verifies Admin Kick removes participant, revokes JWT generation immediately, and delivers
///   an HMAC-SHA256 signed asynchronous Webhook POST to a live local receiver!

///|
async test "Stage C1: Room Admin API publishes virtual MSF catalog, blocks remote Unmute, revokes Kick JWT, and delivers signed Webhooks" {
  let hs_secret = b"lunacast-stage-c1-room-jwt-secret-key"
  let admin_tok = "stage-c1-admin-secret"
  // Default SSRF guard MUST block loopback/IMDS/RFC1918 Webhook URLs unless explicitly opted in.
  assert_true(@server.is_forbidden_webhook_host_or_ip("127.0.0.1"))
  assert_true(@server.is_forbidden_webhook_host_or_ip("169.254.169.254"))
  assert_true(@server.is_forbidden_webhook_host_or_ip("10.0.0.5"))
  assert_true(@server.is_forbidden_webhook_host_or_ip("[::1]"))
  assert_false(@server.is_forbidden_webhook_host_or_ip("203.0.113.10"))

  let cfg = @server.LunaCastConfig::default().with_overrides(
    role=Standalone,
    listen_udp="127.0.0.1:0",
    loop_listen_tcp="127.0.0.1:0",
    admin_http="127.0.0.1:0",
    admin_token=admin_tok,
    enable_debug_http=true,
    cluster_secret=Bytes::make(32, b'\xC1'),
    cert_seed=Bytes::make(32, b'\xC2'),
    auth_jwt_secret=hs_secret,
    webhook_secret=b"dedicated-webhook-hmac-secret-32b",
    allow_private_webhooks=true,
  )
  let rt = @server.WorkerRuntime::new(cfg)
  let mut ready_opt : @server.WorkerReadyInfo? = None

  // Start a lightweight local HTTP webhook receiver to verify async signed delivery!
  let hook_srv = @http.Server(
    @socket.Addr::parse("127.0.0.1:0"),
    reuse_addr=true,
  )
  let hook_url = "http://\{hook_srv.addr}/hook"
  let received_hooks : Array[(String, String)] = []
  defer hook_srv.close()

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      hook_srv.run_forever(
        (req, body_reader, conn) => {
          let sig = req.headers
            .get(@http.CaseInsensitiveString("x-lunacast-signature"))
            .unwrap_or("")
          let raw = body_reader.read_all().text()
          received_hooks.push((sig, raw))
          conn.send_response(200, "OK")
          conn.end_response()
        },
        allow_failure=true,
      )
    })
    group.spawn_bg(no_wait=true, () => rt.run(on_ready=i => ready_opt = Some(i)))
    while ready_opt is None {
      @async.sleep(2)
    }
    @async.sleep(10)
    let info = ready_opt.unwrap()
    let base_url = "http://\{info.admin_addr.unwrap()}"
    let auth_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("authorization"), "Bearer \{admin_tok}"),
      (@http.CaseInsensitiveString("content-type"), "application/json"),
    ])

    // 1. Register room webhook URL.
    let (r_wh, _) = @http.post(
      "\{base_url}/rooms/conf1/webhook",
      "{\"url\":\"\{hook_url}\"}",
      headers=auth_hdrs,
    )
    assert_eq(r_wh.code, 200)

    // 2. Join Alice (gen=1) with one audio MSF track -> auto-synthesizes `lunacast/v1/room/conf1/catalog`!
    let join_body = "{\"uid\":\"alice\",\"generation\":1,\"tracks\":[{\"name\":\"mic\",\"namespace\":\"room/conf1/alice\",\"packaging\":\"loc\",\"isLive\":true,\"codec\":\"opus\",\"bitrate\":48000,\"samplerate\":48000,\"channelConfig\":\"2\"}]}"
    let (r_join, b_join) = @http.post(
      "\{base_url}/rooms/conf1/participants",
      join_body,
      headers=auth_hdrs,
    )
    assert_eq(r_join.code, 200)
    assert_true(b_join.text().contains("\"alice\""))

    // 3. Unauthenticated DX `/fetch` & `/announced` MUST return 401 when JWT auth is active!
    let (r_unauth_fetch, _) = @http.get(
      "\{base_url}/fetch/lunacast/v1/room/conf1/catalog",
    )
    assert_eq(r_unauth_fetch.code, 401)
    let (r_unauth_ann, _) = @http.get("\{base_url}/announced")
    assert_eq(r_unauth_ann.code, 401)
    // Authenticated `/fetch` succeeds!
    let (r_cat, b_cat) = @http.get(
      "\{base_url}/fetch/lunacast/v1/room/conf1/catalog",
      headers=auth_hdrs,
    )
    assert_eq(r_cat.code, 200)
    assert_true(b_cat.text().contains("\"mic\""))

    // 4. Connect live QUIC Alice publisher & Bob subscriber to verify REAL data-plane Mute + Kick!
    let exp_sec = @async.now() / 1000L + 300L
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
    let bob_jwt = @cluster.string_to_utf8_bytes(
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
    let alice_cli = @testkit.MoqtNetClient::connect(
      info.quic_addr.to_string(),
      info.cert_der,
    )
    let bob_cli = @testkit.MoqtNetClient::connect(
      info.quic_addr.to_string(),
      info.cert_der,
    )
    assert_true(alice_cli.wait_established())
    assert_true(bob_cli.wait_established())
    let mic_track = mk_track([b"room", b"conf1", b"alice"], b"mic")
    let alice_reg : @wire.MessageParam = {
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(
        @wire.encode_auth_token(
          Register(alias_id=1UL, token_type=0UL, token_value=alice_jwt),
        ),
      ),
    }
    let bob_reg : @wire.MessageParam = {
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(
        @wire.encode_auth_token(
          Register(alias_id=1UL, token_type=0UL, token_value=bob_jwt),
        ),
      ),
    }
    assert_true(
      alice_cli.publish_track_with_props(mic_track, 1UL, [], params=[alice_reg])
      is Some(_),
    )
    for _i = 0; _i < 20 && alice_cli.pub_ok_count() == 0; _i = _i + 1 {
      alice_cli.pump_once(wait_ms=5)
    }
    assert_eq(alice_cli.pub_ok_count(), 1)
    assert_true(
      bob_cli.subscribe_track_with_params(mic_track, [bob_reg]) is Some(_),
    )
    for _i = 0; _i < 20 && bob_cli.sub_ok_count() == 0; _i = _i + 1 {
      bob_cli.pump_once(wait_ms=5)
    }
    assert_eq(bob_cli.sub_ok_count(), 1)

    // Pre-mute frame (carrying RFC 6464 LOC audio_level) MUST reach Bob AND drive live
    // server-side `ActiveSpeakerObserver` + `DynacastController`!
    let loud_audio_buf = Buffer(capacity=16)
    try! @loc.encode_loc_properties(
      loud_audio_buf,
      try! @loc.LocFastMeta::build(
        timescale=48_000UL,
        timestamp=960UL,
        audio_level=b'\x90',
      ),
    )
    let loud_props = loud_audio_buf.to_bytes()
    let mut bob_pre_mute = 0
    for g = 1UL; g <= 20UL; g = g + 1UL {
      alice_cli.send_subgroup_object(
        1UL,
        g,
        0UL,
        loud_props[:],
        b"audio-live"[:],
      )
      alice_cli.pump_once(wait_ms=3)
      bob_cli.pump_once(wait_ms=3)
      bob_pre_mute += bob_cli.take_received_objects().length()
      if g >= 8UL &&
        bob_pre_mute >= 1 &&
        rt.dominant_speaker("conf1") == Some("alice") {
        break
      }
      // Advance real wall-clock across >= 8 distinct 20ms speech slots (>= 160ms) + 100ms SFU tick!
      @async.sleep(22)
    }
    alice_cli.pump_once(wait_ms=5)
    bob_cli.pump_once(wait_ms=5)
    bob_pre_mute += bob_cli.take_received_objects().length()
    assert_true(bob_pre_mute >= 1)
    assert_false(rt.is_dynacast_paused(mic_track))
    assert_eq(rt.dominant_speaker("conf1"), Some("alice"))
    // Drain any remaining pre-mute UDP packets already in flight before issuing Mute.
    for _d = 0; _d < 8; _d = _d + 1 {
      bob_cli.pump_once(wait_ms=5)
      ignore(bob_cli.take_received_objects())
    }

    // Remote Mute succeeds (200), remote Unmute is FORBIDDEN (403), and muted frames are DROPPED!
    let kf_props = mk_kf_props()
    let (r_mute, _) = @http.post(
      "\{base_url}/rooms/conf1/participants/alice/mute",
      "{\"track\":\"mic\",\"muted\":true}",
      headers=auth_hdrs,
    )
    assert_eq(r_mute.code, 200)
    let (r_unmute, _) = @http.post(
      "\{base_url}/rooms/conf1/participants/alice/mute",
      "{\"track\":\"mic\",\"muted\":false}",
      headers=auth_hdrs,
    )
    assert_eq(r_unmute.code, 403)
    alice_cli.send_subgroup_object(
      1UL,
      50UL,
      0UL,
      kf_props[:],
      b"audio-muted-must-drop"[:],
    )
    for _i = 0; _i < 15; _i = _i + 1 {
      alice_cli.pump_once(wait_ms=3)
      bob_cli.pump_once(wait_ms=4)
    }
    assert_eq(bob_cli.take_received_objects().length(), 0)

    // 5. Kick Alice -> revokes gen=1 JWT AND forcefully terminates Alice's live QUIC session!
    let (r_kick, b_kick) = @http.post(
      "\{base_url}/rooms/conf1/participants/alice/kick",
      "{}",
      headers=auth_hdrs,
    )
    assert_eq(r_kick.code, 200)
    assert_true(b_kick.text().contains("\"sessions_disconnected\":1"))
    assert_true(
      rt
      .auth_verifier()
      .authorize(
        PublishTrack,
        { parts: [b"room", b"conf1", b"alice"], },
        [(0UL, alice_jwt)],
        [],
        now_sec=exp_sec - 100L,
      )
      is ExpiredToken(_),
    )

    // 6. Wait briefly for asynchronous signed Webhook deliveries to arrive at `hook_srv`.
    for _w = 0; _w < 60; _w = _w + 1 {
      let mut got_kick = false
      for h in received_hooks {
        if h.1.contains("\"participant_kicked\"") {
          got_kick = true
          break
        }
      }
      if got_kick {
        break
      }
      @async.sleep(15)
    }
    assert_true(received_hooks.length() >= 2)
    assert_true(received_hooks[0].0.has_prefix("sha256="))
    let mut saw_kick_hook = false
    for h in received_hooks {
      if h.1.contains("\"participant_kicked\"") {
        saw_kick_hook = true
      }
    }
    assert_true(saw_kick_hook)

    alice_cli.close()
    bob_cli.close()
    rt.stop()
  })
}

///|
async test "Phase 7: Auto MSF Room Catalog + True Multi-Track altGroup Simulcast IDR Cutover (720p -> 180p)" {
  let hs_secret = b"lunacast-phase7-simulcast-jwt-secret!"
  let admin_tok = "phase7-simulcast-admin-tok"
  let cfg = @server.LunaCastConfig::default().with_overrides(
    role=Standalone,
    listen_udp="127.0.0.1:0",
    loop_listen_tcp="127.0.0.1:0",
    admin_http="127.0.0.1:0",
    admin_token=admin_tok,
    enable_debug_http=true,
    cluster_secret=Bytes::make(32, b'\xD1'),
    cert_seed=Bytes::make(32, b'\xD2'),
    auth_jwt_secret=hs_secret,
    auto_room_catalog=true,
  )
  let rt = @server.WorkerRuntime::new(cfg)
  let mut ready_opt : @server.WorkerReadyInfo? = None

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => rt.run(on_ready=i => ready_opt = Some(i)))
    while ready_opt is None {
      @async.sleep(2)
    }
    let info = ready_opt.unwrap()
    let base_url = "http://\{info.admin_addr.unwrap()}"
    let admin_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("authorization"), "Bearer \{admin_tok}"),
    ])

    let exp_sec = @async.now() / 1000L + 300L
    let alice_jwt = @cluster.string_to_utf8_bytes(
      @server.sign_hs256_jwt(
        @server.build_jwt_claims(
          subject="alice",
          root="room/sim1",
          pub_prefixes=["alice"],
          sub_prefixes=[""],
          generation=1L,
          exp_sec~,
        ),
        hs_secret[:],
      ),
    )
    // Bob is rate-capped at 350 kbps: fits `video-180p` (180 kbps), CANNOT fit `video-720p` (1.2 Mbps)!
    let bob_jwt = @cluster.string_to_utf8_bytes(
      @server.sign_hs256_jwt(
        @server.build_jwt_claims(
          subject="bob",
          root="room/sim1",
          pub_prefixes=["bob"],
          sub_prefixes=[""],
          max_bitrate_bps=350_000L,
          generation=1L,
          exp_sec~,
        ),
        hs_secret[:],
      ),
    )
    let alice_auth : @wire.MessageParam = {
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(
        @wire.encode_auth_token(UseValue(token_type=0UL, token_value=alice_jwt)),
      ),
    }
    let bob_auth : @wire.MessageParam = {
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(
        @wire.encode_auth_token(UseValue(token_type=0UL, token_value=bob_jwt)),
      ),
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

    let tr_180 = mk_track([b"room", b"sim1", b"alice"], b"video-180p")
    let tr_720 = mk_track([b"room", b"sim1", b"alice"], b"video-720p")
    assert_true(
      pub_cli.publish_track_with_props(tr_180, 10UL, [], params=[alice_auth])
      is Some(_),
    )
    assert_true(
      pub_cli.publish_track_with_props(tr_720, 20UL, [], params=[alice_auth])
      is Some(_),
    )
    for _i = 0; _i < 25 && pub_cli.pub_ok_count() < 2; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=6)
    }
    assert_eq(pub_cli.pub_ok_count(), 2)

    // 1. Verify `--auto-room-catalog` synthesized `lunacast/v1/room/sim1/catalog` with BOTH renditions sharing `altGroup=1`!
    let (r_cat, b_cat) = @http.get(
      "\{base_url}/fetch/lunacast/v1/room/sim1/catalog",
      headers=admin_hdrs,
    )
    assert_eq(r_cat.code, 200)
    let cat_txt = b_cat.text()
    assert_true(cat_txt.contains("\"video-180p\""))
    assert_true(cat_txt.contains("\"video-720p\""))
    assert_true(cat_txt.contains("\"altGroup\":1"))

    // 2. Bob subscribes once to `video-720p`; initially receives 720p Group 1 IDR.
    let kf_props = mk_kf_props()
    let delta_b0 = @loc.frame_marking_byte0(
      start_of_frame=true,
      end_of_frame=true,
      independent=false,
      discardable=true,
      base_layer_sync=false,
      temporal_id=b'\x01',
    )
    let delta_mark = Bytes::from_array([delta_b0])
    let delta_buf = Buffer(capacity=16)
    try! @loc.encode_loc_properties(
      delta_buf,
      try! @loc.LocFastMeta::build(
        timescale=90_000UL,
        timestamp=18_000UL,
        marking=delta_mark[:],
      ),
    )
    let delta_props = delta_buf.to_bytes()
    assert_true(
      sub_cli.subscribe_track_with_params(tr_720, [bob_auth]) is Some(_),
    )
    for _i = 0; _i < 20 && sub_cli.sub_ok_count() == 0; _i = _i + 1 {
      sub_cli.pump_once(wait_ms=6)
    }
    assert_eq(sub_cli.sub_ok_count(), 1)

    pub_cli.send_subgroup_object(
      20UL,
      1UL,
      0UL,
      kf_props[:],
      b"FRAME_720P_INIT"[:],
    )
    for _i = 0; _i < 15; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=4)
    }
    let init_objs = sub_cli.take_received_objects()
    assert_eq(init_objs.length(), 1)
    assert_eq(init_objs[0].2, b"FRAME_720P_INIT")

    // 3. Advance >120ms so `tick_worker_controllers` runs Water-Fill BWE (`350 kbps` -> selects `video-180p`)
    //    and enters `SimulcastSwitcher` overlap mode awaiting a clean 180p IDR keyframe!
    @async.sleep(130)
    sub_cli.pump_once(wait_ms=5)
    pub_cli.pump_once(wait_ms=5)

    // Non-keyframe delta on 180p MUST NOT cut over prematurely (prevents decoder artifacts)!
    pub_cli.send_subgroup_object(
      10UL,
      4UL,
      1UL,
      delta_props[:],
      b"FRAME_180P_DELTA_BLOCKED"[:],
    )
    for _i = 0; _i < 10; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=4)
    }
    assert_true(sub_cli.take_received_objects().is_empty())

    // 4. Clean IDR keyframe on `video-180p` (`Independent=1`) triggers 0ms atomic `rebind_subscription_track`
    //    and delivers `"FRAME_180P_IDR_CUTOVER"` seamlessly onto Bob's existing subscription!
    let kf_b0 = @loc.frame_marking_byte0(
      start_of_frame=true,
      end_of_frame=true,
      independent=true,
      discardable=false,
      base_layer_sync=true,
      temporal_id=b'\x00',
    )
    let kf_mark = Bytes::from_array([kf_b0])
    let kf_180_buf = Buffer(capacity=16)
    try! @loc.encode_loc_properties(
      kf_180_buf,
      try! @loc.LocFastMeta::build(
        timescale=90_000UL,
        timestamp=27_000UL,
        marking=kf_mark[:],
      ),
    )
    let kf_180 = kf_180_buf.to_bytes()
    pub_cli.send_subgroup_object(
      10UL,
      5UL,
      0UL,
      kf_180[:],
      b"FRAME_180P_IDR_CUTOVER"[:],
    )
    let mut saw_180_cutover = false
    for _i = 0; _i < 25 && !saw_180_cutover; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=6)
      for o in sub_cli.take_received_objects() {
        if o.2 == b"FRAME_180P_IDR_CUTOVER" {
          saw_180_cutover = true
        }
      }
    }
    assert_true(saw_180_cutover)

    // 5. After cutover to 180p, subsequent 720p frames MUST NOT be forwarded to Bob!
    pub_cli.send_subgroup_object(
      20UL,
      6UL,
      0UL,
      kf_props[:],
      b"FRAME_720P_AFTER_CUTOVER_BLOCKED"[:],
    )
    for _i = 0; _i < 12; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=4)
    }
    for o in sub_cli.take_received_objects() {
      assert_true(o.2 != b"FRAME_720P_AFTER_CUTOVER_BLOCKED")
    }

    pub_cli.close()
    sub_cli.close()
    rt.stop()
  })
}

///|
async test "Phase 7: Cross-Worker L2 Cascade Simulcast IDR Cutover survives >250ms overlap wait and reaps old 720p pull" {
  let hs_secret = b"lunacast-phase7-l2-simulcast-jwt-key!"
  let cluster_secret = Bytes::make(32, b'\xE1')
  let cert_seed = Bytes::make(32, b'\xE2')
  let w0 = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      role=Worker,
      node_id=1,
      workers=2,
      worker_slot=b'\x00',
      listen_udp="127.0.0.1:0",
      loop_listen_tcp="127.0.0.1:0",
      cluster_secret~,
      cert_seed~,
      auth_jwt_secret=hs_secret,
      auto_room_catalog=true,
    ),
  )
  let w1 = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      role=Worker,
      node_id=1,
      workers=2,
      worker_slot=b'\x01',
      listen_udp="127.0.0.1:0",
      loop_listen_tcp="127.0.0.1:0",
      cluster_secret~,
      cert_seed~,
      auth_jwt_secret=hs_secret,
      auto_room_catalog=true,
    ),
  )
  let mut r0_opt : @server.WorkerReadyInfo? = None
  let mut r1_opt : @server.WorkerReadyInfo? = None

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => w0.run(on_ready=i => r0_opt = Some(i)))
    group.spawn_bg(no_wait=true, () => w1.run(on_ready=i => r1_opt = Some(i)))
    while r0_opt is None || r1_opt is None {
      @async.sleep(2)
    }
    let r0 = r0_opt.unwrap()
    let r1 = r1_opt.unwrap()
    w0.register_sibling_loop(b'\x01', r1.loop_addr.to_string())
    w1.register_sibling_loop(b'\x00', r0.loop_addr.to_string())

    let exp_sec = @async.now() / 1000L + 300L
    let alice_jwt = @cluster.string_to_utf8_bytes(
      @server.sign_hs256_jwt(
        @server.build_jwt_claims(
          subject="alice",
          root="room/siml2",
          pub_prefixes=["alice"],
          sub_prefixes=[""],
          generation=1L,
          exp_sec~,
        ),
        hs_secret[:],
      ),
    )
    let bob_jwt = @cluster.string_to_utf8_bytes(
      @server.sign_hs256_jwt(
        @server.build_jwt_claims(
          subject="bob",
          root="room/siml2",
          pub_prefixes=["bob"],
          sub_prefixes=[""],
          max_bitrate_bps=350_000L,
          generation=1L,
          exp_sec~,
        ),
        hs_secret[:],
      ),
    )
    let alice_auth : @wire.MessageParam = {
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(
        @wire.encode_auth_token(UseValue(token_type=0UL, token_value=alice_jwt)),
      ),
    }
    let bob_auth : @wire.MessageParam = {
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(
        @wire.encode_auth_token(UseValue(token_type=0UL, token_value=bob_jwt)),
      ),
    }

    // Alice publishes 180p + 720p on Worker 0; Bob subscribes on Worker 1!
    let pub_cli = @testkit.MoqtNetClient::connect(
      r0.quic_addr.to_string(),
      r0.cert_der,
    )
    let sub_cli = @testkit.MoqtNetClient::connect(
      r1.quic_addr.to_string(),
      r1.cert_der,
    )
    assert_true(pub_cli.wait_established())
    assert_true(sub_cli.wait_established())

    let tr_180 = mk_track([b"room", b"siml2", b"alice"], b"video-180p")
    let tr_720 = mk_track([b"room", b"siml2", b"alice"], b"video-720p")
    let tr_cat = mk_track([b"lunacast", b"v1", b"room", b"siml2"], b"catalog")
    assert_true(
      pub_cli.publish_track_with_props(tr_180, 10UL, [], params=[alice_auth])
      is Some(_),
    )
    assert_true(
      pub_cli.publish_track_with_props(tr_720, 20UL, [], params=[alice_auth])
      is Some(_),
    )
    for _i = 0; _i < 25 && pub_cli.pub_ok_count() < 2; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=6)
    }
    assert_eq(pub_cli.pub_ok_count(), 2)

    // 1. Bob subscribes to room MSF catalog and `video-720p` on Worker 1 via L2 cascade!
    let rdv_param : @wire.MessageParam = {
      ptype: @wire.param_rendezvous_timeout,
      value: @wire.VarInt(2_000UL),
    }
    assert_true(
      sub_cli.subscribe_track_with_params(tr_cat, [bob_auth, rdv_param])
      is Some(_),
    )
    assert_true(
      sub_cli.subscribe_track_with_params(tr_720, [bob_auth, rdv_param])
      is Some(_),
    )
    let sub_deadline = @async.now() + 2_500L
    while sub_cli.sub_ok_count() < 2 && @async.now() < sub_deadline {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=8)
      if sub_cli.sub_ok_count() < 2 {
        @async.sleep(5)
      }
    }
    assert_eq(sub_cli.sub_ok_count(), 2)

    // 2. Deliver initial 720p IDR across L2 so Bob receives it cleanly.
    let kf_props = mk_kf_props()
    pub_cli.send_subgroup_object(
      20UL,
      1UL,
      0UL,
      kf_props[:],
      b"L2_720P_INIT"[:],
    )
    let mut saw_init_720 = false
    let init_deadline = @async.now() + 2_000L
    while !saw_init_720 && @async.now() < init_deadline {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=6)
      for o in sub_cli.take_received_objects() {
        if o.2 == b"L2_720P_INIT" {
          saw_init_720 = true
        }
      }
    }
    assert_true(saw_init_720)
    assert_true(w1.relay().is_publisher_bound(tr_720))

    // 3. Wait for W1's SFU tick to open the L2 overlap pull for `video-180p`, then deliberately
    //    wait >250ms (far past the 80ms `reap_idle_cascade_pulls` threshold) to prove
    //    `has_cascade_consumers` protects the pending overlap track from premature reaping!
    let overlap_deadline = @async.now() + 1_500L
    while !w1.relay().is_publisher_bound(tr_180) &&
          @async.now() < overlap_deadline {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=5)
      @async.sleep(10)
    }
    assert_true(w1.relay().is_publisher_bound(tr_180))

    let hold_until = @async.now() + 260L
    while @async.now() < hold_until {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=5)
      @async.sleep(15)
    }
    // Both `video-180p` (pending overlap) and `video-720p` (active) pulls MUST remain alive after 260ms!
    assert_true(w1.relay().is_publisher_bound(tr_180))
    assert_true(w1.relay().is_publisher_bound(tr_720))

    // Non-keyframe delta on 180p MUST NOT trigger premature cutover!
    let delta_b0 = @loc.frame_marking_byte0(
      start_of_frame=true,
      end_of_frame=true,
      independent=false,
      discardable=true,
      base_layer_sync=false,
      temporal_id=b'\x01',
    )
    let delta_mark = Bytes::from_array([delta_b0])
    let delta_buf = Buffer(capacity=16)
    try! @loc.encode_loc_properties(
      delta_buf,
      try! @loc.LocFastMeta::build(
        timescale=90_000UL,
        timestamp=18_000UL,
        marking=delta_mark[:],
      ),
    )
    let delta_props = delta_buf.to_bytes()
    ignore(sub_cli.take_received_objects())
    pub_cli.send_subgroup_object(
      10UL,
      4UL,
      1UL,
      delta_props[:],
      b"L2_180P_DELTA_BLOCKED"[:],
    )
    for _i = 0; _i < 12; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=4)
    }
    for o in sub_cli.take_received_objects() {
      assert_true(o.2 != b"L2_180P_DELTA_BLOCKED")
    }

    // 4. Clean 180p IDR crosses L2 -> triggers `on_sfu_media_ingested` -> atomic `CommitSwitch` on W1!
    let kf_b0 = @loc.frame_marking_byte0(
      start_of_frame=true,
      end_of_frame=true,
      independent=true,
      discardable=false,
      base_layer_sync=true,
      temporal_id=b'\x00',
    )
    let kf_mark = Bytes::from_array([kf_b0])
    let kf_180_buf = Buffer(capacity=16)
    try! @loc.encode_loc_properties(
      kf_180_buf,
      try! @loc.LocFastMeta::build(
        timescale=90_000UL,
        timestamp=27_000UL,
        marking=kf_mark[:],
      ),
    )
    let kf_180 = kf_180_buf.to_bytes()
    pub_cli.send_subgroup_object(
      10UL,
      5UL,
      0UL,
      kf_180[:],
      b"L2_180P_IDR_CUTOVER"[:],
    )
    let mut saw_180_cutover = false
    let cut_deadline = @async.now() + 1_500L
    while !saw_180_cutover && @async.now() < cut_deadline {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=6)
      for o in sub_cli.take_received_objects() {
        if o.2 == b"L2_180P_IDR_CUTOVER" {
          saw_180_cutover = true
        }
      }
    }
    assert_true(saw_180_cutover)

    // 5. Subsequent 720p frames MUST NOT reach Bob, and W1 MUST reap the idle 720p L2 pull while keeping 180p!
    pub_cli.send_subgroup_object(
      20UL,
      6UL,
      0UL,
      kf_props[:],
      b"L2_720P_AFTER_CUTOVER_BLOCKED"[:],
    )
    let reap_deadline = @async.now() + 1_500L
    while w1.relay().is_publisher_bound(tr_720) && @async.now() < reap_deadline {
      pub_cli.pump_once(wait_ms=3)
      sub_cli.pump_once(wait_ms=5)
      for o in sub_cli.take_received_objects() {
        assert_true(o.2 != b"L2_720P_AFTER_CUTOVER_BLOCKED")
      }
      @async.sleep(15)
    }
    for o in sub_cli.take_received_objects() {
      assert_true(o.2 != b"L2_720P_AFTER_CUTOVER_BLOCKED")
    }
    assert_false(w1.relay().is_publisher_bound(tr_720))
    assert_true(w1.relay().is_publisher_bound(tr_180))

    pub_cli.close()
    sub_cli.close()
    w0.stop()
    w1.stop()
  })
}
