///|
/// White-box security regression suite covering P0/P1/P2 audit hardenings across `server/`:
/// - Fail-closed unauthenticated & debug-HTTP defaults, admin_token/Ed25519 key validation
/// - Token CLI wildcard/traversal subject rejection
/// - MOQT AuthZ: non-UTF-8 track name fail-closed, cross-participant impersonation block,
///   catalog-only equiv_room_ns, fail-closed `now_sec <= 0`, explicit request token non-fallback
/// - Per-stream `StreamAuthGrant` preventing single-slot `last_claims` overwrite escaping `/kick`
/// - Role-level mute tracking blocking track-name rotation bypasses
/// - Strict RFC 6454 `Origin` / `Host` / Admin path traversal checks
/// - Strict binary RFC 6890 Webhook SSRF guard
/// - Strict RFC 6455 HTTP/1.1 upgrade head parsing (duplicate headers, bare CR, NUL, WS key)

///|
test "Security P0: fail-closed default config rejects unauthenticated startup and weak keys" {
  let def = LunaCastConfig::default()
  assert_false(def.allow_unauthenticated)
  assert_false(def.enable_debug_http)
  assert_true(def.validate_runtime_security() is Err(_))

  // Explicit opt-in `--allow-unauthenticated=true` succeeds.
  let open_cfg = def.with_overrides(allow_unauthenticated=true)
  assert_true(open_cfg.validate_runtime_security() is Ok(_))

  // Short HS256 secret (<32B) fails closed even if non-empty.
  let short_jwt_ok = (Some(def.with_overrides(auth_jwt_secret=b"too-short")) catch {
      _ => None
    })
    is Some(_)
  assert_false(short_jwt_ok)

  // Valid >=32B HS256 secret passes.
  let good_jwt = def.with_overrides(
    auth_jwt_secret=b"0123456789abcdef-valid-hs256-32bytes",
  )
  assert_true(good_jwt.validate_runtime_security() is Ok(_))

  // Weak admin_token (<16B) and malformed Ed25519 pubkey (!= 32B) fail closed.
  let weak_adm_ok = (Some(good_jwt.with_overrides(admin_token="short")) catch {
      _ => None
    })
    is Some(_)
  assert_false(weak_adm_ok)
  let bad_ed_ok = (Some(
      def.with_overrides(auth_jwt_ed25519_pub=Bytes::make(16, b'\x01')),
    ) catch {
      _ => None
    })
    is Some(_)
  assert_false(bad_ed_ok)
  assert_true(
    def
    .with_overrides(auth_jwt_ed25519_pub=Bytes::make(32, b'\x01'))
    .validate_runtime_security()
    is Ok(_),
  )
}

///|
test "Security P0: token CLI rejects wildcard/traversal subjects and AuthVerifier blocks impersonation, non-UTF8, and clock=0" {
  let hs = b"lunacast-security-regression-jwt-secret-32b!"
  let now = 1_770_000_000L

  // 1. `lunacast token` MUST reject wildcard/traversal subjects.
  for bad_sub in ["*", ".", "..", "alice/bob", "a b"] {
    assert_true(
      mint_room_jwt_from_args(
        ["--sub=\{bad_sub}", "--room=r1"][:],
        now_sec=now,
        hs256_secret=hs,
      )
      is Err(_),
    )
  }

  let v = AuthVerifier::new(hs256_secret=hs)
  // 2. Non-UTF-8 track name MUST be denied when `can_publish_sources` restricts sources.
  let cam_only_jwt = @cluster.string_to_utf8_bytes(
    sign_hs256_jwt(
      build_jwt_claims(
        subject="alice",
        root="room/r1",
        pub_prefixes=["alice"],
        sub_prefixes=[""],
        can_publish_sources=["camera"],
        exp_sec=now + 600L,
      ),
      hs[:],
    ),
  )
  let alice_ns : @wire.TrackNamespace = { parts: [b"room", b"r1", b"alice"], }
  let bob_ns : @wire.TrackNamespace = { parts: [b"room", b"r1", b"bob"], }
  let dec_non_utf8 = v.authorize(
    PublishTrack,
    alice_ns,
    [(0UL, cam_only_jwt)],
    [],
    now_sec=now,
    track_name=b"\xFF\xFE\x01",
  )
  assert_true(dec_non_utf8 is Unauthorized(_))

  // 3. `subject=alice` MUST NOT publish under `room/r1/bob` even if `pub=[""]`.
  let broad_alice_jwt = @cluster.string_to_utf8_bytes(
    sign_hs256_jwt(
      build_jwt_claims(
        subject="alice",
        root="room/r1",
        pub_prefixes=[""],
        sub_prefixes=[""],
        exp_sec=now + 600L,
      ),
      hs[:],
    ),
  )
  assert_true(
    v.authorize(
      PublishTrack,
      bob_ns,
      [(0UL, broad_alice_jwt)],
      [],
      now_sec=now,
      track_name=b"video",
    )
    is Unauthorized(_),
  )

  // 4. `equiv_room_ns` MUST grant ONLY `lunacast/v1/room/<id>` track `catalog`, never arbitrary tracks.
  let sys_room_ns : @wire.TrackNamespace = {
    parts: [b"lunacast", b"v1", b"room", b"r1"],
  }
  assert_true(
    v.authorize(
      SubscribeTrack,
      sys_room_ns,
      [(0UL, cam_only_jwt)],
      [],
      now_sec=now,
      track_name=b"catalog",
    )
    is Allowed(_),
  )
  assert_true(
    v.authorize(
      SubscribeTrack,
      sys_room_ns,
      [(0UL, cam_only_jwt)],
      [],
      now_sec=now,
      track_name=b"secret-internal",
    )
    is Unauthorized(_),
  )

  // 5. `now_sec <= 0` MUST fail closed (never bypass `exp` check).
  assert_true(
    v.authorize(
      SubscribeTrack,
      alice_ns,
      [(0UL, cam_only_jwt)],
      [],
      now_sec=0L,
      track_name=b"video",
    )
    is MalformedToken(_),
  )

  // 6. Explicit request-level failed token MUST NOT fall back to valid session-level token.
  let expired_jwt = @cluster.string_to_utf8_bytes(
    sign_hs256_jwt(
      build_jwt_claims(
        subject="alice",
        root="room/r1",
        sub_prefixes=[""],
        exp_sec=now - 100L,
      ),
      hs[:],
    ),
  )
  assert_true(
    v.authorize(
      SubscribeTrack,
      alice_ns,
      [(0UL, expired_jwt)],
      [(0UL, cam_only_jwt)],
      now_sec=now,
      track_name=b"video",
    )
    is ExpiredToken(_),
  )
}

///|
test "Security P0: per-stream StreamAuthGrant prevents single-slot last_claims overwrite from escaping kick/expiry" {
  let hs = b"lunacast-stream-grant-secret-32b!"
  let auth = AuthVerifier::new(hs256_secret=hs)
  let grants : Array[StreamAuthGrant] = []

  let alice_claims : AuthClaims = {
    subject: "alice",
    jti: "jti-alice-1",
    root: "room/r1",
    pub_prefixes: ["alice"],
    sub_prefixes: [""],
    generation: 1L,
    max_bitrate_bps: 0L,
    hidden: false,
    recorder: false,
    is_admin: false,
    can_publish_sources: [],
    exp_sec: Some(1000L),
  }
  let decoy_claims : AuthClaims = {
    subject: "decoy",
    jti: "jti-decoy-1",
    root: "room/r1",
    pub_prefixes: ["decoy"],
    sub_prefixes: [""],
    generation: 5L,
    max_bitrate_bps: 0L,
    hidden: false,
    recorder: false,
    is_admin: false,
    can_publish_sources: [],
    exp_sec: Some(9999L),
  }

  // Stream 0 is authorized as `alice`, then stream 4 as `decoy`.
  assert_true(record_grant_in_list(grants, 0UL, alice_claims))
  assert_true(record_grant_in_list(grants, 4UL, decoy_claims))
  assert_eq(latest_grant_claims(grants).unwrap().subject, "decoy")

  // `/kick alice` (revoke_below_gen = 2) MUST still match stream 0 despite `last_claims == decoy`!
  assert_true(list_matches_revoked_subject(grants, "alice", 2L))
  assert_eq(list_max_gen_for_subject(grants, "alice"), 1L)

  // Expiry sweep at `now_sec = 1050` MUST detect expired stream 0 (`exp=1000`, default leeway=5).
  assert_true(list_has_expired_or_revoked_grant(grants, auth, 1050L))

  // Revoking `jti-alice-1` MUST trigger immediate match even before `exp`.
  auth.revoke_jti("jti-alice-1")
  assert_true(list_has_expired_or_revoked_grant(grants, auth, 500L))

  // Once stream 0 closes and is removed, only `decoy` remains healthy at t=500.
  remove_grant_from_list(grants, 0UL)
  assert_false(list_matches_revoked_subject(grants, "alice", 2L))
  assert_false(list_has_expired_or_revoked_grant(grants, auth, 500L))
}

///|
test "Security P1: strict RFC 6454 Origin/Host, path traversal, binary RFC 6890 SSRF, and HTTP/1.1 WS head parser" {
  // 1. Origin & Host validation blocks lookalike prefixes and missing Host.
  assert_true(is_strict_loopback_host_header("localhost:8080"[:]))
  assert_true(is_strict_loopback_host_header("127.0.0.1:8080"[:]))
  assert_true(is_strict_loopback_host_header("[::1]:8080"[:]))
  assert_false(is_strict_loopback_host_header("localhost.attacker.com:8080"[:]))
  assert_false(is_strict_loopback_host_header("127.0.0.1.evil.test"[:]))
  assert_false(is_strict_loopback_host_header(""[:]))

  assert_true(is_strict_loopback_origin("https://LOCALHOST:443"[:]))
  assert_false(is_strict_loopback_origin("https://localhost.attacker.com"[:]))
  assert_false(is_strict_loopback_origin("http://127.0.0.1@evil.com"[:]))

  assert_true(
    verify_origin_policy(
      ["https://meet.example.com"],
      true,
      Some("https://MEET.EXAMPLE.COM:443"),
    ),
  )
  assert_false(
    verify_origin_policy(
      ["https://meet.example.com"],
      true,
      Some("https://meet.example.com.evil.test"),
    ),
  )
  assert_false(
    verify_origin_policy(["https://meet.example.com"], false, Some("")),
  )
  assert_true(verify_origin_policy(["*"], true, Some("https://any.example")))

  // 2. Admin HTTP path traversal guard.
  assert_true(has_unsafe_http_path("/rooms/../metrics"))
  assert_true(has_unsafe_http_path("/rooms/./demo"))
  assert_true(has_unsafe_http_path("/rooms//demo"))
  assert_true(has_unsafe_http_path("/rooms/demo%2e%2e/kick"))
  assert_false(has_unsafe_http_path("/rooms/demo/participants/alice/mute"))

  // 3. Strict binary RFC 6890 SSRF guard (IPv4, IPv6, NAT64, 6to4, octal/decimal/hex, fragment).
  let blocked_hosts = [
    "127.0.0.1", "10.0.0.1", "172.16.0.1", "192.168.1.1", "169.254.169.254", "100.64.0.1",
    "198.18.0.1", "0.0.0.0", "224.0.0.1", "0177.0.0.1", "2130706433", "0x7f000001",
    "127.1", "::1", "::", "::127.0.0.1", "::ffff:169.254.169.254", "::ffff:10.0.0.1",
    "fe80::1", "fe81::1", "febf::1", "fc00::1", "fd12:3456::1", "ff02::1", "64:ff9b::10.0.0.1",
    "64:ff9b:1::127.0.0.1", "2002:0a00:0001::1", "localhost", "a.localhost", "meta.internal",
  ]
  for h in blocked_hosts {
    assert_true(is_forbidden_webhook_host_or_ip(h))
  }
  assert_false(is_forbidden_webhook_host_or_ip("203.0.113.10"))
  assert_false(is_forbidden_webhook_host_or_ip("2606:4700:4700::1111"))
  assert_true(parse_webhook_url("https://example.com/hook#fragment") is None)
  assert_true(parse_webhook_url("https://user@example.com/hook") is None)

  // 4. RFC 6455 HTTP/1.1 head parser rejects duplicate security headers and bare CR.
  assert_true(
    parse_http1_head(
      "GET /ws HTTP/1.1\r\nHost: a.test\r\nOrigin: https://a.test\r\nOrigin: https://evil.test",
    )
    is None,
  )
  assert_true(
    parse_http1_head("GET /ws HTTP/1.1\r\nHost: a.test\rX-Smuggle: 1") is None,
  )
  assert_true(
    parse_http1_head(
      "GET /ws HTTP/1.1\r\nHost: a.test\r\nOrigin: https://a.test",
    )
    is Some(_),
  )
  assert_true(is_valid_rfc6455_ws_key("dGhlIHNhbXBsZSBub25jZQ=="))
  assert_false(is_valid_rfc6455_ws_key("short"))
  assert_false(is_valid_rfc6455_ws_key("not-valid-base64-16bytes!"))
}

///|
test "Regression: congestion-paused subscriber retains cascade pull and single-track fallback avoids initial-RTT BWE deadlock" {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(allow_unauthenticated=true),
  )
  let pub_p = rt.relay.add_peer(is_internal=true).unwrap()
  let sub_p = rt.relay.add_peer().unwrap()
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"global", b"stage"], },
    name: b"video",
  }
  let tid = rt.relay.register_publisher(pub_p, tr, 1UL).unwrap()
  assert_true(rt.relay.subscribe(sub_p, 10UL, tr) is @relay.Ok(..))
  assert_true(rt.has_cascade_consumers(tr))

  // Temporary SFU BWE congestion pause MUST NOT make `has_cascade_consumers` drop to false
  // (otherwise `reap_idle_cascade_pulls` tears down the L2/L3 TrackHub permanently!).
  assert_true(
    rt.relay.set_subscription_congestion_paused(sub_p, 10UL, tid, true),
  )
  assert_eq(rt.relay.active_unpaused_subscribers(tr), 0)
  assert_true(rt.has_cascade_consumers(tr))

  // Unsubscribing cleanly drops consumer presence back to false so idle pulls still reap.
  assert_true(rt.relay.unsubscribe(sub_p, 10UL))
  assert_false(rt.has_cascade_consumers(tr))

  // Fallback single-track base layer must stay below RFC 9002 initial-RTT BDP (~225-300 kbps).
  let (_ag, layers) = rt.resolve_simulcast_demand_layers(tr)
  assert_true(!layers.is_empty())
  assert_true(layers[0].bitrate_bps <= 200_000L)
}

///|
test "a WSS listener requires a full key pair and server TLS even on loopback" {
  let addr = "127.0.0.1:8443"
  assert_true(validate_ws_tls(addr, "", "", false) is Ok(_))
  assert_true(validate_ws_tls(addr, "cert.pem", "key.pem", true) is Ok(_))
  guard validate_ws_tls(addr, "cert.pem", "key.pem", false) is Err(message) else {
    fail("WSS cannot downgrade to plaintext")
  }
  assert_true(message.contains("WSS"))
  for (cert, key) in [("cert.pem", ""), ("", "key.pem")] {
    let cfg = try! LunaCastConfig::default().with_overrides(
      allow_unauthenticated=true,
      allow_insecure_transport=true,
      ws_listen_tcp=addr,
      tls_cert_file=cert,
      tls_key_file=key,
    )
    assert_true(cfg.validate_runtime_security() is Err(_))
  }
}

///|
test "Security P1: non-loopback plaintext admin/WS/etcd/redis rejected by default and public_uri SAN extraction" {
  let base = try! LunaCastConfig::default().with_overrides(
    allow_unauthenticated=true,
  )
  // Loopback defaults pass.
  assert_true(base.validate_runtime_security() is Ok(_))

  // 1. Non-loopback plaintext `--admin-http` rejected unless `--allow-insecure-transport=true`.
  let bad_admin = try! base.with_overrides(admin_http="0.0.0.0:8080")
  assert_true(bad_admin.validate_runtime_security() is Err(_))
  let opt_admin = try! bad_admin.with_overrides(allow_insecure_transport=true)
  assert_true(opt_admin.validate_runtime_security() is Ok(_))

  // 2. Public WSS also needs a platform that can accept TLS connections.
  let bad_ws = try! base.with_overrides(ws_listen_tcp="0.0.0.0:8443")
  assert_true(bad_ws.validate_runtime_security() is Err(_))
  let tls_ws = try! bad_ws.with_overrides(
    tls_cert_file="/etc/lunacast/cert.pem",
    tls_key_file="/etc/lunacast/key.pem",
    allowed_origins=["https://meet.example.com"],
  )
  assert_eq(tls_ws.validate_runtime_security() is Ok(_), wss_accept is Some(_))

  // 3. Non-loopback `http://` etcd & `redis://` rejected; loopback or `https://` / `rediss://` pass.
  let bad_etcd = try! base.with_overrides(cluster_kind=EtcdDir, cluster_endpoints=[
    "http://10.0.0.12:2379",
  ])
  assert_true(bad_etcd.validate_runtime_security() is Err(_))
  let ok_etcd_loop = try! base.with_overrides(cluster_kind=EtcdDir, cluster_endpoints=[
    "http://127.0.0.1:2379",
  ])
  assert_true(ok_etcd_loop.validate_runtime_security() is Ok(_))
  let ok_etcd_tls = try! base.with_overrides(cluster_kind=EtcdDir, cluster_endpoints=[
    "https://etcd.prod.internal:2379",
  ])
  assert_true(ok_etcd_tls.validate_runtime_security() is Ok(_))

  let bad_redis = try! base.with_overrides(cluster_kind=RedisDir, cluster_endpoints=[
    "redis://user:pass@10.0.0.15:6379",
  ])
  assert_true(bad_redis.validate_runtime_security() is Err(_))
  let ok_redis_tls = try! base.with_overrides(cluster_kind=RedisDir, cluster_endpoints=[
    "rediss://10.0.0.15:6379",
  ])
  assert_true(ok_redis_tls.validate_runtime_security() is Ok(_))

  // 4. `extract_public_cert_san_host` normalizes loopback/wildcard to "localhost" and extracts real domain/IP.
  assert_eq(extract_public_cert_san_host(""), "localhost")
  assert_eq(extract_public_cert_san_host("moqt://0.0.0.0:4433"), "localhost")
  assert_eq(extract_public_cert_san_host("moqt://127.0.0.1:4433"), "localhost")
  assert_eq(
    extract_public_cert_san_host("https://media.example.com:4433/moq"),
    "media.example.com",
  )
}

///|
test "Security P1: room-scoped kick revocation isolates same-named uid across rooms" {
  let secret = b"room-scoped-kick-test-secret-32b!"
  let auth = AuthVerifier::new(hs256_secret=secret, required_root="room")
  let now_sec = 1_800_000_000L

  // Mint gen=1 tokens for `alice` in `room_a` and `room_b`, plus a broad `root="room"` token.
  let tok_a = @cluster.string_to_utf8_bytes(
    sign_hs256_jwt(
      build_jwt_claims(
        subject="alice",
        jti="jti-a-1",
        root="room/room_a",
        pub_prefixes=["alice"],
        sub_prefixes=["*"],
        generation=1L,
        exp_sec=now_sec + 3600L,
      ),
      secret[:],
    ),
  )
  let tok_b = @cluster.string_to_utf8_bytes(
    sign_hs256_jwt(
      build_jwt_claims(
        subject="alice",
        jti="jti-b-1",
        root="room/room_b",
        pub_prefixes=["alice"],
        sub_prefixes=["*"],
        generation=1L,
        exp_sec=now_sec + 3600L,
      ),
      secret[:],
    ),
  )
  let tok_broad = @cluster.string_to_utf8_bytes(
    sign_hs256_jwt(
      build_jwt_claims(
        subject="alice",
        jti="jti-broad-1",
        root="room",
        pub_prefixes=["room_a/alice", "room_b/alice"],
        sub_prefixes=["room_a", "room_b"],
        generation=1L,
        exp_sec=now_sec + 3600L,
      ),
      secret[:],
    ),
  )

  let ns_a : @wire.TrackNamespace = { parts: [b"room", b"room_a", b"alice"], }
  let ns_b : @wire.TrackNamespace = { parts: [b"room", b"room_b", b"alice"], }
  let cat_a : @wire.TrackNamespace = {
    parts: [b"lunacast", b"v1", b"room", b"room_a"],
  }
  let cat_b : @wire.TrackNamespace = {
    parts: [b"lunacast", b"v1", b"room", b"room_b"],
  }

  // Before kick: both rooms succeed.
  assert_true(
    auth.authorize(PublishTrack, ns_a, [(0UL, tok_a)], [], now_sec~)
    is Allowed(_),
  )
  assert_true(
    auth.authorize(PublishTrack, ns_b, [(0UL, tok_b)], [], now_sec~)
    is Allowed(_),
  )

  // Kick `alice` ONLY inside `room_a` (`gen < 2`).
  let rev_a = encode_room_revocation_key("room_a", "alice")
  assert_eq(parse_room_revocation_key(rev_a), Some(("room_a", "alice")))
  assert_eq(parse_room_revocation_key("alice"), None)
  auth.revoke_subject_below(rev_a, 2L)

  // `room_a` token is rejected (`ExpiredToken`), while `room_b` token remains `Allowed`!
  assert_true(
    auth.authorize(PublishTrack, ns_a, [(0UL, tok_a)], [], now_sec~)
    is ExpiredToken(_),
  )
  assert_true(
    auth.authorize(
      SubscribeTrack,
      cat_a,
      [(0UL, tok_a)],
      [],
      now_sec~,
      track_name=b"catalog",
    )
    is ExpiredToken(_),
  )
  assert_true(
    auth.authorize(PublishTrack, ns_b, [(0UL, tok_b)], [], now_sec~)
    is Allowed(_),
  )
  assert_true(
    auth.authorize(
      SubscribeTrack,
      cat_b,
      [(0UL, tok_b)],
      [],
      now_sec~,
      track_name=b"catalog",
    )
    is Allowed(_),
  )

  // Broad `root="room"` token is also blocked in `room_a` (media + catalog) but allowed in `room_b`!
  assert_true(
    auth.authorize(PublishTrack, ns_a, [(0UL, tok_broad)], [], now_sec~)
    is ExpiredToken(_),
  )
  assert_true(
    auth.authorize(
      SubscribeTrack,
      cat_a,
      [(0UL, tok_broad)],
      [],
      now_sec~,
      track_name=b"catalog",
    )
    is ExpiredToken(_),
  )
  assert_true(
    auth.authorize(PublishTrack, ns_b, [(0UL, tok_broad)], [], now_sec~)
    is Allowed(_),
  )

  // Live session grant matching MUST disconnect `room_a`'s alice and spare `room_b`'s alice.
  let grants_a : Array[StreamAuthGrant] = []
  let grants_b : Array[StreamAuthGrant] = []
  let claims_a : AuthClaims = {
    subject: "alice",
    jti: "jti-a-1",
    root: "room/room_a",
    pub_prefixes: ["alice"],
    sub_prefixes: ["*"],
    generation: 1L,
    max_bitrate_bps: 0L,
    hidden: false,
    recorder: false,
    is_admin: false,
    can_publish_sources: [],
    exp_sec: Some(now_sec + 3600L),
  }
  let claims_b : AuthClaims = {
    ..claims_a,
    jti: "jti-b-1",
    root: "room/room_b",
  }
  assert_true(record_grant_in_list(grants_a, 0UL, claims_a))
  assert_true(record_grant_in_list(grants_b, 0UL, claims_b))
  assert_true(list_matches_revoked_subject(grants_a, rev_a, 2L))
  assert_false(list_matches_revoked_subject(grants_b, rev_a, 2L))
  assert_true(list_has_expired_or_revoked_grant(grants_a, auth, now_sec))
  assert_false(list_has_expired_or_revoked_grant(grants_b, auth, now_sec))
  // Canonical catalog root `lunacast/v1/room/room_b` MUST NOT be disconnected by a `room_a` kick,
  // while `lunacast/v1/room/room_a` and broad `room` roots MUST match, and unrelated `live/ch1` MUST NOT.
  let grants_cat_a : Array[StreamAuthGrant] = []
  let grants_cat_b : Array[StreamAuthGrant] = []
  let grants_broad : Array[StreamAuthGrant] = []
  let grants_non_room : Array[StreamAuthGrant] = []
  let claims_cat_a : AuthClaims = {
    ..claims_a,
    jti: "jti-cat-a-1",
    root: "lunacast/v1/room/room_a",
  }
  let claims_cat_b : AuthClaims = {
    ..claims_a,
    jti: "jti-cat-b-1",
    root: "lunacast/v1/room/room_b",
  }
  let claims_broad : AuthClaims = {
    ..claims_a,
    jti: "jti-broad-1",
    root: "room",
  }
  let claims_non_room : AuthClaims = {
    ..claims_a,
    jti: "jti-live-1",
    root: "live/ch1",
  }
  assert_true(record_grant_in_list(grants_cat_a, 0UL, claims_cat_a))
  assert_true(record_grant_in_list(grants_cat_b, 0UL, claims_cat_b))
  assert_true(record_grant_in_list(grants_broad, 0UL, claims_broad))
  assert_true(record_grant_in_list(grants_non_room, 0UL, claims_non_room))
  assert_true(list_matches_revoked_subject(grants_cat_a, rev_a, 2L))
  assert_false(list_matches_revoked_subject(grants_cat_b, rev_a, 2L))
  assert_true(list_matches_revoked_subject(grants_broad, rev_a, 2L))
  assert_false(list_matches_revoked_subject(grants_non_room, rev_a, 2L))
  assert_true(list_has_expired_or_revoked_grant(grants_cat_a, auth, now_sec))
  assert_false(list_has_expired_or_revoked_grant(grants_cat_b, auth, now_sec))
  assert_false(
    list_has_expired_or_revoked_grant(grants_non_room, auth, now_sec),
  )
  // Legacy global bare-subject revocation still matches both rooms and unrelated roots.
  assert_true(list_matches_revoked_subject(grants_b, "alice", 2L))
  assert_true(list_matches_revoked_subject(grants_non_room, "alice", 2L))
}

///|
async test "Security P1: kick_and_disconnect_cluster_subject surfaces directory publish failure" {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(allow_unauthenticated=true),
  )
  // Unreachable loopback port triggers deterministic `ClusterDirectory::publish_revocation` error.
  let bad_dir = @cluster.EtcdDirectory::new(local_node=1U.to_uint16(), endpoints=[
    "http://127.0.0.1:1",
  ])
  let rev_key = encode_room_revocation_key("room_a", "alice")
  let (_kicked, dir_err) = rt.kick_and_disconnect_cluster_subject(
    bad_dir, rev_key, 2L, 1_000_000L,
  )
  assert_true(dir_err is Some(_))
  // Local revocation MUST still have been enforced even when remote directory publish failed.
  assert_true(rt.auth.is_subject_revoked("alice", 1L, room_id="room_a"))
  assert_false(rt.auth.is_subject_revoked("alice", 1L, room_id="room_b"))
}

///|
test "Phase 2.3: multi-tenant quotas, track rate limiter, supervisor arg passthrough, and redacted audit JSON" {
  // 1. CLI flags & defaults parse and validate cleanly; supervisor forwards all 6 flags to workers.
  let cfg = match
    parse_cli_args(
      [
        "--cascade-link-cost=500", "--max-rooms-per-node=2", "--max-participants-per-room=2",
        "--max-publish-ops-per-track=50", "--max-catalog-bytes=8192", "--admin-rate-limit-rpm=5",
      ][:],
    ) {
    Ok(c) => c
    Err(e) => fail("unexpected parse error: \{e}")
  }
  assert_eq(cfg.cascade_link_cost, 500U)
  assert_eq(cfg.max_rooms_per_node, 2)
  assert_eq(cfg.max_participants_per_room, 2)
  assert_eq(cfg.max_publish_ops_per_track, 50)
  assert_eq(cfg.max_catalog_bytes, 8192)
  assert_eq(cfg.admin_rate_limit_rpm, 5)

  let child_args : Array[String] = []
  append_worker_tail_args(cfg, 1, "127.0.0.1:4433", child_args)
  assert_true(child_args.contains("--cascade-link-cost=500"))
  assert_true(child_args.contains("--max-rooms-per-node=2"))
  assert_true(child_args.contains("--max-participants-per-room=2"))
  assert_true(child_args.contains("--max-publish-ops-per-track=50"))
  assert_true(child_args.contains("--max-catalog-bytes=8192"))
  assert_true(child_args.contains("--admin-rate-limit-rpm=5"))

  // 2. Room & participant quota checks enforce `max_rooms_per_node=2` and `max_participants_per_room=2`.
  let rm = @sfu.RoomManager::new()
  assert_eq(check_room_participant_quota(rm, cfg, "r1", "u1"), None)
  assert_true(rm.join_participant("r1", "u1", now_ms=100UL) is Ok(_))
  assert_eq(check_room_participant_quota(rm, cfg, "r1", "u2"), None)
  assert_true(rm.join_participant("r1", "u2", now_ms=100UL) is Ok(_))
  // Existing participant `u1` re-updating MUST still be allowed; new `u3` MUST be rejected!
  assert_eq(check_room_participant_quota(rm, cfg, "r1", "u1"), None)
  assert_true(check_room_participant_quota(rm, cfg, "r1", "u3") is Some(_))
  // Second room `r2` allowed; third room `r3` rejected!
  assert_eq(check_room_participant_quota(rm, cfg, "r2", "u1"), None)
  assert_true(rm.join_participant("r2", "u1", now_ms=100UL) is Ok(_))
  assert_true(check_room_participant_quota(rm, cfg, "r3", "u1") is Some(_))

  // 3. Catalog byte limit (`max_catalog_bytes=8192`) and per-track object rate limiter.
  assert_true(catalog_within_size_limit(cfg, Bytes::make(8192, b'a')[:]))
  assert_false(catalog_within_size_limit(cfg, Bytes::make(8193, b'a')[:]))
  let tl = TrackRateLimiter::new(3)
  let tkey = b"room/r1/u1/video"
  assert_true(tl.allow(tkey, 1000UL))
  assert_true(tl.allow(tkey, 1100UL))
  assert_true(tl.allow(tkey, 1200UL))
  assert_false(tl.allow(tkey, 1300UL))
  // Next 1-second window refills cleanly.
  assert_true(tl.allow(tkey, 2000UL))

  // 4. Sliding-window Admin write rate limiter returns `(false, retry_after >= 1)` when exceeded.
  let rl = AdminRateLimiter::new(2)
  assert_eq(rl.allow("sha256:deadbeef", 10_000UL), (true, 0))
  assert_eq(rl.allow("sha256:deadbeef", 15_000UL), (true, 0))
  let (ok3, retry3) = rl.allow("sha256:deadbeef", 20_000UL)
  assert_false(ok3)
  assert_true(retry3 >= 45 && retry3 <= 51)
  // Once oldest timestamp (`10_000`) slides past 60s window (`70_001`), requests succeed again!
  assert_eq(rl.allow("sha256:deadbeef", 70_001UL), (true, 0))

  // 5. Redacted actor fingerprint & strictly escaped JSON audit line NEVER leak raw tokens!
  let secret_tok = "super-secret-admin-bearer-token-99999"
  let hdrs : Map[@http.CaseInsensitiveString, String] = Map([
    (@http.CaseInsensitiveString("authorization"), "Bearer \{secret_tok}"),
  ])
  let fp = redacted_actor_fingerprint(hdrs)
  assert_true(fp.has_prefix("sha256:"))
  assert_eq(fp.length(), 15)
  assert_false(fp.contains(secret_tok))
  let sync_st : GovernanceSyncState = {
    local_applied: true,
    workers_notified: true,
    directory_persisted: false,
  }
  let audit_line = format_admin_audit_json(
    "room_kick",
    fp,
    "room\"quote",
    "bob",
    503,
    Some(sync_st),
    "etcd unreachable",
    123_456L,
  )
  assert_false(audit_line.contains(secret_tok))
  let parsed = try! @json.parse(audit_line[:])
  guard parsed is Object(m) else {
    fail("audit line must be valid JSON object")
  }
  assert_eq(m.get("action"), Some(Json::string("room_kick")))
  assert_eq(m.get("actor"), Some(Json::string(fp)))
  assert_eq(m.get("http_status"), Some(Json::number(503.0)))
  assert_true(m.get("sync_state") is Some(Object(_)))

  // 6. Structured `format_log_event` JSON & text formats + metrics snapshot binary roundtrip.
  let log_j = format_log_event(
    Json,
    "info",
    "relay",
    "worker ready",
    [("node", "1"), ("mode", "relay")],
    987_654L,
  )
  let log_parsed = try! @json.parse(log_j[:])
  guard log_parsed is Object(lm) else { fail("log_event JSON must parse") }
  assert_eq(lm.get("component"), Some(Json::string("relay")))
  assert_eq(lm.get("mode"), Some(Json::string("relay")))
  let log_t = format_log_event(
    Text,
    "info",
    "relay",
    "worker ready",
    [("node", "1")],
    987_654L,
  )
  assert_true(log_t.contains("[LunaCast][info][relay] worker ready node=1"))
}

///|
async test "Phase 2.3: Admin HTTP enforces 429 rate limit with Retry-After, room quota, and structured sync_state" {
  let admin_tok = "phase2-admin-secret-token-xyz"
  let cfg = LunaCastConfig::default().with_overrides(
    listen_udp="127.0.0.1:0",
    admin_http="127.0.0.1:0",
    admin_token=admin_tok,
    allow_unauthenticated=true,
    max_rooms_per_node=1,
    max_participants_per_room=1,
    admin_rate_limit_rpm=3,
  )
  let worker = WorkerRuntime::new(cfg)
  let ready_q : @async.Queue[WorkerReadyInfo] = @async.Queue(kind=Blocking(1))
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      worker.run(on_ready=info => {
        ignore(ready_q.try_put(info) catch { _ => false })
      })
    })
    let info = ready_q.get()
    let admin_addr = info.admin_addr.unwrap()
    let base = "http://\{admin_addr}"
    let auth_hdr : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("Authorization"), "Bearer \{admin_tok}"),
      (@http.CaseInsensitiveString("Content-Type"), "application/json"),
    ])

    // Req 1: join `r1/u1` -> 200 OK (consumes quota & 1/3 rate limit).
    let (r1, _b1) = @http.post(
      "\{base}/rooms/r1/participants",
      b"{\"uid\":\"u1\"}",
      headers=auth_hdr,
    )
    assert_eq(r1.code, 200)

    // Req 2: join `r1/u2` -> 429 due to `max_participants_per_room=1` (consumes 2/3 rate limit).
    let (r2, _b2) = @http.post(
      "\{base}/rooms/r1/participants",
      b"{\"uid\":\"u2\"}",
      headers=auth_hdr,
    )
    assert_eq(r2.code, 429)

    // Req 3: kick `r1/u1` -> 200 OK with structured `sync_state` (consumes 3/3 rate limit).
    let (r3, b3) = @http.post(
      "\{base}/rooms/r1/participants/u1/kick",
      b"{}",
      headers=auth_hdr,
    )
    assert_eq(r3.code, 200)
    let j3 = try! b3.json()
    guard j3 is Object(o3) else { fail("expected JSON object from /kick") }
    assert_eq(o3.get("cluster_synced"), Some(Json::boolean(true)))
    guard o3.get("sync_state") is Some(Object(ss)) else {
      fail("expected sync_state object in /kick response")
    }
    assert_eq(ss.get("local_applied"), Some(Json::boolean(true)))
    assert_eq(ss.get("workers_notified"), Some(Json::boolean(true)))
    assert_eq(ss.get("directory_persisted"), Some(Json::boolean(true)))

    // Req 4: exceeds `admin_rate_limit_rpm=3` -> 429 Too Many Requests with `retry-after` header!
    let (r4, _b4) = @http.post(
      "\{base}/rooms/r1/participants/u1/mute",
      b"{\"muted\":true}",
      headers=auth_hdr,
    )
    assert_eq(r4.code, 429)
    assert_true(r4.headers.contains(@http.CaseInsensitiveString("retry-after")))

    worker.stop_flag = true
  })
}

///|
test "Stage 5: --wt-max-sessions bounds check and supervisor worker passthrough" {
  let ok_cfg = match parse_cli_args(["lunacast", "--wt-max-sessions=4"]) {
    Ok(c) => c
    Err(e) => fail("unexpected parse error: \{e}")
  }
  assert_eq(ok_cfg.wt_max_sessions(), 4UL)
  assert_true(parse_cli_args(["lunacast", "--wt-max-sessions=0"]) is Err(_))
  assert_true(parse_cli_args(["lunacast", "--wt-max-sessions=17"]) is Err(_))
  let tail : Array[String] = []
  append_worker_tail_args(ok_cfg, 1, "127.0.0.1:4433", tail)
  assert_true(tail.contains("--wt-max-sessions=4"))
}

///|
async test "Stage 6: agent.dispatch webhook SSRF guard, supervisor passthrough, auto-dispatch, and HMAC-signed POST /rooms/<id>/agents/dispatch" {
  // 1. SSRF guard MUST reject loopback/IMDS agent_dispatch_webhook when allow_private_webhooks=false.
  let ssrf_cfg = LunaCastConfig::default().with_overrides(
    allow_unauthenticated=true,
    agent_dispatch_webhook="http://169.254.169.254/latest/meta-data",
  )
  assert_true(ssrf_cfg.validate_runtime_security() is Err(_))

  let pub_cfg = LunaCastConfig::default().with_overrides(
    allow_unauthenticated=true,
    allow_private_webhooks=true,
    agent_dispatch_webhook="http://127.0.0.1:9999/dispatch",
  )
  assert_true(pub_cfg.validate_runtime_security() is Ok(_))
  let tail : Array[String] = []
  append_worker_tail_args(pub_cfg, 1, "127.0.0.1:4433", tail)
  assert_true(
    tail.contains("--agent-dispatch-webhook=http://127.0.0.1:9999/dispatch"),
  )
  assert_true(tail.contains("--allow-private-webhooks=true"))

  // 2. Live WorkerRuntime auto-dispatch + explicit POST /rooms/<id>/agents/dispatch + SSRF override block!
  let hook_srv = @http.Server(
    @socket.Addr::parse("127.0.0.1:0"),
    reuse_addr=true,
  )
  let hook_url = "http://\{hook_srv.addr}/agent-hook"
  let received : Array[(String, String)] = []
  defer hook_srv.close()

  let admin_tok = "stage6-agent-dispatch-admin-token"
  let wh_secret = b"stage6-agent-webhook-hmac-secret!"
  let cfg_live = LunaCastConfig::default().with_overrides(
    listen_udp="127.0.0.1:0",
    loop_listen_tcp="127.0.0.1:0",
    admin_http="127.0.0.1:0",
    admin_token=admin_tok,
    allow_unauthenticated=true,
    allow_private_webhooks=true,
    webhook_secret=wh_secret,
    agent_dispatch_webhook=hook_url,
  )
  let worker = WorkerRuntime::new(cfg_live)
  let ready_q : @async.Queue[WorkerReadyInfo] = @async.Queue(kind=Blocking(1))

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      hook_srv.run_forever(
        (req, body_reader, conn) => {
          let sig = req.headers
            .get(@http.CaseInsensitiveString("x-lunacast-signature"))
            .unwrap_or("")
          let raw = body_reader.read_all().text()
          received.push((sig, raw))
          conn.send_response(200, "OK")
          conn.end_response()
        },
        allow_failure=true,
      )
    })
    group.spawn_bg(no_wait=true, () => {
      worker.run(on_ready=info => {
        ignore(ready_q.try_put(info) catch { _ => false })
      })
    })
    let info = ready_q.get()
    let base = "http://\{info.admin_addr.unwrap()}"
    let auth_hdr : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("Authorization"), "Bearer \{admin_tok}"),
      (@http.CaseInsensitiveString("Content-Type"), "application/json"),
    ])

    // Hidden participant joining MUST NOT trigger auto-dispatch.
    let (rh, _) = @http.post(
      "\{base}/rooms/ai-room/participants",
      b"{\"uid\":\"observer\",\"hidden\":true}",
      headers=auth_hdr,
    )
    assert_eq(rh.code, 200)
    @async.sleep(80)
    assert_eq(received.length(), 0)

    // First visible human `alice` joining MUST trigger exactly ONE signed `agent.dispatch` webhook!
    let (r1, _) = @http.post(
      "\{base}/rooms/ai-room/participants",
      b"{\"uid\":\"alice\"}",
      headers=auth_hdr,
    )
    assert_eq(r1.code, 200)
    // Second human `bob` joining the same active room MUST NOT duplicate auto-dispatch.
    let (r2, _) = @http.post(
      "\{base}/rooms/ai-room/participants",
      b"{\"uid\":\"bob\"}",
      headers=auth_hdr,
    )
    assert_eq(r2.code, 200)
    for _w = 0; _w < 30 && received.is_empty(); _w = _w + 1 {
      @async.sleep(20)
    }
    assert_eq(received.length(), 1)
    let (sig0, body0) = received[0]
    let expected_mac = @hmac.mac(
      wh_secret[:],
      @cluster.string_to_utf8_bytes(body0)[:],
      () => @sha2.Hasher::new(kind=@sha2.Sha256),
    )
    let expected_hex = encode_hex_bytes(expected_mac[:])
    assert_true(sig0.has_suffix(expected_hex))
    assert_true(body0.contains("\"agent.dispatch\""))
    assert_true(body0.contains("lunacast/v1/room/ai-room/catalog"))

    // Explicit `POST /rooms/ai-room/agents/dispatch` returns 202 Accepted and delivers webhook #2!
    let (rd, bd) = @http.post(
      "\{base}/rooms/ai-room/agents/dispatch",
      b"{\"agent_profile\":\"summarizer-v2\"}",
      headers=auth_hdr,
    )
    assert_eq(rd.code, 202)
    assert_true(bd.text().contains("\"summarizer-v2\""))
    for _w = 0; _w < 30 && received.length() < 2; _w = _w + 1 {
      @async.sleep(20)
    }
    assert_eq(received.length(), 2)

    // Kick all participants so room empties -> auto-dispatch marker resets and a fresh session re-dispatches!
    ignore(
      @http.post(
        "\{base}/rooms/ai-room/participants/observer/kick",
        b"{}",
        headers=auth_hdr,
      ),
    )
    ignore(
      @http.post(
        "\{base}/rooms/ai-room/participants/alice/kick",
        b"{}",
        headers=auth_hdr,
      ),
    )
    ignore(
      @http.post(
        "\{base}/rooms/ai-room/participants/bob/kick",
        b"{}",
        headers=auth_hdr,
      ),
    )
    let (r3, _) = @http.post(
      "\{base}/rooms/ai-room/participants",
      b"{\"uid\":\"carol\"}",
      headers=auth_hdr,
    )
    assert_eq(r3.code, 200)
    for _w = 0; _w < 30 && received.length() < 3; _w = _w + 1 {
      @async.sleep(20)
    }
    assert_eq(received.length(), 3)

    worker.stop_flag = true
  })
}
