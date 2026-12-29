///|
let route_admin_token : String = "test-only-admin-token"

///|
let route_metrics_token : String = "test-only-metrics-token-0123456789"

///|
let route_jwt_key : Bytes = b"route-only-jwt-key-0123456789abcdef"

///|
priv struct AdminFixture {
  base : String
  worker : WorkerRuntime
}

///|
async fn with_admin_fixture(
  check : async (AdminFixture) -> Unit,
  debug_http~ : Bool = true,
  signed_webhooks~ : Bool = false,
  rate~ : Int32 = 0,
) -> Unit {
  let base = LunaCastConfig::default().with_overrides(
    listen_udp="127.0.0.1:0",
    admin_http="127.0.0.1:0",
    admin_token=route_admin_token,
    auth_jwt_secret=route_jwt_key,
    webhook_secret=if signed_webhooks {
      b"local-test-hook-secret-0123456789"
    } else {
      b""
    },
    admin_rate_limit_rpm=rate,
    drain_grace_ms=60000,
    allowed_origins=["https://console.example"],
    server_mode=Sfu,
    enable_debug_http=debug_http,
  )
  let worker = WorkerRuntime::new({
    ..base,
    metrics_token: route_metrics_token,
  })
  @async.with_timeout(20000, () => {
    @async.with_task_group(group => {
      let mut ready : WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => {
        worker.run(on_ready=i => ready = Some(i))
      })
      while ready is None {
        @async.sleep(1)
      }
      let addr = ready.unwrap().admin_addr.unwrap()
      check({ base: "http://\{addr}", worker, })
    })
  })
}

///|
async fn AdminFixture::request(
  self : AdminFixture,
  meth : @http.RequestMethod,
  path : String,
  status : Int32,
  token~ : String = route_admin_token,
  origin~ : String = "",
  body~ : Bytes = b"",
) -> String {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  if !token.is_empty() {
    headers[@http.CaseInsensitiveString("Authorization")] = "Bearer " + token
  }
  if !origin.is_empty() {
    headers[@http.CaseInsensitiveString("Origin")] = origin
  }
  let (response, data) = @http.request(self.base + path, meth, headers, body)
  assert_eq(response.code, status, msg=path)
  data.text()
}

///|
async test "admin rejects invalid participant track descriptions before consuming a room or quota" {
  with_admin_fixture(f => {
    let path = "/rooms/invalid/participants"
    for
      (body, status) in [
        (b"{\"uid\":\"alice\",\"tracks\":[{}]}", 400),
        (b"{\"uid\":\"alice\",\"tracks\":[1]}", 400),
        (b"{\"uid\":\"alice\",\"tracks\":{}}", 400),
        (
          b"{\"uid\":\"alice\",\"hidden\":true,\"tracks\":[{\"name\":\"events\",\"packaging\":\"eventtimeline\",\"eventType\":\"test\",\"isLive\":true}]}",
          403,
        ),
      ] {
      ignore(f.request(Post, path, status, body~))
      assert_false(f.worker.rooms.has_participant("invalid", "alice"))
      assert_true(f.worker.rooms.room_summary_json("invalid") is None)
      assert_true(f.worker.rooms.take_webhooks().is_empty())
    }
  })
}

///|
async test "admin malformed updates preserve the prior roster, including hidden status and track count" {
  with_admin_fixture(f => {
    let url = "/rooms/meeting/participants"
    let added = f.request(
      Post,
      url,
      200,
      body=b"{\"uid\":\"alice\",\"tracks\":[{\"name\":\"events\",\"packaging\":\"eventtimeline\",\"eventType\":\"test\",\"isLive\":true}]}",
    )
    guard @json.parse(added[:]) is Object(info) &&
      info["participants"] is Array([Object(participant)]) else {
      fail("expected one participant")
    }
    assert_eq(participant["uid"], "alice")
    assert_eq(participant["track_count"], 1)
    ignore(
      f.request(
        Post,
        url,
        400,
        body=b"{\"uid\":\"alice\",\"hidden\":true,\"tracks\":[{}]}",
      ),
    )
    let after = f.request(Get, "/rooms/meeting", 200)
    assert_eq(@json.parse(added[:]), @json.parse(after[:]))
  })
}

///|
async test "admin HTTP enforces read methods, origin checks and separate metrics credentials" {
  with_admin_fixture(f => {
    for
      path in [
        "/livez", "/readyz", "/healthz", "/metrics", "/certificate.sha256", "/announced/test",
        "/fetch/test/camera", "/rooms", "/rooms/studio",
      ] {
      ignore(f.request(Post, path, 405, body=b"{}"))
    }
    for
      path in [
        "/rooms", "/metrics", "/announced", "/fetch/test/camera", "/drain",
      ] {
      ignore(f.request(Get, path, 403, origin="https://other.example"))
    }
    ignore(f.request(Get, "/rooms", 401, token=""))
    ignore(f.request(Get, "/rooms", 401, token=route_metrics_token))
    ignore(f.request(Get, "/metrics", 401, token=""))
    ignore(f.request(Get, "/metrics", 401))
    let metrics = f.request(Get, "/metrics", 200, token=route_metrics_token)
    assert_true(metrics.contains("lunacast_"))
    assert_false(
      metrics.contains(route_metrics_token) ||
      metrics.contains(route_admin_token),
    )
    ignore(f.request(Get, "/rooms/unlisted", 404))
    ignore(f.request(Get, "/rooms/studio/participants", 405))
    ignore(f.request(Get, "/rooms//bad", 400))
    ignore(f.request(Post, "/rooms/studio/not-a-route", 404))
    ignore(f.request(Get, "/not-a-route", 404))
    ignore(f.request(Get, "/drain", 405))
    ignore(f.request(Post, "/drain", 401, token=""))
    let empty = f.request(Get, "/rooms?filter=studio", 200)
    assert_eq(@json.parse(empty[:]), { "rooms": [] })
    ignore(
      f.request(
        Post,
        "/rooms/studio/participants",
        200,
        body=b"{\"uid\":\"alice\"}",
      ),
    )
    let roster = f.request(Get, "/rooms/studio?with=tracks", 200)
    guard @json.parse(f.request(Get, "/rooms", 200)[:]) is Object(list) &&
      list.get("rooms") is Some(Array([room])) else {
      fail("expected one room")
    }
    assert_eq(room, @json.parse(roster[:]))
  })
}

///|
async test "debug endpoints reflect approved origins and accept only scoped discovery tokens" {
  with_admin_fixture(f => {
    let origin = "https://console.example"
    let headers : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("Origin"), origin),
    ])
    for path in ["/announced/test", "/fetch/test/camera"] {
      let (response, _) = @http.request(f.base + path, Options, headers, b"")
      assert_eq(response.code, 204)
      assert_eq(
        response.headers.get(
          @http.CaseInsensitiveString("access-control-allow-origin"),
        ),
        Some(origin),
      )
      assert_eq(
        response.headers.get(@http.CaseInsensitiveString("vary")),
        Some("Origin"),
      )
      ignore(f.request(Options, path, 403, origin="https://other.example"))
      ignore(f.request(Get, path, 401, token="invalid"))
      ignore(f.request(Get, path, 401, token=""))
    }
    ignore(
      f.request(
        Options,
        "/certificate.sha256",
        204,
        origin="https://other.example",
      ),
    )
    ignore(f.request(Get, "/fetch/missing-track", 400))
    guard mint_room_jwt_from_args(
        ["--sub=viewer", "--room=studio"],
        now_sec=@async.now() / 1000L,
        hs256_secret=route_jwt_key,
      )
      is Ok((token, _, _)) else {
      fail("expected room token")
    }
    ignore(f.request(Get, "/fetch/room/other/alice/audio", 401, token~))
    let miss = f.request(
      Get,
      "/fetch/room/studio/alice/audio",
      404,
      token~,
      origin~,
    )
    assert_true(miss.contains("no cached object"))
    ignore(f.request(Get, "/announced/room/other", 401, token~))
    let discovery = f.request(
      Get,
      "/announced/room/studio",
      200,
      token~,
      origin~,
    )
    assert_eq(@json.parse(discovery[:]), { "announced": [] })
  })
  with_admin_fixture(
    f => {
      for path in ["/announced", "/fetch/test/camera"] {
        ignore(f.request(Get, path, 404))
        ignore(f.request(Options, path, 403))
      }
    },
    debug_http=false,
  )
}

///|
async test "invalid drain requests cannot take the worker out of rotation and the write limiter spans routes" {
  with_admin_fixture(f => {
    for
      payload in [
        b"\xff", b"[]", b"{", b"{\"new_session_uri\":9}", b"{\"new_session_uri\":\"http://invalid\"}",
      ] {
      ignore(f.request(Post, "/drain", 400, body=payload))
    }
    ignore(f.request(Post, "/drain", 413, body=Bytes::make(4097, b'x')))
    assert_false(f.worker.is_draining())
    ignore(f.request(Get, "/readyz", 200))
    f.worker.active_ws_conns = max_ws_concurrent_conns
    let capped = f.request(Get, "/ws", 503)
    assert_true(capped.contains("connection cap reached"))
    assert_eq(f.worker.active_ws_conns, max_ws_concurrent_conns)
    f.worker.active_ws_conns = 0
    let sent = f.request(
      Post,
      "/drain",
      200,
      body=b"{\"new_session_uri\":\"https://other.example/meeting\"}",
    )
    assert_true(sent.contains("https://other.example/meeting"))
    assert_true(f.worker.is_draining())
    assert_true(f.request(Get, "/readyz", 503).contains("draining"))
    assert_true(f.request(Get, "/ws", 503).contains("draining"))
    assert_true(f.request(Get, "/healthz", 200).contains("draining"))
    assert_true(f.request(Get, "/livez", 200).contains("alive"))
  })
  with_admin_fixture(
    f => {
      ignore(
        f.request(
          Post,
          "/rooms/room/participants",
          200,
          body=b"{\"uid\":\"u\"}",
        ),
      )
      assert_true(f.request(Post, "/drain", 429).contains("rate limit"))
      assert_false(f.worker.is_draining())
    },
    rate=1,
  )
}

///|
async test "room admin checks bodies, revocation bounds, privacy and dispatch configuration" {
  with_admin_fixture(f => {
    let url = "/rooms/meeting/participants"
    for body in [b"", b"\xff", b"{}", b"[1]", b"not json"] {
      ignore(f.request(Post, url, 400, body~))
    }
    ignore(f.request(Post, url, 413, body=Bytes::make(16385, b'a')))
    ignore(f.request(Post, url + "/absent/kick", 404, body=b"{}"))
    ignore(f.request(Post, url + "/absent/mute", 404, body=b"{}"))
    ignore(f.request(Post, url, 200, body=b"{\"uid\":\"alice\",\"tracks\":[]}"))
    for
      payload in [
        b"{\"revoke_below_gen\":-1}", b"{\"revoke_below_gen\":\"bad\"}",
      ] {
      ignore(f.request(Post, url + "/alice/kick", 400, body=payload))
    }
    assert_true(f.worker.rooms.has_participant("meeting", "alice"))
    ignore(f.request(Post, url + "/alice/mute", 403, body=b"{\"muted\":false}"))
    ignore(
      f.request(
        Post,
        "/rooms/meeting/webhook",
        403,
        body=b"{\"url\":\"https://hooks.example\"}",
      ),
    )
    let dispatch = "/rooms/meeting/agents/dispatch"
    ignore(f.request(Post, dispatch, 400, body=b"{}"))
    let profile : Json = { "agent_profile": Json::string("a".repeat(129)) }
    ignore(
      f.request(
        Post,
        dispatch,
        400,
        body=@cluster.string_to_utf8_bytes(profile.stringify()),
      ),
    )
    ignore(
      f.request(
        Post,
        dispatch,
        403,
        body=b"{\"webhook_url\":\"https://hooks.example\"}",
      ),
    )
    assert_true(f.worker.rooms.room_webhook_url("meeting").is_empty())
  })
  with_admin_fixture(
    f => {
      ignore(
        f.request(
          Post,
          "/rooms/meeting/webhook",
          400,
          body=b"{\"url\":\"not-a-url\"}",
        ),
      )
      ignore(
        f.request(
          Post,
          "/rooms/meeting/agents/dispatch",
          400,
          body=b"{\"webhook_url\":\"not-a-url\"}",
        ),
      )
      assert_false(f.worker.rooms.has_room("meeting"))
    },
    signed_webhooks=true,
  )
}
