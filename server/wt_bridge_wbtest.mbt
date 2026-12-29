///|
/// Drive the server's normal QUIC event loop over packets in memory. This
/// includes TLS, QPACK, HTTP/3, WebTransport and MOQT with no browser timing.
priv struct WtBridge {
  relay : @relay.RelayEngine
  peer : RepairTestPeer
  mut clock : Int64
  objects : Array[(UInt64, Bytes)]
  resets : Array[(UInt64, UInt64)]
  fins : Array[(UInt64, UInt64)]
}

///|
fn WtBridge::new(
  sessions~ : UInt64 = 1UL,
  ingress~ : IngressBudget = IngressBudget::new(0),
) -> WtBridge raise {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let peer = RepairTestPeer::new(
    relay,
    cert,
    alpn="h3",
    wt_sessions=sessions,
    ingress~,
  )
  let test_peer : WtBridge = {
    relay,
    peer,
    clock: 20000L,
    objects: [],
    resets: [],
    fins: [],
  }
  test_peer.exchange()
  assert_true(peer.pc.is_wt && peer.pc.transport_bound)
  let wt = peer.pc.wt.unwrap()
  for i, init in wt.server_init_streams() {
    assert_eq(peer.client.read(3UL + 4UL * i.to_uint64()), init)
  }
  assert_true(peer.pc.ctrl_sid is None)
  assert_true(peer.pc.open_app_bidi_stream(peer.sess) is None)
  let settings = [
    (0x08UL, 1UL),
    (0x33UL, 1UL),
    (@webtransport_h3.setting_wt_enabled, 1UL),
  ]
  if sessions > 1UL {
    settings.push((@webtransport_h3.setting_wt_initial_max_data, 1048576UL))
    settings.push((@webtransport_h3.setting_wt_initial_max_streams_uni, 128UL))
    settings.push((@webtransport_h3.setting_wt_initial_max_streams_bidi, 128UL))
  }
  peer.client.write(2UL, @http3.control(settings))
  test_peer.exchange()
  test_peer
}

///|
fn WtBridge::exchange(
  self : WtBridge,
  others~ : Array[RepairTestPeer] = [],
) -> Unit raise {
  let peers = [self.peer] + others
  let { endpoint, client, pc, sess, } = self.peer
  let addr = @socket.Addr::parse("127.0.0.1:9000")
  let wall = @async.now() / 1000L
  for _ in 0..<16 {
    let us = self.clock
    for pkt in client.poll_out(us) {
      endpoint.recv(pkt, addr, us, wall~)
    }
    pc.on_quic_session_wake(
      sess,
      1,
      self.relay,
      us,
      on_object_ingested=(_, obj) => {
        self.objects.push((obj.group_id, obj.payload.to_owned()))
      },
      on_subgroup_reset=(_, g, sg, _) => self.resets.push((g, sg)),
      on_subgroup_finished=(_, g, sg, _) => self.fins.push((g, sg)),
      find_conn_by_peer=p => repair_test_find(peers, p),
    )
    while endpoint.poll_out(us) is Some((pkt, _)) {
      client.recv(pkt, us)
    }
    self.clock += 1000L
    if pc.closed {
      break
    }
    client.tick(self.clock)
    endpoint.tick(self.clock)
  }
}

///|
fn WtBridge::connect(
  self : WtBridge,
  sid : UInt64,
  protocol~ : String = "",
) -> Bytes raise {
  let headers = [@header.Header::of("origin", "https://viewer.example")]
  if !protocol.is_empty() {
    headers.push(@header.Header::of("wt-available-protocols", protocol))
  }
  self.peer.client.write(
    sid,
    @http3.connect(
      "https", "localhost:4433", "/moq", "webtransport-h3", headers,
    ),
  )
  self.exchange()
  self.peer.client.read(sid)
}

///|
fn WtBridge::setup(self : WtBridge, sid : UInt64) -> Unit raise {
  let { pc, sess, client, .. } = self.peer
  assert_eq(pc.wt_session_id, Some(sid))
  assert_eq(pc.wt.unwrap().active_session_count(), 1)
  let control = pc.ctrl_sid.unwrap()
  assert_eq(control, 15UL)
  let raw = client.read(control)
  let header = @webtransport_h3.encode_uni_stream_header(sid)
  assert_eq(raw[:header.length()].to_owned(), header)
  guard @wire.decode_control_msg(raw[header.length():]) is Some((Setup(_), n)) else {
    fail("missing server SETUP")
  }
  assert_eq(n + header.length(), raw.length())
  let moqt = @session.MoqtSession::new(Client, transport=WebTransport)
  client.write(6UL, header + moqt.build_setup())
  self.exchange()
  assert_eq(pc.moqt.state(), Established)
  pc.send_server_setup(sess, 1)
  self.exchange()
  assert_true(client.read(control).is_empty())
}

///|
test "HTTP/3 rejects an incompatible offer, binds the next CONNECT once and drains without duplicate notices" {
  let wt = WtBridge::new(sessions=30UL)
  let { pc, sess, client, .. } = wt.peer
  assert_eq(pc.wt_max_sessions, 16UL)
  assert_eq(
    wt.connect(0UL, protocol="\"not-moq\""),
    @http3.response("406", [], b""),
  )
  assert_true(pc.wt_session_id is None)
  assert_eq(
    wt.connect(4UL, protocol="\"moqt-23\""),
    @http3.response(
      "200",
      [@header.Header::of("wt-protocol", "\"moqt-23\"")],
      b"",
    ),
  )
  wt.setup(4UL)
  assert_eq(wt.connect(8UL), @http3.response("429", [], b""))
  assert_eq(pc.wt_session_id, Some(4UL))
  let bsid = pc.open_app_bidi_stream(sess).unwrap()
  wt.exchange()
  assert_eq(client.read(bsid), @webtransport_h3.encode_bidi_stream_header(4UL))
  pc.send_graceful_drain(
    sess,
    "https://next.example/meeting",
    wt.clock,
    legacy_goaway=false,
  )
  wt.exchange()
  assert_true(pc.goaway_sent)
  assert_eq(client.read(4UL), @webtransport_h3.encode_drain_capsule_frame())
  guard @wire.decode_control_msg(client.read(15UL)[:])
    is Some((Goaway(new_session_uri~, timeout_ms~), _)) else {
    fail("expected GOAWAY on the server control stream")
  }
  assert_eq(new_session_uri, b"https://next.example/meeting")
  assert_eq(timeout_ms, 10000UL)
  pc.send_graceful_drain(sess, "", wt.clock, legacy_goaway=false)
  wt.exchange()
  assert_true(client.read(15UL).is_empty() && client.read(4UL).is_empty())
  client.write(
    4UL,
    @webtransport_h3.encode_close_capsule_frame(0U, "done"),
    fin=true,
  )
  wt.exchange()
  assert_true(pc.closed)
  assert_eq(pc.wt.unwrap().active_session_count(), 0)
}

///|
test "WebTransport delivers datagrams and live MOQT objects with independent FIN and reset events" {
  let wt = WtBridge::new(sessions=0UL)
  let { pc, client, .. } = wt.peer
  assert_eq(pc.wt_max_sessions, 1UL)
  assert_eq(wt.connect(0UL), @http3.response("200", [], b""))
  wt.setup(0UL)
  // Without multi-session flow control HTTP/3 rejects the extra CONNECT
  // before the worker receives it. The original session must keep working.
  assert_true(wt.connect(4UL).is_empty())
  let events = client.take_events()
  assert_true(events.contains(Reset(4UL, @webtransport_h3.h3_request_rejected)))
  assert_true(
    events.contains(Stopped(4UL, @webtransport_h3.h3_request_rejected)),
  )
  assert_eq(pc.wt_session_id, Some(0UL))
  wt.peer.sess.reset(4UL, 1UL)
  wt.peer.sess.write(4UL, b"late reply", fin=true)
  wt.exchange()
  assert_true(client.take_events().is_empty())
  assert_true(client.read(4UL).is_empty())
  let publish = @wire.encode_control_msg(
    Publish(
      request_id=0UL,
      track=repair_test_track,
      track_alias=1UL,
      params=[],
      track_properties=[],
    ),
  )
  client.write(8UL, @webtransport_h3.encode_bidi_stream_header(0UL) + publish)
  wt.exchange()
  assert_true(
    @wire.decode_control_msg(client.read(8UL)[:]) is Some((RequestOk(..), _)),
  )
  assert_true(wt.relay.is_publisher_bound(repair_test_track))
  let dg = Buffer()
  @wire.encode_datagram_raw(
    dg,
    1UL,
    4UL,
    0UL,
    false,
    b'\x40',
    true,
    false,
    0UL,
    b""[:],
    b"datagram"[:],
  )
  assert_true(
    client.send_datagram(
      @webtransport_h3.encode_datagram(0UL, dg.to_bytes()[:]),
    ),
  )
  wt.exchange()
  assert_eq(wt.objects, [(4UL, b"datagram")])
  for (sid, gid) in [(10UL, 5UL), (14UL, 6UL)] {
    let writer = @wire.SubgroupWriter::new({
      has_properties: false,
      subgroup_id_mode: Zero,
      end_of_group: false,
      default_priority: false,
      first_object: true,
      track_alias: 1UL,
      group_id: gid,
      subgroup_id: 0UL,
      priority: b'\x40',
    })
    let buf = Buffer()
    writer.write_header(buf)
    writer.write_object(buf, 0UL, b""[:], b"stream"[:])
    client.write(
      sid,
      @webtransport_h3.encode_uni_stream_header(0UL) + buf.to_bytes(),
      fin=gid == 5UL,
    )
    wt.exchange()
  }
  assert_eq(wt.objects, [(4UL, b"datagram"), (5UL, b"stream"), (6UL, b"stream")])
  assert_eq(wt.fins, [(5UL, 0UL)])
  client.sender.abandon(14UL, @webtransport_h3.wt_app_code_to_h3(0U))
  wt.exchange()
  assert_eq(wt.resets, [(6UL, 0UL)])
  assert_false(pc.closed)
}

///|
test "WebTransport ingress budget closes oversized bursts and mesh endpoints refuse HTTP/3" {
  let limit = IngressBudget::new(1)
  let wt = WtBridge::new(ingress=limit)
  limit.credit = 0L
  ignore(wt.connect(0UL))
  assert_true(wt.peer.pc.closed)
  assert_true(wt.peer.pc.quic_events.is_empty())
  let relay = @relay.RelayEngine::new()
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for (alpn, mesh) in [("h3", true), ("other", false)] {
    let peer = RepairTestPeer::new(relay, cert, alpn~, mesh~)
    peer.pc.on_quic_session_wake(peer.sess, 1, relay, 20000L)
    assert_true(peer.pc.closed)
    assert_true(peer.pc.wt is None && peer.pc.ctrl_sid is None)
  }
}
