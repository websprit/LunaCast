///|
test "close reasons honor UTF-8 byte limits at scalar boundaries" {
  let reason = "Aé中🎥"
  let wire = b"A\xc3\xa9\xe4\xb8\xad\xf0\x9f\x8e\xa5"
  let lengths = [0, 1, 1, 3, 3, 3, 6, 6, 6, 6, 10]
  for limit, length in lengths {
    let bytes = utf8_encode_bounded(reason, limit)
    assert_eq(bytes, wire[:length].to_owned())
    assert_true(utf8_decode_strict(bytes[:]) is Some(_))
  }
  assert_eq(utf8_decode_strict(wire[:]), Some(reason))
  for
    invalid in [
      b"\xc0\x80", b"\xe0\x9f\x80", b"\xed\xa0\x80", b"\xf4\x90\x80\x80", b"\xc3",
      b"\xe4\xb8", b"\xf0\x9f\x8e", b"\xc3!", b"\xe4\xb8!", b"\xf0\x9f!\xa5",
    ] {
    assert_eq(utf8_decode_strict(invalid[:]), None)
  }
}

///|
test "HTTP/3 SETTINGS rejects duplicate, forbidden and incomplete pairs" {
  for
    (payload, expected) in [
      (b"\x01\x00\x01\x01", h3_settings_error),
      (b"\x02\x00", h3_settings_error),
      (b"\x05\x01", h3_settings_error),
      (b"\x01\x40", h3_frame_error),
    ] {
    guard decode_settings_strict(payload[:]) is Err((code, _)) else {
      fail("malformed SETTINGS accepted")
    }
    assert_eq(code, expected)
  }
}

///|
test "HTTP/3 rejects duplicate, forbidden and prematurely closed critical streams" {
  for
    (stream, duplicate, fin, expected) in [
      (b"\x00", true, false, h3_stream_creation_error),
      (b"\x01", false, false, h3_stream_creation_error),
      (b"\x02", true, false, h3_stream_creation_error),
      (b"\x03", true, false, h3_stream_creation_error),
      (b"\x03", false, true, h3_closed_critical_stream),
      (b"\x03\x00", false, false, h3_qpack_decoder_stream_error),
    ] {
    let server = H3WebTransportServer::new()
    server.on_stream_data(2UL, stream, fin)
    if duplicate {
      assert_false(
        server.take_actions().any(act => act is CloseConnection(_, _)),
      )
      server.on_stream_data(6UL, stream, false)
    }
    let actions = server.take_actions()
    assert_true(
      actions.any(act => act is CloseConnection(code, _) && code == expected),
    )
    guard server.take_events() is [ProtocolError(code, detail)] else {
      fail("critical stream failure must produce one protocol error")
    }
    assert_eq(code, expected)
    assert_false(detail.is_empty())
  }
}

///|
test "HTTP/3 control framing reports the wire error even when headers arrive in pieces" {
  for
    (body, fin, expected) in [
      (b"\x00\x00", false, h3_frame_unexpected),
      (b"\x07\x01\x00", false, h3_missing_settings),
      (b"\x04\x00\x04\x00", false, h3_frame_unexpected),
      (b"\x04\x00\x07\x00", false, h3_frame_error),
      (b"\x04\x00", true, h3_closed_critical_stream),
      (b"\x04\x80\x00\x40\x01", false, h3_excessive_load),
      (
        Bytes::make(max_control_buf_bytes + 1, b'\x00'),
        false,
        h3_excessive_load,
      ),
    ] {
    let server = H3WebTransportServer::new()
    server.on_stream_data(2UL, b"\x00", false)
    server.on_stream_data(2UL, body, fin)
    let events = server.take_events()
    assert_true(
      events.any(ev => ev is ProtocolError(code, _) && code == expected),
    )
    server.on_stream_data(2UL, b"\x04\x00", false)
    assert_true(server.take_events().is_empty())
  }
  let goaway = try {
    ignore(encode_h3_goaway_frame(MAX_VARINT + 1UL))
    false
  } catch {
    InvalidSessionId(id) => id == MAX_VARINT + 1UL
  }
  assert_true(goaway)
}
