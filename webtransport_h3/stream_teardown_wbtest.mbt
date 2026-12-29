///|
test "split child headers, half-closed bidi and colliding uni streams retain the right parent" {
  let s = credit_server()
  let uni = encode_uni_stream_header(0UL)
  let bidi = encode_bidi_stream_header(0UL)
  for
    (sid, hdr) in [
      (6UL, uni),
      (134UL, uni),
      (262UL, encode_uni_stream_header(4UL)),
      (8UL, bidi),
    ] {
    s.on_stream_data(sid, hdr[:1].to_owned(), false)
    s.on_stream_data(sid, b"", false)
    s.on_stream_data(sid, hdr[1:].to_owned(), false)
  }
  let opened = s.take_events()
  assert_true(opened.contains(UniStreamOpened(0UL, 134UL)))
  assert_true(opened.contains(BidiStreamOpened(0UL, 8UL)))
  s.on_stream_data(8UL, b"a", true)
  s.on_stream_data(8UL, b"ignored", true)
  assert_true(s.take_events() == [ClientBidiData(0UL, 8UL, b"a"[:], true)])
  s.on_stream_reset(0UL, 0UL)
  let acts = s.take_actions()
  assert_true(acts.contains(StopSending(134UL, wt_session_gone)))
  assert_true(acts.contains(ResetStream(8UL, wt_session_gone)))
  assert_false(acts.contains(ReleaseStream(262UL)))
  s.on_stream_data(262UL, b"still open", true)
  assert_true(
    s.take_events().contains(ClientUniData(4UL, 262UL, b"still open"[:], true)),
  )
}

///|
test "critical stream FIN, decoder instruction and RESET have distinct connection errors" {
  for
    (kind, tail, fin, code) in [
      (b"\x02", b"\x20", true, h3_closed_critical_stream),
      (b"\x03", b"", true, h3_closed_critical_stream),
      (b"\x03", b"\x01", false, h3_qpack_decoder_stream_error),
    ] {
    let s = H3WebTransportServer::new()
    s.on_stream_data(2UL, kind, false)
    assert_false(s.is_closed())
    s.on_stream_data(2UL, tail, fin)
    assert_true(
      s.take_actions() is [CloseConnection(actual, _)] && actual == code,
    )
  }
  for kind in [b"\x00", b"\x02", b"\x03"] {
    let s = H3WebTransportServer::new()
    s.on_stream_data(2UL, kind, false)
    s.on_stream_reset(2UL, 0UL)
    s.on_stream_reset(2UL, 0UL)
    assert_true(
      s.take_actions() is [CloseConnection(code, _)] &&
      code == h3_closed_critical_stream,
    )
    assert_false(s.accept_session(0UL))
    assert_false(s.reject_session(0UL))
    assert_false(s.close_session(0UL))
    assert_false(s.drain_session(0UL))
    assert_false(s.send_wt_max_data(0UL, 1UL))
    assert_eq(s.expire_early_streams(1000L), 0)
    assert_eq(s.take_actions().length(), 0)
  }
}

///|
test "event and action queue limits preserve the terminal excessive load signal" {
  for events in [true, false] {
    let s = credit_server()
    for _ in 0..<default_max_queue {
      if events {
        s.on_datagram(b"\x00x")
      } else {
        assert_true(s.send_wt_max_data(0UL, 1UL))
      }
    }
    assert_false(s.is_closed())
    if events {
      s.on_datagram(b"\x00x")
    } else {
      ignore(s.send_wt_max_data(0UL, 2UL))
    }
    assert_true(s.is_closed())
    let a = s.take_actions()
    assert_true(
      a[a.length() - 1] is CloseConnection(code, _) && code == h3_excessive_load,
    )
    let e = s.take_events()
    assert_true(
      e[e.length() - 1] is ProtocolError(code, _) && code == h3_excessive_load,
    )
  }
}

///|
test "SETTINGS dispatch skips reset requests, preserves order and includes acceptance headers" {
  let s = H3WebTransportServer::new()
  let req = @http3.connect("https", "localhost", "/moq", "webtransport-h3", [
    @header.Header::of("origin", "https://example.org"),
  ])
  for sid in [0UL, 4UL, 8UL] {
    s.on_stream_data(sid, req, false)
  }
  s.on_stream_reset(4UL, 0UL)
  assert_eq(s.awaiting_settings_order, [0UL, 8UL])
  s.on_stream_data(
    2UL,
    @http3.control([(setting_h3_datagram, 1UL), (setting_wt_enabled, 1UL)]),
    false,
  )
  assert_true(
    s.take_events()
    is [
      PeerSettings(_),
      SessionRequest({ session_id: 0UL, .. }),
      SessionRequest({ session_id: 8UL, .. }),
    ],
  )
  let extra_headers = [@header.Header::of("x-server", "relay")]
  assert_true(s.accept_session(0UL, extra_headers~))
  assert_true(
    s
    .take_actions()
    .contains(
      WriteStream(0UL, @http3.response("200", extra_headers, b""), false),
    ),
  )
  assert_false(s.accept_session(8UL))
}
