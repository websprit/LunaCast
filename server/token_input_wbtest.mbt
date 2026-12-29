///|
async test "token command reads mounted credentials in preference to the injected environment" {
  let dir = @fs.tmpdir(prefix="lunacast-token-")
  defer @fs.rmdir(dir, recursive=true)
  let secret = b"test-only-credentials-0123456789abcdef"
  let seed = Bytes::make(32, b'\x55')
  let pubkey = ed25519_public_key_from_seed(seed[:])
  let verifier = AuthVerifier::new(hs256_secret=secret, ed25519_pub=pubkey)
  let other = encode_hex_bytes(Bytes::make(32, b'\x17')[:])
  let env : Map[String, String] = {
    "LUNACAST_AUTH_JWT_SECRET": "another-test-value",
    "LUNACAST_AUTH_JWT_SECRET_HEX": other,
    "LUNACAST_AUTH_ED25519_SEED_HEX": other,
  }
  let path = dir + "/signing-test"
  let file = "--secret-file=" + path
  let ns : @wire.TrackNamespace = { parts: [b"room", b"demo", b"alice"], }
  for alg in ["HS256", "EdDSA"] {
    if alg == "HS256" {
      @fs.write_file(path, secret)
    } else {
      @fs.write_file(path, encode_hex_bytes(seed[:]) + "\n")
      assert_eq(
        token_from_env([file, "--print-ed25519-pub"], k => env.get(k)),
        Ok(encode_hex_bytes(pubkey[:])),
      )
    }
    let args = [
      "--alg=" + alg,
      file,
      "--uid=alice",
      "--room=demo",
      "--json",
      "--pub=alice,,studio",
      "--sub-prefixes=alice,bob",
      "--require-e2ee=false",
      "--gen=3",
      "--jti=meeting-test",
      "--max-bitrate-bps=256000",
      "--ttl-sec=300",
    ]
    guard token_from_env(args[:], k => env.get(k)) is Ok(raw) &&
      @json.parse(raw[:]) is Object(envelope) &&
      envelope.get("token") is Some(String(token)) else {
      fail("missing JSON token")
    }
    assert_eq(envelope["alg"], Json::string(alg))
    assert_eq(envelope["root"], "room/demo")
    assert_eq(envelope["gen"], 3)
    let tokens = [(0UL, @cluster.string_to_utf8_bytes(token))]
    guard verifier.authorize(
        PublishTrack,
        ns,
        tokens,
        [],
        now_sec=@async.now() / 1000L,
      )
      is Allowed(claims) else {
      fail("mounted signing key did not produce an accepted token")
    }
    assert_eq(claims.jti, "meeting-test")
    assert_eq(claims.generation, 3L)
    assert_eq(claims.max_bitrate_bps, 256000L)
    assert_eq(claims.pub_prefixes, ["alice", "studio"])
    assert_eq(claims.sub_prefixes, ["alice", "bob"])
  }
}

///|
async test "observer token from the environment is read-only and explicit opt-outs deny subscribe" {
  let key = b"01234567890123456789012345678901"
  let verifier = AuthVerifier::new(hs256_secret=key)
  let ns : @wire.TrackNamespace = { parts: [b"room", b"demo", b"observer"], }
  for flag in ["true", "false"] {
    guard token_from_env(
        [
          "--sub=observer",
          "--room=demo",
          "--recorder=true",
          "--hidden=true",
          "--can-subscribe=" + flag,
        ],
        k => {
          if k == "LUNACAST_AUTH_JWT_SECRET_HEX" {
            Some(encode_hex_bytes(key[:]))
          } else {
            None
          }
        },
      )
      is Ok(token) else {
      fail("token creation failed")
    }
    let tokens = [(0UL, @cluster.string_to_utf8_bytes(token))]
    let now = @async.now() / 1000L
    assert_true(
      verifier.authorize(PublishTrack, ns, tokens, [], now_sec=now)
      is Unauthorized(_),
    )
    let access = verifier.authorize(SubscribeTrack, ns, tokens, [], now_sec=now)
    if flag == "true" {
      assert_true(
        access is Allowed(c) &&
        c.hidden &&
        c.recorder &&
        c.pub_prefixes.is_empty(),
      )
    } else {
      assert_true(access is Unauthorized(_))
    }
  }
}

///|
async test "invalid key sources and token arguments fail without printing private input" {
  assert_eq(run_token_subcommand(["--help"]), Ok(token_cli_usage_text()))
  let dir = @fs.tmpdir(prefix="lunacast-token-error-")
  defer @fs.rmdir(dir, recursive=true)
  let file = "--secret-file=" + dir + "/bad"
  @fs.write_file(dir + "/bad", "bad-test-material")
  for
    args in [
      [file, "--print-ed25519-pub"],
      ["--print-ed25519-pub"],
      ["--secret-file=" + dir + "/missing"],
      ["--alg=EdDSA", "--sub=a", "--room=b"],
    ] {
    assert_true(
      token_from_env(args[:], _ => None) is Err(msg) &&
      !msg.contains("bad-test-material"),
    )
  }
  for
    key in [
      "LUNACAST_AUTH_JWT_SECRET_HEX", "LUNACAST_AUTH_JWT_ED25519_SEED", "LUNACAST_AUTH_JWT_ED25519_SEED_HEX",
    ] {
    assert_true(
      token_from_env([], k => {
        if k == key {
          Some("bad-test-material")
        } else {
          None
        }
      })
      is Err(msg) &&
      msg.contains(key) &&
      !msg.contains("bad-test-material"),
    )
  }
  let common = ["--room=studio", "--sub=alice"]
  for
    arg in [
      "positional", "--bad=1", "--alg=bad", "--room=.hidden", "--room=", "--sub=",
      "--issuer=", "--audience=", "--require-e2ee=maybe", "--ttl-sec=", "--ttl-sec=oops",
      "--gen=0", "--gen=9007199254740991", "--max-bitrate-bps=9007199254740992",
      "--max-bitrate-bps=18446744073709551616", "--secret=bad-test-material",
    ] {
    let result = mint_room_jwt_from_args(
      [..common, arg][:],
      now_sec=1770000000L,
      hs256_secret=Bytes::make(32, b'\x13'),
    )
    assert_true(
      result is Err(msg) && !msg.contains("bad-test-material"),
      msg=arg,
    )
  }
}
