///|
/// Binary WebSocket transport for driving the worker's MOQT session. Waiting
/// for a specific reply keeps the publisher and subscriber in protocol order.
priv struct QmuxTestSocket {
  incoming : @async.Queue[WsRxEvent]
  outgoing : @async.Queue[QmuxFrame]
  mut close_reason : String?
  mut closed : Int32
  mut fail_write : Bool
}

///|
fn QmuxTestSocket::new() -> QmuxTestSocket raise {
  let socket : QmuxTestSocket = {
    incoming: @async.Queue(kind=Blocking(32)),
    outgoing: @async.Queue(kind=Blocking(64)),
    close_reason: None,
    closed: 0,
    fail_write: false,
  }
  let client = @session.MoqtSession::new(Client, transport=WebTransport)
  socket.send(StreamData(stream_id=2UL, fin=false, data=client.build_setup()))
  socket
}

///|
fn QmuxTestSocket::adapter(self : QmuxTestSocket) -> WsTransportAdapter {
  {
    recv_ev: () => self.incoming.get(),
    send_binary: buf => {
      if self.fail_write {
        return false
      }
      guard decode_qmux_frame(buf) is Some(frame) else {
        fail("invalid QMUX output")
      }
      self.outgoing.put(frame)
      true
    },
    send_close: (_, reason) => self.close_reason = Some(reason),
    ping: () => true,
    close: () => self.closed += 1,
  }
}

///|
fn QmuxTestSocket::send(self : QmuxTestSocket, frame : QmuxFrame) -> Unit raise {
  assert_true(self.incoming.try_put(Frame(encode_qmux_frame(frame))))
}

///|
fn QmuxTestSocket::request(
  self : QmuxTestSocket,
  msg : @wire.ControlMsg,
  sid~ : UInt64 = 0UL,
) -> Unit raise {
  self.send(
    StreamData(stream_id=sid, fin=false, data=@wire.encode_control_msg(msg)),
  )
}

///|
async fn QmuxTestSocket::next(self : QmuxTestSocket) -> QmuxFrame {
  guard queue_get_timeout(self.outgoing, 2500) is Some(frame) else {
    fail("QMUX response timed out")
  }
  frame
}

///|
async fn QmuxTestSocket::response(
  self : QmuxTestSocket,
  sid~ : UInt64 = 0UL,
) -> @wire.ControlMsg {
  guard self.next() is StreamData(stream_id~, data~, ..) &&
    @wire.decode_control_msg(data[:]) is Some((msg, _)) else {
    fail("expected a MOQT reply")
  }
  assert_eq(stream_id, sid)
  msg
}

///|
async fn QmuxTestSocket::expect_setup(self : QmuxTestSocket) -> Unit {
  assert_true(self.next() is StreamData(stream_id=3UL, fin=false, ..))
}

///|
async test "QMUX relays datagrams, fragmented live ingress, resets, and publication notices" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let pub_socket = QmuxTestSocket::new()
  let sub = QmuxTestSocket::new()
  let track = repair_test_track
  @async.with_task_group(group => {
    let publisher = group.spawn(() => {
      handle_ws_qmux_session_core(rt, ctx, pub_socket.adapter())
    })
    pub_socket.expect_setup()
    pub_socket.request(
      Publish(request_id=0UL, track~, track_alias=1UL, params=[], track_properties=[]),
    )
    assert_true(pub_socket.response() is RequestOk(..))
    let viewer = group.spawn(() => {
      handle_ws_qmux_session_core(rt, ctx, sub.adapter())
    })
    sub.expect_setup()
    sub.request(Subscribe(request_id=0UL, track~, params=[]))
    guard sub.response() is SubscribeOk(track_alias~, ..) else {
      fail("subscribe failed")
    }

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
      b"hello"[:],
    )
    pub_socket.send(Datagram(data=dg.to_bytes()))
    guard sub.next() is Datagram(data~) &&
      @wire.parse_object_datagram(data[:]) is Some(chunk) else {
      fail("missing datagram")
    }
    assert_eq(chunk.track_alias, track_alias)
    assert_eq(chunk.data.to_owned(), b"hello")
    let src = Buffer()
    let writer = @wire.SubgroupWriter::new({
      has_properties: false,
      subgroup_id_mode: Zero,
      end_of_group: false,
      default_priority: false,
      first_object: true,
      track_alias: 1UL,
      group_id: 5UL,
      subgroup_id: 0UL,
      priority: b'\x40',
    })
    let payload = Bytes::makei(ws_qmux_rx_slice_bytes + 15, i => {
      (i % 241).to_byte()
    })
    writer.write_header(src)
    writer.write_object(src, 0UL, b""[:], payload[:])
    pub_socket.send(StreamData(stream_id=6UL, fin=false, data=src.to_bytes()))
    let received = Buffer()
    while received.length() < payload.length() {
      guard sub.next() is StreamData(stream_id=7UL, fin=false, data~) else {
        fail("expected open subgroup stream")
      }
      received.write_bytesview(data[:])
    }
    let bytes = received.to_bytes()
    guard @wire.parse_uni_stream_header(bytes[:]) is Some((Subgroup(h), n)) else {
      fail("missing header")
    }
    assert_eq(h.track_alias, track_alias)
    let media = Buffer()
    @wire.SubgroupReader::new(h).feed(bytes[n:], false, c => {
      media.write_bytesview(c.data)
    })
    assert_true(media.to_bytes() == payload)
    pub_socket.send(ResetStream(stream_id=6UL, code=@wire.reset_cancelled))
    assert_true(sub.next() is ResetStream(stream_id=7UL, ..))
    pub_socket.request(PublishStateNotify(params=[]))
    assert_true(sub.response() is PublishStateNotify(..))
    pub_socket.request(
      PublishDone(
        status_code=@wire.pub_done_track_ended,
        stream_count=1UL,
        reason=b"finished",
      ),
    )
    guard sub.response() is PublishDone(reason~, status_code~, ..) else {
      fail("missing PUBLISH_DONE")
    }
    assert_eq(reason, b"finished")
    assert_eq(status_code, @wire.pub_done_track_ended)
    assert_false(rt.relay.is_publisher_bound(track))
    pub_socket.send(Close(code=0UL, reason=b""))
    sub.send(Close(code=0UL, reason=b""))
    publisher.wait()
    viewer.wait()
  })
  assert_eq(pub_socket.closed, 1)
  assert_eq(sub.closed, 1)
  assert_true(rt.ws_peers.is_empty())
  assert_eq(rt.relay.external_peer_count(), 0)
}

///|
async test "QMUX authorization, drain and kick preserve control order and reclaim grants" {
  let rt = session_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let viewer = QmuxTestSocket::new()
  let track = repair_test_track
  let claims = build_jwt_claims(
    subject="viewer",
    jti="ws-grant",
    root="room/test",
    sub_prefixes=["*"],
    generation=1L,
    max_bitrate_bps=420000L,
    exp_sec=@async.now() / 1000L + 60L,
  )
  let token = @cluster.string_to_utf8_bytes(
    sign_hs256_jwt(claims, b"session-local-test-fixture-32bytes"[:]),
  )
  let auth = @wire.encode_auth_token(
    UseValue(token_type=0UL, token_value=token),
  )
  let params : Array[@wire.MessageParam] = [
    { ptype: @wire.param_authorization_token, value: LenBytes(auth), },
  ]
  @async.with_task_group(group => {
    let server = group.spawn(() => {
      handle_ws_qmux_session_core(rt, ctx, viewer.adapter())
    })
    viewer.expect_setup()
    viewer.request(Subscribe(request_id=0UL, track~, params=[]))
    assert_true(viewer.response() is RequestError(..))
    viewer.request(
      SubscribeNamespace(request_id=4UL, prefix=track.track_ns, params~),
      sid=4UL,
    )
    assert_true(viewer.response(sid=4UL) is RequestOk(..))
    let wp = rt.ws_peers.values().to_array()[0]
    assert_eq(wp.max_bitrate_bps, 420000L)
    assert_eq(wp.stream_grants.length(), 1)
    assert_true(rt.peer_auth_claims(wp.peer_id) is Some(_))
    let uri = "https://next.test/ws"
    assert_eq(rt.trigger_local_goaway(uri, ctx.clock.now_us()), 1)
    (wp.wake_rx_fn)()
    guard viewer.next() is StreamData(stream_id=3UL, data~, ..) &&
      @wire.decode_control_msg(data[:])
      is Some((Goaway(new_session_uri~, ..), _)) else {
      fail("missing GOAWAY")
    }
    assert_eq(new_session_uri, @cluster.string_to_utf8_bytes(uri))
    (wp.kick_fn)(@wire.err_unauthorized)
    assert_false((wp.send_track_update_fn)(track, []))
    (wp.wake_rx_fn)()
    guard viewer.next() is Close(code~, reason~) else { fail("missing kick") }
    assert_eq(code, @wire.err_unauthorized)
    assert_eq(reason, b"participant kicked from room")
    server.wait()
    assert_true(rt.peer_auth_claims(wp.peer_id) is None)
  })
  assert_eq(viewer.closed, 1)
  assert_true(rt.ws_peers.is_empty())
  assert_true(rt.admission.peers.is_empty())
}

///|
async test "QMUX writer failure wakes a blocked reader and a new client can connect" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let bad = QmuxTestSocket::new()
  bad.fail_write = true
  @async.with_timeout(4000, () => {
    handle_ws_qmux_session_core(rt, ctx, bad.adapter())
  })
  assert_eq(bad.closed, 1)
  assert_true(rt.ws_peers.is_empty())
  let good = QmuxTestSocket::new()
  good.incoming.put(Wake)
  good.send(Close(code=0UL, reason=b""))
  @async.with_timeout(4000, () => {
    handle_ws_qmux_session_core(rt, ctx, good.adapter())
  })
  assert_eq(good.closed, 1)
  assert_eq(rt.relay.external_peer_count(), 0)
}

///|
async test "QMUX enforces the configured ingress budget before decoding an over-budget message" {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      allow_unauthenticated=true,
      max_ingress_bps=8000,
    ),
  )
  let socket = QmuxTestSocket::new()
  socket.incoming.put(Frame(Bytes::make(65537, b'\x00')))
  @async.with_timeout(4000, () => {
    handle_ws_qmux_session_core(rt, new_mirror_ctx(), socket.adapter())
  })
  assert_eq(socket.close_reason, Some("ingress rate exceeded"))
  assert_eq(socket.closed, 1)
  assert_eq(rt.relay.external_peer_count(), 0)
}

///|
async test "QMUX drains an upstream reset even after exhausting the subscriber's token bucket" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let owner = rt.relay.add_peer().unwrap()
  let track = repair_test_track
  ignore(rt.relay.register_publisher(owner, track, 3UL, kind=Video).unwrap())
  let viewer = QmuxTestSocket::new()
  @async.with_timeout(6000, () => {
    @async.with_task_group(group => {
      let server = group.spawn(() => {
        handle_ws_qmux_session_core(rt, ctx, viewer.adapter())
      })
      viewer.expect_setup()
      viewer.request(Subscribe(request_id=0UL, track~, params=[]))
      assert_true(viewer.response() is SubscribeOk(..))
      let peer = rt.ws_peers.values().to_array()[0]
      peer.max_bitrate_bps = 800L
      let data = Bytes::make(5200, b'\x01')
      let chunk = {
        ..repair_test_chunk(),
        data: data[:],
        payload_len: data.length(),
      }
      rt.relay.on_subgroup_header(owner, {
        has_properties: true,
        subgroup_id_mode: Explicit,
        end_of_group: false,
        default_priority: false,
        first_object: true,
        track_alias: chunk.track_alias,
        group_id: chunk.group_id,
        subgroup_id: chunk.subgroup_id,
        priority: chunk.priority,
      })
      let now = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
      ignore(rt.relay.on_object_chunk(owner, chunk, now))
      (peer.wake_rx_fn)()
      guard viewer.next() is StreamData(stream_id~, fin=false, data=wire) else {
        fail("subscriber missing first slice")
      }
      assert_true(wire.length() >= data.length())
      rt.relay.on_upstream_stream_reset(
        owner,
        chunk.track_alias,
        chunk.group_id,
        chunk.subgroup_id,
        code=@wire.reset_cancelled,
      )
      (peer.wake_rx_fn)()
      guard viewer.next() is ResetStream(stream_id=reset_id, code~) else {
        fail("reset blocked by rate limiter")
      }
      assert_eq(reset_id, stream_id)
      assert_eq(code, @wire.reset_cancelled)
      viewer.send(Close(code=0UL, reason=b""))
      server.wait()
    })
  })
  assert_true(rt.ws_peers.is_empty())
  assert_eq(viewer.closed, 1)
}

///|
async test "QMUX failed SFU probe wakes an idle session and releases its peer exactly once" {
  let rt = fetch_test_worker(b'\x00')
  let socket = QmuxTestSocket::new()
  let mut probes = 0
  let adapter = {
    ..socket.adapter(),
    ping: () => {
      probes += 1
      false
    },
  }
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let server = group.spawn(() => {
        handle_ws_qmux_session_core(rt, new_mirror_ctx(), adapter)
      })
      socket.expect_setup()
      let peer = rt.ws_peers.values().to_array()[0]
      peer.probe_requested = true
      server.wait()
      assert_false(peer.probe_requested)
    })
  })
  assert_eq(probes, 1)
  assert_eq(socket.closed, 1)
  assert_eq(rt.relay.external_peer_count(), 0)
  assert_true(rt.ws_peers.is_empty())
}
