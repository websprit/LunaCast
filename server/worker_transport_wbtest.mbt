///|
/// Exercise the callbacks installed by WorkerRuntime::run. Both listeners use
/// real UDP sockets and the mesh client presents a different node's leaf.
priv struct WorkerTestLink {
  client : @conn.Client
  mesh : Bool
  udp : @socket.UdpClient
  clock : @driver.MonotonicClock
  rx : FixedArray[Byte]
  unread : Map[UInt64, Bytes]
}

///|
async fn WorkerTestLink::new(
  rt : WorkerRuntime,
  ready : WorkerReadyInfo,
  mesh~ : Bool = false,
  alpn~ : String = "moqt-23",
) -> WorkerTestLink {
  let (addr, client) = if mesh {
    let leaf = derive_mesh_cert(rt.cfg.with_overrides(node_id=2))
    (
      ready.mesh_addr.unwrap(),
      new_test_quic_client(rt.mesh_ca_cert_der, alpn, identity=leaf),
    )
  } else {
    (ready.quic_addr, new_test_quic_client(ready.cert_der, alpn))
  }
  {
    client,
    mesh,
    udp: @socket.UdpClient(addr),
    clock: @driver.MonotonicClock::start(),
    rx: FixedArray::make(65536, b'\x00'),
    unread: Map([]),
  }
}

///|
async fn WorkerTestLink::flush(self : WorkerTestLink) -> Unit {
  let us = self.clock.now_us()
  self.client.tick(us)
  for packet in self.client.poll_out(us) {
    self.udp.send(packet)
  }
}

///|
async fn WorkerTestLink::step(self : WorkerTestLink) -> Unit {
  self.flush()
  let n = recv_mesh_datagram(() => self.udp.recv(self.rx))
  if n > 0 {
    self.client.recv(Bytes::from_array(self.rx[:n]), self.clock.now_us())
  }
}

///|
async fn WorkerTestLink::send(
  self : WorkerTestLink,
  sid : UInt64,
  msg : @wire.ControlMsg,
  fin~ : Bool = false,
) -> Unit {
  self.client.write(sid, @wire.encode_control_msg(msg), fin~)
  self.flush()
}

///|
/// Stream reads can split one message or coalesce a reply and a namespace.
async fn WorkerTestLink::control(
  self : WorkerTestLink,
  sid : UInt64,
) -> @wire.ControlMsg {
  for pending = self.unread.get(sid).unwrap_or(b"") {
    let data = pending + self.client.read(sid)
    if @wire.decode_control_msg(data[:]) is Some((msg, used)) {
      self.unread[sid] = data[used:].to_owned()
      return msg
    }
    assert_eq(
      self.client.phase(),
      Active,
      msg="closed before stream \{sid} replied",
    )
    self.step()
    continue data
  }
}

///|
async fn WorkerTestLink::setup(self : WorkerTestLink) -> Unit {
  guard self.control(3UL) is Setup(opts) else { fail("missing server SETUP") }
  let origin = @cascade.parse_mesh_setup_options(opts[:])
  let options = if self.mesh {
    assert_eq(origin, Some((1, b'\x00')))
    @cascade.build_mesh_setup_options(2, b'\x01')
  } else {
    assert_true(origin is None)
    []
  }
  let setup = @session.MoqtSession::new(Client).build_setup(
    extra_options=options,
  )
  self.client.write(self.client.open_uni(), setup)
  self.flush()
}

///|
fn loopback_worker_config() -> LunaCastConfig raise {
  LunaCastConfig::default().with_overrides(
    listen_udp="127.0.0.1:0",
    mesh_listen_udp="127.0.0.1:0",
    drain_grace_ms=10,
    server_mode=Relay,
    auto_room_catalog=false,
    allow_unauthenticated=true,
  )
}

///|
async fn with_loopback_worker(
  rt : WorkerRuntime,
  run : async (WorkerReadyInfo, @async.TaskGroup[Unit]) -> Unit,
) -> Unit {
  @async.with_timeout(15000, () => {
    @async.with_task_group(group => {
      let mut ready : WorkerReadyInfo? = None
      let worker = group.spawn(() => rt.run(on_ready=i => ready = Some(i)))
      defer rt.stop()
      while ready is None {
        @async.sleep(2)
      }
      run(ready.unwrap(), group)
      rt.stop()
      worker.wait()
    })
  })
}

///|
async test "one public slot is enough to finish a multi-packet QUIC handshake and exchange MOQT" {
  let rt = WorkerRuntime::new(
    loopback_worker_config().with_overrides(max_client_connections=1),
  )
  with_loopback_worker(rt, (ready, _) => {
    let link = WorkerTestLink::new(rt, ready)
    defer link.udp.close()
    let first = link.client.poll_out(link.clock.now_us())
    let secret = effective_cid_secret(rt.cfg)
    assert_true(
      first.filter(p => @cid.route_udp_packet(p[:], secret) is Initial).length() >
      1,
      msg="expected a split client flight",
    )
    for packet in first {
      link.udp.send(packet)
    }
    while !link.client.is_connected() {
      link.step()
      if link.clock.now_us() > 3_000_000L {
        fail("multi-packet handshake stalled in the only QUIC slot")
      }
    }
    link.setup()
    link.send(
      0UL,
      TrackStatus(request_id=0UL, track=repair_test_track, params=[]),
    )
    check_metadata_response(0, link.control(0UL))
    assert_eq(rt.conns.length(), 1)
    assert_true(rt.at_client_limit())
  })
}

///|
async test "a WebSocket occupying the last public slot rejects QUIC until it disconnects" {
  let cfg = loopback_worker_config().with_overrides(
    admin_http="127.0.0.1:0",
    max_client_connections=2,
  )
  let rt = WorkerRuntime::new(cfg)
  with_loopback_worker(rt, (ready, _) => {
    let url = "ws://\{ready.admin_addr.unwrap()}/ws"
    let remaining = @websocket.Conn::connect(url)
    defer remaining.close()
    let ws = @websocket.Conn::connect(url)
    defer ws.close()
    assert_eq(rt.active_ws_conns, 2)
    let refused = WorkerTestLink::new(rt, ready)
    defer refused.udp.close()
    while refused.client.phase() == Active {
      refused.step()
    }
    assert_true(
      refused.client.take_events().contains(Closed(@wire.err_goaway_timeout)),
    )
    assert_true(
      rt.conns.is_empty() &&
      rt.sess_refs.is_empty() &&
      rt.peer_to_cid.is_empty(),
    )
    ws.send_close()
    while rt.active_ws_conns > 1 {
      @async.sleep(2)
    }
    assert_eq(rt.ws_peers.length(), 1)
    let accepted = WorkerTestLink::new(rt, ready)
    defer accepted.udp.close()
    accepted.setup()
    accepted.send(
      0UL,
      TrackStatus(request_id=0UL, track=repair_test_track, params=[]),
    )
    check_metadata_response(0, accepted.control(0UL))
    assert_eq(rt.conns.length(), 1)
    assert_eq(rt.relay.external_peer_count(), 2)
    remaining.send_close()
  })
}

///|
async test "expired early WebTransport data resets one stream without losing a later CONNECT" {
  let rt = WorkerRuntime::new(loopback_worker_config())
  with_loopback_worker(rt, (ready, _) => {
    let link = WorkerTestLink::new(rt, ready, alpn="h3")
    defer link.udp.close()
    let cli = link.client
    while !cli.is_connected() {
      link.step()
    }
    cli.write(
      2UL,
      @http3.control([
        (0x08UL, 1UL),
        (0x33UL, 1UL),
        (@webtransport_h3.setting_wt_enabled, 1UL),
      ]),
    )
    // Stream 4 refers to the session on stream 0 before CONNECT arrives.
    cli.write(4UL, @webtransport_h3.encode_bidi_stream_header(0UL) + b"stale")
    let mut stopped = false
    let mut reset = false
    while !stopped || !reset {
      link.step()
      for event in cli.take_events() {
        match event {
          Stopped(4UL, code) => {
            assert_eq(code, @webtransport_h3.wt_buffered_stream_rejected)
            stopped = true
          }
          Reset(4UL, code) => {
            assert_eq(code, @webtransport_h3.wt_buffered_stream_rejected)
            reset = true
          }
          Closed(code) => fail("unexpected connection close \{code}")
          _ => ()
        }
      }
    }
    cli.write(
      0UL,
      @http3.connect("https", "localhost:4433", "/moq", "webtransport-h3", [
        @header.Header::of("origin", "https://viewer.example"),
      ]),
    )
    let expected = @http3.response("200", [], b"")
    let mut reply = b""
    while reply.length() < expected.length() {
      link.step()
      reply = reply + cli.read(0UL)
    }
    assert_eq(reply, expected)
    assert_eq(rt.conns.length(), 1)
    let peer = rt.conns.values().to_array()[0]
    assert_eq(peer.wt_session_id, Some(0UL))
    assert_false(peer.closed)
  })
}

///|
async test "worker rotates a stale public certificate and serves the new fingerprint and TLS leaf" {
  let cfg = loopback_worker_config().with_overrides(admin_http="127.0.0.1:0")
  let rt = WorkerRuntime::new(cfg)
  let old = derive_public_cert(cfg, serial_epoch=1UL)
  rt.cert = old
  rt.public_tls_server.replace_leaf_cert(old)
  rt.cert_rotation_seq = 1UL
  with_loopback_worker(rt, (ready, _) => {
    while rt.cert_rotation_seq == 1UL {
      @async.sleep(2)
    }
    let fresh = rt.cert
    assert_true(fresh.cert_der() != old.cert_der())
    let (status, body) = @http.get(
      "http://\{ready.admin_addr.unwrap()}/certificate.sha256",
    )
    assert_eq(status.code, 200)
    assert_eq(body.text(), fresh.sha256_hex())
    let link = WorkerTestLink::new(rt, { ..ready, cert_der: fresh.cert_der(), })
    defer link.udp.close()
    link.setup()
    assert_true(link.client.is_connected())
  })
}

///|
async test "public and mesh publishers forward namespace, refusal, retry and completion to a QMUX viewer" {
  for mesh in [false, true] {
    let rt = WorkerRuntime::new(loopback_worker_config())
    with_loopback_worker(rt, (ready, group) => {
      let source = WorkerTestLink::new(rt, ready, mesh~)
      defer source.udp.close()
      source.setup()
      let viewer = QmuxTestSocket::new()
      let sub = viewer.open(rt, new_mirror_ctx(), group)
      let track = repair_test_track
      let prefix : @wire.TrackNamespace = { parts: [b"room", b"test"], }
      let suffix : @wire.TrackNamespace = { parts: [b"source"], }
      viewer.request(SubscribeNamespace(request_id=0UL, prefix~, params=[]))
      assert_true(viewer.response() is RequestOk(..))
      source.send(
        0UL,
        PublishNamespace(request_id=0UL, prefix=track.track_ns, params=[]),
      )
      assert_true(source.control(0UL) is RequestOk(..))
      assert_eq(viewer.response(), Namespace(suffix~, params=[]))

      viewer.request(Subscribe(request_id=4UL, track~, params=[]), sid=4UL)
      assert_true(
        source.control(1UL) is Subscribe(track=got, ..) && got == track,
      )
      let denied = @wire.RequestError(
        error_code=@wire.req_err_unauthorized,
        retry_interval_ms=0UL,
        reason=b"private track",
        details=[],
      )
      source.send(1UL, denied, fin=true)
      assert_eq(viewer.response(sid=4UL), denied)
      assert_true(rt.relay.subscription_track(sub.peer_id, 4UL) is None)
      assert_false(rt.relay.is_publisher_bound(track))
      assert_eq(rt.upstream_setup_hist.count, 0UL)

      // Reuse the same connections. The failed request must not consume the
      // alias or receive either the new acknowledgement or its terminal event.
      let publishers = if mesh { rt.mesh_conns } else { rt.conns }
      let publisher = publishers.values().to_array()[0]
      let downstream = WorkerTestLink::new(rt, ready, mesh~)
      defer downstream.udp.close()
      downstream.setup()
      viewer.request(Subscribe(request_id=8UL, track~, params=[]), sid=8UL)
      assert_true(
        source.control(5UL) is Subscribe(track=got, ..) && got == track,
      )
      // A second subscriber joins the outstanding pull on a different transport.
      // Do not acknowledge either subscriber until the publisher accepts.
      let pull = publisher.upstream_pulls[0]
      downstream.send(0UL, Subscribe(request_id=0UL, track~, params=[]))
      while pull.waiters.length() < 2 {
        downstream.step()
      }
      assert_eq(publisher.upstream_pulls.length(), 1)
      assert_true(downstream.client.read(0UL).is_empty())
      assert_true(viewer.outgoing.try_get() is None)
      let props = [@wire.IntPair(@wire.prop_max_cache_duration, 5000UL)]
      source.send(
        5UL,
        SubscribeOk(track_alias=7UL, params=[], track_properties=props),
      )
      assert_true(
        viewer.response(sid=8UL) is SubscribeOk(track_properties~, ..) &&
        track_properties == props,
      )
      assert_true(
        downstream.control(0UL) is SubscribeOk(track_properties~, ..) &&
        track_properties == props,
      )
      assert_true(publisher.upstream_pulls.is_empty())
      assert_eq(rt.relay.subscription_track(sub.peer_id, 8UL), Some(track))
      assert_eq(rt.relay.active_unpaused_subscribers(track), 2)
      if !mesh {
        assert_eq(rt.upstream_setup_hist.count, 1UL)
      }
      source.send(
        5UL,
        PublishDone(
          status_code=@wire.pub_done_track_ended,
          stream_count=0UL,
          reason=b"ended",
        ),
        fin=true,
      )
      guard viewer.response(sid=8UL) is PublishDone(status_code~, reason~, ..) else {
        fail("missing downstream PUBLISH_DONE")
      }
      assert_eq((status_code, reason), (@wire.pub_done_track_ended, b"ended"))
      assert_true(downstream.control(0UL) is PublishDone(reason=b"ended", ..))
      assert_false(rt.relay.is_publisher_bound(track))
      source.client.write(0UL, b"", fin=true)
      source.flush()
      assert_eq(viewer.response(), NamespaceDone(suffix~))
      assert_true(rt.relay.list_announced_namespaces(prefix~).is_empty())
      viewer.finish()
      assert_true(rt.ws_peers.is_empty())
    })
  }
}

///|
fn worker_test_subgroup(group : UInt64, end_of_group~ : Bool) -> Bytes raise {
  let writer = @wire.SubgroupWriter::new({
    track_alias: 3UL,
    group_id: group,
    subgroup_id: 5UL,
    subgroup_id_mode: Explicit,
    end_of_group,
    has_properties: false,
    default_priority: false,
    first_object: true,
    priority: b'\x40',
  })
  let buf = Buffer()
  writer.write_header(buf)
  writer.write_object(buf, 0UL, b""[:], b"frame"[:])
  buf.to_bytes()
}

///|
async test "a local publisher wins a sibling lookup without losing the first object beside SUBSCRIBE_OK" {
  let rt = WorkerRuntime::new(
    loopback_worker_config().with_overrides(workers=2),
  )
  with_loopback_worker(rt, (ready, _) => {
    let source = WorkerTestLink::new(rt, ready)
    defer source.udp.close()
    source.setup()
    let viewer = WorkerTestLink::new(rt, ready)
    defer viewer.udp.close()
    viewer.setup()
    let track = repair_test_track
    source.send(
      0UL,
      PublishNamespace(request_id=0UL, prefix=track.track_ns, params=[]),
    )
    assert_true(source.control(0UL) is RequestOk(..))
    // A stale sibling announcement also matches. The viewer waits on the
    // L2 lookup while its local candidate is asked for the same track.
    rt.record_sibling_ns(track.track_ns, b'\x01')
    viewer.send(0UL, Subscribe(request_id=0UL, track~, params=[]))
    assert_true(source.control(1UL) is Subscribe(track=got, ..) && got == track)
    assert_true(rt.loop_pulls.has_track(track))
    assert_false(rt.relay.is_publisher_bound(track))

    // Queue the ACK and media before a single network flush. A viewer
    // attached only on the next periodic drain can miss this live object.
    let ok = @wire.SubscribeOk(track_alias=3UL, params=[], track_properties=[])
    source.client.write(1UL, @wire.encode_control_msg(ok))
    source.client.write(
      source.client.open_uni(),
      worker_test_subgroup(17UL, end_of_group=true),
      fin=true,
    )
    source.flush()
    guard viewer.control(0UL) is SubscribeOk(track_alias~, ..) else {
      fail("missing viewer SUBSCRIBE_OK")
    }
    let mut data = viewer.client.read(7UL)
    while data.is_empty() || !viewer.client.finished(7UL) {
      viewer.step()
      data = data + viewer.client.read(7UL)
    }
    guard @wire.parse_uni_stream_header(data[:]) is Some((Subgroup(h), n)) else {
      fail("missing first subgroup")
    }
    assert_eq(
      (h.track_alias, h.group_id, h.subgroup_id),
      (track_alias, 17UL, 5UL),
    )
    let objects = []
    @wire.SubgroupReader::new(h).feed(data[n:], true, obj => {
      objects.push((obj.object_id, obj.data.to_owned()))
    })
    assert_eq(objects, [(0UL, b"frame")])
    while rt.loop_pulls.has_track(track) {
      viewer.step()
    }
    assert_true(rt.selecting_sources.is_empty())
    assert_eq(rt.relay.active_unpaused_subscribers(track), 1)
    assert_eq(rt.upstream_setup_hist.count, 1UL)
  })
}

///|
async test "public and mesh waiters see a sibling snapshot and resume on a late track binding" {
  let rt = WorkerRuntime::new(
    loopback_worker_config().with_overrides(workers=2),
  )
  let track = repair_test_track
  let prefix : @wire.TrackNamespace = { parts: [b"events"], }
  let suffix : @wire.TrackNamespace = { parts: [b"other"], }
  with_loopback_worker(rt, (ready, _) => {
    rt.record_sibling_ns({ parts: prefix.parts + suffix.parts, }, b'\x01')
    let public = WorkerTestLink::new(rt, ready)
    defer public.udp.close()
    let mesh = WorkerTestLink::new(rt, ready, mesh=true)
    defer mesh.udp.close()
    for link in [public, mesh] {
      link.setup()
      link.send(0UL, SubscribeNamespace(request_id=0UL, prefix~, params=[]))
      assert_true(link.control(0UL) is RequestOk(..))
      assert_eq(link.control(0UL), Namespace(suffix~, params=[]))
      link.send(
        4UL,
        Subscribe(request_id=4UL, track~, params=[
          { ptype: @wire.param_rendezvous_timeout, value: VarInt(10000UL), },
        ]),
      )
      let conns = if link.mesh { rt.mesh_conns } else { rt.conns }
      let peer = conns.values().to_array()[0]
      while peer.pending_rendezvous.is_empty() {
        link.step()
      }
      assert_true(link.client.read(4UL).is_empty())
    }
    assert_eq(rt.sub_setup_hist.count, 0UL)
    // No new client request wakes the listeners. Each drain loop must find
    // the newly bound track and complete its own waiting subscription once.
    let owner = rt.relay.add_peer().unwrap()
    let id = rt.relay.register_publisher(owner, track, 3UL).unwrap()
    for link in [public, mesh] {
      assert_true(link.control(4UL) is SubscribeOk(..))
    }
    assert_eq(rt.sub_setup_hist.count, 2UL)
    assert_eq(rt.relay.track_subscriber_count(id), 2)
    for table in [rt.conns, rt.mesh_conns] {
      assert_true(table.values().to_array()[0].pending_rendezvous.is_empty())
    }
  })
}
