///|
fn wt_test_pair(kind : UInt64, len : UInt64) -> Bytes {
  let b = Buffer()
  @quic.write(b, kind)
  @quic.write(b, len)
  b.to_bytes()
}

///|
fn wt_test_capsule(kind : UInt64, body : Bytes) -> Bytes {
  wt_test_pair(kind, body.length().to_uint64()) + body
}

///|
test "every split of a 16-byte extension frame header preserves the following DATA and FIN" {
  // Both fields deliberately use the widest QUIC representation.
  let header = b"\xc0\x00\x00\x00\x00\x00\x00\x21\xc0\x00\x00\x00\x00\x01\x00\x01"
  let body = Bytes::make(65537, b'\x1d')
  let tail = body + encode_drain_capsule_frame()
  for split in 1..<16 {
    let s = credit_server()
    s.on_stream_data(0UL, header[:split].to_owned(), false)
    s.on_stream_data(0UL, b"", false)
    assert_true(s.take_events().is_empty())
    s.on_stream_data(0UL, header[split:].to_owned() + tail, true)
    assert_true(
      s.take_events() == [SessionDraining(0UL), SessionClosed(0UL, 0U, "")],
    )
    assert_true(s.has_session(4UL))
    assert_false(s.is_closed())
  }
}

///|
test "short split DATA headers consume exactly their own bytes before a second frame" {
  let s = credit_server()
  let frame = encode_wt_varint_capsule_frame(capsule_wt_max_streams_uni, 512UL)
  s.on_stream_data(0UL, frame[:1].to_owned(), false)
  s.on_stream_data(
    0UL,
    frame[1:].to_owned() + encode_drain_capsule_frame(),
    false,
  )
  assert_true(
    s.take_events() ==
    [SessionMaxStreams(0UL, false, 512UL), SessionDraining(0UL)],
  )
}

///|
test "repeated stream cleanup at the guard limits consumes no extra slots" {
  let s = H3WebTransportServer::new()
  for i in 0..<max_ignored_streams {
    s.mark_ignored_stream(i.to_uint64() * 4UL + 2UL)
  }
  for i in 0..<max_closed_sessions {
    s.mark_session_terminated(i.to_uint64() * 4UL)
  }
  s.mark_ignored_stream(2UL)
  s.mark_session_terminated(0UL)
  assert_false(s.is_closed())
  assert_eq(s.ignored_streams.length(), max_ignored_streams)
  assert_eq(s.closed_sessions.length(), max_closed_sessions)
  s.mark_session_terminated(max_closed_sessions.to_uint64() * 4UL)
  assert_true(s.is_closed())
}

///|
test "MAX_STREAMS grants are monotonic and flow errors are confined to one session" {
  for
    (kind, bidi) in [
      (capsule_wt_max_streams_bidi, true),
      (capsule_wt_max_streams_uni, false),
    ] {
    let s = credit_server()
    for n in [512UL, MAX_WT_STREAMS] {
      s.on_stream_data(0UL, encode_wt_varint_capsule_frame(kind, n), false)
      assert_true(s.take_events() == [SessionMaxStreams(0UL, bidi, n)])
    }
    s.on_stream_data(0UL, encode_wt_varint_capsule_frame(kind, 512UL), false)
    assert_true(
      s.take_actions().contains(ResetStream(0UL, wt_flow_control_error)),
    )
    assert_false(s.has_session(0UL))
    assert_true(s.has_session(4UL))
    s.on_stream_data(
      4UL,
      encode_wt_varint_capsule_frame(kind, MAX_WT_STREAMS + 1UL),
      false,
    )
    assert_true(
      s.take_actions().contains(ResetStream(4UL, wt_flow_control_error)),
    )
    assert_false(s.is_closed())
  }
}

///|
test "malformed close, padding and flow-control payloads reset the session exactly once" {
  let close = capsule_close_wt_session
  let ok = wt_test_capsule(close, b"\x00\x00\x00\x07done")
  for
    (payload, expected) in [
      (wt_test_capsule(close, b"abc"), h3_message_error),
      (
        wt_test_capsule(close, Bytes::make(4 + MAX_CLOSE_REASON_BYTES + 1, 0)),
        h3_message_error,
      ),
      (ok + b"x", h3_message_error),
      (wt_test_capsule(capsule_wt_max_data, b"\x01\x02"), h3_message_error),
      (Bytes::make(max_capsule_bytes * 2 + 1, 0), h3_excessive_load),
    ] {
    let s = credit_server()
    s.on_stream_data(0UL, @http3.Frame::encode(Data(payload)), false)
    let actions = s.take_actions()
    assert_true(actions.contains(ResetStream(0UL, expected)))
    assert_true(actions.contains(StopSending(0UL, expected)))
    assert_true(s.take_events() is [SessionClosed(0UL, _, _)])
    assert_true(s.has_session(4UL))
  }
}

///|
test "large unknown capsules are skipped at either side of a DATA frame boundary" {
  let padding = wt_test_capsule(0x77UL, Bytes::make(max_capsule_bytes + 1, 0))
  let drain = wt_test_capsule(capsule_drain_wt_session, b"")
  for split in [0, padding.length() - 1] {
    let s = credit_server()
    s.on_stream_data(
      0UL,
      @http3.Frame::encode(Data(padding[:split].to_owned())),
      false,
    )
    assert_eq(s.take_events().length(), 0)
    s.on_stream_data(
      0UL,
      @http3.Frame::encode(Data(padding[split:].to_owned() + drain)),
      false,
    )
    assert_true(s.take_events() == [SessionDraining(0UL)])
    assert_true(s.has_session(0UL))
  }
}

///|
test "FIN distinguishes a complete CONNECT from each incomplete HTTP and capsule boundary" {
  for
    piece in [
      b"\x00", b"\x00\x04a", b"\x21\x05xy", b"\x00\x01\x40", b"\x00\x03\x20\x04a",
    ] {
    let s = credit_server()
    s.on_stream_data(6UL, encode_uni_stream_header(0UL), false)
    s.on_stream_data(0UL, piece, true)
    assert_false(s.has_session(0UL))
    assert_true(s.stream_get(6UL) is None)
    assert_true(
      s
      .take_events()
      .contains(
        ProtocolError(
          h3_frame_error, "WebTransport CONNECT stream ended mid-frame or mid-capsule",
        ),
      ),
    )
  }
  let srv = credit_server()
  let unknown = wt_test_capsule(256UL, b"skip")
  for i in 0..<unknown.length() {
    srv.on_stream_data(0UL, unknown[i:i + 1].to_owned(), false)
    srv.on_stream_data(0UL, b"", false)
  }
  srv.on_stream_data(0UL, b"", true)
  assert_true(srv.take_events() == [SessionClosed(0UL, 0U, "")])
  assert_true(srv.take_actions().contains(WriteStream(0UL, b"", true)))
  assert_true(srv.has_session(4UL))
}

///|
test "forbidden split frame and bytes following CLOSE trigger distinct actions" {
  let s = credit_server()
  s.on_stream_data(0UL, b"\x04", false)
  s.on_stream_data(0UL, b"\x00", false)
  assert_true(
    s.take_actions() is [CloseConnection(code, _)] &&
    code == h3_frame_unexpected,
  )
  let other = credit_server()
  let close = encode_close_capsule_frame(7U, "done")
  other.on_stream_data(0UL, close + encode_drain_capsule_frame(), false)
  assert_true(other.take_actions().contains(ResetStream(0UL, h3_message_error)))
  other.on_stream_data(4UL, close, false)
  other.on_stream_data(4UL, b"", true)
  assert_true(other.take_actions().contains(ReleaseStream(4UL)))
  assert_true(
    other.take_events() ==
    [SessionClosed(0UL, 7U, "done"), SessionClosed(4UL, 7U, "done")],
  )
  assert_false(other.is_closed())
}
