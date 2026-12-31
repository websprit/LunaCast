///|
/// Use real stream credit and wire bytes without a network listener.
priv struct RepairTestPeer {
  pc : ActivePeerConn
  sess : @driver.QuicPeer
  endpoint : @conn.Endpoint[@socket.Addr]
  client : @conn.Client
}

///|
fn new_test_quic_client(
  trusted_der : Bytes,
  alpn : String,
  identity? : @driver.ServerCert,
  credit~ : UInt64 = 32UL,
  uni_credit~ : UInt64 = 16UL,
) -> @conn.Client raise {
  let scid = @driver.crypto_rand(8)
  let params = @conn.Limits::new(
    data=262_144UL,
    stream_data_bidi_local=65536UL,
    stream_data_bidi_remote=65536UL,
    stream_data_uni=65536UL,
    streams_bidi=credit,
    streams_uni=uni_credit,
    datagram_frame=1200UL,
  ).params()
  params.push({ kind: @conn.Kind::InitialScid, value: scid, })
  let tls = match identity {
    Some(cert) => @driver.build_mtls_client(cert, [trusted_der][:], alpn=[alpn])
    None => @driver.build_tls_client([trusted_der][:], alpn=[alpn])
  }
  @conn.Client::new(
    tls,
    "localhost",
    @conn.encode(params[:]),
    @driver.system_rand,
    @driver.crypto_rand(8),
    scid,
    @async.now() / 1000L,
    cfg={
      ..@conn.Config::default(),
      streams_bidi: credit,
      streams_uni: uni_credit,
      max_datagram_frame_size: 1200UL,
    },
  )
}

///|
fn RepairTestPeer::new(
  relay : @relay.RelayEngine,
  cert : @driver.ServerCert,
  credit~ : UInt64 = 32UL,
  uni_credit~ : UInt64 = 16UL,
  auth~ : AuthVerifier = AuthVerifier::new(),
  alpn~ : String = "moqt-23",
  mesh~ : Bool = false,
  bind_setup~ : Bool = true,
  wt_sessions~ : UInt64 = 1UL,
  ingress~ : IngressBudget = IngressBudget::new(0),
) -> RepairTestPeer raise {
  let cfg = { ..@driver.QuicServerConfig::default(), alpn: [alpn], }
  let endpoint : @conn.Endpoint[@socket.Addr] = @driver.build_quic_endpoint(
    cfg, cert,
  )
  let client = new_test_quic_client(cert.cert_der(), alpn, credit~, uni_credit~)
  let wall = @async.now() / 1000L
  let addr = @socket.Addr::parse("127.0.0.1:9000")
  for i in 1..<12 {
    let us = i.to_int64() * 1000L
    for pkt in client.poll_out(us) {
      endpoint.recv(pkt, addr, us, wall~)
    }
    while endpoint.poll_out(us) is Some((pkt, _)) {
      client.recv(pkt, us)
    }
  }
  assert_true(client.is_connected())
  let sess = @driver.QuicPeer::from_moon(
    endpoint.conn(endpoint.conn_ids()[0]).unwrap(),
  )
  assert_eq(sess.max_server_bidi(), credit)
  let pc = ActivePeerConn::new(
    relay.add_peer().unwrap(),
    ws_peers=Map([]),
    auth~,
    is_mesh=mesh,
    wt_max_sessions=wt_sessions,
    ingress~,
  )
  if alpn == "moqt-23" && bind_setup {
    let setup = @session.MoqtSession::new(Client).build_setup()
    ignore(pc.moqt.build_setup())
    pc.moqt.on_uni_stream_data(2UL, setup[:], false, _ => ())
    ignore(pc.moqt.take_events())
    assert_eq(pc.moqt.state(), Established)
  }
  { pc, sess, endpoint, client, }
}

///|
let repair_test_track : @wire.FullTrackName = {
  track_ns: { parts: [b"room", b"test", b"source"], },
  name: b"video-720p-sframe",
}

///|
fn repair_test_params() -> Array[@wire.MessageParam] {
  [
    {
      ptype: @wire.param_location_filter,
      value: LocFilter({
        filter_type: @wire.loc_filter_absolute_range,
        start_group: 17UL,
        start_object: 5UL,
        end_group_delta: 0UL,
        end_object: 5UL,
      }),
    },
    { ptype: @wire.param_include_properties, value: U8(b'\x00'), },
    { ptype: @wire.param_fill_timeout, value: VarInt(500UL), },
  ]
}

///|
fn RepairTestPeer::dispatch(
  self : RepairTestPeer,
  relay : @relay.RelayEngine,
  peers : Array[RepairTestPeer],
  us~ : Int64 = 50_000L,
  on_sibling_fetch~ : (FetchQuery, (FetchReply, Int64) -> Unit) -> Bool = (_, _) => {
    false
  },
) -> Unit {
  self.pc.dispatch_moqt_events(
    self.sess,
    1U.to_uint16(),
    relay,
    us,
    (us / 1000L).reinterpret_as_uint64(),
    _ => (),
    (_, _) => (),
    _ => (),
    _ => (),
    _ => false,
    (_, _, _, _) => (),
    p => repair_test_find(peers, p),
    _ => None,
    on_sibling_fetch~,
  )
  self.pc.flush_moqt(self.sess, us)
}

///|
fn repair_test_find(
  peers : Array[RepairTestPeer],
  p : @relay.PeerId,
) -> (ActivePeerConn, @driver.QuicPeer)? {
  for peer in peers {
    if peer.pc.peer_id == p {
      return Some((peer.pc, peer.sess))
    }
  }
  None
}

///|
fn RepairTestPeer::request(
  self : RepairTestPeer,
  relay : @relay.RelayEngine,
  peers : Array[RepairTestPeer],
  req : UInt64,
  params~ : Array[@wire.MessageParam] = repair_test_params(),
  on_sibling_fetch~ : (FetchQuery, (FetchReply, Int64) -> Unit) -> Bool = (_, _) => {
    false
  },
) -> Unit raise {
  let track = repair_test_track
  assert_true(relay.subscribe(self.pc.peer_id, 2UL, track) is Ok(..))
  self.pc.is_wt = true
  self.pc.wt_session_id = Some(0UL)
  let payload = @wire.encode_control_msg(Fetch(request_id=req, track~, params~))
  self.client.write(4UL, payload, fin=true)
  for pkt in self.client.poll_out(30_000L) {
    self.endpoint.recv(
      pkt,
      @socket.Addr::parse("127.0.0.1:9000"),
      31_000L,
      wall=@async.now() / 1000L,
    )
  }
  for ev in self.sess.take_events() {
    if ev is @driver.PeerEvent::Readable(4UL, data, fin) {
      self.pc.moqt.on_bidi_stream_data(4UL, data[:], fin)
    }
  }
  self.dispatch(relay, peers, on_sibling_fetch~)
}

///|
fn RepairTestPeer::accept(
  self : RepairTestPeer,
  relay : @relay.RelayEngine,
  peers : Array[RepairTestPeer],
  fp : UpstreamFetchProxy,
) -> Unit raise {
  let ok = @wire.encode_control_msg(RequestOk(params=[], track_properties=[]))
  self.pc.moqt.on_bidi_stream_data(fp.srv_bsid, ok[:], true)
  self.dispatch(relay, peers)
}

///|
fn RepairTestPeer::send(
  self : RepairTestPeer,
  relay : @relay.RelayEngine,
  peers : Array[RepairTestPeer],
  fp : UpstreamFetchProxy,
  oid~ : UInt64 = 5UL,
  complete~ : Bool = true,
) -> Unit raise {
  let b = Buffer()
  @wire.encode_fetch_header(b, fp.up_req_id)
  @wire.FetchWriter::new().write_object(
    b,
    17UL,
    Some(oid),
    oid,
    b'\x80',
    b"\x02\x01"[:],
    b"ciphertext"[:],
  )
  let wire = b.to_bytes()
  let n = wire.length() - 3
  let read = ch => {
    self.pc.forward_upstream_fetch_chunk(ch, p => repair_test_find(peers, p))
  }
  self.pc.moqt.on_uni_stream_data(6UL, wire[:n], false, read)
  self.dispatch(relay, peers)
  assert_eq(peers[1].sess.buffered(3UL), 0UL)
  if complete {
    self.pc.moqt.on_uni_stream_data(6UL, wire[n:], true, read)
    self.dispatch(relay, peers)
  }
}

///|
fn RepairTestPeer::verify_reply(
  self : RepairTestPeer,
  req : UInt64,
) -> Unit raise {
  while self.endpoint.poll_out(100_000L) is Some((pkt, _)) {
    self.client.recv(pkt, 100_000L)
  }
  let msg = self.client.read(4UL)
  assert_true(@wire.decode_control_msg(msg[:]) is Some((RequestOk(..), _)))
  let wire = self.client.read(3UL)
  let header = @webtransport_h3.encode_uni_stream_header(0UL)
  assert_true(wire.has_prefix(header))
  let data = wire[header.length():]
  let (hdr, n) = @wire.parse_uni_stream_header(data).unwrap()
  assert_eq(hdr, FetchStream(req))
  let received = []
  @wire.FetchReader::new(req).feed(data[n:], true, ch => {
    received.push(
      (ch.group_id, ch.object_id, ch.properties.to_owned(), ch.data.to_owned()),
    )
  })
  assert_eq(received, [(17UL, 5UL, b"\x02\x01", b"ciphertext")])
  assert_eq(self.pc.moqt.open_request_streams(), 0)
}

///|
test "repair coalesces misses and forwards one complete object per subscriber after both OK and FIN" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for data_first in [true, false] {
    let relay = @relay.RelayEngine::new()
    let up = RepairTestPeer::new(relay, cert, credit=1UL)
    let a = RepairTestPeer::new(relay, cert)
    let b = RepairTestPeer::new(relay, cert)
    let peers = [up, a, b]
    ignore(
      relay
      .register_publisher(up.pc.peer_id, repair_test_track, 3UL, kind=Video)
      .unwrap(),
    )
    let params = repair_test_params()
    params.push({
      ptype: @wire.param_authorization_token,
      value: LenBytes(
        @wire.encode_auth_token(
          UseValue(token_type=0UL, token_value=b"private"),
        ),
      ),
    })
    a.request(relay, peers, 4UL, params~)
    b.request(relay, peers, 68UL)
    assert_eq(up.pc.upstream_fetches.length(), 1)
    let fp = up.pc.upstream_fetches[0]
    assert_eq(fp.repair.unwrap().waiters.length(), 2)
    assert_true(up.pc.open_app_bidi_stream(up.sess) is None)
    while up.endpoint.poll_out(50_000L) is Some((pkt, _)) {
      up.client.recv(pkt, 50_000L)
    }
    let sent = up.client.read(fp.srv_bsid)
    guard @wire.decode_control_msg(sent[:]) is Some((Fetch(params=fwd, ..), _)) else {
      fail("missing upstream FETCH")
    }
    assert_eq(fwd.length(), 3)
    assert_false(
      fwd.iter().any(p => p.ptype == @wire.param_authorization_token),
    )
    if data_first {
      up.send(relay, peers, fp)
      assert_eq(a.sess.buffered(3UL), 0UL)
      up.accept(relay, peers, fp)
    } else {
      up.accept(relay, peers, fp)
      assert_eq(a.sess.buffered(3UL), 0UL)
      up.send(relay, peers, fp)
    }
    assert_eq(up.pc.moqt.state(), Established)
    assert_eq(fp.fetch_eof, data_first)
    assert_true(fp.responded)
    assert_eq(fp.repair.unwrap().received, 10)
    assert_eq(up.pc.upstream_fetches.length(), 0)
    assert_eq(up.pc.moqt.open_request_streams(), 0)
    a.verify_reply(4UL)
    b.verify_reply(68UL)
  }
}

///|
test "repair waits for a clean control FIN after REQUEST_OK even when the independent data stream has ended" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for event in ["fin", "reset", "reset before data", "timeout", "error"] {
    let relay = @relay.RelayEngine::new()
    let up = RepairTestPeer::new(relay, cert)
    let a = RepairTestPeer::new(relay, cert)
    let peers = [up, a]
    ignore(
      relay
      .register_publisher(up.pc.peer_id, repair_test_track, 3UL, kind=Video)
      .unwrap(),
    )
    a.request(relay, peers, 4UL)
    let fp = up.pc.upstream_fetches[0]
    let response = if event == "error" {
      @wire.encode_control_msg(
        RequestError(
          error_code=@wire.req_err_does_not_exist,
          retry_interval_ms=0UL,
          reason=b"private",
          details=[],
        ),
      )
    } else {
      @wire.encode_control_msg(RequestOk(params=[], track_properties=[]))
    }
    up.pc.moqt.on_bidi_stream_data(fp.srv_bsid, response[:], false)
    up.dispatch(relay, peers)
    if event == "reset before data" {
      up.pc.moqt.on_stream_reset(fp.srv_bsid)
      up.dispatch(relay, peers)
    }
    up.send(relay, peers, fp)
    assert_eq(a.sess.buffered(3UL), 0UL)
    if event != "error" && event != "reset before data" {
      assert_eq(a.sess.buffered(4UL), 0UL)
      assert_eq(up.pc.upstream_fetches.length(), 1)
      assert_eq(up.pc.moqt.open_request_streams(), 1)
      if event == "fin" {
        up.pc.moqt.on_bidi_stream_data(fp.srv_bsid, b""[:], true)
      } else if event == "reset" {
        up.pc.moqt.on_stream_reset(fp.srv_bsid)
      } else {
        up.pc.tick_upstream_pulls(up.sess, relay, 550_000L, p => {
          repair_test_find(peers, p)
        })
      }
    }
    up.dispatch(relay, peers)
    assert_eq(up.pc.moqt.state(), Established)
    assert_eq(up.pc.moqt.open_request_streams(), 0)
    assert_eq(up.pc.moqt.active_data_streams(), 0)
    assert_eq(up.pc.upstream_fetches.length(), 0)
    if event == "fin" {
      a.verify_reply(4UL)
    } else {
      assert_eq(a.pc.moqt.open_request_streams(), 0)
      assert_eq(a.sess.buffered(3UL), 0UL)
      while a.endpoint.poll_out(100_000L) is Some((pkt, _)) {
        a.client.recv(pkt, 100_000L)
      }
      let msg = a.client.read(4UL)
      guard @wire.decode_control_msg(msg[:])
        is Some((RequestError(error_code~, reason~, details~, ..), _)) else {
        fail("request did not fail")
      }
      assert_eq(reason, b"")
      assert_eq(details, [])
      if event == "error" {
        assert_eq(error_code, @wire.req_err_does_not_exist)
      } else if event == "timeout" {
        assert_eq(error_code, @wire.req_err_timeout)
      } else {
        assert_eq(error_code, @wire.req_err_internal_error)
      }
    }
  }
}

///|
test "repair timeout, reset, wrong object, rejected response or new subscription cannot leak bytes" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for
    event in [
      "timeout", "late", "reset", "control reset", "object", "rejoin", "rejected",
    ] {
    let relay = @relay.RelayEngine::new()
    let up = RepairTestPeer::new(relay, cert)
    let a = RepairTestPeer::new(relay, cert)
    let peers = [up, a]
    ignore(
      relay
      .register_publisher(up.pc.peer_id, repair_test_track, 3UL, kind=Video)
      .unwrap(),
    )
    a.request(relay, peers, 4UL)
    let fp = up.pc.upstream_fetches[0]
    match event {
      "rejected" => {
        up.send(relay, peers, fp)
        let err = @wire.encode_control_msg(
          RequestError(
            error_code=@wire.req_err_unauthorized,
            reason=b"private",
            retry_interval_ms=0UL,
            details=[],
          ),
        )
        up.pc.moqt.on_bidi_stream_data(fp.srv_bsid, err[:], true)
      }
      "control reset" => {
        up.send(relay, peers, fp, complete=false)
        up.pc.moqt.on_stream_reset(fp.srv_bsid)
      }
      "late" => {
        up.send(relay, peers, fp)
        let ok = @wire.encode_control_msg(
          RequestOk(params=[], track_properties=[]),
        )
        up.pc.moqt.on_bidi_stream_data(fp.srv_bsid, ok[:], true)
        up.dispatch(relay, peers, us=550_000L)
      }
      "timeout" | "reset" => {
        up.accept(relay, peers, fp)
        up.send(relay, peers, fp, complete=false)
        assert_eq(up.pc.moqt.active_data_streams(), 1)
        if event == "timeout" {
          up.pc.tick_upstream_pulls(up.sess, relay, 550_000L, p => {
            repair_test_find(peers, p)
          })
        } else {
          up.pc.moqt.on_stream_reset(6UL)
        }
      }
      _ => {
        up.accept(relay, peers, fp)
        if event == "rejoin" {
          assert_true(relay.unsubscribe(a.pc.peer_id, 2UL))
          assert_true(
            relay.subscribe(a.pc.peer_id, 8UL, repair_test_track) is Ok(..),
          )
        }
        up.send(relay, peers, fp, oid=if event == "object" { 6UL } else { 5UL })
      }
    }
    up.dispatch(relay, peers)
    assert_eq(up.pc.moqt.state(), Established)
    assert_eq(up.pc.upstream_fetches.length(), 0)
    assert_eq(up.pc.moqt.active_data_streams(), 0)
    assert_eq(a.pc.moqt.open_request_streams(), 0)
    assert_eq(a.sess.buffered(3UL), 0UL)
    assert_true(a.sess.buffered(4UL) > 0UL)
  }
}

///|
test "a cancelled repair waiter cannot receive a copy or cancel its peer" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let up = RepairTestPeer::new(relay, cert)
  let a = RepairTestPeer::new(relay, cert)
  let b = RepairTestPeer::new(relay, cert)
  let peers = [up, a, b]
  ignore(
    relay
    .register_publisher(up.pc.peer_id, repair_test_track, 3UL, kind=Video)
    .unwrap(),
  )
  a.request(relay, peers, 4UL)
  b.request(relay, peers, 6UL)
  let fp = up.pc.upstream_fetches[0]
  up.accept(relay, peers, fp)
  a.pc.moqt.on_stop_sending(4UL)
  a.dispatch(relay, peers)
  up.send(relay, peers, fp)
  assert_eq(a.sess.buffered(3UL), 0UL)
  assert_eq(a.pc.moqt.open_request_streams(), 0)
  b.verify_reply(6UL)
}

///|
test "coalesced repairs check each FETCH grant at admission and after a mid-flight revocation" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let secret = b"test-only-repair-signing-key-32bytes"
  let auth = AuthVerifier::new(hs256_secret=secret)
  let up = RepairTestPeer::new(relay, cert)
  let a = RepairTestPeer::new(relay, cert, auth~)
  let b = RepairTestPeer::new(relay, cert, auth~)
  let other = RepairTestPeer::new(relay, cert, auth~)
  let broad = RepairTestPeer::new(relay, cert, auth~)
  let peers = [up, a, b, other, broad]
  ignore(
    relay
    .register_publisher(up.pc.peer_id, repair_test_track, 3UL, kind=Video)
    .unwrap(),
  )
  for i, peer in [a, b, other, broad] {
    let claims = build_jwt_claims(
      subject="viewer-\{i}",
      jti="token-\{i}",
      generation=1L,
      root=match i {
        2 => "room/other"
        3 => "room"
        _ => "room/test"
      },
      sub_prefixes=["*"],
      exp_sec=@async.now() / 1000L + 60L,
    )
    let token = @cluster.string_to_utf8_bytes(sign_hs256_jwt(claims, secret[:]))
    let params = repair_test_params()
    params.push({
      ptype: @wire.param_authorization_token,
      value: LenBytes(
        @wire.encode_auth_token(UseValue(token_type=0UL, token_value=token)),
      ),
    })
    peer.request(relay, peers, 4UL, params~)
  }
  assert_eq(up.pc.upstream_fetches.length(), 1)
  let fp = up.pc.upstream_fetches[0]
  assert_eq(fp.repair.unwrap().waiters.length(), 3)
  assert_eq(other.pc.repair_requests.length(), 0)
  assert_eq(other.sess.buffered(3UL), 0UL)
  up.accept(relay, peers, fp)
  auth.revoke_jti("token-0")
  auth.revoke_subject_below(encode_room_revocation_key("test", "viewer-3"), 2L)
  up.send(relay, peers, fp)
  for peer in [a, broad] {
    assert_eq(peer.sess.buffered(3UL), 0UL)
    assert_eq(peer.pc.moqt.open_request_streams(), 0)
    while peer.endpoint.poll_out(100_000L) is Some((pkt, _)) {
      peer.client.recv(pkt, 100_000L)
    }
    let msg = peer.client.read(4UL)
    assert_true(
      @wire.decode_control_msg(msg[:])
      is Some((RequestError(error_code~, ..), _)) &&
      error_code == @wire.req_err_expired_auth_token,
    )
  }
  b.verify_reply(4UL)
}

///|
fn repair_test_chunk() -> @wire.ObjectChunk {
  {
    delivery: @wire.Subgroup,
    track_alias: 3UL,
    request_id: 0UL,
    group_id: 17UL,
    subgroup_id: 5UL,
    object_id: 5UL,
    priority: b'\x80',
    default_priority: false,
    end_of_group: false,
    status: @wire.obj_status_normal,
    properties: b"\x02\x01"[:],
    payload_len: 10,
    offset: 0,
    data: b"ciphertext"[:],
  }
}

///|
test "repair cache hit still requires permission and does not consume upstream stream credit" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let up = RepairTestPeer::new(relay, cert, credit=0UL)
  let a = RepairTestPeer::new(relay, cert)
  let b = RepairTestPeer::new(
    relay,
    cert,
    auth=AuthVerifier::new(hs256_secret=b"test-only-repair-signing-key-32bytes"),
  )
  let c = RepairTestPeer::new(relay, cert)
  let peers = [up, a, b, c]
  ignore(
    relay
    .register_publisher(up.pc.peer_id, repair_test_track, 3UL, kind=Video)
    .unwrap(),
  )
  c.request(relay, peers, 4UL)
  assert_eq(up.pc.upstream_fetches.length(), 0)
  assert_eq(c.pc.moqt.open_request_streams(), 0)
  assert_eq(c.sess.buffered(3UL), 0UL)
  assert_eq(up.sess.buffered(1UL), 0UL)
  let chunk = repair_test_chunk()
  ignore(relay.on_object_chunk(up.pc.peer_id, chunk, 40UL))
  b.request(relay, peers, 4UL)
  assert_eq(b.pc.repair_requests.length(), 0)
  assert_eq(b.sess.buffered(3UL), 0UL)
  assert_true(b.sess.buffered(4UL) > 0UL)
  a.request(relay, peers, 4UL)
  assert_eq(a.pc.repair_requests.length(), 1)
  a.verify_reply(4UL)
  assert_eq(up.pc.upstream_fetches.length(), 0)
}

///|
test "repair admission bounds aggregate rate, object size, range and coalescing" {
  let relay = @relay.RelayEngine::new()
  let up = relay.add_peer().unwrap()
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let peer = RepairTestPeer::new(relay, cert)
  let a = peer.pc
  let track = repair_test_track
  ignore(relay.register_publisher(up, track, 3UL, kind=Video).unwrap())
  let params = repair_test_params()
  let (filter, _, _, _) = parse_fetch_params(params)
  let check = fn() { a.video_repair(relay, track, params, filter) }
  a.is_wt = true
  assert_true(check() is None)
  assert_true(relay.subscribe(a.peer_id, 2UL, track) is Ok(..))
  a.is_wt = false
  assert_true(check() is None)
  a.is_wt = true
  let target = check().unwrap()
  assert_true(
    a.video_repair(relay, track, params, { ..filter, end_object: 6UL, }) is None,
  )
  params.push({ ptype: @wire.param_subscriber_priority, value: U8(b'\x80'), })
  assert_true(check() is None)
  for _ in 0..<16 {
    assert_true(a.admit_repair(peer.sess, 100UL))
  }
  assert_false(a.admit_repair(peer.sess, 1099UL))
  assert_true(a.admit_repair(peer.sess, 1100UL))
  let waiter = target.waiter(a.peer_id, 4UL, 4UL)
  let batch = RepairBatch::new(target, waiter)
  assert_false(batch.join({ ..target, object_id: 6UL, }, waiter, 500UL, 10UL))
  assert_false(batch.join(target, waiter, 500UL, 101UL))
  for _ in 1..<32 {
    assert_true(batch.join(target, waiter, 500UL, 100UL))
  }
  assert_false(batch.join(target, waiter, 500UL, 100UL))
  assert_false(
    batch.accept_chunk({
      delivery: @wire.Fetch,
      track_alias: 0UL,
      request_id: 1UL,
      group_id: 17UL,
      subgroup_id: 5UL,
      object_id: 5UL,
      priority: b'\x80',
      default_priority: false,
      end_of_group: false,
      status: 0UL,
      properties: b""[:],
      payload_len: 16 * 1024 + 1,
      offset: 0,
      data: b"prefix"[:],
    }),
  )
  assert_true(batch.invalid)
}

///|
test "long-lived publisher reuses granted MAX_STREAMS_BIDI credit beyond 64 requests" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let up = RepairTestPeer::new(relay, cert, credit=8UL)
  let addr = @socket.Addr::parse("127.0.0.1:9000")
  let wall = @async.now() / 1000L
  for i in 0..<128 {
    let us = 40_000L + i.to_int64() * 5000L
    let sid = up.pc.open_app_bidi_stream(up.sess).unwrap()
    assert_eq(sid, 1UL + i.to_uint64() * 4UL)
    up.sess.write(sid, b"FETCH", fin=true)
    while up.endpoint.poll_out(us) is Some((pkt, _)) {
      up.client.recv(pkt, us)
    }
    assert_eq(up.client.read(sid), b"FETCH")
    up.client.write(sid, b"OK", fin=true)
    for pkt in up.client.poll_out(us + 1000L) {
      up.endpoint.recv(pkt, addr, us + 1000L, wall~)
    }
    let events = up.sess.take_events()
    assert_true(
      events
      .iter()
      .any(ev => ev is @driver.PeerEvent::Readable(id, b"OK", true) && id == sid),
    )
    @driver.release_client_stream(up.client, sid)
    up.sess.release(sid)
  }
}

///|
test "long-lived subscriber recycles bidirectional FETCH requests and unidirectional replies" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let a = RepairTestPeer::new(relay, cert)
  let pub_id = relay.add_peer().unwrap()
  let track = repair_test_track
  ignore(relay.register_publisher(pub_id, track, 3UL, kind=Video).unwrap())
  assert_true(relay.subscribe(a.pc.peer_id, 2UL, track) is Ok(..))
  a.pc.is_wt = true
  a.pc.wt_session_id = Some(0UL)
  let addr = @socket.Addr::parse("127.0.0.1:9000")
  let wall = @async.now() / 1000L
  let n = 768
  for i in 0..<n {
    let us = 100_000L + i.to_int64() * 100_000L
    let group = i.to_uint64() + 1UL
    let chunk : @wire.ObjectChunk = {
      delivery: @wire.Subgroup,
      track_alias: 3UL,
      request_id: 0UL,
      group_id: group,
      subgroup_id: 5UL,
      object_id: 5UL,
      priority: b'\x80',
      default_priority: false,
      end_of_group: false,
      status: 0UL,
      properties: b"\x02\x01"[:],
      payload_len: 10,
      offset: 0,
      data: b"ciphertext"[:],
    }
    ignore(
      relay.on_object_chunk(pub_id, chunk, (us / 1000L).reinterpret_as_uint64()),
    )
    let req = 4UL + i.to_uint64() * 2UL
    let sid = 4UL + i.to_uint64() * 4UL
    let params = repair_test_params()
    params[0] = {
      ptype: @wire.param_location_filter,
      value: LocFilter({
        filter_type: @wire.loc_filter_absolute_range,
        start_group: group,
        start_object: 5UL,
        end_group_delta: 0UL,
        end_object: 5UL,
      }),
    }
    let body = @wire.encode_control_msg(Fetch(request_id=req, track~, params~))
    a.client.write(sid, body, fin=true)
    for pkt in a.client.poll_out(us) {
      a.endpoint.recv(pkt, addr, us, wall~)
    }
    for ev in a.sess.take_events() {
      if ev is @driver.PeerEvent::Readable(id, data, fin) {
        a.pc.moqt.on_bidi_stream_data(id, data[:], fin)
      }
    }
    a.dispatch(relay, [a], us~)
    a.pc.flush_deferred_releases(a.sess, us)
    while a.endpoint.poll_out(us + 1000L) is Some((pkt, _)) {
      a.client.recv(pkt, us + 1000L)
    }
    let msg = a.client.read(sid)
    assert_true(@wire.decode_control_msg(msg[:]) is Some((RequestOk(..), _)))
    let uni = sid - 1UL
    let data = a.client.read(uni)
    let head = @webtransport_h3.encode_uni_stream_header(0UL)
    assert_true(data.has_prefix(head))
    let (hdr, _) = @wire.parse_uni_stream_header(data[head.length():]).unwrap()
    assert_eq(hdr, FetchStream(req))
    assert_true(a.client.finished(uni))
    @driver.release_client_stream(a.client, uni)
    @driver.release_client_stream(a.client, sid)
    ignore(a.client.take_events())
  }
  assert_eq(a.pc.moqt.open_request_streams(), 0)
  assert_true(a.pc.pending_releases.length() <= 12)
}

///|
test "an upstream REDIRECT becomes a valid private rejection for each repair waiter" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let up = RepairTestPeer::new(relay, cert)
  let a = RepairTestPeer::new(relay, cert)
  let b = RepairTestPeer::new(relay, cert)
  let peers = [up, a, b]
  ignore(
    relay
    .register_publisher(up.pc.peer_id, repair_test_track, 3UL, kind=Video)
    .unwrap(),
  )
  a.request(relay, peers, 4UL)
  b.request(relay, peers, 68UL)
  assert_eq(up.pc.upstream_fetches.length(), 1)
  let id = up.pc.upstream_fetches[0].srv_bsid
  let msg = @wire.encode_control_msg(
    RequestError(
      error_code=@wire.req_err_redirect,
      retry_interval_ms=0UL,
      reason=b"private",
      details=[BytesPair(@wire.err_detail_redirect, b"private")],
    ),
  )
  up.pc.moqt.on_bidi_stream_data(id, msg[:], true)
  up.dispatch(relay, peers)
  assert_eq(up.pc.moqt.state(), Established)
  assert_eq(up.pc.upstream_fetches.length(), 0)
  for receiver in [a, b] {
    while receiver.endpoint.poll_out(100_000L) is Some((pkt, _)) {
      receiver.client.recv(pkt, 100_000L)
    }
    let body = receiver.client.read(4UL)
    guard @wire.decode_control_msg(body[:])
      is Some((RequestError(error_code~, reason~, details~, ..), _)) else {
      fail("missing repair error")
    }
    assert_eq(error_code, @wire.req_err_internal_error)
    assert_eq(reason, b"")
    assert_eq(details, [])
    assert_eq(receiver.pc.moqt.open_request_streams(), 0)
  }
}

///|
test "STOP before deferred FETCH data suppresses cache hits and upstream work" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for cached in [false, true] {
    let relay = @relay.RelayEngine::new()
    let up = RepairTestPeer::new(relay, cert)
    let a = RepairTestPeer::new(relay, cert)
    ignore(
      relay
      .register_publisher(up.pc.peer_id, repair_test_track, 3UL, kind=Video)
      .unwrap(),
    )
    if cached {
      ignore(relay.on_object_chunk(up.pc.peer_id, repair_test_chunk(), 40UL))
    }
    a.pc.is_wt = true
    a.pc.wt_session_id = Some(0UL)
    for _ in 0..<2 {
      a.pc.on_peer_stopped(a.sess, relay, 4UL, @wire.reset_cancelled, 30_000L)
    }
    assert_eq(a.pc.stopped_bidi, [4UL])
    a.request(relay, [up, a], 4UL)
    a.dispatch(relay, [up, a])
    assert_eq(a.pc.stopped_bidi.length(), 0)
    assert_eq(a.pc.moqt.open_request_streams(), 0)
    assert_eq(a.pc.repair_requests.length(), 0)
    assert_eq(a.sess.buffered(3UL), 0UL)
    assert_eq(up.pc.upstream_fetches.length(), 0)
    assert_eq(a.pc.moqt.state(), Established)
  }
}

///|
test "stalled uni credit bounds repair replies independently of rate and STOP frees one slot" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let up = relay.add_peer().unwrap()
  let a = RepairTestPeer::new(relay, cert, uni_credit=0UL)
  let track = repair_test_track
  ignore(relay.register_publisher(up, track, 3UL, kind=Video).unwrap())
  assert_true(relay.subscribe(a.pc.peer_id, 2UL, track) is Ok(..))
  a.pc.is_wt = true
  a.pc.wt_session_id = Some(0UL)
  ignore(relay.on_object_chunk(up, repair_test_chunk(), 40UL))
  for i in 0..<17 {
    let sid = 4UL + i.to_uint64() * 4UL
    let msg = @wire.encode_control_msg(
      Fetch(
        request_id=4UL + i.to_uint64() * 2UL,
        track~,
        params=repair_test_params(),
      ),
    )
    a.pc.moqt.on_bidi_stream_data(sid, msg[:], true)
    a.dispatch(relay, [a], us=50_000L + i.to_int64() * 100_000L)
  }
  assert_eq(a.pc.repair_replies.length(), 16)
  assert_eq(a.sess.buffered(67UL), 0UL)
  assert_false(a.pc.admit_repair(a.sess, 3000UL))
  let sid = a.pc.repair_replies[15]
  assert_true(a.sess.buffered(sid) > 0UL)
  a.pc.on_peer_stopped(a.sess, relay, sid, @wire.reset_cancelled, 3_000_000L)
  assert_eq(a.sess.buffered(sid), 0UL)
  assert_eq(a.pc.repair_replies.length(), 15)
  assert_true(a.pc.admit_repair(a.sess, 3001UL))
  assert_eq(a.pc.moqt.state(), Established)
}

///|
test "draining QUIC events replaces a peer's batch and never replays old payloads" {
  let relay = @relay.RelayEngine::new()
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let p = RepairTestPeer::new(relay, cert)
  let events : Array[@driver.PeerEvent] = [Closed(99UL)]
  p.sess.drain_events_into(events)
  assert_true(events.any(fn(ev) { ev is Connected }))
  assert_false(events.any(fn(ev) { ev is Closed(_) }))
  for i in 1..<=2 {
    let sid = p.client.open_uni()
    p.client.write(sid, b"payload", fin=true)
    let us = 30000L + i.to_int64() * 2000L
    for pkt in p.client.poll_out(us) {
      p.endpoint.recv(
        pkt,
        @socket.Addr::parse("127.0.0.1:9000"),
        us + 500L,
        wall=@async.now() / 1000L,
      )
    }
    p.sess.drain_events_into(events)
    assert_true(
      events.any(fn(ev) {
        ev is Readable(id, bytes, true) && id == sid && bytes == b"payload"
      }),
    )
    p.sess.drain_events_into(events)
    assert_true(events.is_empty())
  }
}
