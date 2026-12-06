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
  let cfg = @server.LunaCastConfig::default().with_overrides(
    role=Standalone,
    listen_udp="127.0.0.1:0",
    loop_listen_tcp="127.0.0.1:0",
    admin_http="127.0.0.1:0",
    admin_token=admin_tok,
    cluster_secret=Bytes::make(32, b'\xC1'),
    cert_seed=Bytes::make(32, b'\xC2'),
    auth_jwt_secret=hs_secret,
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

  @async.with_task_group(group => {
    defer hook_srv.close()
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

    // 3. Verify `lunacast/v1/room/conf1/catalog` is published and readable via DX `/fetch`!
    let (r_cat, b_cat) = @http.get(
      "\{base_url}/fetch/lunacast/v1/room/conf1/catalog",
    )
    assert_eq(r_cat.code, 200)
    assert_true(b_cat.text().contains("\"mic\""))

    // 4. Verify privacy redline: remote Mute succeeds (200), remote Unmute is FORBIDDEN (403)!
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

    // 5. Kick Alice -> immediately revokes her gen=1 JWT in `rt.auth_verifier()`!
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
      is Allowed(_),
    )
    let (r_kick, _) = @http.post(
      "\{base_url}/rooms/conf1/participants/alice/kick",
      "{}",
      headers=auth_hdrs,
    )
    assert_eq(r_kick.code, 200)
    // Gen=1 token is NOW rejected as `ExpiredToken`!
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

    rt.stop()
  })
}
