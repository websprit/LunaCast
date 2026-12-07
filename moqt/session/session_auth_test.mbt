///|
/// MOQT `draft-23` §8.2 & §9.4.1 Authorization Token Alias Cache Tests (Native + Wasm-GC).

///|
fn setup_auth_pair(
  max_cache~ : UInt64 = 4_096UL,
) -> (@session.MoqtSession, @session.MoqtSession) {
  let cli = @session.MoqtSession::new(
    Client,
    max_auth_token_cache_size=max_cache,
  )
  let srv = @session.MoqtSession::new(
    Server,
    max_auth_token_cache_size=max_cache,
  )
  let cb = try! cli.build_setup()
  let sb = try! srv.build_setup()
  srv.on_uni_stream_data(2UL, cb[:], false, _ => ())
  cli.on_uni_stream_data(3UL, sb[:], false, _ => ())
  ignore(cli.take_events())
  ignore(srv.take_events())
  ignore(cli.take_actions())
  ignore(srv.take_actions())
  (cli, srv)
}

///|
test "AuthToken wire round-trip and malformed rejection" {
  let cases : Array[@wire.AuthToken] = [
    Delete(alias_id=7UL),
    Register(alias_id=1UL, token_type=0UL, token_value=b"jwt-token-abc"),
    UseAlias(alias_id=1UL),
    UseValue(token_type=2UL, token_value=b"inline-secret"),
  ]
  for c in cases {
    let raw = @wire.encode_auth_token(c)
    let dec = try! @wire.decode_auth_token(raw[:])
    assert_eq(dec, c)
  }
  // Trailing bytes on USE_ALIAS MUST fail with err_malformed_auth_token (0x16).
  let bad_trailing = b"\x02\x01\x99"
  let mut err_code = 0UL
  ignore(
    @wire.decode_auth_token(bad_trailing[:]) catch {
      WireError(c, _) => {
        err_code = c
        UseAlias(alias_id=0UL)
      }
    },
  )
  assert_eq(err_code, @wire.err_malformed_auth_token)
  // Unknown Alias Type 0x04 MUST fail with err_malformed_auth_token (0x16).
  let bad_type = b"\x04\x01"
  err_code = 0UL
  ignore(
    @wire.decode_auth_token(bad_type[:]) catch {
      WireError(c, _) => {
        err_code = c
        UseAlias(alias_id=0UL)
      }
    },
  )
  assert_eq(err_code, @wire.err_malformed_auth_token)
}

///|
test "MoqtSession REGISTER -> USE_ALIAS -> DELETE lifecycle and exact 16+len accounting" {
  let (cli, srv) = setup_auth_pair(max_cache=128UL)
  assert_eq(cli.peer_max_auth_token_cache_size(), 128UL)
  assert_eq(srv.peer_max_auth_token_cache_size(), 128UL)

  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"1"], },
    name: b"audio",
  }
  let reg_raw = @wire.encode_auth_token(
    Register(alias_id=1UL, token_type=0UL, token_value=b"tok-alpha"),
  )
  let r0 = cli.next_request_id()
  assert_true(
    cli.send_request(
      0UL,
      Subscribe(request_id=r0, track=tr, params=[
        {
          ptype: @wire.param_authorization_token,
          value: @wire.LenBytes(reg_raw),
        },
      ]),
    ),
  )
  for a in cli.take_actions() {
    if a is WriteStream(sid, b, fin) {
      srv.on_bidi_stream_data(sid, b[:], fin)
    }
  }
  assert_eq(srv.state(), Established)
  assert_eq(srv.auth_token_cache_bytes(), 16UL + 9UL)
  assert_eq(srv.stream_auth_tokens(0UL), [(0UL, b"tok-alpha")])

  // Subsequent request references alias 1 via 2-byte USE_ALIAS.
  let use_raw = @wire.encode_auth_token(UseAlias(alias_id=1UL))
  let r2 = cli.next_request_id()
  assert_true(
    cli.send_request(
      4UL,
      Subscribe(request_id=r2, track=tr, params=[
        {
          ptype: @wire.param_authorization_token,
          value: @wire.LenBytes(use_raw),
        },
      ]),
    ),
  )
  for a in cli.take_actions() {
    if a is WriteStream(sid, b, fin) {
      srv.on_bidi_stream_data(sid, b[:], fin)
    }
  }
  assert_eq(srv.stream_auth_tokens(4UL), [(0UL, b"tok-alpha")])

  // DELETE frees exact accounted bytes and allows alias re-registration later.
  let del_raw = @wire.encode_auth_token(Delete(alias_id=1UL))
  let r4 = cli.next_request_id()
  assert_true(
    cli.send_request(
      8UL,
      TrackStatus(request_id=r4, track=tr, params=[
        {
          ptype: @wire.param_authorization_token,
          value: @wire.LenBytes(del_raw),
        },
      ]),
    ),
  )
  for a in cli.take_actions() {
    if a is WriteStream(sid, b, fin) {
      srv.on_bidi_stream_data(sid, b[:], fin)
    }
  }
  assert_eq(srv.auth_token_cache_bytes(), 0UL)

  // Using deleted alias MUST terminate with UNKNOWN_AUTH_TOKEN_ALIAS (0x17).
  let r6 = cli.next_request_id()
  assert_true(
    cli.send_request(
      12UL,
      TrackStatus(request_id=r6, track=tr, params=[
        {
          ptype: @wire.param_authorization_token,
          value: @wire.LenBytes(use_raw),
        },
      ]),
    ),
  )
  for a in cli.take_actions() {
    if a is WriteStream(sid, b, fin) {
      srv.on_bidi_stream_data(sid, b[:], fin)
    }
  }
  assert_eq(srv.state(), Closed(@wire.err_unknown_auth_token_alias))
}

///|
test "MoqtSession SETUP downgrades overflowing REGISTER to USE_VALUE and rejects DELETE with ROLE_VIOLATION" {
  // 1. Server cache limit = 20B; SETUP carries REGISTER with 16+10=26B -> MUST NOT fail,
  //    MUST downgrade to USE_VALUE (available in session_auth_tokens, 0B cached).
  let cli1 = @session.MoqtSession::new(Client, max_auth_token_cache_size=64UL)
  let srv1 = @session.MoqtSession::new(Server, max_auth_token_cache_size=20UL)
  let big_reg = @wire.encode_auth_token(
    Register(alias_id=1UL, token_type=0UL, token_value=b"0123456789"),
  )
  let cb1 = try! cli1.build_setup(extra_options=[
    BytesPair(@wire.setup_opt_authorization_token, big_reg),
  ])
  srv1.on_uni_stream_data(2UL, cb1[:], false, _ => ())
  assert_eq(srv1.state(), Established)
  assert_eq(srv1.auth_token_cache_bytes(), 0UL)
  assert_eq(srv1.session_auth_tokens(), [(0UL, b"0123456789")])

  // 2. SETUP carrying DELETE or USE_ALIAS MUST fail with ROLE_VIOLATION (0x304).
  let cli2 = @session.MoqtSession::new(Client)
  let srv2 = @session.MoqtSession::new(Server)
  let del_opt = @wire.encode_auth_token(Delete(alias_id=1UL))
  let cb2 = try! cli2.build_setup(extra_options=[
    BytesPair(@wire.setup_opt_authorization_token, del_opt),
  ])
  srv2.on_uni_stream_data(2UL, cb2[:], false, _ => ())
  assert_eq(srv2.state(), Closed(@wire.err_role_violation))
}

///|
test "MoqtSession closes with AUTH_TOKEN_CACHE_OVERFLOW (0x13) and DUPLICATE_AUTH_TOKEN_ALIAS (0x14)" {
  let tr : @wire.FullTrackName = { track_ns: { parts: [b"a"], }, name: b"v", }

  // 1. Cache overflow on request -> AUTH_TOKEN_CACHE_OVERFLOW (0x13).
  let (cli1, srv1) = setup_auth_pair(max_cache=20UL)
  let too_big = @wire.encode_auth_token(
    Register(alias_id=1UL, token_type=0UL, token_value=b"12345"),
  )
  let r0 = cli1.next_request_id()
  assert_true(
    cli1.send_request(
      0UL,
      Subscribe(request_id=r0, track=tr, params=[
        {
          ptype: @wire.param_authorization_token,
          value: @wire.LenBytes(too_big),
        },
      ]),
    ),
  )
  for a in cli1.take_actions() {
    if a is WriteStream(sid, b, fin) {
      srv1.on_bidi_stream_data(sid, b[:], fin)
    }
  }
  assert_eq(srv1.state(), Closed(@wire.err_auth_token_cache_overflow))

  // 2. Duplicate alias registration -> DUPLICATE_AUTH_TOKEN_ALIAS (0x14).
  let (cli2, srv2) = setup_auth_pair(max_cache=256UL)
  let reg1 = @wire.encode_auth_token(
    Register(alias_id=9UL, token_type=0UL, token_value=b"a"),
  )
  let reg2 = @wire.encode_auth_token(
    Register(alias_id=9UL, token_type=0UL, token_value=b"b"),
  )
  let a0 = cli2.next_request_id()
  assert_true(
    cli2.send_request(
      0UL,
      TrackStatus(request_id=a0, track=tr, params=[
        { ptype: @wire.param_authorization_token, value: @wire.LenBytes(reg1), },
      ]),
    ),
  )
  let a2 = cli2.next_request_id()
  assert_true(
    cli2.send_request(
      4UL,
      TrackStatus(request_id=a2, track=tr, params=[
        { ptype: @wire.param_authorization_token, value: @wire.LenBytes(reg2), },
      ]),
    ),
  )
  for a in cli2.take_actions() {
    if a is WriteStream(sid, b, fin) {
      srv2.on_bidi_stream_data(sid, b[:], fin)
    }
  }
  assert_eq(srv2.state(), Closed(@wire.err_duplicate_auth_token_alias))
}

///|
test "Security regression: >8 auth tokens per message fails closed, DELETE purges session_auth_tokens, rejected PUBLISH frees rx_alias" {
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"sec"], },
    name: b"v",
  }

  // 1. More than 8 AUTHORIZATION_TOKEN parameters in a single request -> MALFORMED_AUTH_TOKEN.
  let (cli1, srv1) = setup_auth_pair(max_cache=4096UL)
  let many_params : Array[@wire.MessageParam] = []
  for i = 0; i < 9; i = i + 1 {
    many_params.push({
      ptype: @wire.param_authorization_token,
      value: @wire.LenBytes(
        @wire.encode_auth_token(UseValue(token_type=0UL, token_value=b"t")),
      ),
    })
  }
  let r0 = cli1.next_request_id()
  assert_true(
    cli1.send_request(
      0UL,
      Subscribe(request_id=r0, track=tr, params=many_params),
    ),
  )
  for a in cli1.take_actions() {
    if a is WriteStream(sid, b, fin) {
      srv1.on_bidi_stream_data(sid, b[:], fin)
    }
  }
  assert_eq(srv1.state(), Closed(@wire.err_malformed_auth_token))

  // 2. DELETE(alias) registered during SETUP MUST also remove the token from `session_auth_tokens`.
  let cli2 = @session.MoqtSession::new(Client, max_auth_token_cache_size=4096UL)
  let srv2 = @session.MoqtSession::new(Server, max_auth_token_cache_size=4096UL)
  let reg_setup = @wire.encode_auth_token(
    Register(alias_id=42UL, token_type=0UL, token_value=b"setup-jwt-token"),
  )
  let cb = try! cli2.build_setup(extra_options=[
    @wire.BytesPair(@wire.setup_opt_authorization_token, reg_setup),
  ])
  let sb = try! srv2.build_setup()
  srv2.on_uni_stream_data(2UL, cb[:], false, _ => ())
  cli2.on_uni_stream_data(3UL, sb[:], false, _ => ())
  assert_eq(srv2.session_auth_tokens().length(), 1)
  let del_raw = @wire.encode_auth_token(Delete(alias_id=42UL))
  let dr = cli2.next_request_id()
  assert_true(
    cli2.send_request(
      0UL,
      TrackStatus(request_id=dr, track=tr, params=[
        {
          ptype: @wire.param_authorization_token,
          value: @wire.LenBytes(del_raw),
        },
      ]),
    ),
  )
  for a in cli2.take_actions() {
    if a is WriteStream(sid, b, fin) {
      srv2.on_bidi_stream_data(sid, b[:], fin)
    }
  }
  assert_eq(srv2.state(), Established)
  assert_eq(srv2.session_auth_tokens().length(), 0)

  // 3. Rejecting an inbound PUBLISH via `respond_error` MUST release `rx_alias` immediately!
  let (cli3, srv3) = setup_auth_pair(max_cache=4096UL)
  let pr1 = cli3.next_request_id()
  assert_true(
    cli3.send_request(
      0UL,
      Publish(request_id=pr1, track=tr, track_alias=77UL, params=[], track_properties=[]),
    ),
  )
  for a in cli3.take_actions() {
    if a is WriteStream(sid, b, fin) {
      srv3.on_bidi_stream_data(sid, b[:], fin)
    }
  }
  assert_true(
    srv3.respond_error(0UL, @wire.req_err_unauthorized, reason=b"denied"),
  )
  // Reusing track_alias=77UL on a subsequent PUBLISH MUST NOT trigger DUPLICATE_TRACK_ALIAS!
  let pr2 = cli3.next_request_id()
  assert_true(
    cli3.send_request(
      4UL,
      Publish(request_id=pr2, track=tr, track_alias=77UL, params=[], track_properties=[]),
    ),
  )
  for a in cli3.take_actions() {
    if a is WriteStream(sid, b, fin) {
      srv3.on_bidi_stream_data(sid, b[:], fin)
    }
  }
  assert_eq(srv3.state(), Established)
}
