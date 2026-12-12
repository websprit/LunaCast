///|
fn track(name : Bytes) -> @wire.FullTrackName {
  { track_ns: { parts: [b"room1", b"alice"], }, name, }
}

///|
/// Control stream IDs: client-initiated uni = 2, server-initiated uni = 3.
fn ctrl_sid(s : @session.MoqtSession) -> UInt64 {
  match s.role {
    Client => 2UL
    Server => 3UL
  }
}

///|
fn noop(_c : @wire.ObjectChunk) -> Unit {
  ()
}

///|
/// Deliver `from`'s queued actions to `to`; returns the actions for inspection.
fn pump(
  from : @session.MoqtSession,
  to : @session.MoqtSession,
) -> Array[@session.SessionAction] {
  let acts = from.take_actions()
  for a in acts {
    match a {
      WriteControl(b) =>
        to.on_uni_stream_data(ctrl_sid(from), b[:], false, noop)
      WriteStream(sid, b, fin) => to.on_bidi_stream_data(sid, b[:], fin)
      ResetStream(sid, _) => to.on_stream_reset(sid)
      StopSending(sid, _) => to.on_stop_sending(sid)
      _ => ()
    }
  }
  acts
}

///|
fn handshake(
  cli : @session.MoqtSession,
  srv : @session.MoqtSession,
) -> Unit raise {
  let cs = cli.build_setup()
  for i = 0; i < cs.length(); i = i + 1 {
    srv.on_uni_stream_data(2UL, cs[i:i + 1], false, noop)
  }
  let ss = srv.build_setup()
  for i = 0; i < ss.length(); i = i + 1 {
    cli.on_uni_stream_data(3UL, ss[i:i + 1], false, noop)
  }
  assert_eq(srv.state(), Established)
  assert_eq(cli.state(), Established)
}

///|
fn subscribe(
  cli : @session.MoqtSession,
  srv : @session.MoqtSession,
  sid : UInt64,
  track_alias : UInt64,
) -> Unit raise {
  let rid = cli.next_request_id()
  let msg : @wire.ControlMsg = Subscribe(
    request_id=rid,
    track=track(b"video"),
    params=[],
  )
  assert_true(cli.send_request(sid, msg))
  ignore(pump(cli, srv))
  assert_eq(srv.take_events(), [RequestReceived(stream_id=sid, msg~)])
  assert_true(srv.respond_subscribe_ok(sid, track_alias))
  ignore(pump(srv, cli))
  ignore(cli.take_events())
  assert_true(cli.has_rx_track_alias(track_alias))
}

///|
fn subgroup_bytes(track_alias : UInt64, payloads : Array[Bytes]) -> Bytes raise {
  let w = @wire.SubgroupWriter::new({
    has_properties: false,
    subgroup_id_mode: Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x80',
  })
  let b = Buffer()
  w.write_header(b)
  for i = 0; i < payloads.length(); i = i + 1 {
    w.write_object(b, i.to_uint64(), b""[:], payloads[i][:])
  }
  b.to_bytes()
}

///|
test "subscribe, data, update, PUBLISH_DONE and bidirectional close" {
  let cli = @session.MoqtSession::new(Client)
  let srv = @session.MoqtSession::new(Server, max_request_updates=1UL)
  handshake(cli, srv)
  match cli.take_events() {
    [SetupComplete(opts)] =>
      assert_true(
        opts.contains(IntPair(@wire.setup_opt_max_request_updates, 1UL)),
      )
    _ => fail("expected SetupComplete")
  }
  ignore(srv.take_events())
  subscribe(cli, srv, 0UL, 7UL)
  // Objects on server uni stream 7; FIN arrives in its own empty chunk.
  let got : Array[Bytes] = []
  cli.on_uni_stream_data(7UL, subgroup_bytes(7UL, [b"idr", b"p"])[:], false, fn(
    c,
  ) {
    got.push(c.data.to_owned())
  })
  cli.on_uni_stream_data(7UL, b""[:], true, noop)
  assert_eq(got, [b"idr", b"p"])
  assert_eq(cli.take_events(), [
    SubgroupHeaderReceived(stream_id=7UL, hdr={
      has_properties: false,
      subgroup_id_mode: Zero,
      end_of_group: true,
      default_priority: false,
      first_object: true,
      track_alias: 7UL,
      group_id: 1UL,
      subgroup_id: 0UL,
      priority: b'\x80',
    }),
    SubgroupFinished(
      stream_id=7UL,
      track_alias=7UL,
      group_id=1UL,
      subgroup_id=0UL,
      last_object_id=Some(1UL),
      end_of_group=true,
    ),
  ])
  assert_true(cli.take_actions().contains(ReleaseStream(7UL)))
  // REQUEST_UPDATE consumes Request ID 2; the peer allows one outstanding update.
  let p : Array[@wire.MessageParam] = [
    { ptype: @wire.param_subscriber_priority, value: U8(b'\x01'), },
  ]
  assert_eq(cli.send_request_update(0UL, p), Some(2UL))
  assert_eq(cli.send_request_update(0UL, p), None)
  ignore(pump(cli, srv))
  assert_eq(srv.take_events(), [
    RequestUpdateReceived(stream_id=0UL, request_id=2UL, params=p),
  ])
  assert_true(srv.respond_ok(0UL))
  ignore(pump(srv, cli))
  match cli.take_events() {
    [ResponseReceived(stream_id=0UL, msg=RequestOk(..))] => ()
    _ => fail("expected REQUEST_OK for the update")
  }
  // PUBLISH_DONE + FIN from the publisher completes the request on both sides.
  assert_true(srv.send_publish_done(0UL, 2UL, 1UL))
  ignore(pump(srv, cli))
  match cli.take_events() {
    [
      StreamMessage(msg=PublishDone(..), ..),
      RequestClosed(stream_id=0UL, complete=true),
    ] => ()
    _ => fail("expected PUBLISH_DONE then a complete close")
  }
  assert_false(cli.has_rx_track_alias(7UL))
  ignore(pump(cli, srv))
  assert_eq(srv.take_events(), [RequestClosed(stream_id=0UL, complete=true)])
  assert_false(srv.has_tx_track_alias(7UL))
  assert_eq(srv.open_request_streams(), 0)
  assert_eq(cli.open_request_streams(), 0)
}

///|
test "rejected request: peer FIN after REQUEST_ERROR does not fail the session" {
  let cli = @session.MoqtSession::new(Client)
  let srv = @session.MoqtSession::new(Server)
  handshake(cli, srv)
  ignore(cli.take_events())
  ignore(srv.take_events())
  let f : @wire.ControlMsg = Fetch(request_id=0UL, track=track(b"video"), params=[])
  assert_true(cli.send_request(4UL, f))
  ignore(pump(cli, srv))
  ignore(srv.take_events())
  assert_true(
    srv.respond_error(4UL, @wire.req_err_does_not_exist, reason=b"nope"),
  )
  ignore(pump(srv, cli))
  match cli.take_events() {
    [
      ResponseReceived(msg=RequestError(..), ..),
      RequestClosed(stream_id=4UL, complete=false),
    ] => ()
    _ => fail("expected REQUEST_ERROR then an incomplete close")
  }
  ignore(pump(cli, srv))
  assert_eq(srv.state(), Established)
  assert_eq(srv.take_events(), [RequestClosed(stream_id=4UL, complete=false)])
  assert_eq(srv.open_request_streams(), 0)
}

///|
test "Request ID rules: parity, duplicates, out-of-order arrival, update limit" {
  let srv = @session.MoqtSession::new(Server, max_request_updates=1UL)
  let cli = @session.MoqtSession::new(Client)
  handshake(cli, srv)
  let sub = fn(rid : UInt64) raise {
    @wire.encode_control_msg(
      Subscribe(request_id=rid, track=track(b"v"), params=[]),
    )
  }
  // Request 4 arrives before request 0: both accepted.
  srv.on_bidi_stream_data(4UL, sub(4UL)[:], false)
  srv.on_bidi_stream_data(0UL, sub(0UL)[:], false)
  assert_eq(srv.state(), Established)
  // Two REQUEST_UPDATEs exceed MAX_REQUEST_UPDATES = 1.
  srv.on_bidi_stream_data(
    0UL,
    @wire.encode_control_msg(RequestUpdate(request_id=2UL, params=[]))[:],
    false,
  )
  assert_eq(srv.state(), Established)
  srv.on_bidi_stream_data(
    0UL,
    @wire.encode_control_msg(RequestUpdate(request_id=6UL, params=[]))[:],
    false,
  )
  assert_eq(srv.state(), Closed(@wire.err_too_many_request_updates))
  // Duplicate Request ID.
  let s2 = @session.MoqtSession::new(Server)
  handshake(@session.MoqtSession::new(Client), s2)
  s2.on_bidi_stream_data(0UL, sub(0UL)[:], false)
  s2.on_bidi_stream_data(4UL, sub(0UL)[:], false)
  assert_eq(s2.state(), Closed(@wire.err_invalid_request_id))
  // Odd Request ID from a client.
  let s3 = @session.MoqtSession::new(Server)
  handshake(@session.MoqtSession::new(Client), s3)
  s3.on_bidi_stream_data(0UL, sub(1UL)[:], false)
  assert_eq(s3.state(), Closed(@wire.err_invalid_request_id))
}

///|
test "unknown Track Alias data is dropped, not fatal (§3.1.3.1)" {
  let cli = @session.MoqtSession::new(Client, max_data_streams=1)
  let srv = @session.MoqtSession::new(Server)
  handshake(cli, srv)
  ignore(cli.take_events())
  ignore(srv.take_events())
  let bytes = subgroup_bytes(99UL, [b"x"])
  // Header in draft-23 vi64: type 0x58 (1B), alias 99 (1B), group 0 (1B), priority (1B) = 4 bytes.
  cli.on_uni_stream_data(7UL, bytes[0:3], false, noop)
  assert_eq(cli.take_actions(), [])
  cli.on_uni_stream_data(7UL, bytes[3:4], false, noop)
  assert_eq(cli.take_actions(), [StopSending(7UL, @wire.reset_cancelled)])
  cli.on_uni_stream_data(7UL, bytes[4:], false, noop)
  cli.on_uni_stream_data(7UL, b""[:], true, noop)
  assert_eq(cli.take_actions(), [ReleaseStream(7UL)])
  assert_eq(cli.dropped_streams(), 1UL)
  let dg = Buffer()
  @wire.encode_object_datagram(dg, {
    track_alias: 99UL,
    group_id: 0UL,
    object_id: 0UL,
    priority: None,
    end_of_group: false,
    status: None,
    properties: b""[:],
    payload: b"x"[:],
  })
  let mut delivered = 0
  cli.on_datagram(dg.to_bytes()[:], fn(_c) { delivered += 1 })
  assert_eq(delivered, 0)
  assert_eq(cli.dropped_datagrams(), 1UL)
  // Data stream cap: the second concurrent stream is shed with EXCESSIVE_LOAD.
  subscribe(cli, srv, 0UL, 7UL)
  cli.on_uni_stream_data(11UL, subgroup_bytes(7UL, [b"a"])[:], false, noop)
  cli.on_uni_stream_data(15UL, subgroup_bytes(7UL, [b"b"])[:], false, noop)
  assert_eq(cli.take_actions(), [StopSending(15UL, @wire.reset_excessive_load)])
  assert_eq(cli.active_data_streams(), 1)
  assert_eq(cli.state(), Established)
}

///|
test "GOAWAY: auto-rejection, GOAWAY_TIMEOUT, duplicates and role rules" {
  let cli = @session.MoqtSession::new(Client)
  let srv = @session.MoqtSession::new(Server)
  handshake(cli, srv)
  ignore(cli.take_events())
  ignore(srv.take_events())
  assert_true(
    srv.send_goaway(now_ms=0UL, new_session_uri=b"moqt://n2", timeout_ms=100UL),
  )
  let acts = pump(srv, cli)
  assert_eq(cli.take_events(), [
    GoawayReceived(new_session_uri=b"moqt://n2", timeout_ms=100UL),
  ])
  let sub : @wire.ControlMsg = Subscribe(request_id=0UL, track=track(b"v"), params=[])
  assert_false(cli.send_request(0UL, sub))
  // A request sent anyway is rejected with GOING_AWAY.
  srv.on_bidi_stream_data(0UL, @wire.encode_control_msg(sub)[:], false)
  match srv.take_actions() {
    [WriteStream(0UL, b, true)] =>
      match @wire.decode_control_msg(b[:]) {
        Some((RequestError(error_code~, ..), _)) =>
          assert_eq(error_code, @wire.req_err_going_away)
        _ => fail("expected REQUEST_ERROR")
      }
    _ => fail("expected a rejection")
  }
  srv.on_timer(50UL)
  assert_eq(srv.state(), Established)
  srv.on_timer(150UL)
  assert_eq(srv.state(), Closed(@wire.err_goaway_timeout))
  // Duplicate GOAWAY on the control stream.
  match acts {
    [WriteControl(ga)] => {
      cli.on_uni_stream_data(3UL, ga[:], false, noop)
      assert_eq(cli.state(), Closed(@wire.err_unexpected_message))
    }
    _ => fail("expected one control write")
  }
  // A client GOAWAY with a New Session URI is a ROLE_VIOLATION.
  let s2 = @session.MoqtSession::new(Server)
  handshake(@session.MoqtSession::new(Client), s2)
  s2.on_uni_stream_data(
    2UL,
    @wire.encode_control_msg(Goaway(new_session_uri=b"x", timeout_ms=0UL))[:],
    false,
    noop,
  )
  assert_eq(s2.state(), Closed(@wire.err_role_violation))
}

///|
test "control and request stream message placement" {
  let mk = fn() raise {
    let s = @session.MoqtSession::new(Server)
    handshake(@session.MoqtSession::new(Client), s)
    s
  }
  let s1 = mk()
  s1.on_uni_stream_data(
    2UL,
    @wire.encode_control_msg(
      Subscribe(request_id=0UL, track=track(b"v"), params=[]),
    )[:],
    false,
    noop,
  )
  assert_eq(s1.state(), Closed(@wire.err_unexpected_message))
  let s2 = mk()
  s2.on_uni_stream_data(2UL, b""[:], true, noop)
  assert_eq(s2.state(), Closed(@wire.err_closed_control_stream))
  let s3 = mk()
  s3.on_stream_reset(2UL)
  assert_eq(s3.state(), Closed(@wire.err_closed_control_stream))
  let s4 = mk()
  s4.on_uni_stream_data(
    2UL,
    @session.MoqtSession::new(Client).build_setup()[:],
    false,
    noop,
  )
  assert_eq(s4.state(), Closed(@wire.err_unexpected_message))
  let s5 = mk()
  s5.on_bidi_stream_data(
    0UL,
    @wire.encode_control_msg(
      SubscribeOk(track_alias=1UL, params=[], track_properties=[]),
    )[:],
    false,
  )
  assert_eq(s5.state(), Closed(@wire.err_unexpected_message))
  // Request before SETUP (§6.3): buffered by default and replayed once SETUP arrives;
  // when `buffer_before_setup=false`, the stream is reset while the session survives.
  let s6_buf = @session.MoqtSession::new(Server)
  s6_buf.on_bidi_stream_data(
    0UL,
    @wire.encode_control_msg(
      Subscribe(request_id=0UL, track=track(b"v"), params=[]),
    )[:],
    false,
  )
  assert_eq(s6_buf.take_actions(), [])
  assert_eq(s6_buf.state(), AwaitingSetup)
  s6_buf.on_uni_stream_data(
    2UL,
    @session.MoqtSession::new(Client).build_setup()[:],
    false,
    noop,
  )
  assert_eq(s6_buf.state(), Established)
  assert_eq(s6_buf.take_events().length(), 2) // SetupComplete + RequestReceived

  // Resetting a pre-SETUP buffered stream MUST purge its queued chunks so SETUP never replays it!
  let s6_rst = @session.MoqtSession::new(Server)
  s6_rst.on_bidi_stream_data(
    0UL,
    @wire.encode_control_msg(
      Subscribe(request_id=0UL, track=track(b"v"), params=[]),
    )[:],
    false,
  )
  s6_rst.on_stream_reset(0UL)
  s6_rst.on_uni_stream_data(
    2UL,
    @session.MoqtSession::new(Client).build_setup()[:],
    false,
    noop,
  )
  assert_eq(s6_rst.state(), Established)
  assert_eq(s6_rst.take_events().length(), 1) // Only SetupComplete, no ghost RequestReceived!

  // Overflowing pre-SETUP budget on an already-buffered stream MUST purge prior chunks of that stream!
  let s6_ovf = @session.MoqtSession::new(Server, max_request_buffer_bytes=32)
  let big_sub = @wire.encode_control_msg(
    Subscribe(request_id=0UL, track=track(b"v"), params=[]),
  )
  s6_ovf.on_bidi_stream_data(0UL, big_sub[:4], false)
  s6_ovf.on_bidi_stream_data(0UL, Bytes::make(40, b'\x00')[:], true)
  assert_true(
    s6_ovf.take_actions().contains(ResetStream(0UL, @wire.reset_excessive_load)),
  )
  s6_ovf.on_uni_stream_data(
    2UL,
    @session.MoqtSession::new(Client).build_setup()[:],
    false,
    noop,
  )
  assert_eq(s6_ovf.state(), Established)
  assert_eq(s6_ovf.take_events().length(), 1) // Only SetupComplete!

  let s6 = @session.MoqtSession::new(Server, buffer_before_setup=false)
  s6.on_bidi_stream_data(
    0UL,
    @wire.encode_control_msg(
      Subscribe(request_id=0UL, track=track(b"v"), params=[]),
    )[:],
    false,
  )
  assert_eq(s6.take_actions(), [
    ResetStream(0UL, @wire.reset_excessive_load),
    StopSending(0UL, @wire.reset_excessive_load),
  ])
  assert_eq(s6.state(), AwaitingSetup)
}

///|
test "request reassembly budget resets the offending stream" {
  let srv = @session.MoqtSession::new(Server, max_request_buffer_bytes=1000)
  handshake(@session.MoqtSession::new(Client), srv)
  ignore(srv.take_actions())
  // SUBSCRIBE declaring a 60000-byte body (3-byte vi64 C0 EA 60), 400 body bytes so far (404B).
  let partial = Buffer()
  partial.write_bytesview(b"\x03\xC0\xEA\x60"[:])
  partial.write_bytesview(Bytes::make(400, b'\x00')[:])
  let p = partial.to_bytes()
  srv.on_bidi_stream_data(0UL, p[:], false)
  srv.on_bidi_stream_data(4UL, p[:], false)
  assert_eq(srv.request_buffered_bytes(), 808)
  srv.on_bidi_stream_data(8UL, p[:], false)
  assert_eq(srv.take_actions(), [
    ResetStream(8UL, @wire.reset_excessive_load),
    StopSending(8UL, @wire.reset_excessive_load),
    ReleaseStream(8UL),
  ])
  assert_eq(srv.request_buffered_bytes(), 808)
  assert_eq(srv.state(), Established)
}

///|
test "SETUP option rules: PATH and MAX_CONTROL_MESSAGE_SIZE" {
  // PATH over WebTransport is rejected by the server.
  let s1 = @session.MoqtSession::new(Server)
  s1.on_uni_stream_data(
    2UL,
    @wire.encode_control_msg(Setup([BytesPair(@wire.setup_opt_path, b"/x")]))[:],
    false,
    noop,
  )
  assert_eq(s1.state(), Closed(@wire.err_invalid_path))
  // A client must not receive PATH from the server.
  let c1 = @session.MoqtSession::new(Client, transport=NativeQuic)
  c1.on_uni_stream_data(
    3UL,
    @wire.encode_control_msg(Setup([BytesPair(@wire.setup_opt_path, b"/x")]))[:],
    false,
    noop,
  )
  assert_eq(c1.state(), Closed(@wire.err_invalid_path))
  // Native QUIC client PATH is accepted.
  let c2 = @session.MoqtSession::new(Client, transport=NativeQuic)
  let s2 = @session.MoqtSession::new(Server, transport=NativeQuic)
  s2.on_uni_stream_data(
    2UL,
    c2.build_setup(extra_options=[BytesPair(@wire.setup_opt_path, b"/live")])[:],
    false,
    noop,
  )
  assert_eq(s2.state(), Established)
  // MAX_CONTROL_MESSAGE_SIZE below 65535 is malformed.
  let s3 = @session.MoqtSession::new(Server)
  s3.on_uni_stream_data(
    2UL,
    @wire.encode_control_msg(
      Setup([BytesPair(@wire.setup_opt_max_control_message_size, b"\x40\x10")]),
    )[:],
    false,
    noop,
  )
  assert_eq(s3.state(), Closed(@wire.err_malformed_key_value))
}

///|
test "FETCH response stream decodes with the requested group order" {
  let cli = @session.MoqtSession::new(Client)
  let srv = @session.MoqtSession::new(Server)
  handshake(cli, srv)
  ignore(cli.take_events())
  ignore(srv.take_events())
  let f : @wire.ControlMsg = Fetch(request_id=0UL, track=track(b"video"), params=[
    { ptype: @wire.param_group_order, value: U8(b'\x02'), },
  ])
  assert_true(cli.send_request(0UL, f))
  ignore(pump(cli, srv))
  ignore(srv.take_events())
  assert_true(srv.respond_ok(0UL))
  ignore(pump(srv, cli))
  ignore(cli.take_events())
  let b = Buffer()
  @wire.encode_fetch_header(b, 0UL)
  let w = @wire.FetchWriter::new(descending=true)
  w.write_object(b, 9UL, Some(0UL), 0UL, b'\x10', b""[:], b"g9"[:])
  w.write_object(b, 4UL, Some(0UL), 0UL, b'\x10', b""[:], b"g4"[:])
  let groups : Array[UInt64] = []
  cli.on_uni_stream_data(7UL, b.to_bytes()[:], true, fn(c) {
    groups.push(c.group_id)
  })
  assert_eq(groups, [9UL, 4UL])
  assert_eq(cli.take_events(), [FetchFinished(stream_id=7UL, request_id=0UL)])
  // FETCH_HEADER for an unknown request is dropped.
  let b2 = Buffer()
  @wire.encode_fetch_header(b2, 98UL)
  cli.on_uni_stream_data(11UL, b2.to_bytes()[:], false, noop)
  assert_true(
    cli.take_actions().contains(StopSending(11UL, @wire.reset_cancelled)),
  )
  assert_eq(cli.state(), Established)
}

///|
test "undrained event queue closes the session instead of growing" {
  let srv = @session.MoqtSession::new(Server, max_pending=2)
  let cli = @session.MoqtSession::new(Client)
  handshake(cli, srv)
  let sub = fn(rid : UInt64) raise {
    @wire.encode_control_msg(
      Subscribe(request_id=rid, track=track(b"v"), params=[]),
    )
  }
  srv.on_bidi_stream_data(0UL, sub(0UL)[:], false)
  srv.on_bidi_stream_data(4UL, sub(2UL)[:], false)
  assert_eq(srv.state(), Closed(@wire.err_internal_error))
}

///|
fn next_rand(s : Ref[UInt64]) -> UInt64 {
  let mut x = s.val
  x = x ^ (x << 13)
  x = x ^ (x >> 7)
  x = x ^ (x << 17)
  s.val = x
  x
}

///|
fn mutate(s : Ref[UInt64], base : Bytes) -> Bytes {
  let b = FixedArray::make(base.length(), b'\x00')
  for j = 0; j < base.length(); j = j + 1 {
    b[j] = base[j]
  }
  // One input in sixteen gets a random byte flip and a random truncation.
  if (next_rand(s) & 15UL) == 0UL && b.length() > 0 {
    let pos = (next_rand(s) % b.length().to_uint64()).to_int()
    b[pos] = (next_rand(s) & 0xFFUL).to_byte()
    let cut = (next_rand(s) % (b.length() + 1).to_uint64()).to_int()
    return Bytes::from_array(b[0:cut])
  }
  Bytes::from_array(b[:])
}

///|
test "fuzz: mostly-valid and mutated stream traffic never panics" {
  let s = Ref(0x2545_F491_4F6C_DD1DUL)
  let mut closed = 0
  let mut ops_while_open = 0
  let mut delivered = 0
  for _round = 0; _round < 400; _round = _round + 1 {
    let srv = @session.MoqtSession::new(Server, max_pending=256)
    let cli = @session.MoqtSession::new(Client)
    handshake(cli, srv)
    // A PUBLISH registers Track Alias 7 so data and datagrams reach the object callback.
    srv.on_bidi_stream_data(
      0UL,
      @wire.encode_control_msg(
        Publish(
          request_id=0UL,
          track=track(b"cam"),
          track_alias=7UL,
          params=[],
          track_properties=[],
        ),
      )[:],
      false,
    )
    let mut next_sid = 4UL
    let mut next_rid = 2UL
    let alive : Array[UInt64] = []
    let mut next_uni = 6UL
    for _op = 0; _op < 50; _op = _op + 1 {
      if srv.state() == Established {
        ops_while_open += 1
      }
      match next_rand(s) % 5UL {
        0UL => {
          let req = @wire.encode_control_msg(
            Subscribe(request_id=next_rid, track=track(b"v"), params=[]),
          )
          let fin = (next_rand(s) & 7UL) == 0UL
          srv.on_bidi_stream_data(next_sid, mutate(s, req)[:], fin)
          if !fin {
            alive.push(next_sid)
          }
          next_sid += 4UL
          next_rid += 2UL
        }
        1UL =>
          if alive.length() > 0 {
            let sid = alive[(next_rand(s) % alive.length().to_uint64()).to_int()]
            let upd = @wire.encode_control_msg(
              RequestUpdate(request_id=next_rid, params=[]),
            )
            srv.on_bidi_stream_data(sid, mutate(s, upd)[:], false)
            next_rid += 2UL
          }
        2UL => {
          let data = subgroup_bytes(7UL, [b"abc", b"de"])
          let m = mutate(s, data)
          let split = (next_rand(s) % (m.length() + 1).to_uint64()).to_int()
          srv.on_uni_stream_data(next_uni, m[0:split], false, fn(_c) {
            delivered += 1
          })
          srv.on_uni_stream_data(next_uni, m[split:], true, fn(_c) {
            delivered += 1
          })
          next_uni += 4UL
        }
        3UL => {
          let dg = Buffer()
          @wire.encode_object_datagram(dg, {
            track_alias: 5UL + next_rand(s) % 4UL,
            group_id: 1UL,
            object_id: next_rand(s) % 3UL,
            priority: None,
            end_of_group: false,
            status: None,
            properties: b""[:],
            payload: b"pp"[:],
          })
          srv.on_datagram(mutate(s, dg.to_bytes())[:], fn(_c) { delivered += 1 })
        }
        _ =>
          if alive.length() > 0 {
            let i = (next_rand(s) % alive.length().to_uint64()).to_int()
            srv.on_stream_reset(alive.remove(i))
          }
      }
      ignore(srv.take_events())
      ignore(srv.take_actions())
    }
    if srv.state() is Closed(_) {
      closed += 1
    }
  }
  // Mutations close some sessions; without mutations the only closures observed are
  // TOO_MANY_REQUEST_UPDATES from the generator exceeding the advertised limit.
  assert_true(closed > 0)
  assert_true(ops_while_open > 10_000)
  assert_true(delivered > 1_000)
}

///|
test "regression: ref-counted shared tx_alias, FirstObjectId>0 SubgroupFinished, >1024 IdWindow, and duplicate Setup option" {
  let cli = @session.MoqtSession::new(Client, max_request_streams=16)
  let srv = @session.MoqtSession::new(Server, max_request_streams=16)
  handshake(cli, srv)
  ignore(cli.take_events())
  ignore(srv.take_events())

  // 1. Two concurrent subscriptions for the SAME track share `tx_alias = 7` on `srv`.
  //    Closing subscription 0 MUST NOT revoke `tx_alias = 7` while subscription 4 remains live!
  subscribe(cli, srv, 0UL, 7UL)
  let rid2 = cli.next_request_id()
  assert_true(
    cli.send_request(
      4UL,
      Subscribe(request_id=rid2, track=track(b"video"), params=[]),
    ),
  )
  ignore(pump(cli, srv))
  ignore(srv.take_events())
  assert_true(srv.respond_subscribe_ok(4UL, 7UL))
  ignore(pump(srv, cli))
  ignore(cli.take_events())

  assert_true(cli.finish_stream(0UL))
  assert_true(srv.finish_stream(0UL))
  ignore(pump(cli, srv))
  ignore(pump(srv, cli))
  ignore(srv.take_events())
  ignore(cli.take_events())
  // `tx_alias = 7` MUST still be claimed by `srv` for subscription 4 (binding a different track to 7 fails)!
  let rid3 = cli.next_request_id()
  assert_true(
    cli.send_request(
      8UL,
      Subscribe(request_id=rid3, track=track(b"audio"), params=[]),
    ),
  )
  ignore(pump(cli, srv))
  ignore(srv.take_events())
  assert_false(srv.respond_subscribe_ok(8UL, 7UL))

  // 2. FirstObjectId mode where first object has `object_id = 5` MUST report `subgroup_id == 5` in `SubgroupFinished`!
  let fhdr : @wire.SubgroupHeader = {
    has_properties: false,
    subgroup_id_mode: FirstObjectId,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 7UL,
    group_id: 3UL,
    subgroup_id: 5UL,
    priority: b'\x80',
  }
  let fbuf = Buffer()
  let fw = @wire.SubgroupWriter::new(fhdr)
  fw.write_header(fbuf)
  fw.write_object(fbuf, 5UL, b""[:], b"obj5"[:])
  cli.on_uni_stream_data(7UL, fbuf.to_bytes()[:], true, noop)
  let mut saw_sg5 = false
  for ev in cli.take_events() {
    if ev is @session.SubgroupFinished(subgroup_id=5UL, end_of_group=true, ..) {
      saw_sg5 = true
    }
  }
  assert_true(saw_sg5)

  // 3. Peer Request ID jump across 2000 slots (> old 1024-bit window, within 8192-bit window) succeeds!
  let hi_cli = @session.MoqtSession::new(Client)
  let hi_srv = @session.MoqtSession::new(Server)
  handshake(hi_cli, hi_srv)
  let hi_sub = try! @wire.encode_control_msg(
    Subscribe(request_id=4000UL, track=track(b"video"), params=[]),
  )
  hi_srv.on_bidi_stream_data(0UL, hi_sub[:], false)
  let lo_sub = try! @wire.encode_control_msg(
    Subscribe(request_id=2UL, track=track(b"video"), params=[]),
  )
  hi_srv.on_bidi_stream_data(4UL, lo_sub[:], false)
  assert_eq(hi_srv.state(), Established)

  // 4. Duplicate Setup Option key closes session with `err_protocol_violation` / `err_invalid_parameter`.
  let bad_srv = @session.MoqtSession::new(Server)
  // Manually craft SETUP (AF 00) with two identical even option keys (0x08 followed by delta 0x00):
  // Type AF00, Len 0004 -> AF 00 04 08 02 00 04
  bad_srv.on_uni_stream_data(
    2UL,
    b"\xAF\x00\x04\x08\x02\x00\x04"[:],
    false,
    noop,
  )
  assert_true(bad_srv.state() is Closed(_))
}

///|
test "regression: REQUEST_ERROR on one shared-alias Publish decrements refs instead of wiping live tx_alias" {
  let cli = @session.MoqtSession::new(Client, max_request_streams=16)
  let srv = @session.MoqtSession::new(Server, max_request_streams=16)
  handshake(cli, srv)
  ignore(cli.take_events())
  ignore(srv.take_events())

  // Open two concurrent `Publish` requests for `video` sharing `track_alias = 9` on `cli`.
  let r1 = cli.next_request_id()
  assert_true(
    cli.send_request(
      0UL,
      Publish(
        request_id=r1,
        track=track(b"video"),
        track_alias=9UL,
        params=[],
        track_properties=[],
      ),
    ),
  )
  let r2 = cli.next_request_id()
  assert_true(
    cli.send_request(
      4UL,
      Publish(
        request_id=r2,
        track=track(b"video"),
        track_alias=9UL,
        params=[],
        track_properties=[],
      ),
    ),
  )
  ignore(pump(cli, srv))
  ignore(srv.take_events())

  // Server accepts stream 0 (`RequestOk`) and rejects stream 4 (`RequestError`).
  assert_true(srv.respond_ok(0UL))
  assert_true(srv.respond_error(4UL, @wire.req_err_unauthorized))
  ignore(pump(srv, cli))
  ignore(cli.take_events())

  // `tx_alias = 9` MUST still be owned by `video` on `cli` (attempting to bind `audio` to 9 MUST fail)!
  let r3 = cli.next_request_id()
  assert_false(
    cli.send_request(
      8UL,
      Publish(
        request_id=r3,
        track=track(b"audio"),
        track_alias=9UL,
        params=[],
        track_properties=[],
      ),
    ),
  )

  // Once stream 0 finishes (`send_publish_done`), `tx_alias = 9` drops to 0 refs and can be reused.
  assert_true(cli.send_publish_done(0UL, 0UL, 0UL))
  assert_true(srv.finish_stream(0UL))
  ignore(pump(cli, srv))
  ignore(pump(srv, cli))
  let r4 = cli.next_request_id()
  assert_true(
    cli.send_request(
      8UL,
      Publish(
        request_id=r4,
        track=track(b"audio"),
        track_alias=9UL,
        params=[],
        track_properties=[],
      ),
    ),
  )

  // REQUEST_UPDATE on PUBLISH_NAMESPACE carrying forbidden `SUBSCRIBER_PRIORITY` MUST be rejected!
  let r5 = cli.next_request_id()
  assert_true(
    cli.send_request(
      12UL,
      PublishNamespace(request_id=r5, prefix={ parts: [b"live"], }, params=[]),
    ),
  )
  ignore(pump(cli, srv))
  assert_true(
    cli.send_request_update(12UL, [
      { ptype: @wire.param_subscriber_priority, value: U8(b'\x10'), },
    ])
    is None,
  )
  // Inject raw disallowed REQUEST_UPDATE from wire -> server closes with `err_invalid_parameter`.
  let bad_upd = try! @wire.encode_control_msg(
    RequestUpdate(request_id=cli.next_request_id(), params=[
      { ptype: @wire.param_subscriber_priority, value: U8(b'\x10'), },
    ]),
  )
  srv.on_bidi_stream_data(12UL, bad_upd[:], false)
  assert_eq(srv.state(), Closed(@wire.err_invalid_parameter))
}

///|
test "SETUP negotiates MAX_FILTER_RANGES option cleanly" {
  let cli = @session.MoqtSession::new(Client, max_filter_ranges=12UL)
  let srv = @session.MoqtSession::new(Server, max_filter_ranges=16UL)
  handshake(cli, srv)
  assert_eq(cli.peer_max_filter_ranges(), 16UL)
  assert_eq(srv.peer_max_filter_ranges(), 12UL)
}

///|
test "REQUEST_OK with FIN can precede FETCH data, with bounded single-use targets" {
  let cli = @session.MoqtSession::new(Client, max_data_streams=1)
  let srv = @session.MoqtSession::new(Server)
  handshake(cli, srv)
  for i in 0..<3 {
    let sid = (i * 4).to_uint64()
    let f : @wire.ControlMsg = Fetch(
      request_id=cli.next_request_id(),
      track=track(b"late"),
      params=[],
    )
    assert_true(cli.send_request(sid, f, fin=true))
    ignore(pump(cli, srv))
    if i == 2 {
      assert_true(srv.respond_error(sid, @wire.req_err_does_not_exist))
    } else {
      assert_true(srv.respond_ok(sid, fin=true))
    }
    ignore(pump(srv, cli))
    assert_eq(cli.open_request_streams(), 0)
  }
  ignore(cli.take_events())
  let seen : Array[UInt64] = []
  // Evicted, rejected, valid late stream, then duplicate of the valid stream.
  for i, rid in [0UL, 4UL, 2UL, 2UL] {
    let b = Buffer()
    @wire.encode_fetch_header(b, rid)
    @wire.FetchWriter::new().write_object(
      b,
      rid,
      Some(0UL),
      0UL,
      b'\x10',
      b""[:],
      b"late"[:],
    )
    let bytes = b.to_bytes()
    let sid = 7UL + i.to_uint64() * 4UL
    cli.on_uni_stream_data(sid, bytes[:1], false, noop)
    cli.on_uni_stream_data(sid, bytes[1:], true, chunk => {
      seen.push(chunk.group_id)
    })
  }
  assert_eq(seen, [2UL])
  assert_eq(cli.take_events(), [FetchFinished(stream_id=15UL, request_id=2UL)])
}
