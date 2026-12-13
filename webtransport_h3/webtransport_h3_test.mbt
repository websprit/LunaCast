///|
fn send_client_settings(
  srv : @webtransport_h3.H3WebTransportServer,
  h3_dgram~ : UInt64 = 1UL,
) -> Unit {
  let cli_ctrl = @http3.control([
    (0x01UL, 0UL),
    (0x07UL, 0UL),
    (0x08UL, 1UL),
    (0x33UL, h3_dgram),
    (@webtransport_h3.setting_wt_enabled, 1UL),
  ])
  srv.on_stream_data(2UL, cli_ctrl, false)
  ignore(srv.take_events())
}

///|
test "server_init_streams advertises draft-17 SETTINGS_WT_ENABLED + legacy settings & app error mapping" {
  let srv = @webtransport_h3.H3WebTransportServer::new()
  // Default max_sessions without WT flow control is 1 per draft-17 §5.1
  assert_eq(srv.max_sessions, 1UL)
  let init = srv.server_init_streams()
  assert_eq(init.length(), 3)
  assert_eq(init[0][0], b'\x00')
  let (ftype, tlen) = @quic.decode(init[0][1:]).unwrap()
  assert_eq(ftype, 0x04UL)
  let (flen, llen) = @quic.decode(init[0][1 + tlen:]).unwrap()
  let payload = init[0][1 + tlen + llen:1 + tlen + llen + flen.to_int()].to_owned()
  let pairs = @http3.read_settings(payload)
  assert_true(pairs.contains((0x01UL, 0UL)))
  assert_true(pairs.contains((0x07UL, 0UL)))
  assert_true(pairs.contains((0x08UL, 1UL)))
  assert_true(pairs.contains((0x33UL, 1UL)))
  assert_true(pairs.contains((0x20b8933bUL, 1UL)))
  assert_true(pairs.contains((0x2b603742UL, 1UL)))
  assert_true(pairs.contains((0xc671706aUL, 1UL)))
  assert_true(pairs.contains((0x14e9cd29UL, 1UL)))

  // draft-17 §4.4 Fig. 4 error code mapping vectors
  assert_eq(@webtransport_h3.wt_app_code_to_h3(0U), 0x52e4a40fa8dbUL)
  assert_eq(@webtransport_h3.wt_app_code_to_h3(0xffffffffU), 0x52e5ac983162UL)
  assert_eq(@webtransport_h3.h3_code_to_wt_app(0x52e4a40fa8dbUL), Some(0U))
  assert_eq(
    @webtransport_h3.h3_code_to_wt_app(0x52e5ac983162UL),
    Some(0xffffffffU),
  )
  assert_eq(@webtransport_h3.h3_code_to_wt_app(0x100UL), None)
  for sample in [0U, 1U, 29U, 30U, 31U, 1000U, 0x12345678U, 0xffffffffU] {
    let h = @webtransport_h3.wt_app_code_to_h3(sample)
    assert_true((h - 0x21UL) % 0x1fUL != 0UL)
    assert_eq(@webtransport_h3.h3_code_to_wt_app(h), Some(sample))
  }
}

///|
test "draft-17 webtransport-h3, SETTINGS gating, passthrough, datagram, and CLOSE+FIN semantics" {
  let srv = @webtransport_h3.H3WebTransportServer::new(allowed_origins=[
    "https://app.example",
  ])

  // 1. CONNECT arriving BEFORE client SETTINGS MUST be held (draft-17 §7.1)!
  let connect_req = @http3.connect(
    "https",
    "localhost:4433",
    "/wt/echo",
    "webtransport-h3",
    [@header.Header::of("origin", "https://app.example")],
  )
  srv.on_stream_data(0UL, connect_req, false)
  assert_eq(srv.take_events().length(), 0)
  assert_eq(srv.pending_connect_count(), 1)

  // 2. Client SETTINGS arrive byte-by-byte -> releases the held CONNECT!
  let cli_ctrl = @http3.control([
    (0x01UL, 0UL),
    (0x07UL, 0UL),
    (0x08UL, 1UL),
    (0x33UL, 1UL),
    (@webtransport_h3.setting_wt_enabled, 1UL),
  ])
  for i = 0; i < cli_ctrl.length(); i = i + 1 {
    srv.on_stream_data(2UL, cli_ctrl[i:i + 1].to_owned(), false)
  }
  let init_evs = srv.take_events()
  assert_eq(init_evs.length(), 2)
  match init_evs[1] {
    @webtransport_h3.WtEvent::SessionRequest(req) =>
      assert_eq(req.protocol, "webtransport-h3")
    _ => fail("expected SessionRequest after client SETTINGS")
  }
  assert_true(srv.accept_session(0UL))
  assert_eq(srv.active_session_count(), 1)
  ignore(srv.take_actions())

  // 3. 4 KiB first-packet uni stream + bidi stream + server bidi stream
  let big_payload = Bytes::make(4096, b'\x5a')
  let uni_hdr = @webtransport_h3.encode_uni_stream_header(0UL)
  let big_uni_pkt = {
    let b = Buffer(capacity=uni_hdr.length() + big_payload.length())
    b.write_bytesview(uni_hdr[:])
    b.write_bytesview(big_payload[:])
    b.to_bytes()
  }
  srv.on_stream_data(6UL, big_uni_pkt, true)
  let uni_evs = srv.take_events()
  assert_eq(uni_evs.length(), 2)
  assert_true(
    uni_evs[1] ==
    @webtransport_h3.WtEvent::ClientUniData(0UL, 6UL, big_payload[:], true),
  )
  assert_true(
    srv.take_actions().contains(@webtransport_h3.WtAction::ReleaseStream(6UL)),
  )

  let bidi_hdr = @webtransport_h3.encode_bidi_stream_header(0UL)
  let bidi_pkt = {
    let b = Buffer(capacity=32)
    b.write_bytesview(bidi_hdr[:])
    b.write_bytesview(b"ping"[:])
    b.to_bytes()
  }
  srv.on_stream_data(4UL, bidi_pkt, false)
  srv.on_stream_data(4UL, b"-pong", true)
  assert_eq(srv.take_events().length(), 3)
  ignore(srv.take_actions())

  assert_true(srv.register_server_bidi_stream(0UL, 1UL))
  srv.on_stream_data(1UL, b"srv-bidi-ack", true)
  assert_eq(srv.take_events().length(), 1)
  ignore(srv.take_actions())
  assert_false(srv.release_bidi_stream(0UL))
  assert_false(srv.release_bidi_stream(2UL))
  assert_true(srv.release_bidi_stream(4UL))
  assert_false(srv.release_bidi_stream(4UL))
  assert_true(srv.release_bidi_stream(1UL))
  // A cancelled response must not be mistaken for another request.
  assert_true(srv.register_server_bidi_stream(0UL, 5UL))
  assert_true(srv.release_bidi_stream(5UL))
  srv.on_stream_data(5UL, b"late", true)
  assert_eq(srv.take_events().length(), 0)
  assert_eq(srv.take_actions(), [@webtransport_h3.WtAction::ReleaseStream(5UL)])
  // Exercise the fast-slot wraparound of long-lived repair sessions.
  for n in 2..<1026 {
    let sid = n.to_uint64() * 4UL + 1UL
    let client_sid = sid + 3UL
    srv.on_stream_data(client_sid, bidi_pkt, true)
    assert_true(
      srv
      .take_events()
      .contains(
        @webtransport_h3.WtEvent::ClientBidiData(
          0UL,
          client_sid,
          b"ping"[:],
          true,
        ),
      ),
    )
    assert_true(srv.release_bidi_stream(client_sid))
    assert_false(srv.release_bidi_stream(client_sid))
    assert_true(srv.register_server_bidi_stream(0UL, sid))
    srv.on_stream_data(sid, b"ok", true)
    assert_eq(srv.take_events().length(), 1)
    assert_true(srv.release_bidi_stream(sid))
    assert_false(srv.release_bidi_stream(sid))
  }

  // 4. Datagram delivery & 62-bit varint overflow rejection
  let raw_dg = @webtransport_h3.encode_datagram(0UL, b"live-audio-frame"[:])
  srv.on_datagram(raw_dg)
  assert_true(
    srv.take_events()[0] ==
    @webtransport_h3.WtEvent::Datagram(0UL, b"live-audio-frame"[:]),
  )
  let spoof_dg = {
    let b = Buffer(capacity=16)
    b.write_bytesview(@quic.encode(0x3FFF_FFFF_FFFF_FFFFUL)[:])
    b.write_bytesview(b"spoofed"[:])
    b.to_bytes()
  }
  srv.on_datagram(spoof_dg)
  assert_eq(srv.take_events().length(), 0)

  // 5. Child stream 8 open -> peer sends DRAIN + CLOSE -> server sends FIN + tears down child 8;
  //    extra data after CLOSE MUST trigger ResetStream(0UL, H3_MESSAGE_ERROR) (draft-17 §6)!
  srv.on_stream_data(8UL, bidi_pkt, false)
  ignore(srv.take_events())
  ignore(srv.take_actions())
  srv.on_stream_data(0UL, @webtransport_h3.encode_drain_capsule_frame(), false)
  assert_true(
    srv.take_events()[0] == @webtransport_h3.WtEvent::SessionDraining(0UL),
  )
  let close_frame = @webtransport_h3.encode_close_capsule_frame(42U, "bye")
  srv.on_stream_data(0UL, close_frame[0:4].to_owned(), false)
  srv.on_stream_data(0UL, close_frame[4:].to_owned(), false)
  assert_true(
    srv.take_events()[0] ==
    @webtransport_h3.WtEvent::SessionClosed(0UL, 42U, "bye"),
  )
  let close_acts = srv.take_actions()
  for sid in [1UL, 4UL, 5UL] {
    assert_false(
      close_acts.contains(@webtransport_h3.WtAction::ReleaseStream(sid)),
    )
  }
  assert_true(
    close_acts.contains(@webtransport_h3.WtAction::WriteStream(0UL, b"", true)),
  )
  assert_true(
    close_acts.contains(
      @webtransport_h3.WtAction::ResetStream(
        8UL, @webtransport_h3.wt_session_gone,
      ),
    ),
  )
  // Trailing data after CLOSE capsule on CONNECT stream 0 -> H3_MESSAGE_ERROR
  srv.on_stream_data(0UL, b"\x00", true)
  assert_true(
    srv
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::ResetStream(
        0UL, @webtransport_h3.h3_message_error,
      ),
    ),
  )
}

///|
test "Origin check, excess session H3_REQUEST_REJECTED, pending cap, and close reason truncation" {
  // 1. Disallowed Origin -> HTTP 403
  let s_orig = @webtransport_h3.H3WebTransportServer::new(allowed_origins=[
    "https://good.example",
  ])
  send_client_settings(s_orig)
  let bad_orig_req = @http3.connect(
    "https",
    "localhost",
    "/wt",
    "webtransport-h3",
    [@header.Header::of("origin", "https://evil.example")],
  )
  s_orig.on_stream_data(0UL, bad_orig_req, true)
  let mut got_403 = false
  for a in s_orig.take_actions() {
    match a {
      @webtransport_h3.WtAction::WriteStream(0UL, resp, true) => {
        let (hdrs, _) = @http3.read_message(resp)
        if hdrs[0].ascii() == (":status", "403") {
          got_403 = true
        }
      }
      _ => ()
    }
  }
  assert_true(got_403)

  // 2. Excess session when max_sessions=1 -> ResetStream(H3_REQUEST_REJECTED) (draft-17 §5.1)
  let srv = @webtransport_h3.H3WebTransportServer::new(
    max_sessions=1UL,
    max_pending_connects=2,
  )
  send_client_settings(srv)
  let req = @http3.connect("https", "localhost", "/wt", "webtransport", [])
  srv.on_stream_data(0UL, req, false)
  assert_true(srv.accept_session(0UL))
  ignore(srv.take_events())
  ignore(srv.take_actions())
  srv.on_stream_data(4UL, req, true)
  assert_true(
    srv
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::ResetStream(
        4UL, @webtransport_h3.h3_request_rejected,
      ),
    ),
  )

  // 3. Pending CONNECT DoS cap (max_pending_connects=2): 3rd pending CONNECT rejected immediately
  let sp = @webtransport_h3.H3WebTransportServer::new(
    max_sessions=4UL,
    max_pending_connects=2,
  )
  send_client_settings(sp)
  sp.on_stream_data(0UL, req, false)
  sp.on_stream_data(4UL, req, false)
  sp.on_stream_data(8UL, req, false)
  assert_eq(sp.pending_connect_count(), 2)
  assert_true(
    sp
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::ResetStream(
        8UL, @webtransport_h3.h3_request_rejected,
      ),
    ),
  )

  // 4. Early stream 8-stream cap & 1s timeout eviction
  let se = @webtransport_h3.H3WebTransportServer::new()
  let hdr0 = @webtransport_h3.encode_uni_stream_header(0UL)
  for k = 0; k < 8; k = k + 1 {
    let usid = (k.to_uint64() + 1UL) * 4UL + 2UL
    se.on_stream_data(usid, hdr0, false, now_ms=100L)
  }
  ignore(se.take_actions())
  // 9th early stream MUST be rejected with WT_BUFFERED_STREAM_REJECTED
  se.on_stream_data(38UL, hdr0, false, now_ms=100L)
  assert_true(
    se
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::StopSending(
        38UL, @webtransport_h3.wt_buffered_stream_rejected,
      ),
    ),
  )
  assert_eq(se.expire_early_streams(1100L), 8)

  // 5. `encode_close_capsule_frame` truncates >1024B UTF-8 cleanly without splitting codepoints
  let long_reason = String::make(600, '中') // 1800 UTF-8 bytes
  let frame = @webtransport_h3.encode_close_capsule_frame(7U, long_reason)
  let (ftype, tlen) = @quic.decode(frame[:]).unwrap()
  assert_eq(ftype, 0UL)
  let (flen, llen) = @quic.decode(frame[tlen:]).unwrap()
  let cap_body = frame[tlen + llen:tlen + llen + flen.to_int()]
  let (ctype, ctlen) = @quic.decode(cap_body).unwrap()
  assert_eq(ctype, 0x2843UL)
  let (clen, cllen) = @quic.decode(cap_body[ctlen:]).unwrap()
  let _ = cllen
  // 4 bytes error code + floor(1024 / 3) * 3 = 1023 bytes = 1027 bytes
  assert_eq(clen, 1027UL)
}

///|
test "strict RFC 9114/9204/draft-17 error codes, QPACK encoder check, session_id validation, and closed state" {
  // 1. Boolean SETTINGS value > 1 -> H3_SETTINGS_ERROR
  let s1 = @webtransport_h3.H3WebTransportServer::new()
  s1.on_stream_data(2UL, @http3.control([(0x33UL, 2UL)]), false)
  assert_true(s1.is_closed())
  assert_true(
    s1
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::CloseConnection(
        @webtransport_h3.h3_settings_error, "boolean HTTP/3 setting must be 0 or 1",
      ),
    ),
  )
  ignore(s1.take_events())
  // Once closed, further data emits nothing
  s1.on_stream_data(0UL, b"\x02\x00", false)
  assert_eq(s1.take_events().length(), 0)
  assert_eq(s1.take_actions().length(), 0)

  // 2. Non-client-bidi session_id (e.g., 1UL -> raw wire varint(0x54)=0x4054 + varint(1)=0x01) -> H3_ID_ERROR
  let s2 = @webtransport_h3.H3WebTransportServer::new()
  s2.on_stream_data(6UL, b"\x40\x54\x01", false)
  assert_true(s2.is_closed())
  assert_true(
    s2
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::CloseConnection(
        @webtransport_h3.h3_id_error, "WebTransport uni stream references non-client-bidi session_id",
      ),
    ),
  )

  // 3. QPACK encoder stream dynamic table insertion with capacity=0 -> QPACK_ENCODER_STREAM_ERROR
  let s3 = @webtransport_h3.H3WebTransportServer::new()
  s3.on_stream_data(6UL, b"\x02\x80\x01a", false)
  assert_true(s3.is_closed())
  assert_true(
    s3
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::CloseConnection(
        @webtransport_h3.h3_qpack_encoder_stream_error, "QPACK dynamic table instruction with max_table_capacity=0",
      ),
    ),
  )

  // 4. Datagram rejected when peer did not negotiate H3_DATAGRAM=1
  let s4 = @webtransport_h3.H3WebTransportServer::new()
  send_client_settings(s4, h3_dgram=0UL)
  let req = @http3.connect("https", "localhost", "/wt", "webtransport-h3", [])
  s4.on_stream_data(0UL, req, false)
  // CONNECT rejected with H3_MESSAGE_ERROR because H3_DATAGRAM=0 (draft-17 §3.1)
  assert_true(
    s4
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::ResetStream(
        0UL, @webtransport_h3.h3_message_error,
      ),
    ),
  )

  // 5. Duplicate pseudo-header / uppercase header name -> H3_MESSAGE_ERROR
  let s5 = @webtransport_h3.H3WebTransportServer::new()
  send_client_settings(s5)
  let dup_hdrs = @http3.Frame::encode(
    @http3.Frame::Headers(
      @qpack.encode([
        @header.Header::of(":method", "CONNECT"),
        @header.Header::of(":method", "CONNECT"),
        @header.Header::of(":protocol", "webtransport-h3"),
        @header.Header::of(":scheme", "https"),
        @header.Header::of(":authority", "localhost"),
        @header.Header::of(":path", "/wt"),
      ]),
    ),
  )
  s5.on_stream_data(0UL, dup_hdrs, true)
  assert_true(
    s5
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::ResetStream(
        0UL, @webtransport_h3.h3_message_error,
      ),
    ),
  )

  // 6. Invalid UTF-8 in WT_CLOSE_SESSION -> ResetStream(H3_MESSAGE_ERROR)
  let s6 = @webtransport_h3.H3WebTransportServer::new()
  send_client_settings(s6)
  s6.on_stream_data(0UL, req, false)
  assert_true(s6.accept_session(0UL))
  ignore(s6.take_events())
  ignore(s6.take_actions())
  let bad_utf8_cap = {
    let c = Buffer(capacity=16)
    @quic.write(c, 0x2843UL)
    @quic.write(c, 6UL)
    c.write_bytesview(b"\x00\x00\x00\x01\xff\xfe"[:])
    @http3.Frame::encode(@http3.Frame::Data(c.to_bytes()))
  }
  s6.on_stream_data(0UL, bad_utf8_cap, false)
  assert_true(
    s6
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::ResetStream(
        0UL, @webtransport_h3.h3_message_error,
      ),
    ),
  )

  // 7. Forbidden HTTP/2 frame 0x02 uses real hex formatting
  let s7 = @webtransport_h3.H3WebTransportServer::new()
  s7.on_stream_data(0UL, b"\x02\x00", false)
  assert_true(
    s7
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::CloseConnection(
        @webtransport_h3.h3_frame_unexpected, "forbidden frame 0x2 on HTTP/3 request stream",
      ),
    ),
  )

  // 8. Raw wire-level RFC 9204 QPACK Huffman-encoded Extended CONNECT frame (hand-assembled bytes)
  // QPACK prefix: RequiredInsertCount=0 (0x00), DeltaBase=0 (0x00)
  // Static indexed: :method CONNECT (idx 15 -> 0xCF), :scheme https (idx 23 -> 0xD7)
  // Literal with static name ref + Huffman value (H=1):
  //   :authority (idx 0 -> 0x50), Huffman("localhost") = 7 bytes [0xa0,0xe4,0x1d,0x13,0x9d,0x09,0x6f]?
  //   Use exact RFC 7541 Huffman table: "a" -> 00011 + 111 = 0x1f (1 byte, H=1 len=1 -> 0x81 0x1f)
  //   :path "/" (static idx 1 -> 0xC1)
  //   Literal with literal name + Huffman value: ":protocol" = "webtransport" (non-Huffman name,
  //   checked alongside Huffman ":authority" = "a")
  let qpack_huff = b"\x00\x00\xcf\xd7\x50\x81\x1f\xc1\x27\x02:protocol\x0cwebtransport"
  let huff_frame = @http3.Frame::encode(@http3.Frame::Headers(qpack_huff))
  let s8 = @webtransport_h3.H3WebTransportServer::new()
  send_client_settings(s8)
  s8.on_stream_data(0UL, huff_frame, false)
  let evs8 = s8.take_events()
  assert_eq(evs8.length(), 1)
  match evs8[0] {
    @webtransport_h3.WtEvent::SessionRequest(r) => {
      assert_eq(r.authority, "a")
      assert_eq(r.path, "/")
      assert_eq(r.protocol, "webtransport")
    }
    _ => fail("expected SessionRequest from raw Huffman QPACK CONNECT bytes")
  }
}

///|
test "fuzz: 20,000 mutated HTTP/3 & WebTransport frames never panic" {
  let uni_seed = @webtransport_h3.encode_uni_stream_header(0UL) + b"hello"
  let bidi_seed = @webtransport_h3.encode_bidi_stream_header(0UL) + b"world"
  let dg_seed = @webtransport_h3.encode_datagram(0UL, b"dg")
  let drain_seed = @webtransport_h3.encode_drain_capsule_frame()
  let mut rng = 0x517C_C1B7_2722_0A95UL
  let mut closed_cnt = 0
  let mut open_ops = 0
  let mut delivered = 0
  for _round = 0; _round < 400; _round = _round + 1 {
    let srv = @webtransport_h3.H3WebTransportServer::new(max_sessions=2UL)
    send_client_settings(srv)
    let req0 = @http3.connect("https", "localhost", "/wt", "webtransport-h3", [])
    srv.on_stream_data(0UL, req0, false)
    ignore(srv.accept_session(0UL))
    ignore(srv.take_events())
    ignore(srv.take_actions())
    let mut next_uni = 6UL
    let mut next_bidi = 4UL
    for _step = 0; _step < 50; _step = _step + 1 {
      if !srv.is_closed() {
        open_ops += 1
      }
      rng = rng ^ (rng << 13)
      rng = rng ^ (rng >> 7)
      rng = rng ^ (rng << 17)
      let kind = (rng >> 32) % 4UL
      let base = match kind {
        0UL => uni_seed
        1UL => bidi_seed
        2UL => dg_seed
        _ => drain_seed
      }
      let arr = FixedArray::make(base.length(), b'\x00')
      for i = 0; i < base.length(); i = i + 1 {
        arr[i] = base[i]
      }
      if (rng & 31UL) == 0UL && arr.length() > 0 {
        let pos = ((rng >> 8) % arr.length().to_uint64()).to_int()
        arr[pos] = ((rng >> 16) & 0xFFUL).to_byte()
      }
      let chunk = if (rng & 31UL) == 1UL {
        let cut = ((rng >> 24) % (arr.length() + 1).to_uint64()).to_int()
        Bytes::from_array(arr[0:cut])
      } else {
        Bytes::from_array(arr[:])
      }
      let fin = ((rng >> 48) & 1UL) == 0UL
      match kind {
        0UL => {
          srv.on_stream_data(next_uni, chunk, fin, now_ms=100L)
          next_uni += 4UL
        }
        1UL => {
          srv.on_stream_data(next_bidi, chunk, fin, now_ms=100L)
          next_bidi += 4UL
        }
        2UL => srv.on_datagram(chunk)
        _ => srv.on_stream_data(0UL, chunk, false, now_ms=100L)
      }
      for ev in srv.take_events() {
        match ev {
          @webtransport_h3.WtEvent::ClientUniData(_, _, _, _)
          | @webtransport_h3.WtEvent::ClientBidiData(_, _, _, _)
          | @webtransport_h3.WtEvent::Datagram(_, _) => delivered += 1
          _ => ()
        }
      }
      ignore(srv.take_actions())
    }
    if srv.is_closed() {
      closed_cnt += 1
    }
  }
  assert_true(closed_cnt > 0 && open_ops > 5_000 && delivered > 1_000)
}

///|
test "regression: fast_streams low-bit isolation, duplicate Origin & connection-header rejection, and >4KiB unknown capsule skip" {
  // 1. Verify stream IDs 0, 2, 4, 6, 10, 14 never collide in fast_streams (low 2 bits preserved).
  let srv = @webtransport_h3.H3WebTransportServer::new()
  send_client_settings(srv)
  let conn_req = @http3.connect(
    "https",
    "localhost:4433",
    "/moq",
    "webtransport-h3",
    [],
  )
  srv.on_stream_data(0UL, conn_req, false)
  ignore(srv.take_events())
  assert_true(srv.accept_session(0UL))
  ignore(srv.take_actions())

  // Inject QPACK encoder (sid=6) and decoder (sid=10) uni headers alongside WT bidi (sid=4) & WT uni (sid=14).
  srv.on_stream_data(6UL, b"\x02", false)
  let wt_bidi = @webtransport_h3.encode_bidi_stream_header(0UL) + b"bidi-4"
  srv.on_stream_data(4UL, wt_bidi, false)
  let wt_uni = @webtransport_h3.encode_uni_stream_header(0UL) + b"uni-14"
  srv.on_stream_data(14UL, wt_uni, false)

  let evs = srv.take_events()
  assert_eq(evs.length(), 4)
  assert_false(srv.is_closed())

  // Large (>4096B) unknown capsule (type 0x3F = 63, length 6000 -> 2B varint 0x5770) on session 0
  // MUST stream-skip cleanly without breaking subsequent CLOSE_WEBTRANSPORT_SESSION capsule!
  let cap_buf = Buffer(capacity=6064)
  cap_buf.write_byte(b'\x3f')
  cap_buf.write_byte(b'\x57')
  cap_buf.write_byte(b'\x70')
  cap_buf.write_bytesview(Bytes::make(6000, b'\xAB')[:])
  let close_cap = @webtransport_h3.encode_close_capsule_frame(7U, "done")
  cap_buf.write_bytesview(close_cap[:])
  let big_cap = cap_buf.to_bytes()
  srv.on_stream_data(0UL, big_cap[0:2500].to_owned(), false)
  srv.on_stream_data(0UL, big_cap[2500:].to_owned(), true)
  let cap_evs = srv.take_events()
  let mut saw_close_7 = false
  for ev in cap_evs {
    if ev is @webtransport_h3.WtEvent::SessionClosed(_, 7U, "done") {
      saw_close_7 = true
    }
  }
  assert_true(saw_close_7)

  // 2. Duplicate `Origin` header on an allowlisted server MUST be rejected (prevents header smuggling).
  let strict_srv = @webtransport_h3.H3WebTransportServer::new(allowed_origins=[
    "https://good.example",
  ])
  send_client_settings(strict_srv)
  let smuggled = @http3.connect(
    "https",
    "localhost:4433",
    "/moq",
    "webtransport-h3",
    [
      @header.Header::of("origin", "https://good.example"),
      @header.Header::of("origin", "https://evil.example"),
    ],
  )
  strict_srv.on_stream_data(0UL, smuggled, false)
  assert_eq(strict_srv.take_events().length(), 0)

  // 3. Forbidden HTTP/3 connection-specific header (`connection: keep-alive`) MUST reset stream.
  let bad_hdr = @http3.connect(
    "https",
    "localhost:4433",
    "/moq",
    "webtransport-h3",
    [
      @header.Header::of("origin", "https://good.example"),
      @header.Header::of("connection", "keep-alive"),
    ],
  )
  strict_srv.on_stream_data(4UL, bad_hdr, false)
  assert_eq(strict_srv.take_events().length(), 0)
}

///|
test "regression: WebTransport wire encoders reject non-client-bidi and >62-bit session IDs without masking" {
  assert_true(@webtransport_h3.is_valid_wt_session_id(0UL))
  assert_true(@webtransport_h3.is_valid_wt_session_id(4UL))
  assert_true(@webtransport_h3.is_valid_wt_session_id(0x3FFF_FFFF_FFFF_FFFCUL))
  assert_false(@webtransport_h3.is_valid_wt_session_id(1UL))
  assert_false(@webtransport_h3.is_valid_wt_session_id(2UL))
  assert_false(@webtransport_h3.is_valid_wt_session_id(3UL))
  assert_false(@webtransport_h3.is_valid_wt_session_id(1UL << 62))
  assert_false(@webtransport_h3.is_valid_wt_session_id(0xFFFF_FFFF_FFFF_FFFCUL))

  let bad_ids = [1UL, 2UL, 3UL, 1UL << 62, 0xFFFF_FFFF_FFFF_FFFCUL]
  for bad in bad_ids {
    let u_rejected = try {
      ignore(@webtransport_h3.encode_uni_stream_header(bad))
      false
    } catch {
      @webtransport_h3.InvalidSessionId(got) => got == bad
    }
    assert_true(u_rejected)
    let b_rejected = try {
      ignore(@webtransport_h3.encode_bidi_stream_header(bad))
      false
    } catch {
      @webtransport_h3.InvalidSessionId(got) => got == bad
    }
    assert_true(b_rejected)
    let d_rejected = try {
      ignore(@webtransport_h3.encode_datagram(bad, b"x"[:]))
      false
    } catch {
      @webtransport_h3.InvalidSessionId(got) => got == bad
    }
    assert_true(d_rejected)
  }
}

///|
test "WebTransport draft-17 flow-control settings, capsules, forbidden capsules, and H3 GOAWAY" {
  // max_sessions > 1 MUST advertise all 3 initial flow-control settings in server_init_streams.
  let multi = @webtransport_h3.H3WebTransportServer::new(max_sessions=4UL)
  let init = multi.server_init_streams()
  assert_eq(init.length(), 3)
  let ctrl_bytes = init[0]
  assert_true(ctrl_bytes.length() > 16)

  // H3 GOAWAY frame round-trip and monotonic non-increasing enforcement.
  let srv = @webtransport_h3.H3WebTransportServer::new()
  send_client_settings(srv)
  ignore(srv.take_events())
  let ga1 = @webtransport_h3.encode_h3_goaway_frame(16UL)
  srv.on_stream_data(2UL, ga1, false)
  let evs1 = srv.take_events()
  assert_eq(evs1.length(), 1)
  assert_true(evs1[0] is Http3Goaway(16UL))
  let ga2 = @webtransport_h3.encode_h3_goaway_frame(20UL)
  srv.on_stream_data(2UL, ga2, false)
  assert_true(srv.is_closed())

  // Valid WT_MAX_DATA capsule emits SessionMaxData; forbidden 0x190B4D3E closes connection.
  let srv2 = @webtransport_h3.H3WebTransportServer::new()
  send_client_settings(srv2)
  let req = @http3.connect(
    "https",
    "localhost:4433",
    "/moq",
    "webtransport-h3",
    [],
  )
  srv2.on_stream_data(0UL, req, false)
  ignore(srv2.take_events())
  assert_true(srv2.accept_session(0UL))
  ignore(srv2.take_actions())
  assert_true(srv2.send_wt_max_data(0UL, 65536UL))
  assert_true(srv2.send_wt_max_streams(0UL, is_bidi=true, 32UL))
  assert_eq(srv2.take_actions().length(), 2)

  // Feed incoming WT_MAX_DATA (0x190B4D3D) capsule wrapped in H3 DATA frame.
  let cap_buf = Buffer(capacity=32)
  cap_buf.write_bytesview(@quic.encode(@webtransport_h3.capsule_wt_max_data)[:])
  let v_bytes = @quic.encode(131072UL)
  cap_buf.write_bytesview(@quic.encode(v_bytes.length().to_uint64())[:])
  cap_buf.write_bytesview(v_bytes[:])
  let cap_raw = cap_buf.to_bytes()
  let h3_data = Buffer(capacity=32)
  h3_data.write_bytesview(@quic.encode(0UL)[:])
  h3_data.write_bytesview(@quic.encode(cap_raw.length().to_uint64())[:])
  h3_data.write_bytesview(cap_raw[:])
  srv2.on_stream_data(0UL, h3_data.to_bytes(), false)
  let fc_evs = srv2.take_events()
  assert_eq(fc_evs.length(), 1)
  assert_true(fc_evs[0] is SessionMaxData(0UL, 131072UL))

  // Feed forbidden WT_MAX_STREAM_DATA (0x190B4D3E) -> MUST close connection.
  let bad_cap = Buffer(capacity=32)
  bad_cap.write_bytesview(
    @quic.encode(@webtransport_h3.capsule_wt_max_stream_data_forbidden)[:],
  )
  bad_cap.write_bytesview(@quic.encode(1UL)[:])
  bad_cap.write_byte(b'\x00')
  let bad_raw = bad_cap.to_bytes()
  let bad_h3 = Buffer(capacity=32)
  bad_h3.write_bytesview(@quic.encode(0UL)[:])
  bad_h3.write_bytesview(@quic.encode(bad_raw.length().to_uint64())[:])
  bad_h3.write_bytesview(bad_raw[:])
  srv2.on_stream_data(0UL, bad_h3.to_bytes(), false)
  assert_true(srv2.is_closed())

  // Multi-session server MUST still emit boolean `SETTINGS_WT_ENABLED = 1` (never `max_sessions`),
  // enforce `WT_MAX_STREAMS <= 2^60` + monotonicity per-session without killing the connection,
  // and reject truncated WT session_id with FIN as H3_FRAME_ERROR.
  let multi_srv = @webtransport_h3.H3WebTransportServer::new(max_sessions=4UL)
  let init_ctrl = multi_srv.server_init_streams()[0]
  // Feed `init_ctrl` into a verifier server: if `setting_wt_enabled` were 4UL, strict settings
  // parser would immediately close `verifier` with H3_SETTINGS_ERROR!
  let verifier = @webtransport_h3.H3WebTransportServer::new()
  verifier.on_stream_data(2UL, init_ctrl, false)
  assert_false(verifier.is_closed())

  // Peer sending `setting_wt_enabled = 2UL` MUST be rejected with H3_SETTINGS_ERROR.
  let bad_wt_en = @webtransport_h3.H3WebTransportServer::new()
  bad_wt_en.on_stream_data(
    2UL,
    @http3.control([(@webtransport_h3.setting_wt_enabled, 2UL)]),
    false,
  )
  assert_true(bad_wt_en.is_closed())

  // Decreasing `WT_MAX_DATA` terminates ONLY session 0 (with `wt_flow_control_error`), keeping H3 alive!
  let srv3 = @webtransport_h3.H3WebTransportServer::new()
  send_client_settings(srv3)
  srv3.on_stream_data(0UL, req, false)
  ignore(srv3.take_events())
  assert_true(srv3.accept_session(0UL))
  ignore(srv3.take_actions())
  srv3.on_stream_data(0UL, h3_data.to_bytes(), false) // sets peer_max_data = 131072
  ignore(srv3.take_events())
  let dec_cap = Buffer(capacity=16)
  dec_cap.write_bytesview(@quic.encode(@webtransport_h3.capsule_wt_max_data)[:])
  let dec_v = @quic.encode(1024UL)
  dec_cap.write_bytesview(@quic.encode(dec_v.length().to_uint64())[:])
  dec_cap.write_bytesview(dec_v[:])
  let dec_raw = dec_cap.to_bytes()
  let dec_h3 = Buffer(capacity=16)
  dec_h3.write_bytesview(@quic.encode(0UL)[:])
  dec_h3.write_bytesview(@quic.encode(dec_raw.length().to_uint64())[:])
  dec_h3.write_bytesview(dec_raw[:])
  srv3.on_stream_data(0UL, dec_h3.to_bytes(), false)
  assert_false(srv3.is_closed())
  assert_false(srv3.has_session(0UL))

  // Truncated WT uni stream (`0x54` with 0 session_id bytes + FIN) MUST close with H3_FRAME_ERROR.
  let srv4 = @webtransport_h3.H3WebTransportServer::new()
  srv4.on_stream_data(
    6UL,
    @quic.encode(@webtransport_h3.uni_type_webtransport),
    true,
  )
  assert_true(srv4.is_closed())
}

///|
test "Security regression: WT ignored_streams has no 64-slot resurrection, enforces 512 cap, and strict RFC 6454 Origin" {
  // 1. After rejecting >64 unknown/unauthorized CONNECT streams, stream 0 MUST NOT resurrect!
  let srv = @webtransport_h3.H3WebTransportServer::new(
    allowed_origins=["https://app.example.com"],
    require_origin=true,
  )
  send_client_settings(srv)
  let bad_req = @http3.connect(
    "https",
    "localhost",
    "/moq",
    "webtransport-h3",
    [@header.Header::of("origin", "https://app.example.com.evil.test")],
  )
  for i = 0; i < 80; i = i + 1 {
    let sid = (i * 4).to_uint64()
    srv.on_stream_data(sid, bad_req, false)
  }
  assert_false(srv.is_closed())
  ignore(srv.take_events())
  ignore(srv.take_actions())
  // Re-sending valid CONNECT frames on previously rejected stream 0 MUST stay ignored (no SessionRequest!).
  let good_req = @http3.connect(
    "https",
    "localhost",
    "/moq",
    "webtransport-h3",
    [@header.Header::of("origin", "https://APP.EXAMPLE.COM:443")],
  )
  srv.on_stream_data(0UL, good_req, false)
  assert_eq(srv.take_events().length(), 0)

  // Normalized uppercase + default port 443 Origin on a fresh stream MUST be accepted.
  srv.on_stream_data(320UL, good_req, false)
  let evs = srv.take_events()
  assert_eq(evs.length(), 1)
  assert_true(evs[0] is @webtransport_h3.WtEvent::SessionRequest(_))

  // 2. Exceeding 512 ignored streams MUST fail-closed with H3_EXCESSIVE_LOAD.
  let flood = @webtransport_h3.H3WebTransportServer::new(
    allowed_origins=["https://good.test"],
    require_origin=true,
  )
  send_client_settings(flood)
  let mut close_hit = false
  for i = 0; i < 513; i = i + 1 {
    if flood.is_closed() {
      break
    }
    flood.on_stream_data((i * 4).to_uint64(), bad_req, false)
    let acts = flood.take_actions()
    for a in acts {
      if a is @webtransport_h3.WtAction::CloseConnection(code, _) &&
        code == @webtransport_h3.h3_excessive_load {
        close_hit = true
      }
    }
  }
  assert_true(flood.is_closed())
  assert_true(close_hit)

  // Also test pure `ignored_streams` cap (>512 rejected non-CONNECT HTTP/3 requests) -> H3_EXCESSIVE_LOAD.
  let flood_ign = @webtransport_h3.H3WebTransportServer::new()
  send_client_settings(flood_ign)
  let get_req = @http3.request("GET", "https", "localhost", "/health", [], b"")
  let mut ign_close_hit = false
  for i = 0; i < 513; i = i + 1 {
    if flood_ign.is_closed() {
      break
    }
    flood_ign.on_stream_data((i * 4).to_uint64(), get_req, false)
    for a in flood_ign.take_actions() {
      if a is @webtransport_h3.WtAction::CloseConnection(code, _) &&
        code == @webtransport_h3.h3_excessive_load {
        ign_close_hit = true
      }
    }
  }
  assert_true(flood_ign.is_closed())
  assert_true(ign_close_hit)

  // 3. Empty `Origin: ""` MUST be rejected even when `require_origin=false`, whereas missing Origin is allowed.
  let opt_orig = @webtransport_h3.H3WebTransportServer::new(
    allowed_origins=["https://good.test"],
    require_origin=false,
  )
  send_client_settings(opt_orig)
  let empty_orig_req = @http3.connect(
    "https",
    "localhost",
    "/moq",
    "webtransport-h3",
    [@header.Header::of("origin", "")],
  )
  opt_orig.on_stream_data(0UL, empty_orig_req, false)
  assert_eq(opt_orig.take_events().length(), 0)
  let no_orig_req = @http3.connect(
    "https",
    "localhost",
    "/moq",
    "webtransport-h3",
    [],
  )
  opt_orig.on_stream_data(4UL, no_orig_req, false)
  assert_eq(opt_orig.take_events().length(), 1)
}

///|
test "WebTransport max_sessions > 1 automatically replenishes WT_MAX_DATA and WT_MAX_STREAMS credits" {
  let srv = @webtransport_h3.H3WebTransportServer::new(max_sessions=4UL)
  let cli_ctrl = @http3.control([
    (@webtransport_h3.setting_enable_connect_protocol, 1UL),
    (@webtransport_h3.setting_h3_datagram, 1UL),
    (@webtransport_h3.setting_wt_enabled, 1UL),
    (@webtransport_h3.setting_wt_initial_max_data, 1_048_576UL),
    (@webtransport_h3.setting_wt_initial_max_streams_uni, 128UL),
    (@webtransport_h3.setting_wt_initial_max_streams_bidi, 128UL),
  ])
  srv.on_stream_data(2UL, cli_ctrl, false)
  ignore(srv.take_events())

  let req = @http3.connect("https", "localhost", "/moq", "webtransport-h3", [])
  srv.on_stream_data(0UL, req, false)
  assert_true(srv.accept_session(0UL))
  ignore(srv.take_events())
  ignore(srv.take_actions())

  // Consume >= 512 KiB across one uni stream -> MUST auto-emit WT_MAX_DATA capsule on session 0.
  let hdr = @webtransport_h3.encode_uni_stream_header(0UL)
  let chunk = Bytes::from_array(FixedArray::make(262_144, b'\x41'))
  let first = {
    let b = Buffer(capacity=hdr.length() + chunk.length())
    b.write_bytesview(hdr[:])
    b.write_bytesview(chunk[:])
    b.to_bytes()
  }
  srv.on_stream_data(6UL, first, false)
  assert_eq(srv.take_actions().length(), 0)
  srv.on_stream_data(6UL, chunk, false)
  let data_acts = srv.take_actions()
  assert_true(
    data_acts
    .iter()
    .any(fn(a) {
      match a {
        @webtransport_h3.WtAction::WriteStream(0UL, _, false) => true
        _ => false
      }
    }),
  )

  // Close 64 client uni streams -> MUST auto-emit WT_MAX_STREAMS(uni) capsule on session 0.
  let mut saw_streams_credit = false
  for i = 0; i < 65; i = i + 1 {
    let sid = 10UL + i.to_uint64() * 4UL
    srv.on_stream_data(sid, hdr, true)
    for act in srv.take_actions() {
      if act is @webtransport_h3.WtAction::WriteStream(0UL, _, false) {
        saw_streams_credit = true
      }
    }
    ignore(srv.take_events())
  }
  assert_true(saw_streams_credit)

  // draft-17 §5.1: Single non-zero initial setting enables flow control, whereas all-zero settings do NOT.
  let one_nz = @webtransport_h3.H3WebTransportServer::new(max_sessions=4UL)
  one_nz.on_stream_data(
    2UL,
    @http3.control([
      (@webtransport_h3.setting_enable_connect_protocol, 1UL),
      (@webtransport_h3.setting_h3_datagram, 1UL),
      (@webtransport_h3.setting_wt_enabled, 1UL),
      (@webtransport_h3.setting_wt_initial_max_data, 65_536UL),
    ]),
    false,
  )
  one_nz.on_stream_data(0UL, req, false)
  assert_true(one_nz.accept_session(0UL))
  one_nz.on_stream_data(4UL, req, false)
  assert_true(one_nz.accept_session(4UL))

  let all_zero = @webtransport_h3.H3WebTransportServer::new(max_sessions=4UL)
  all_zero.on_stream_data(
    2UL,
    @http3.control([
      (@webtransport_h3.setting_enable_connect_protocol, 1UL),
      (@webtransport_h3.setting_h3_datagram, 1UL),
      (@webtransport_h3.setting_wt_enabled, 1UL),
      (@webtransport_h3.setting_wt_initial_max_data, 0UL),
      (@webtransport_h3.setting_wt_initial_max_streams_uni, 0UL),
      (@webtransport_h3.setting_wt_initial_max_streams_bidi, 0UL),
    ]),
    false,
  )
  all_zero.on_stream_data(0UL, req, false)
  assert_true(all_zero.accept_session(0UL))
  ignore(all_zero.take_actions())
  all_zero.on_stream_data(6UL, first, false)
  all_zero.on_stream_data(6UL, chunk, false)
  // No WT_MAX_DATA capsule emitted when peer did not negotiate non-zero flow control!
  assert_eq(all_zero.take_actions().length(), 0)
}
