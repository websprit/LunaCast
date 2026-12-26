///|
fn credit_server(max_sessions~ : UInt64 = 2UL) -> H3WebTransportServer raise {
  let srv = H3WebTransportServer::new(max_sessions~)
  srv.on_stream_data(
    2UL,
    @http3.control([
      (setting_enable_connect_protocol, 1UL),
      (setting_h3_datagram, 1UL),
      (setting_wt_enabled, 1UL),
      (setting_wt_initial_max_data, 1_048_576UL),
      (setting_wt_initial_max_streams_uni, 128UL),
      (setting_wt_initial_max_streams_bidi, 128UL),
    ]),
    false,
  )
  let req = @http3.connect("https", "localhost", "/moq", "webtransport-h3", [])
  for session in [0UL, 4UL] {
    srv.on_stream_data(session, req, false)
    assert_true(srv.accept_session(session))
    if max_sessions == 1UL {
      break
    }
  }
  ignore(srv.take_actions())
  ignore(srv.take_events())
  srv
}

///|
fn expect_credit(
  srv : H3WebTransportServer,
  session : UInt64,
  kind : UInt64,
  value : UInt64,
) -> Unit raise {
  guard srv.take_actions() is [WriteStream(id, data, false)] else {
    fail("expected one credit update on the CONNECT stream")
  }
  assert_eq(id, session)
  assert_eq(data, encode_wt_varint_capsule_frame(kind, value))
}

///|
test "WT_DATA_BLOCKED returns only newly consumed bytes on the affected session" {
  let srv = credit_server()
  let blocked = encode_wt_varint_capsule_frame(
    capsule_wt_data_blocked, 1_048_576UL,
  )
  srv.on_stream_data(6UL, encode_uni_stream_header(4UL), false)
  srv.on_stream_data(6UL, b"abc", false)
  srv.on_stream_data(0UL, blocked, false)
  assert_eq(srv.take_actions().length(), 0)
  srv.on_stream_data(4UL, blocked, false)
  expect_credit(srv, 4UL, capsule_wt_max_data, 1_048_579UL)
  srv.on_stream_data(4UL, blocked, false)
  assert_eq(srv.take_actions().length(), 0)
  srv.on_stream_data(6UL, b"x", false)
  srv.on_stream_data(4UL, blocked, false)
  expect_credit(srv, 4UL, capsule_wt_max_data, 1_048_580UL)
}

///|
test "WT_STREAMS_BLOCKED replenishes each direction once and only after FIN" {
  let srv = credit_server()
  let uni = encode_wt_varint_capsule_frame(
    capsule_wt_streams_blocked_uni, 128UL,
  )
  let bidi = encode_wt_varint_capsule_frame(
    capsule_wt_streams_blocked_bidi, 128UL,
  )
  srv.on_stream_data(6UL, encode_uni_stream_header(0UL), false)
  srv.on_stream_data(8UL, encode_bidi_stream_header(0UL), false)
  srv.on_stream_data(0UL, uni, false)
  srv.on_stream_data(0UL, bidi, false)
  assert_eq(srv.take_actions().length(), 0)
  srv.on_stream_data(6UL, b"", true)
  assert_true(srv.take_actions() is [ReleaseStream(6UL)])
  srv.on_stream_data(0UL, bidi, false)
  srv.on_stream_data(4UL, uni, false)
  srv.on_stream_data(0UL, uni, false)
  expect_credit(srv, 0UL, capsule_wt_max_streams_uni, 129UL)
  srv.on_stream_data(8UL, b"", true)
  srv.on_stream_data(0UL, uni, false)
  srv.on_stream_data(0UL, bidi, false)
  expect_credit(srv, 0UL, capsule_wt_max_streams_bidi, 129UL)
  srv.on_stream_data(0UL, bidi, false)
  assert_eq(srv.take_actions().length(), 0)
}

///|
test "WT bidi half-window grants credit on the 64th close" {
  let srv = credit_server()
  let hdr = encode_bidi_stream_header(4UL)
  for i in 0..<63 {
    srv.on_stream_data(8UL + i.to_uint64() * 4UL, hdr, true)
  }
  assert_eq(srv.take_actions().length(), 0)
  srv.on_stream_data(260UL, hdr, true)
  expect_credit(srv, 4UL, capsule_wt_max_streams_bidi, 192UL)
}

///|
test "single-session mode ignores blocked capsules even after consuming data" {
  let srv = credit_server(max_sessions=1UL)
  srv.on_stream_data(6UL, encode_uni_stream_header(0UL), false)
  srv.on_stream_data(6UL, b"abc", true)
  assert_true(srv.take_actions() is [ReleaseStream(6UL)])
  for kind in [capsule_wt_data_blocked, capsule_wt_streams_blocked_uni] {
    srv.on_stream_data(0UL, encode_wt_varint_capsule_frame(kind, 1UL), false)
  }
  assert_false(srv.is_closed())
  assert_eq(srv.take_actions().length(), 0)
}

///|
test "WT blocked credits saturate at the wire bounds without repeating the maximum" {
  let srv = credit_server()
  guard srv.stream_get(0UL) is Some(WtConnectActive(st)) else {
    fail("missing session")
  }
  // Preload counters to avoid sending exabytes of test traffic.
  st.local_rx_data_consumed = MAX_VARINT - 1UL
  st.local_closed_uni_streams = MAX_WT_STREAMS - 1UL
  st.local_closed_bidi_streams = MAX_WT_STREAMS - 1UL
  for
    (blocked, credit, cap) in [
      (capsule_wt_data_blocked, capsule_wt_max_data, MAX_VARINT),
      (
        capsule_wt_streams_blocked_uni,
        capsule_wt_max_streams_uni,
        MAX_WT_STREAMS,
      ),
      (
        capsule_wt_streams_blocked_bidi,
        capsule_wt_max_streams_bidi,
        MAX_WT_STREAMS,
      ),
    ] {
    let msg = encode_wt_varint_capsule_frame(blocked, cap - 1UL)
    srv.on_stream_data(0UL, msg, false)
    expect_credit(srv, 0UL, credit, cap)
    srv.on_stream_data(0UL, msg, false)
    assert_eq(srv.take_actions().length(), 0)
  }
}

///|
test "automatic WT grants saturate and never wrap after further traffic" {
  let srv = credit_server()
  guard srv.stream_get(0UL) is Some(WtConnectActive(st)) else {
    fail("missing session")
  }
  st.local_rx_data_consumed = MAX_VARINT - 1UL
  st.local_closed_uni_streams = MAX_WT_STREAMS - 2UL
  st.local_closed_bidi_streams = MAX_WT_STREAMS - 2UL
  srv.on_stream_data(6UL, encode_uni_stream_header(0UL), false)
  srv.on_stream_data(6UL, b"more", false)
  expect_credit(srv, 0UL, capsule_wt_max_data, MAX_VARINT)
  assert_eq(st.local_rx_data_consumed, MAX_VARINT)
  srv.on_stream_data(6UL, b"", true)
  let grant = encode_wt_varint_capsule_frame(
    capsule_wt_max_streams_uni,
    MAX_WT_STREAMS,
  )
  assert_true(
    srv.take_actions() == [WriteStream(0UL, grant, false), ReleaseStream(6UL)],
  )
  srv.on_stream_data(8UL, encode_bidi_stream_header(0UL), true)
  expect_credit(srv, 0UL, capsule_wt_max_streams_bidi, MAX_WT_STREAMS)
  for i in 0..<2 {
    srv.on_stream_data(
      10UL + 4UL * i.to_uint64(),
      encode_uni_stream_header(0UL),
      true,
    )
    srv.on_stream_data(
      12UL + 4UL * i.to_uint64(),
      encode_bidi_stream_header(0UL),
      true,
    )
  }
  assert_true(srv.take_actions() is [ReleaseStream(10UL), ReleaseStream(14UL)])
  assert_eq(st.local_closed_uni_streams, MAX_WT_STREAMS)
  assert_eq(st.local_closed_bidi_streams, MAX_WT_STREAMS)
}
