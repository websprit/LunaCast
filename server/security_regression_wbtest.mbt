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

  // Short HS256 secret (<16B) fails closed even if non-empty.
  let short_jwt_ok = (Some(def.with_overrides(auth_jwt_secret=b"too-short")) catch {
      _ => None
    })
    is Some(_)
  assert_false(short_jwt_ok)

  // Valid >=16B HS256 secret passes.
  let good_jwt = def.with_overrides(
    auth_jwt_secret=b"0123456789abcdef-valid-hs256",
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
    can_publish_sources: [],
    exp_sec: Some(9999L),
  }

  // Stream 0 authorized as `alice`, then stream 4 overwrites `last_claims` with `decoy`.
  record_grant_in_list(grants, 0UL, alice_claims)
  record_grant_in_list(grants, 4UL, decoy_claims)
  let last_claims : AuthClaims? = Some(decoy_claims)

  // `/kick alice` (revoke_below_gen = 2) MUST still match stream 0 despite `last_claims == decoy`!
  assert_true(list_matches_revoked_subject(grants, last_claims, "alice", 2L))
  assert_eq(list_max_gen_for_subject(grants, last_claims, "alice"), 1L)

  // Expiry sweep at `now_sec = 1050` MUST detect expired stream 0 (`exp=1000`, default leeway=5).
  assert_true(
    list_has_expired_or_revoked_grant(grants, last_claims, auth, 1050L),
  )

  // Revoking `jti-alice-1` MUST trigger immediate match even before `exp`.
  auth.revoke_jti("jti-alice-1")
  assert_true(
    list_has_expired_or_revoked_grant(grants, last_claims, auth, 500L),
  )

  // Once stream 0 closes and is removed, only `decoy` remains healthy at t=500.
  remove_grant_from_list(grants, 0UL)
  assert_false(list_matches_revoked_subject(grants, last_claims, "alice", 2L))
  assert_false(
    list_has_expired_or_revoked_grant(grants, last_claims, auth, 500L),
  )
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

  // 2. Non-loopback `--ws-listen` without TLS certs rejected; with TLS certs passes.
  let bad_ws = try! base.with_overrides(ws_listen_tcp="0.0.0.0:8443")
  assert_true(bad_ws.validate_runtime_security() is Err(_))
  let tls_ws = try! bad_ws.with_overrides(
    tls_cert_file="/etc/lunacast/cert.pem",
    tls_key_file="/etc/lunacast/key.pem",
  )
  assert_true(tls_ws.validate_runtime_security() is Ok(_))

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
    can_publish_sources: [],
    exp_sec: Some(now_sec + 3600L),
  }
  let claims_b : AuthClaims = {
    ..claims_a,
    jti: "jti-b-1",
    root: "room/room_b",
  }
  record_grant_in_list(grants_a, 0UL, claims_a)
  record_grant_in_list(grants_b, 0UL, claims_b)
  assert_true(list_matches_revoked_subject(grants_a, Some(claims_a), rev_a, 2L))
  assert_false(
    list_matches_revoked_subject(grants_b, Some(claims_b), rev_a, 2L),
  )
  assert_true(
    list_has_expired_or_revoked_grant(grants_a, Some(claims_a), auth, now_sec),
  )
  assert_false(
    list_has_expired_or_revoked_grant(grants_b, Some(claims_b), auth, now_sec),
  )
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
  record_grant_in_list(grants_cat_a, 0UL, claims_cat_a)
  record_grant_in_list(grants_cat_b, 0UL, claims_cat_b)
  record_grant_in_list(grants_broad, 0UL, claims_broad)
  record_grant_in_list(grants_non_room, 0UL, claims_non_room)
  assert_true(
    list_matches_revoked_subject(grants_cat_a, Some(claims_cat_a), rev_a, 2L),
  )
  assert_false(
    list_matches_revoked_subject(grants_cat_b, Some(claims_cat_b), rev_a, 2L),
  )
  assert_true(
    list_matches_revoked_subject(grants_broad, Some(claims_broad), rev_a, 2L),
  )
  assert_false(
    list_matches_revoked_subject(
      grants_non_room,
      Some(claims_non_room),
      rev_a,
      2L,
    ),
  )
  assert_true(
    list_has_expired_or_revoked_grant(
      grants_cat_a,
      Some(claims_cat_a),
      auth,
      now_sec,
    ),
  )
  assert_false(
    list_has_expired_or_revoked_grant(
      grants_cat_b,
      Some(claims_cat_b),
      auth,
      now_sec,
    ),
  )
  assert_false(
    list_has_expired_or_revoked_grant(
      grants_non_room,
      Some(claims_non_room),
      auth,
      now_sec,
    ),
  )
  // Legacy global bare-subject revocation still matches both rooms and unrelated roots.
  assert_true(
    list_matches_revoked_subject(grants_b, Some(claims_b), "alice", 2L),
  )
  assert_true(
    list_matches_revoked_subject(
      grants_non_room,
      Some(claims_non_room),
      "alice",
      2L,
    ),
  )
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
