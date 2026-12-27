///|
test "legacy drain requires opt-in and the exact implementation on the control stream" {
  let legacy = @wire.BytesPair(
    @wire.setup_opt_moqt_implementation, b"imquic 0.0.3/alpha",
  )
  let modern = @wire.BytesPair(
    @wire.setup_opt_moqt_implementation, b"imquic 0.0.4",
  )
  assert_true(is_imquic_alpha([legacy]))
  assert_false(is_imquic_alpha([]))
  assert_false(is_imquic_alpha([modern]))
  assert_false(is_imquic_alpha([legacy, modern]))
  assert_false(is_imquic_alpha([modern, legacy]))
  let msg = @wire.encode_control_msg(
    Goaway(new_session_uri=b"", timeout_ms=20UL),
  )
  let other = @wire.encode_control_msg(Setup([]))
  assert_eq(msg, b"\x10\x02\x00\x14")
  assert_eq(drain_control(msg, false, true, 7UL), msg)
  assert_eq(drain_control(msg, true, false, 7UL), msg)
  assert_eq(drain_control(other, true, true, 7UL), other)
  assert_eq(drain_control(msg, true, true, 7UL), b"\x10\x03\x00\x14\x07")
  let uri = b"moqt://relay.example/long/path/for/a/session/that/uses/more/than/64/bytes"
  let update = @wire.encode_control_msg(
    Goaway(new_session_uri=uri, timeout_ms=70000UL),
  )
  let compat = drain_control(update, true, true, 129UL)
  let (len, n) = @wire.decode_varint(compat[1:]).unwrap()
  assert_eq(len.to_int() + 1 + n, compat.length())
  assert_eq(compat[1 + n:update.length()], update[1 + n:])
  assert_eq(@wire.decode_varint(compat[update.length():]), Some((129UL, 2)))
  assert_true((@wire.decode_control_msg(compat[:]) catch { _ => None }) is None)
}

///|
test "legacy GOAWAY option is off by default and rejects malformed flags" {
  assert_true(parse_cli_args([][:]) is Ok({ imquic_legacy_goaway: false, .. }))
  assert_true(
    parse_cli_args(["--imquic-legacy-goaway=true"][:])
    is Ok({ imquic_legacy_goaway: true, .. }),
  )
  assert_true(
    parse_cli_args(["--imquic-legacy-goaway=false"][:])
    is Ok({ imquic_legacy_goaway: false, .. }),
  )
  assert_true(parse_cli_args(["--imquic-legacy-goaway=maybe"][:]) is Err(_))
}
