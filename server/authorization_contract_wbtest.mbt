///|
test "JWK verifiers honor the same scope and token limit on both supported signing algorithms" {
  let key = b"0123456789abcdef0123456789abcdef"
  let encode = fn(b : Bytes) {
    @cluster.base64_encode(b[:])
    .replace_all(old="+", new="-")
    .replace_all(old="/", new="_")
    .trim_end(chars="=")
    .to_owned()
  }
  let jwks : Array[Json] = [
    { "kty": "oct", "k": Json::string(encode(key)) },
    {
      "kty": "OKP",
      "crv": "Ed25519",
      "x": Json::string(encode(ed25519_public_key_from_seed(key[:]))),
    },
  ]
  assert_true(AuthVerifier::from_jwk("not json") is Err(_))
  let claims = build_jwt_claims(
    subject="alice",
    root="room/r",
    pub_prefixes=["alice"],
    sub_prefixes=["*"],
    generation=2L,
    exp_sec=2000L,
    nbf_sec=100L,
  )
  let tokens = [
    sign_hs256_jwt(claims, key[:]),
    sign_ed25519_jwt(claims, key[:]),
  ]
  let other = Bytes::make(32, b'q')
  let unrelated = [
    sign_hs256_jwt(claims, other[:]),
    sign_ed25519_jwt(claims, other[:]),
  ]
  let ns : @wire.TrackNamespace = { parts: [b"room", b"r", b"alice"], }
  for i, jwk in jwks {
    guard AuthVerifier::from_jwk(
        jwk.stringify()[:],
        required_root="room/r",
        leeway_sec=0L,
      )
      is Ok(auth) else {
      fail("valid JWK rejected")
    }
    let good = (0UL, @cluster.string_to_utf8_bytes(tokens[i]))
    assert_true(
      auth.verify_single_jwt(good.1[:], 99L, SubscribeTrack, b"audio")
      is Unauthorized("JWT not yet valid"),
    )
    assert_true(
      auth.verify_single_jwt(good.1[:], 100L, SubscribeTrack, b"audio")
      is Allowed(_),
    )
    for
      bad in [
        b"\xff",
        @cluster.string_to_utf8_bytes(unrelated[i]),
        @cluster.string_to_utf8_bytes(tokens[1 - i]),
      ] {
      assert_true(
        auth.verify_single_jwt(bad[:], 1000L, SubscribeTrack, b"audio")
        is MalformedToken(_),
      )
    }
    let unsupported = (99UL, b"not supported")
    let verify = fn(req, session) {
      auth.authorize(SubscribeTrack, ns, req, session, now_sec=1000L)
    }
    let reply = verify([], [good])
    assert_true(reply is Allowed(_))
    assert_true(auth_decision_error(reply) is None)
    let attempts = Array::make(8, unsupported)
    attempts.push(good)
    let denied = verify(attempts, [good])
    assert_true(denied is MalformedToken(_))
    assert_eq(
      auth_decision_error(denied).unwrap().0,
      @wire.req_err_malformed_auth_token,
    )
    attempts[7] = good
    assert_true(verify(attempts, []) is Allowed(_))
    let expired = auth.authorize(SubscribeTrack, ns, [good], [], now_sec=2100L)
    assert_eq(
      auth_decision_error(expired).unwrap().0,
      @wire.req_err_expired_auth_token,
    )
    guard reply is Allowed(grant) else { fail("missing claims") }
    assert_true(
      claims_grant_namespace(grant, PublishTrack, { parts: [], }, b"audio")
      is Err(_),
    )
    assert_true(
      claims_grant_namespace(grant, PublishTrack, ns, b"\xff") is Ok(_),
    )
  }
  assert_true(auth_decision_error(OpenMode) is None)
}

///|
test "revocation floors remain monotone and invalid room scopes are never confused with room ids" {
  let auth = AuthVerifier::new()
  auth.revoke_subject_below("", 3L)
  assert_false(auth.is_subject_revoked("", 1L))
  assert_true(auth.export_subject_revocations().is_empty())
  assert_eq(encode_room_revocation_key("", "alice"), "alice")
  for key in ["room/", "room/r", "room/r/u/track"] {
    assert_true(parse_room_revocation_key(key) is None)
  }
  assert_true(is_broad_room_root("lunacast/v1/room"))
  assert_false(is_broad_room_root("lunacast/v1/room/r"))
  assert_false(is_system_reserved_namespace({ parts: [], }))
  assert_false(segments_has_prefix([b"room", b"r"], [b"room"]))
  assert_true(extract_room_id_from_ns({ parts: [b"room", b"\xff"], }) is None)
  assert_true(
    extract_room_id_from_ns({ parts: [b"lunacast", b"v1", b"room", b"\xff"], })
    is None,
  )
  for
    parts in [
      [b"room", b"\xff", b"id"],
      [b"room", b"id", b"\xff"],
      [b"room", b"", b"id"],
    ] {
    assert_true(parse_room_participant_ns({ parts, }) is None)
  }
  assert_eq(auth.next_revocation_gen("alice"), 2L)
  auth.revoke_subject_below("alice", 7L)
  assert_eq(auth.next_revocation_gen("alice"), 8L)
  let top = 0x7fff_ffff_ffff_ffffL
  auth.revoke_subject_below("alice", top)
  assert_eq(auth.next_revocation_gen("alice"), top)
}
