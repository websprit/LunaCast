///|
test "origin normalization matches default ports, explicit IPv6 ports and rejects malformed authorities" {
  for
    raw in [
      "https://a b", "localhost", "ftp://box", "https://", "https://box/path", "https://[::1",
      "https://[]", "https://[::1]x", "https://[::1]:0", "http://foo]", "http://a:b:c",
      "https://:443", "http://x:00080", "http://x:", "http://x:123456", "http://x:65536",
      "http://x:xx",
    ] {
    assert_eq(wt_parse_origin_normalized(raw[:]), None, msg=raw)
  }
  assert_eq(
    wt_parse_origin_normalized("HTTP://EXAMPLE.NET"),
    Some(("http", "example.net", 80)),
  )
  let srv = H3WebTransportServer::new(allowed_origins=[
    "bad", "https://[2001:DB8::F]:443",
  ])
  assert_true(srv.is_origin_allowed(true, "HTTPS://[2001:db8::f]"))
  assert_false(srv.is_origin_allowed(true, "https://[2001:db8::f]:444"))
  let any = H3WebTransportServer::new(
    allowed_origins=["*"],
    require_origin=true,
  )
  assert_true(any.is_origin_allowed(true, "http://example.net:65535"))
  assert_false(any.is_origin_allowed(true, "https://user@host"))
  assert_false(any.is_origin_allowed(false, ""))
  assert_eq(h3_code_to_wt_app(WT_APP_ERR_FIRST + 30UL), None)
}

///|
fn request_headers(fields : Array[(String, String)]) -> Bytes {
  let headers = fields.map(p => @header.Header::of(p.0, p.1))
  @http3.Frame::encode(Headers(@qpack.encode(headers, huffman=false)))
}

///|
test "malformed pseudo headers and field octets reset just the HTTP request" {
  let verb = (":method", "CONNECT")
  let proto = (":protocol", "webtransport-h3")
  let scheme = (":scheme", "https")
  let authority = (":authority", "example.org")
  let path = (":path", "/moq")
  for
    fields in [
      [verb, verb],
      [scheme, scheme],
      [authority, authority],
      [path, path],
      [proto, proto],
      [(":unknown", "?")],
      [("x-data", "foo"), verb],
      [("X-Upper", "foo")],
      [("x-data", "line\r\n")],
      [path],
      [(":method", "GET"), proto],
      [verb, proto, scheme, authority],
    ] {
    let srv = H3WebTransportServer::new()
    srv.on_stream_data(0UL, request_headers(fields), false)
    assert_true(srv.take_actions().contains(ResetStream(0UL, h3_message_error)))
    assert_false(srv.is_closed())
    assert_eq(srv.pending_connect_count(), 0)
  }
  let invalid = H3WebTransportServer::new()
  invalid.on_stream_data(0UL, @http3.Frame::encode(Headers(b"\xff")), false)
  assert_true(
    invalid.take_actions() is [CloseConnection(code, _)] &&
    code == h3_qpack_decompression_failed,
  )
}

///|
test "HTTP request head budget is refunded after completion or reset, even on a slot collision" {
  let s = H3WebTransportServer::new(
    max_sessions=0UL,
    max_pending_connects=0,
    max_request_heads=0,
  )
  assert_eq(s.effective_max_sessions(), 1UL)
  assert_eq(s.max_sessions, 1UL)
  assert_eq(s.max_pending_connects, 1)
  assert_eq(s.max_request_heads, 1)
  let req = @http3.connect("https", "example.org", "/moq", "webtransport-h3", [])
  s.on_stream_data(0UL, req[:3].to_owned(), false)
  s.on_stream_data(4UL, req[:3].to_owned(), false)
  assert_true(s.take_actions().contains(ResetStream(4UL, h3_request_rejected)))
  assert_eq(s.request_head_count, 1)
  s.on_stream_data(0UL, req[3:].to_owned(), false)
  assert_eq(s.request_head_count, 0)
  assert_eq(s.pending_connect_count(), 1)
  for sid in [256UL, 8UL] {
    s.on_stream_data(sid, req[:3].to_owned(), false)
    assert_eq(s.request_head_count, 1)
    s.on_stream_reset(sid, 0UL)
    assert_eq(s.request_head_count, 0)
  }
  let insecure = @http3.connect(
    "http",
    "example.org",
    "/moq",
    "webtransport-h3",
    [],
  )
  let b = Buffer()
  @quic.write(b, h3_frame_headers)
  @quic.write(b, max_header_section_bytes.to_uint64() + 1UL)
  for (bytes, status) in [(insecure, "400"), (b.to_bytes(), "431")] {
    let srv = H3WebTransportServer::new()
    srv.on_stream_data(0UL, bytes, false)
    assert_true(
      srv
      .take_actions()
      .contains(WriteStream(0UL, @http3.response(status, [], b""), true)),
    )
    assert_eq(srv.pending_connect_count(), 0)
  }
}

///|
test "draft02 negotiation holds a fragmented CONNECT body until acceptance" {
  let s = H3WebTransportServer::new()
  s.on_datagram(b"\x00early")
  assert_eq(s.take_events().length(), 0)
  assert_true(s.peer_settings() is None)
  let req = @http3.connect("https", "localhost", "/moq", "webtransport", [
    @header.Header::of("sec-webtransport-http3-draft02", "1"),
  ])
  let data = encode_drain_capsule_frame()
  s.on_stream_data(0UL, req + data[:1].to_owned(), false)
  s.on_stream_data(0UL, data[1:].to_owned(), false)
  assert_eq(s.take_events().length(), 0)
  s.on_stream_data(
    2UL,
    @http3.control([
      (setting_h3_datagram, 1UL),
      (setting_enable_webtransport_draft02, 1UL),
    ]),
    false,
  )
  assert_true(
    s.peer_settings() is Some({ wt_draft02: true, wt_max_sessions: 1UL, .. }),
  )
  s.dispatch_pending_connect(0UL)
  assert_true(
    s.take_events() is [PeerSettings(_), SessionRequest({ draft02: true, .. })],
  )
  assert_true(s.accept_session(0UL))
  let expected = @http3.response(
    "200",
    [@header.Header::of("sec-webtransport-http3-draft", "draft02")],
    b"",
  )
  assert_true(s.take_actions().contains(WriteStream(0UL, expected, false)))
  assert_true(s.take_events() == [SessionDraining(0UL)])
}

///|
test "early payloads cannot outgrow the connection budget during or after classification" {
  let srv = H3WebTransportServer::new()
  let full = Bytes::make(max_early_bytes, 1)
  let hdr = encode_bidi_stream_header(0UL)
  srv.on_stream_data(4UL, hdr + full, false)
  assert_eq(srv.early_total_bytes, max_early_bytes)
  srv.on_stream_data(8UL, hdr + b"+", false)
  assert_true(
    srv.take_actions().contains(ResetStream(8UL, wt_buffered_stream_rejected)),
  )
  srv.on_stream_data(4UL, b"+", false)
  assert_eq(srv.early_total_bytes, 0)
  assert_true(
    srv.take_actions().contains(ResetStream(4UL, wt_buffered_stream_rejected)),
  )
  assert_false(srv.is_closed())
}

///|
test "pending CONNECT byte limit is independent of how headers and payload are split" {
  let req = @http3.connect("https", "localhost", "/moq", "webtransport-h3", [])
  let body = Bytes::make(max_capsule_bytes + 1, 1)
  for initial in [0, max_capsule_bytes, max_capsule_bytes + 1] {
    let srv = H3WebTransportServer::new()
    srv.on_stream_data(6UL, encode_uni_stream_header(0UL) + b"child", false)
    srv.on_stream_data(0UL, req + body[:initial].to_owned(), false)
    if initial < body.length() {
      assert_eq(srv.pending_connect_count(), 1)
      srv.on_stream_data(0UL, body[initial:].to_owned(), false)
    }
    assert_eq(srv.pending_connect_count(), 0)
    assert_eq(srv.early_total_bytes, 0)
    assert_eq(srv.awaiting_settings_order.length(), 0)
    assert_true(
      srv
      .take_actions()
      .contains(WriteStream(0UL, @http3.response("413", [], b""), true)),
    )
    assert_true(srv.is_session_terminated(0UL))
    assert_false(srv.is_closed())
  }
}
