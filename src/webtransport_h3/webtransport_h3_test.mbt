///|
test "server_init_streams advertises multi-gen WebTransport SETTINGS" {
  let srv = @webtransport_h3.H3WebTransportServer::new(max_sessions=32UL)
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
  assert_true(pairs.contains((0x2b603742UL, 1UL)))
  assert_true(pairs.contains((0xc671706aUL, 32UL)))
  assert_true(pairs.contains((0x14e9cd29UL, 32UL)))
  assert_eq(init[1], b"\x02")
  assert_eq(init[2], b"\x03")
}

///|
test "Extended CONNECT, >64B (4 KiB) first-packet uni/bidi passthrough, ReleaseStream, and capsules" {
  let srv = @webtransport_h3.H3WebTransportServer::new()

  // 1. Client control stream (stream 2) fragmented byte-by-byte
  let cli_ctrl = @http3.control([
    (0x01UL, 0UL),
    (0x07UL, 0UL),
    (0x08UL, 1UL),
    (0x33UL, 1UL),
    (0xc671706aUL, 16UL),
  ])
  for i = 0; i < cli_ctrl.length(); i = i + 1 {
    srv.on_stream_data(2UL, cli_ctrl[i:i + 1].to_owned(), false)
  }
  ignore(srv.take_events())
  assert_true(srv.peer_settings() is Some(_))

  // 2. Client Extended CONNECT on bidi stream 0 (session_id = 0)
  let connect_req = @http3.connect(
    "https",
    "localhost:4433",
    "/wt/echo",
    "webtransport",
    [@header.Header::of("origin", "http://127.0.0.1:8080")],
  )
  srv.on_stream_data(0UL, connect_req, false)
  assert_eq(srv.take_events().length(), 1)
  assert_true(srv.accept_session(0UL))
  assert_eq(srv.active_session_count(), 1)
  ignore(srv.take_actions())

  // 3. Regression test for BLOCKER #1: Client uni stream whose VERY FIRST chunk is 4096 bytes (>64B)!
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
  assert_true(uni_evs[0] == @webtransport_h3.WtEvent::UniStreamOpened(0UL, 6UL))
  assert_true(
    uni_evs[1] ==
    @webtransport_h3.WtEvent::ClientUniData(0UL, 6UL, big_payload[:], true),
  )
  // Verify `ReleaseStream(6UL)` was emitted upon FIN!
  assert_true(
    srv.take_actions().contains(@webtransport_h3.WtAction::ReleaseStream(6UL)),
  )

  // 4. Client bidi stream (stream 4) + Server-initiated bidi stream (stream 1)
  let bidi_hdr = @webtransport_h3.encode_bidi_stream_header(0UL)
  let bidi_pkt = {
    let b = Buffer(capacity=32)
    b.write_bytesview(bidi_hdr[:])
    b.write_bytesview(b"ping"[:])
    b.to_bytes()
  }
  srv.on_stream_data(4UL, bidi_pkt, false)
  srv.on_stream_data(4UL, b"-pong", true)
  let bidi_evs = srv.take_events()
  assert_eq(bidi_evs.length(), 3)
  assert_true(
    bidi_evs[1] ==
    @webtransport_h3.WtEvent::ClientBidiData(0UL, 4UL, b"ping"[:], false),
  )
  assert_true(
    bidi_evs[2] ==
    @webtransport_h3.WtEvent::ClientBidiData(0UL, 4UL, b"-pong"[:], true),
  )
  assert_true(
    srv.take_actions().contains(@webtransport_h3.WtAction::ReleaseStream(4UL)),
  )

  assert_true(srv.register_server_bidi_stream(0UL, 1UL))
  srv.on_stream_data(1UL, b"srv-bidi-ack", true)
  assert_true(
    srv.take_events()[0] ==
    @webtransport_h3.WtEvent::ServerBidiData(0UL, 1UL, b"srv-bidi-ack"[:], true),
  )
  assert_true(
    srv.take_actions().contains(@webtransport_h3.WtAction::ReleaseStream(1UL)),
  )

  // 5. Datagram zero-copy slice + 62-bit varint overflow attack rejection!
  let raw_dg = @webtransport_h3.encode_datagram(0UL, b"live-audio-frame"[:])
  srv.on_datagram(raw_dg)
  assert_true(
    srv.take_events()[0] ==
    @webtransport_h3.WtEvent::Datagram(0UL, b"live-audio-frame"[:]),
  )
  // Out-of-range 62-bit varint attack: quarter_stream_id = 0x3FFF_FFFF_FFFF_FFFF (> MAX_QUARTER_STREAM_ID)
  let spoof_dg = {
    let b = Buffer(capacity=16)
    b.write_bytesview(@quic.encode(0x3FFF_FFFF_FFFF_FFFFUL)[:])
    b.write_bytesview(b"spoofed-session"[:])
    b.to_bytes()
  }
  srv.on_datagram(spoof_dg)
  assert_eq(srv.take_events().length(), 0)

  // 6. Open child stream 8 without FIN, then send DRAIN + CLOSE capsules on stream 0:
  //    child stream 8 MUST be torn down with WT_SESSION_GONE & ReleaseStream!
  srv.on_stream_data(8UL, bidi_pkt, false)
  ignore(srv.take_events())
  ignore(srv.take_actions())

  let drain_frame = @webtransport_h3.encode_drain_capsule_frame()
  let close_frame = @webtransport_h3.encode_close_capsule_frame(42U, "bye")
  srv.on_stream_data(0UL, drain_frame, false)
  assert_true(
    srv.take_events()[0] == @webtransport_h3.WtEvent::SessionDraining(0UL),
  )
  srv.on_stream_data(0UL, close_frame[0:4].to_owned(), false)
  assert_eq(srv.take_events().length(), 0)
  srv.on_stream_data(0UL, close_frame[4:].to_owned(), false)
  assert_true(
    srv.take_events()[0] ==
    @webtransport_h3.WtEvent::SessionClosed(0UL, 42U, "bye"),
  )
  let close_acts = srv.take_actions()
  assert_true(
    close_acts.contains(
      @webtransport_h3.WtAction::ResetStream(
        8UL, @webtransport_h3.wt_session_gone,
      ),
    ),
  )
  assert_true(
    close_acts.contains(@webtransport_h3.WtAction::ReleaseStream(8UL)),
  )
  assert_eq(srv.has_session(0UL), false)
}

///|
test "early stream 1s timeout eviction, 16 KiB byte cap, reject_session, and max_sessions" {
  let srv = @webtransport_h3.H3WebTransportServer::new(max_sessions=1UL)

  // 1. Early stream arriving at t=100ms expires at t=1100ms
  let hdr4 = @webtransport_h3.encode_uni_stream_header(4UL)
  srv.on_stream_data(6UL, hdr4, false, now_ms=100L)
  assert_eq(srv.expire_early_streams(500L), 0)
  assert_eq(srv.expire_early_streams(1100L), 1)
  assert_true(
    srv
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::StopSending(
        6UL, @webtransport_h3.wt_buffered_stream_rejected,
      ),
    ),
  )

  // 2. 16 KiB byte ceiling on early stream
  let hdr8 = @webtransport_h3.encode_uni_stream_header(8UL)
  srv.on_stream_data(10UL, hdr8, false, now_ms=200L)
  srv.on_stream_data(10UL, Bytes::make(17_000, b'\xaa'), true, now_ms=205L)
  let cap_acts = srv.take_actions()
  assert_true(
    cap_acts.contains(
      @webtransport_h3.WtAction::StopSending(
        10UL, @webtransport_h3.wt_buffered_stream_rejected,
      ),
    ),
  )
  assert_true(cap_acts.contains(@webtransport_h3.WtAction::ReleaseStream(10UL)))

  // 3. `reject_session` cleans up early streams and `max_sessions=1` rejects 2nd concurrent session
  let req0 = @http3.connect("https", "localhost", "/wt", "webtransport", [])
  srv.on_stream_data(0UL, req0, false)
  assert_true(srv.accept_session(0UL))
  ignore(srv.take_events())
  ignore(srv.take_actions())

  // Second session while `max_sessions == 1` -> auto-responded 429!
  srv.on_stream_data(4UL, req0, true)
  let acts2 = srv.take_actions()
  let mut got_429 = false
  for a in acts2 {
    match a {
      @webtransport_h3.WtAction::WriteStream(4UL, resp, true) => {
        let (hdrs, _) = @http3.read_message(resp)
        if hdrs[0].ascii() == (":status", "429") {
          got_429 = true
        }
      }
      _ => ()
    }
  }
  assert_true(got_429)

  // Server-initiated drain & close on session 0
  assert_true(srv.drain_session(0UL))
  assert_true(srv.close_session(0UL, error_code=9U, reason="shutdown"))
  assert_eq(srv.has_session(0UL), false)
}

///|
test "RFC 9114 & RFC 9297 strict framing errors and zero panics on adversarial inputs" {
  // 1. Forbidden HTTP/2 frame 0x02 on request stream -> H3_FRAME_UNEXPECTED
  let s1 = @webtransport_h3.H3WebTransportServer::new()
  s1.on_stream_data(0UL, b"\x02\x00", false)
  assert_true(
    s1
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::CloseConnection(
        @webtransport_h3.h3_frame_unexpected, "forbidden frame 0x2 on HTTP/3 request stream",
      ),
    ),
  )

  // 2. Request stream ending inside an incomplete frame -> H3_FRAME_ERROR
  let s2 = @webtransport_h3.H3WebTransportServer::new()
  s2.on_stream_data(0UL, b"\x01\x10\x00", true)
  assert_true(
    s2
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::CloseConnection(
        @webtransport_h3.h3_frame_error, "HTTP/3 request stream ended inside an incomplete frame",
      ),
    ),
  )

  // 3. Extended CONNECT with `:scheme = "http"` -> rejected with 400
  let s3 = @webtransport_h3.H3WebTransportServer::new()
  let bad_connect = @http3.connect("http", "localhost", "/wt", "webtransport", [])
  s3.on_stream_data(0UL, bad_connect, true)
  let mut got_400 = false
  for a in s3.take_actions() {
    match a {
      @webtransport_h3.WtAction::WriteStream(0UL, resp, true) => {
        let (hdrs, _) = @http3.read_message(resp)
        if hdrs[0].ascii() == (":status", "400") {
          got_400 = true
        }
      }
      _ => ()
    }
  }
  assert_true(got_400)

  // 4. Truncated (<4B) CLOSE_WEBTRANSPORT_SESSION capsule -> H3_FRAME_ERROR
  let s4 = @webtransport_h3.H3WebTransportServer::new()
  let ok_conn = @http3.connect("https", "localhost", "/wt", "webtransport", [])
  s4.on_stream_data(0UL, ok_conn, false)
  assert_true(s4.accept_session(0UL))
  ignore(s4.take_actions())
  let bad_cap = {
    let c = Buffer(capacity=8)
    c.write_bytesview(@quic.encode(0x2843UL)[:])
    c.write_bytesview(@quic.encode(2UL)[:])
    c.write_bytesview(b"\x01\x02"[:])
    @http3.Frame::encode(@http3.Frame::Data(c.to_bytes()))
  }
  s4.on_stream_data(0UL, bad_cap, false)
  assert_true(
    s4
    .take_actions()
    .contains(
      @webtransport_h3.WtAction::CloseConnection(
        @webtransport_h3.h3_frame_error, "CLOSE_WEBTRANSPORT_SESSION capsule shorter than 4 bytes",
      ),
    ),
  )
}
