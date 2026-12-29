///|
fn session_error(
  expected : UInt64,
  action : () -> Unit raise @wire.WireError,
) -> Unit raise {
  action() catch {
    WireError(code, message) => {
      assert_eq(code, expected, msg=message)
      return
    }
  }
  fail("session accepted invalid input")
}

///|
fn option_varint(value : UInt64) -> Bytes {
  let b = Buffer()
  @wire.write_varint(b, value)
  b.to_bytes()
}

///|
test "SETUP respects local overrides and bounds the peer control limit" {
  let cli = MoqtSession::new(
    Client,
    transport=NativeQuic,
    max_filter_ranges=2UL,
    max_auth_token_cache_size=64UL,
  )
  let ctrl = @wire.setup_opt_max_control_message_size
  let opts : Array[@wire.KeyValuePair] = [
    BytesPair(@wire.setup_opt_authority, b"example.com"),
    BytesPair(@wire.setup_opt_path, b"/moq"),
    IntPair(@wire.setup_opt_max_filter_ranges, 3UL),
    IntPair(@wire.setup_opt_max_auth_token_cache_size, 80UL),
    BytesPair(ctrl, option_varint(65536UL)),
  ]
  let srv = MoqtSession::new(Server, transport=NativeQuic)
  let setup = cli.build_setup(extra_options=opts)
  srv.on_uni_stream_data(2UL, setup[:], false, _ => ())
  assert_eq(srv.state, Established)
  assert_eq(srv.peer_max_filter_ranges, 3UL)
  assert_eq(srv.peer_max_auth_token_cache_size, 80UL)
  assert_eq(srv.peer_max_control_bytes, 65536)
  let large = MoqtSession::new(Client)
  large.apply_peer_setup([BytesPair(ctrl, option_varint(0xffffffffUL))])
  assert_eq(large.peer_max_control_bytes, 0x7fff0000)
  for opt in opts {
    session_error(@wire.err_malformed_key_value, () => {
      MoqtSession::new(Server, transport=NativeQuic).apply_peer_setup([opt, opt])
    })
  }
  session_error(@wire.err_malformed_key_value, () => {
    srv.apply_peer_setup([BytesPair(ctrl, option_varint(65534UL))])
  })
  for peer in [cli, MoqtSession::new(Server, transport=WebTransport)] {
    session_error(@wire.err_invalid_authority, () => {
      peer.apply_peer_setup([opts[0]])
    })
  }
  for endpoint in [srv, MoqtSession::new(Client, transport=WebTransport)] {
    session_error(@wire.err_internal_error, () => {
      ignore(endpoint.build_setup(extra_options=[opts[0]]))
    })
  }
}

///|
fn auth_option(token : @wire.AuthToken) -> @wire.KeyValuePair {
  BytesPair(@wire.setup_opt_authorization_token, @wire.encode_auth_token(token))
}

///|
fn auth_param(token : @wire.AuthToken) -> @wire.MessageParam {
  {
    ptype: @wire.param_authorization_token,
    value: LenBytes(@wire.encode_auth_token(token)),
  }
}

///|
test "SETUP and request token limits count independent values and reject ambiguous aliases" {
  let setup : Array[@wire.KeyValuePair] = []
  let params : Array[@wire.MessageParam] = []
  for i in 0..<=max_auth_tokens_per_msg {
    let tok : @wire.AuthToken = UseValue(
      token_type=i.to_uint64(),
      token_value=b"value",
    )
    setup.push(auth_option(tok))
    params.push(auth_param(tok))
  }
  let srv = MoqtSession::new(Server)
  let bad = @wire.err_malformed_auth_token
  session_error(bad, () => srv.process_setup_auth_tokens(setup))
  session_error(bad, () => ignore(srv.process_message_auth_tokens(params)))
  session_error(bad, () => srv.process_setup_auth_tokens([setup[0], setup[0]]))
  session_error(bad, () => {
    ignore(
      srv.process_message_auth_tokens([
        { ptype: @wire.param_authorization_token, value: VarInt(1UL), },
      ]),
    )
  })
  let reg : @wire.AuthToken = Register(
    alias_id=9UL,
    token_type=0UL,
    token_value=b"value",
  )
  let fresh = MoqtSession::new(Server, max_auth_token_cache_size=128UL)
  session_error(bad, () => {
    fresh.process_setup_auth_tokens([setup[0], auth_option(reg)])
  })
  session_error(bad, () => {
    ignore(fresh.process_message_auth_tokens([params[0], auth_param(reg)]))
  })
  assert_eq(fresh.auth_token_cache_bytes, 0UL)
  session_error(@wire.err_duplicate_auth_token_alias, () => {
    fresh.process_setup_auth_tokens([auth_option(reg), auth_option(reg)])
  })
  session_error(bad, () => {
    ignore(
      fresh.process_message_auth_tokens([
        params[0],
        auth_param(UseAlias(alias_id=9UL)),
      ]),
    )
  })
  assert_eq(fresh.auth_token_cache_bytes, 21UL)
}

///|
test "deleting a token invalidates only that SETUP identity and refunds its exact byte cost" {
  let srv = MoqtSession::new(Server, max_auth_token_cache_size=40UL)
  srv.process_setup_auth_tokens([
    auth_option(Register(alias_id=1UL, token_type=1UL, token_value=b"one")),
    auth_option(Register(alias_id=2UL, token_type=1UL, token_value=b"two")),
  ])
  let del = auth_param(Delete(alias_id=2UL))
  assert_eq(srv.process_message_auth_tokens([del]).length(), 0)
  assert_eq(srv.session_auth_tokens(), [(1UL, b"one")])
  assert_eq(srv.auth_token_cache_bytes, 19UL)
  session_error(@wire.err_unknown_auth_token_alias, () => {
    ignore(srv.process_message_auth_tokens([del]))
  })
  assert_eq(srv.stream_auth_tokens(128UL).length(), 0)
}

///|
test "GOAWAY enforces direction, sequencing, wire limits and saturating deadlines" {
  let cli = MoqtSession::new(Client)
  let srv = MoqtSession::new(Server)
  let go : @wire.ControlMsg = Goaway(new_session_uri=b"/next", timeout_ms=5UL)
  assert_false(cli.send_goaway(now_ms=0UL))
  session_error(@wire.err_unexpected_message, () => cli.on_control_msg(go))
  cli.on_control_msg(Setup([]))
  srv.on_control_msg(Setup([]))
  assert_false(cli.send_goaway(now_ms=0UL, new_session_uri=b"/next"))
  assert_false(
    srv.send_goaway(
      now_ms=0UL,
      new_session_uri=Bytes::make(@wire.max_goaway_uri_bytes + 1, 0),
    ),
  )
  assert_false(srv.local_goaway)
  assert_true(srv.send_goaway(now_ms=0xfffffffffffffffeUL, timeout_ms=5UL))
  assert_eq(srv.goaway_deadline_ms, Some(0xffffffffffffffffUL))
  assert_false(cli.peer_goaway_received())
  cli.on_control_msg(go)
  assert_true(cli.peer_goaway_received())
  assert_false(
    cli.send_request(
      0UL,
      SubscribeNamespace(request_id=0UL, prefix={ parts: [b"a"], }, params=[]),
    ),
  )
}
