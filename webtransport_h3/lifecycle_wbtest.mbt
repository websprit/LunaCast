///|
test "pending CONNECT reset and rejection discard children including late data" {
  let req = @http3.connect("https", "localhost", "/moq", "webtransport-h3", [])
  let uni = encode_uni_stream_header(0UL)
  let bidi = encode_bidi_stream_header(0UL)
  for reset in [true, false] {
    let srv = H3WebTransportServer::new()
    srv.on_stream_data(0UL, req, false)
    assert_eq(srv.pending_connect_count(), 1)
    assert_false(srv.accept_session(0UL))
    srv.on_stream_data(6UL, uni + b"one", false, now_ms=10L)
    srv.on_stream_data(4UL, bidi + b"two", false, now_ms=10L)
    assert_eq(srv.early_total_bytes, 6)
    srv.on_stream_reset(6UL, 9UL)
    assert_eq(srv.early_total_bytes, 3)
    if reset {
      srv.on_stream_reset(0UL, 8UL)
    } else {
      assert_true(srv.reject_session(0UL, status="403"))
    }
    assert_eq(srv.early_total_bytes, 0)
    assert_eq(srv.pending_connect_count(), 0)
    assert_false(srv.accept_session(0UL))
    assert_false(srv.reject_session(0UL))
    ignore(srv.take_actions())
    srv.on_stream_data(10UL, uni + b"late", false)
    srv.on_stream_data(8UL, bidi + b"later", false)
    let actions = srv.take_actions()
    assert_true(actions.contains(StopSending(10UL, wt_session_gone)))
    assert_true(actions.contains(ResetStream(8UL, wt_session_gone)))
    assert_eq(srv.early_total_bytes, 0)
    assert_eq(srv.expire_early_streams(5000L), 0)
    assert_false(srv.is_closed())
  }
}

///|
test "resets release active WT streams and close only their parent session" {
  let srv = credit_server()
  srv.on_stream_data(6UL, encode_uni_stream_header(0UL) + b"u", false)
  srv.on_stream_data(8UL, encode_bidi_stream_header(0UL) + b"b", false)
  assert_true(srv.register_server_bidi_stream(0UL, 1UL))
  assert_false(srv.register_server_bidi_stream(0UL, 2UL))
  ignore(srv.take_events())
  for sid in [6UL, 8UL, 1UL] {
    srv.on_stream_reset(sid, sid + 99UL)
    assert_true(srv.take_events() == [StreamReset(0UL, sid, sid + 99UL)])
    srv.on_stream_reset(sid, 0UL)
    assert_true(srv.take_events_if_any() is None)
  }
  assert_true(srv.register_server_bidi_stream(0UL, 257UL))
  srv.on_stream_reset(0UL, 0UL)
  assert_true(srv.take_events() == [SessionClosed(0UL, 0U, "connect reset")])
  assert_true(srv.take_actions().contains(ResetStream(257UL, wt_session_gone)))
  assert_false(srv.drain_session(0UL))
  assert_false(srv.close_session(0UL))
  assert_false(srv.register_server_bidi_stream(0UL, 5UL))
  assert_true(srv.has_session(4UL))
  srv.on_datagram(b"\x00late")
  srv.on_datagram(b"\x01here")
  assert_true(srv.take_events() == [Datagram(4UL, b"here"[:])])
  assert_true(srv.drain_session(4UL))
  assert_true(srv.send_wt_max_data(4UL, 2000000UL))
  assert_true(srv.send_wt_max_streams(4UL, is_bidi=true, 250UL))
  assert_true(srv.send_wt_max_streams(4UL, is_bidi=false, 250UL))
  assert_false(
    srv.send_wt_max_streams(4UL, is_bidi=false, MAX_WT_STREAMS + 1UL),
  )
  assert_true(srv.close_session(4UL, error_code=1U, reason="done"))
  assert_eq(srv.active_session_count(), 0)
  assert_false(srv.send_wt_max_data(4UL, 1UL))
  assert_false(srv.send_wt_max_streams(4UL, is_bidi=true, 1UL))
  assert_false(srv.is_closed())
}

///|
test "CONNECT losing the last session slot cannot reopen a child buffer" {
  let srv = H3WebTransportServer::new(max_sessions=1UL)
  srv.on_stream_data(
    2UL,
    @http3.control([
      (setting_enable_connect_protocol, 1UL),
      (setting_h3_datagram, 1UL),
      (setting_wt_enabled, 1UL),
    ]),
    false,
  )
  let req = @http3.connect("https", "localhost", "/moq", "webtransport-h3", [])
  srv.on_stream_data(0UL, req, false)
  srv.on_stream_data(4UL, req, false)
  assert_eq(srv.pending_connect_count(), 2)
  assert_true(srv.accept_session(0UL))
  assert_false(srv.accept_session(4UL))
  assert_eq(srv.pending_connect_count(), 0)
  srv.on_stream_data(6UL, encode_uni_stream_header(4UL) + b"stale", false)
  assert_true(srv.take_actions().contains(StopSending(6UL, wt_session_gone)))
  assert_eq(srv.early_total_bytes, 0)
  assert_true(srv.has_session(0UL))
}

///|
test "a delayed CONNECT releases each early stream in order and emits FIN once" {
  for bidi in [true, false] {
    for (empty, finish_early) in [(false, true), (false, false), (true, true)] {
      let srv = H3WebTransportServer::new()
      srv.on_stream_data(
        2UL,
        @http3.control([
          (setting_enable_connect_protocol, 1UL),
          (setting_h3_datagram, 1UL),
          (setting_wt_enabled, 1UL),
        ]),
        false,
      )
      let connect = @http3.connect(
        "https",
        "localhost",
        "/moq",
        "webtransport-h3",
        [],
      )
      srv.on_stream_data(0UL, connect, false)
      ignore(srv.take_events())
      let (sid, head) = if bidi {
        (4UL, encode_bidi_stream_header(0UL))
      } else {
        (6UL, encode_uni_stream_header(0UL))
      }
      if empty {
        srv.on_stream_data(sid, head, true)
      } else {
        srv.on_stream_data(sid, head + b"first", false)
        srv.on_stream_data(sid, b"second", finish_early)
      }
      assert_eq(srv.early_total_bytes, if empty { 0 } else { 11 })
      assert_true(srv.take_events_if_any() is None)
      assert_true(srv.accept_session(0UL))
      assert_eq(srv.early_total_bytes, 0)
      assert_true(srv.early_streams.is_empty())
      let expected : Array[WtEvent] = [
        if bidi {
          BidiStreamOpened(0UL, sid)
        } else {
          UniStreamOpened(0UL, sid)
        },
      ]
      let data = fn(bytes : Bytes, fin : Bool) -> WtEvent {
        if bidi {
          ClientBidiData(0UL, sid, bytes[:], fin)
        } else {
          ClientUniData(0UL, sid, bytes[:], fin)
        }
      }
      if empty {
        expected.push(data(b"", true))
      } else {
        expected.push(data(b"first", false))
        expected.push(data(b"second", finish_early))
      }
      assert_true(srv.take_events() == expected)
      if !finish_early {
        srv.on_stream_data(sid, b"last", true)
        assert_true(srv.take_events() == [data(b"last", true)])
      }
      assert_eq(srv.expire_early_streams(60000L), 0)
      assert_false(srv.accept_session(0UL))
      assert_true(srv.take_events_if_any() is None)
      assert_true(srv.has_session(0UL))
    }
  }
}
