///|
test "meeting JWTs pin the expected issuer, audience and bounded validity window on both algorithms" {
  let secret = b"12345678901234567890123456789012"
  let now = 1770000000L
  let verifier = AuthVerifier::new(
    hs256_secret=secret,
    ed25519_pub=ed25519_public_key_from_seed(secret[:]),
    issuer="meeting-prod",
    audience="sfu-prod",
  )
  let ns : @wire.TrackNamespace = { parts: [b"room", b"r", b"alice"], }
  for alg in ["HS256", "EdDSA"] {
    let args = [
      "--alg=\{alg}",
      "--sub=alice",
      "--room=r",
      "--issuer=meeting-prod",
      "--audience=sfu-prod",
      "--ttl-sec=43200",
      "--require-e2ee=true",
      "--sources=camera,microphone,screen",
    ]
    guard mint_room_jwt_from_args(
        args[:],
        now_sec=now,
        hs256_secret=secret,
        ed25519_seed=secret,
      )
      is Ok((token, _, _)) else {
      fail("valid meeting token refused")
    }
    let tokens = [(0UL, @cluster.string_to_utf8_bytes(token))]
    for name in [b"video-720p-sframe", b"audio-sframe", b"screen-sframe"] {
      assert_true(
        verifier.authorize(
          PublishTrack,
          ns,
          tokens,
          [],
          now_sec=now,
          track_name=name,
        )
        is Allowed(_),
      )
    }
    for name in [b"video-720p", b"audio", b"screen", b""] {
      assert_true(
        verifier.authorize(
          PublishTrack,
          ns,
          tokens,
          [],
          now_sec=now,
          track_name=name,
        )
        is Unauthorized(_),
      )
    }
    for
      wrong in [
        "iss", "aud", "exp", "nbf", "missing", "fraction", "gen", "rate", "require_e2ee",
        "unsafe",
      ] {
      let claims = build_jwt_claims(
        subject="alice",
        root="room/r",
        sub_prefixes=[""],
        issuer="meeting-prod",
        audience="sfu-prod",
        nbf_sec=now,
        exp_sec=now + 600L,
      )
      match wrong {
        "iss" | "aud" => claims[wrong] = Json::string("staging")
        "exp" => claims["exp"] = Json::number((now + 86400L).to_double())
        "nbf" => claims["nbf"] = Json::number((now - 86400L).to_double())
        "fraction" => claims["exp"] = Json::number(now.to_double() + 60.5)
        "gen" => claims["gen"] = Json::number(-1.0)
        "unsafe" => claims["gen"] = Json::number(9007199254740992.0)
        "rate" => claims["rate"] = Json::string("4000000")
        "require_e2ee" => claims["require_e2ee"] = Json::string("true")
        _ => claims.remove("aud")
      }
      let forged = if alg == "HS256" {
        sign_hs256_jwt(claims, secret[:])
      } else {
        sign_ed25519_jwt(claims, secret[:])
      }
      let denied = verifier.authorize(
        SubscribeTrack,
        ns,
        [(0UL, @cluster.string_to_utf8_bytes(forged))],
        [],
        now_sec=now,
      )
      assert_false(denied is (Allowed(_) | OpenMode))
    }
  }
}

///|
test "meeting JWTs reject short symmetric keys without falling back to open mode or allowing longer tickets" {
  let weak = Bytes::make(31, b'a')
  let strong = Bytes::make(32, b'a')
  let cfg = LunaCastConfig::default()
  assert_true(
    (Some(cfg.with_overrides(auth_jwt_secret=weak)) catch { _ => None }) is None,
  )
  assert_true(AuthVerifier::new(hs256_secret=weak).is_enabled())
  assert_true(
    AuthVerifier::from_jwk("{\"kty\":\"oct\",\"k\":\"MDEyMzQ1Njc4OWFiY2RlZg\"}")
    is Err(_),
  )
  let args = ["--sub=a", "--room=r"]
  assert_true(
    mint_room_jwt_from_args(args[:], now_sec=1770000000L, hs256_secret=weak)
    is Err(_),
  )
  args.push("--ttl-sec=43201")
  assert_true(
    mint_room_jwt_from_args(args[:], now_sec=1770000000L, hs256_secret=strong)
    is Err(_),
  )
}

///|
test "invitation roles isolate the participant, room, catalog, subscription and fetch" {
  let seed = Bytes::make(32, b's')
  let now = 1770000000L
  let verifier = AuthVerifier::new(
    ed25519_pub=ed25519_public_key_from_seed(seed[:]),
    required_root="room",
  )
  let own : @wire.TrackNamespace = { parts: [b"room", b"board", b"alice"], }
  let peer : @wire.TrackNamespace = { parts: [b"room", b"board", b"bob"], }
  let other : @wire.TrackNamespace = { parts: [b"room", b"board2", b"alice"], }
  let catalog : @wire.TrackNamespace = {
    parts: [b"lunacast", b"v1", b"room", b"board"],
  }
  let foreign : @wire.TrackNamespace = {
    parts: [b"lunacast", b"v1", b"room", b"board2"],
  }
  for presenter in [true, false] {
    let args = [
      "--alg=EdDSA",
      "--room=board",
      "--sub=alice",
      "--gen=1",
      "--ttl-sec=600",
      "--require-e2ee=true",
      "--can-publish=\{presenter}",
      "--sources=camera,microphone,screen",
    ]
    guard mint_room_jwt_from_args(args[:], now_sec=now, ed25519_seed=seed)
      is Ok((raw, _, _)) else {
      fail("meeting ticket rejected")
    }
    let tokens = [(0UL, @cluster.string_to_utf8_bytes(raw))]
    for setup in [true, false] {
      let allowed = fn(action, ns, track) {
        let (request, session) = if setup { ([], tokens) } else { (tokens, []) }
        verifier.authorize(
          action,
          ns,
          request,
          session,
          now_sec=now,
          track_name=track,
        )
        is Allowed(_)
      }
      assert_eq(allowed(PublishTrack, own, b"video-720p-sframe"), presenter)
      assert_eq(allowed(PublishNamespace, own, b""), presenter)
      assert_false(allowed(PublishTrack, own, b"video-720p"))
      assert_false(allowed(PublishTrack, peer, b"audio-sframe"))
      assert_false(allowed(PublishTrack, other, b"audio-sframe"))
      assert_false(allowed(PublishTrack, own, b"e2ee-ctrl"))
      for action in [SubscribeTrack, FetchTrack, TrackStatus] {
        assert_true(allowed(action, catalog, b"catalog"))
        assert_true(allowed(action, peer, b"audio-sframe"))
        assert_false(allowed(action, other, b"audio-sframe"))
        assert_false(allowed(action, foreign, b"catalog"))
        assert_false(allowed(action, catalog, b"other"))
      }
      assert_false(allowed(SubscribeNamespace, other, b""))
      assert_false(allowed(PublishNamespace, other, b""))
    }
  }
}

///|
async test "issuer key files enforce 32 bytes after trimming and reserve the metrics secret" {
  let tmp = @fs.tmpdir(prefix="lunacast-secret-")
  defer @fs.rmdir(tmp, recursive=true)
  let path = tmp + "/secret"
  @fs.write_file(
    path,
    "1234567890123456789012345678901\n",
    create_mode=CreateNew,
    permission=0o600,
  )
  guard parse_cli_args(["--auth-jwt-secret-file=\{path}"][:]) is Ok(cfg) else {
    fail("file option refused")
  }
  assert_true(cfg.resolve_secret_files() is Err(_))
  @fs.write_file(path, "12345678901234567890123456789012\n")
  assert_true(cfg.resolve_secret_files() is Ok(_))
  let args = [
    "--admin-token-file=\{path}",
    "--metrics-token-file=\{path}",
    "--allow-unauthenticated=true",
  ]
  guard parse_cli_args(args[:]) is Ok(parsed) else {
    fail("metrics file option refused")
  }
  guard parsed.resolve_secret_files() is Ok(loaded) else {
    fail("expected file loading")
  }
  assert_true(loaded.validate_runtime_security() is Err(_))
  guard parse_cli_args(["--metrics-token=secret-test-value"][:]) is Err(msg) else {
    fail("plaintext metrics credential accepted")
  }
  assert_false(msg.contains("secret-test-value"))
}
