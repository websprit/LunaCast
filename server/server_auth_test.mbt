///|
/// Stage B1 Authorization & JWT Prefix Grant Verification Tests (`server`):
/// 1. Segment-wise prefix matching blocks `"room/a"` -> `"room/admin"` confusion attacks
/// 2. HS256 & EdDSA (Ed25519) signing/verification, Scoped Key confinement, expiry, and
///    revocation generation (`revoke_subject_below` / `revoke_jti`)
/// 3. Live QUIC MOQT `draft-23` E2E: `REGISTER` -> `USE_ALIAS` compression + `UNAUTHORIZED`
///    + live `EXPIRED_AUTH_TOKEN` after runtime subject generation revocation

///|
test "Stage B1: AuthVerifier enforces segment-wise HS256/EdDSA prefix grants, Scoped Root, and revocation" {
  let hs_secret = b"lunacast-stage-b1-hs256-test-secret-key"
  let verifier = @server.AuthVerifier::new(
    hs256_secret=hs_secret,
    required_root="org1",
  )
  let now_sec = 1_750_000_000L

  // Valid token for `org1/room/a`, publish `alice`, subscribe `` (all under org1/room/a).
  let claims = @server.build_jwt_claims(
    subject="alice",
    jti="tok-1",
    root="org1/room/a",
    pub_prefixes=["alice"],
    sub_prefixes=[""],
    generation=1L,
    max_bitrate_bps=2_000_000L,
    exp_sec=now_sec + 300L,
  )
  let jwt_bytes = @cluster.string_to_utf8_bytes(
    @server.sign_hs256_jwt(claims, hs_secret[:]),
  )
  let req_toks = [(0UL, jwt_bytes)]

  // Exact segment match succeeds.
  assert_true(
    verifier.authorize(
      PublishTrack,
      { parts: [b"org1", b"room", b"a", b"alice", b"cam"], },
      req_toks,
      [],
      now_sec~,
    )
    is Allowed(_),
  )
  // Prefix-confusion attacks MUST fail (`"a"` != `"admin"`, `"alice"` != `"alice2"`).
  assert_true(
    verifier.authorize(
      SubscribeTrack,
      { parts: [b"org1", b"room", b"admin", b"cam"], },
      req_toks,
      [],
      now_sec~,
    )
    is Unauthorized(_),
  )
  assert_true(
    verifier.authorize(
      PublishTrack,
      { parts: [b"org1", b"room", b"a", b"alice2", b"cam"], },
      req_toks,
      [],
      now_sec~,
    )
    is Unauthorized(_),
  )
  // Scoped Key confinement: token escaping `required_root="org1"` MUST fail!
  let rogue_claims = @server.build_jwt_claims(
    subject="mallory",
    root="org2/room/a",
    pub_prefixes=[""],
    exp_sec=now_sec + 300L,
  )
  let rogue_bytes = @cluster.string_to_utf8_bytes(
    @server.sign_hs256_jwt(rogue_claims, hs_secret[:]),
  )
  assert_true(
    verifier.authorize(
      PublishTrack,
      { parts: [b"org2", b"room", b"a"], },
      [(0UL, rogue_bytes)],
      [],
      now_sec~,
    )
    is Unauthorized(_),
  )
  // Expiry maps cleanly to `ExpiredToken` -> `req_err_expired_auth_token (0x5)`.
  assert_true(
    verifier.authorize(
      SubscribeTrack,
      { parts: [b"org1", b"room", b"a", b"bob"], },
      req_toks,
      [],
      now_sec=now_sec + 400L,
    )
    is ExpiredToken(_),
  )
  // Runtime generation revocation immediately invalidates gen=1 tokens!
  verifier.revoke_subject_below("alice", 2L)
  assert_true(
    verifier.authorize(
      PublishTrack,
      { parts: [b"org1", b"room", b"a", b"alice", b"cam"], },
      req_toks,
      [],
      now_sec~,
    )
    is ExpiredToken(_),
  )

  // EdDSA (Ed25519) asymmetric signing & verification.
  let ed_seed = Bytes::make(32, b'\x42')
  let ed_pub = @server.ed25519_public_key_from_seed(ed_seed[:])
  let ed_verifier = @server.AuthVerifier::new(ed25519_pub=ed_pub)
  let ed_claims = @server.build_jwt_claims(
    subject="bob",
    jti="ed-jti-1",
    root="conf/42",
    pub_prefixes=["bob"],
    sub_prefixes=[""],
    exp_sec=now_sec + 600L,
  )
  let ed_jwt = @cluster.string_to_utf8_bytes(
    @server.sign_ed25519_jwt(ed_claims, ed_seed[:]),
  )
  assert_true(
    ed_verifier.authorize(
      PublishTrack,
      { parts: [b"conf", b"42", b"bob"], },
      [(0UL, ed_jwt)],
      [],
      now_sec~,
    )
    is Allowed(_),
  )
  ed_verifier.revoke_jti("ed-jti-1")
  assert_true(
    ed_verifier.authorize(
      PublishTrack,
      { parts: [b"conf", b"42", b"bob"], },
      [(0UL, ed_jwt)],
      [],
      now_sec~,
    )
    is ExpiredToken(_),
  )

  // Missing `exp` claim MUST be rejected (`MalformedToken`), never accepted as immortal!
  let no_exp_claims = @server.build_jwt_claims(
    subject="immortal",
    root="conf/42",
    pub_prefixes=["immortal"],
  )
  let no_exp_jwt = @cluster.string_to_utf8_bytes(
    @server.sign_ed25519_jwt(no_exp_claims, ed_seed[:]),
  )
  assert_true(
    ed_verifier.authorize(
      PublishTrack,
      { parts: [b"conf", b"42", b"immortal"], },
      [(0UL, no_exp_jwt)],
      [],
      now_sec~,
    )
    is MalformedToken(_),
  )

  // Empty `root=""` + `pub_prefixes=["/"]` MUST NOT collapse into global root wildcard!
  let slash_claims = @server.build_jwt_claims(
    subject="slash",
    root="",
    pub_prefixes=["/"],
    exp_sec=now_sec + 600L,
  )
  let slash_jwt = @cluster.string_to_utf8_bytes(
    @server.sign_ed25519_jwt(slash_claims, ed_seed[:]),
  )
  assert_true(
    ed_verifier.authorize(
      PublishTrack,
      { parts: [b"any", b"room"], },
      [(0UL, slash_jwt)],
      [],
      now_sec~,
    )
    is Unauthorized(_),
  )

  // System-reserved `lunacast/...` namespace MUST block external publish even in OpenMode or `*`!
  let open_verifier = @server.AuthVerifier::new()
  assert_true(
    open_verifier.authorize(
      PublishTrack,
      { parts: [b"lunacast", b"v1", b"room", b"conf1"], },
      [],
      [],
      now_sec~,
    )
    is Unauthorized(_),
  )

  // `hidden=true` blocks publishing; `can_publish_sources=["camera"]` blocks `"screen"`!
  let hidden_claims = @server.build_jwt_claims(
    subject="ghost",
    root="conf/42",
    pub_prefixes=["ghost"],
    hidden=true,
    exp_sec=now_sec + 600L,
  )
  let hidden_jwt = @cluster.string_to_utf8_bytes(
    @server.sign_ed25519_jwt(hidden_claims, ed_seed[:]),
  )
  assert_true(
    ed_verifier.authorize(
      PublishTrack,
      { parts: [b"conf", b"42", b"ghost"], },
      [(0UL, hidden_jwt)],
      [],
      now_sec~,
    )
    is Unauthorized(_),
  )
  let src_claims = @server.build_jwt_claims(
    subject="camonly",
    root="conf/42",
    pub_prefixes=["camonly"],
    can_publish_sources=["camera"],
    exp_sec=now_sec + 600L,
  )
  let src_jwt = @cluster.string_to_utf8_bytes(
    @server.sign_ed25519_jwt(src_claims, ed_seed[:]),
  )
  assert_true(
    ed_verifier.authorize(
      PublishTrack,
      { parts: [b"conf", b"42", b"camonly"], },
      [(0UL, src_jwt)],
      [],
      now_sec~,
      track_name=b"camera",
    )
    is Allowed(_),
  )
  assert_true(
    ed_verifier.authorize(
      PublishTrack,
      { parts: [b"conf", b"42", b"camonly"], },
      [(0UL, src_jwt)],
      [],
      now_sec~,
      track_name=b"screen",
    )
    is Unauthorized(_),
  )

  // Dynamic K8s `derive_node_id_from_identity` verification.
  assert_eq(@server.derive_node_id_from_identity("lunacast-0"), Some(1))
  assert_eq(@server.derive_node_id_from_identity("lunacast-2"), Some(3))
  assert_eq(@server.derive_node_id_from_identity("42"), Some(42))
  assert_eq(@server.derive_node_id_from_identity("0"), None)
  let fnv_nid = @server.derive_node_id_from_identity("worker-node-eu-west-1a")
  assert_true(fnv_nid is Some(n) && n >= 1)
}

///|
async test "Stage B1: Live MOQT server enforces JWT REGISTER/USE_ALIAS and runtime revocation over QUIC" {
  check_alias_revocation(Relay)
}

///|
async test "SFU removes the live session after revoking its registered JWT generation" {
  check_alias_revocation(Sfu)
}

///|
async fn check_alias_revocation(server_mode : @server.ServerMode) -> Unit {
  let hs_secret = b"lunacast-live-e2e-jwt-secret-key-32b"
  let cfg = @server.LunaCastConfig::default().with_overrides(
    server_mode~,
    role=Standalone,
    listen_udp="127.0.0.1:0",
    loop_listen_tcp="127.0.0.1:0",
    cluster_secret=Bytes::make(32, b'\x71'),
    cert_seed=Bytes::make(32, b'\x81'),
    auth_jwt_secret=hs_secret,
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
    let ep = info.quic_addr.to_string()

    let allowed_track = mk_track([b"room", b"alpha", b"alice"], b"cam")
    let forbidden_track = mk_track([b"room", b"alpha", b"bob"], b"cam")

    // 1. Publishing without token MUST fail with `req_err_unauthorized (0x1)`.
    // last_req_error persists across successful requests. Keep this denial
    // separate so step 4 must observe the actual response to its PUBLISH.
    let anon = @testkit.MoqtNetClient::connect(ep, info.cert_der)
    assert_true(anon.wait_established())
    assert_true(anon.publish_track(allowed_track, 0UL))
    for _i = 0; _i < 20 && anon.last_req_error() is None; _i = _i + 1 {
      anon.pump_once(wait_ms=6)
    }
    assert_eq(anon.last_req_error(), Some(@wire.req_err_unauthorized))
    anon.close()

    // 2. Mint valid JWT (gen=1) and REGISTER under alias=1 on first PUBLISH -> succeeds!
    let cli = @testkit.MoqtNetClient::connect(ep, info.cert_der)
    assert_true(cli.wait_established())
    let exp_sec = @async.now() / 1000L + 600L
    let claims = @server.build_jwt_claims(
      subject="alice",
      root="room/alpha",
      pub_prefixes=["alice"],
      sub_prefixes=[""],
      generation=1L,
      exp_sec~,
    )
    let jwt_bytes = @cluster.string_to_utf8_bytes(
      @server.sign_hs256_jwt(claims, hs_secret[:]),
    )
    let reg_param : @wire.MessageParam = {
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(
        @wire.encode_auth_token(
          Register(alias_id=1UL, token_type=0UL, token_value=jwt_bytes),
        ),
      ),
    }
    assert_true(
      cli.publish_track_with_props(allowed_track, 1UL, [], params=[reg_param])
      is Some(_),
    )
    for _i = 0; _i < 20 && cli.pub_ok_count() == 0; _i = _i + 1 {
      cli.pump_once(wait_ms=6)
    }
    assert_eq(cli.pub_ok_count(), 1)

    // 3. Subsequent SUBSCRIBE uses compact 2-byte `USE_ALIAS(1)` -> succeeds!
    let use_param : @wire.MessageParam = {
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(@wire.encode_auth_token(UseAlias(alias_id=1UL))),
    }
    assert_true(
      cli.subscribe_track_with_params(allowed_track, [use_param]) is Some(_),
    )
    for _i = 0; _i < 20 && cli.sub_ok_count() == 0; _i = _i + 1 {
      cli.pump_once(wait_ms=6)
    }
    assert_eq(cli.sub_ok_count(), 1)

    // 4. Attempting to PUBLISH to `room/alpha/bob` with alice's alias -> `UNAUTHORIZED (0x1)`!
    assert_true(cli.last_req_error() is None)
    assert_true(
      cli.publish_track_with_props(forbidden_track, 2UL, [], params=[use_param])
      is Some(_),
    )
    for _i = 0; _i < 20 && cli.pub_ok_count() == 1; _i = _i + 1 {
      cli.pump_once(wait_ms=5)
      if cli.last_req_error() == Some(@wire.req_err_unauthorized) {
        break
      }
    }
    assert_eq(cli.last_req_error(), Some(@wire.req_err_unauthorized))

    // 5. REGISTER persists even if the application rejects the request.
    // This client holds an alias but no active grant for the sweep to close.
    let probe = @testkit.MoqtNetClient::connect(ep, info.cert_der)
    defer probe.close()
    assert_true(probe.wait_established())
    assert_true(
      probe.publish_track_with_props(forbidden_track, 1UL, [], params=[
        reg_param,
      ])
      is Some(_),
    )
    let denied_by = @async.now() + 1500L
    while probe.last_req_error() is None && @async.now() < denied_by {
      probe.pump_once(wait_ms=5)
    }
    assert_eq(probe.last_req_error(), Some(@wire.req_err_unauthorized))
    rt.auth_verifier().revoke_subject_below("alice", 2L)
    assert_true(
      probe.subscribe_track_with_params(allowed_track, [use_param]) is Some(_),
    )
    let deadline = @async.now() + 1500L
    while probe.last_req_error() != Some(@wire.req_err_expired_auth_token) &&
          probe.is_established() &&
          @async.now() < deadline {
      probe.pump_once(wait_ms=5)
    }
    assert_eq(probe.last_req_error(), Some(@wire.req_err_expired_auth_token))
    assert_eq(probe.sub_ok_count(), 0)
    assert_eq(probe.pub_ok_count(), 0)

    // 6. The original client has live grants. Both Relay and SFU must
    // disconnect it for authorization loss, independently of step 5.
    while cli.is_established() && @async.now() < deadline {
      cli.pump_once(wait_ms=5)
    }
    assert_eq(cli.sub_ok_count(), 1)
    assert_eq(cli.pub_ok_count(), 1)
    assert_false(cli.is_established())
    assert_eq(cli.close_code(), Some(@wire.err_unauthorized))

    cli.close()
    rt.stop()
  })
}

///|
test "Phase 7: lunacast token CLI mints HS256 & EdDSA room JWTs, bans plaintext CLI secrets, and grants same-room catalog read" {
  let hs_secret = b"lunacast-token-cli-hs256-secret-32b"
  // 1. Plaintext `--secret=` flag and path-segment injection in `--sub`/`--room` MUST be rejected!
  assert_true(
    @server.mint_room_jwt_from_args(
      ["--sub=alice", "--room=demo", "--secret=leaked"][:],
      now_sec=1_700_000_000L,
      hs256_secret=hs_secret,
    )
    is Err(_),
  )
  assert_true(
    @server.mint_room_jwt_from_args(
      ["--sub=alice/evil", "--room=demo"][:],
      now_sec=1_700_000_000L,
      hs256_secret=hs_secret,
    )
    is Err(_),
  )
  assert_true(
    @server.mint_room_jwt_from_args(
      ["--sub=alice", "--room=demo/escape"][:],
      now_sec=1_700_000_000L,
      hs256_secret=hs_secret,
    )
    is Err(_),
  )

  // 2. Mint Alice's HS256 room token (`--sub=alice --room=demo --sources=camera,microphone --max-bitrate-bps=900000`).
  guard @server.mint_room_jwt_from_args(
      [
        "--sub=alice", "--room=demo", "--sources=camera,microphone", "--max-bitrate-bps=900000",
        "--ttl-sec=600", "--gen=3",
      ][:],
      now_sec=1_700_000_000L,
      hs256_secret=hs_secret,
    )
    is Ok((alice_tok, _, false)) else {
    fail("expected HS256 token minting to succeed")
  }
  let v_hs = @server.AuthVerifier::new(
    hs256_secret=hs_secret,
    required_root="room",
  )
  let tok_bytes = @cluster.string_to_utf8_bytes(alice_tok)
  // Alice CAN publish camera video in `room/demo/alice`, CANNOT publish screen, CANNOT publish as bob!
  assert_true(
    v_hs.authorize(
      PublishTrack,
      { parts: [b"room", b"demo", b"alice"], },
      [(0UL, tok_bytes)],
      [],
      now_sec=1_700_000_100L,
      track_name=b"video-720p",
    )
    is Allowed(_),
  )
  assert_true(
    v_hs.authorize(
      PublishTrack,
      { parts: [b"room", b"demo", b"alice"], },
      [(0UL, tok_bytes)],
      [],
      now_sec=1_700_000_100L,
      track_name=b"screen",
    )
    is Unauthorized(_),
  )
  // Alice CAN subscribe to same-room synthesized MSF catalog `lunacast/v1/room/demo/catalog`,
  // and CANNOT subscribe to another room's catalog `lunacast/v1/room/secret-room/catalog`!
  assert_true(
    v_hs.authorize(
      SubscribeTrack,
      { parts: [b"lunacast", b"v1", b"room", b"demo"], },
      [(0UL, tok_bytes)],
      [],
      now_sec=1_700_000_100L,
      track_name=b"catalog",
    )
    is Allowed(_),
  )
  assert_true(
    v_hs.authorize(
      SubscribeTrack,
      { parts: [b"lunacast", b"v1", b"room", b"secret-room"], },
      [(0UL, tok_bytes)],
      [],
      now_sec=1_700_000_100L,
      track_name=b"catalog",
    )
    is Unauthorized(_),
  )

  // 3. Mint EdDSA room token and verify against derived 32-byte Ed25519 public key!
  let ed_seed = Bytes::make(32, b'\x42')
  let ed_pub = @server.ed25519_public_key_from_seed(ed_seed[:])
  guard @server.mint_room_jwt_from_args(
      [
        "--sub=bob", "--room=demo", "--alg=EdDSA", "--can-publish=false", "--json",
      ][:],
      now_sec=1_700_000_000L,
      ed25519_seed=ed_seed,
    )
    is Ok((bob_tok, meta_j, true)) else {
    fail("expected EdDSA token minting to succeed")
  }
  assert_true(meta_j.stringify().contains("ed25519_public_key_hex"))
  let v_ed = @server.AuthVerifier::new(ed25519_pub=ed_pub, required_root="room")
  let bob_bytes = @cluster.string_to_utf8_bytes(bob_tok)
  assert_true(
    v_ed.authorize(
      SubscribeTrack,
      { parts: [b"room", b"demo", b"alice"], },
      [(0UL, bob_bytes)],
      [],
      now_sec=1_700_000_050L,
      track_name=b"video-180p",
    )
    is Allowed(_),
  )
  assert_true(
    v_ed.authorize(
      PublishTrack,
      { parts: [b"room", b"demo", b"bob"], },
      [(0UL, bob_bytes)],
      [],
      now_sec=1_700_000_050L,
      track_name=b"video",
    )
    is Unauthorized(_),
  )

  // 4. Custom `--root` mode MUST default to read-only (deny publish, allow subscribe) unless
  //    `--pub=...` or `--can-publish=true` is explicitly supplied!
  guard @server.mint_room_jwt_from_args(
      ["--sub=viewer", "--root=room"][:],
      now_sec=1_700_000_000L,
      hs256_secret=hs_secret,
    )
    is Ok((ro_tok, _, false)) else {
    fail("expected custom --root read-only token minting to succeed")
  }
  let ro_bytes = @cluster.string_to_utf8_bytes(ro_tok)
  assert_true(
    v_hs.authorize(
      SubscribeTrack,
      { parts: [b"room", b"demo", b"alice"], },
      [(0UL, ro_bytes)],
      [],
      now_sec=1_700_000_050L,
      track_name=b"video-720p",
    )
    is Allowed(_),
  )
  assert_true(
    v_hs.authorize(
      PublishTrack,
      { parts: [b"room", b"demo", b"viewer"], },
      [(0UL, ro_bytes)],
      [],
      now_sec=1_700_000_050L,
      track_name=b"video",
    )
    is Unauthorized(_),
  )
  // Explicit `--can-publish=true` in `--root` mode opens publish under the root.
  guard @server.mint_room_jwt_from_args(
      ["--sub=broadcaster", "--root=room/live", "--can-publish=true"][:],
      now_sec=1_700_000_000L,
      hs256_secret=hs_secret,
    )
    is Ok((rw_tok, _, false)) else {
    fail("expected custom --root --can-publish=true token minting to succeed")
  }
  let rw_bytes = @cluster.string_to_utf8_bytes(rw_tok)
  assert_true(
    v_hs.authorize(
      PublishTrack,
      { parts: [b"room", b"live", b"broadcaster"], },
      [(0UL, rw_bytes)],
      [],
      now_sec=1_700_000_050L,
      track_name=b"video",
    )
    is Allowed(_),
  )
}
