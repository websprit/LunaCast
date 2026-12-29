///|
let pump_video : @wire.FullTrackName = {
  track_ns: { parts: [b"room", b"netem", b"sender1"], },
  name: b"video-720p-sframe",
}

///|
fn pump_chunk(
  group_id : UInt64,
  key : Bool,
  size~ : Int32 = 12,
) -> @wire.ObjectChunk raise {
  let props = Buffer()
  @wire.encode_kvps(props, [BytesPair(9UL, if key { b"\xe0" } else { b"\xc0" })])
  {
    ..repair_test_chunk(),
    group_id,
    subgroup_id: 0UL,
    object_id: if key {
      0UL
    } else {
      1UL
    },
    properties: props.to_bytes()[:],
    payload_len: size,
    data: Bytes::make(size, b'\x34')[:],
  }
}

///|
fn RepairTestPeer::pump_packets(
  self : RepairTestPeer,
  us : Int64,
) -> Unit raise {
  while self.endpoint.poll_out(us) is Some((pkt, _)) {
    self.client.recv(pkt, us)
  }
}

///|
test "QUIC media rate debt blocks new payloads but not RESET_STREAM on native or WebTransport" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for
    (wt, limited) in [
      (false, true),
      (true, true),
      (false, false),
      (true, false),
    ] {
    let relay = @relay.RelayEngine::new()
    let owner = relay.add_peer().unwrap()
    let viewer = RepairTestPeer::new(relay, cert)
    let pc = viewer.pc
    pc.is_wt = wt
    if wt {
      pc.wt_session_id = Some(0UL)
    }
    let trace = MediaTrace::new()
    pc.media_trace = Some(trace)
    pc.observe_media(viewer.sess)
    if limited {
      pc.max_bitrate_bps = 8000L
    }
    ignore(
      relay.register_publisher(owner, pump_video, 3UL, kind=Video).unwrap(),
    )
    assert_true(relay.subscribe(pc.peer_id, 8UL, pump_video) is Ok(..))
    let chunk = pump_chunk(1UL, true, size=4097)
    relay.on_subgroup_header(
      owner,
      {
        track_alias: 3UL,
        group_id: 1UL,
        subgroup_id: 0UL,
        subgroup_id_mode: Zero,
        has_properties: true,
        first_object: true,
        end_of_group: false,
        default_priority: false,
        priority: chunk.priority,
      },
      stream_id=6UL,
    )
    assert_eq(relay.on_object_chunk(owner, chunk, 100UL, stream_id=6UL), 1)
    pc.pump_media_out(viewer.sess, relay, 100UL)
    assert_eq(pc.media_rate.can_send(), !limited)
    assert_eq(pc.out_uni.length(), 1)
    let sid = pc.out_uni[0].quic_sid
    assert_true(trace.streams.contains(sid))
    viewer.pump_packets(100000L)
    assert_true(trace.streams[sid].new_bytes > 0UL)
    relay.on_upstream_stream_reset(
      owner,
      3UL,
      1UL,
      0UL,
      stream_id=6UL,
      code=@wire.reset_cancelled,
    )
    pc.pump_media_out(viewer.sess, relay, 101UL)
    assert_true(pc.out_uni.is_empty())
    assert_true(trace.streams.is_empty())
    viewer.pump_packets(120000L)
    let code = if wt {
      @webtransport_h3.wt_app_code_to_h3(@wire.reset_cancelled.to_uint())
    } else {
      @wire.reset_cancelled
    }
    assert_true(viewer.client.take_events().contains(Reset(sid, code)))
    assert_eq(relay.peer_stats(pc.peer_id).unwrap().active_streams, 0)
    pc.pump_media_out(viewer.sess, relay, 250UL)
    assert_true(pc.media_rate.can_send())
  }
}

///|
test "datagrams reach the client with the negotiated WebTransport context and exact media" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for wt in [false, true] {
    let relay = @relay.RelayEngine::new()
    let owner = relay.add_peer().unwrap()
    let viewer = RepairTestPeer::new(relay, cert)
    let pc = viewer.pc
    pc.is_wt = wt
    if wt {
      pc.wt_session_id = Some(12UL)
    }
    ignore(
      relay.register_publisher(owner, pump_video, 3UL, kind=Audio).unwrap(),
    )
    assert_true(relay.subscribe(pc.peer_id, 8UL, pump_video) is Ok(..))
    let dg = {
      ..repair_test_chunk(),
      delivery: @wire.Datagram,
      subgroup_id: 0UL,
      end_of_group: true,
      properties: b""[:],
    }
    assert_eq(relay.on_object_chunk(owner, dg, 99UL), 1)
    pc.max_bitrate_bps = 8000L
    pc.pump_media_out(viewer.sess, relay, 100UL)
    viewer.pump_packets(100000L)
    guard viewer.client.take_datagrams() is [packet] else {
      fail("missing datagram")
    }
    let data = if wt {
      assert_eq(packet[0], b'\x03')
      packet[1:]
    } else {
      packet[:]
    }
    guard @wire.parse_object_datagram(data) is Some(decoded) else {
      fail("missing object")
    }
    assert_eq(decoded.data.to_owned(), b"ciphertext")
    assert_eq(decoded.group_id, dg.group_id)
    assert_true(decoded.end_of_group)
    assert_eq(pc.media_rate.bytes, 4096L - data.length().to_int64())
    assert_true(pc.out_uni.is_empty())
  }
}

///|
test "revised deadline retires only the superseded delta and preserves the new keyframe" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let owner = relay.add_peer().unwrap()
  let fixture = RepairTestPeer::new(relay, cert)
  let pc = { ..fixture.pc, policy: MediaPolicy::parse("both"), }
  let trace = MediaTrace::new()
  pc.media_trace = Some(trace)
  pc.observe_media(fixture.sess)
  ignore(relay.register_publisher(owner, pump_video, 3UL, kind=Video).unwrap())
  assert_true(relay.subscribe(pc.peer_id, 8UL, pump_video) is Ok(..))
  for id in [1UL, 2UL] {
    assert_eq(
      relay.on_object_chunk(owner, pump_chunk(id, id == 2UL), 99UL + id),
      1,
    )
    relay.on_subgroup_finished(owner, 3UL, id, false, now_ms=99UL + id)
    pc.pump_media_out(fixture.sess, relay, 99UL + id)
  }
  assert_eq(pc.out_uni.length(), 2)
  let delta = pc.out_uni[0]
  let key = pc.out_uni[1]
  assert_true(delta.single_delta && !key.single_delta)
  assert_true(
    relay.update_subscription(pc.peer_id, 8UL, [
      { ptype: @wire.param_object_delivery_timeout, value: VarInt(50UL), },
    ]),
  )
  pc.pump_media_out(fixture.sess, relay, 149UL)
  assert_eq(pc.out_uni.length(), 2)
  assert_eq(delta.delta_expiry_ms, 150UL)
  pc.pump_media_out(fixture.sess, relay, 150UL)
  assert_eq(pc.out_uni.length(), 1)
  assert_eq(pc.out_uni[0].quic_sid, key.quic_sid)
  assert_false(trace.streams.contains(delta.quic_sid))
  assert_true(trace.streams.contains(key.quic_sid))
  fixture.pump_packets(151000L)
  assert_true(
    fixture.client
    .take_events()
    .contains(Reset(delta.quic_sid, @wire.reset_delivery_timeout)),
  )
  assert_true(fixture.client.read(key.quic_sid).length() > 0)
  assert_true(fixture.client.finished(key.quic_sid))
  fixture.client.tick(190000L)
  for pkt in fixture.client.poll_out(190000L) {
    fixture.endpoint.recv(
      pkt,
      @socket.Addr::parse("127.0.0.1:9000"),
      191000L,
      wall=@async.now() / 1000L,
    )
  }
  pc.pump_media_out(fixture.sess, relay, 192UL)
  assert_true(pc.out_uni.is_empty())
  assert_true(trace.streams.is_empty())
}

///|
test "a media stream cap smaller than the relay pacer evicts the oldest unacknowledged stream" {
  let cfg = {
    ..@relay.RelayConfig::default(),
    max_active_streams_per_peer: max_out_uni_per_conn + 2,
  }
  let relay = @relay.RelayEngine::new(config=cfg)
  let owner = relay.add_peer().unwrap()
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let peer = RepairTestPeer::new(relay, cert, uni_credit=512UL)
  let pc = peer.pc
  let trace = MediaTrace::new()
  pc.media_trace = Some(trace)
  ignore(relay.register_publisher(owner, pump_video, 3UL, kind=Data).unwrap())
  assert_true(relay.subscribe(pc.peer_id, 8UL, pump_video) is Ok(..))
  for i in 0..<=max_out_uni_per_conn {
    let obj = {
      ..repair_test_chunk(),
      group_id: i.to_uint64(),
      subgroup_id: 0UL,
      object_id: 0UL,
      properties: b""[:],
    }
    assert_eq(relay.on_object_chunk(owner, obj, 100UL), 1)
    relay.on_subgroup_finished(owner, 3UL, obj.group_id, false, now_ms=100UL)
    pc.pump_media_out(peer.sess, relay, 100UL)
    if i == 0 {
      assert_eq(pc.out_uni[0].quic_sid, 3UL)
      assert_true(peer.sess.buffered(3UL) > 0UL)
    }
  }
  assert_eq(pc.out_uni.length(), max_out_uni_per_conn)
  assert_eq(pc.out_uni[0].quic_sid, 7UL)
  assert_eq(
    relay.peer_stats(pc.peer_id).unwrap().active_streams,
    max_out_uni_per_conn,
  )
  peer.pump_packets(101000L)
  assert_true(
    peer.client.take_events().contains(Reset(3UL, @wire.reset_delivery_timeout)),
  )
}

///|
test "camera diagnostics track bound video and retire trace state when keyframes are superseded" {
  let relay = @relay.RelayEngine::new()
  let owner = relay.add_peer().unwrap()
  let (pc, sess, sender, key) = keyframe_peer(relay, owner)
  let trace = MediaTrace::new()
  let msg = @wire.encode_control_msg(
    Publish(request_id=0UL, track=pump_video, track_alias=3UL, params=[], track_properties=[]),
  )
  pc.moqt.on_bidi_stream_data(0UL, msg[:], false)
  assert_eq(pc.moqt.rx_track_for_alias(3UL), Some(pump_video))
  trace.ingest(pc.moqt, key)
  pc.media_trace = Some(trace)
  pc.observe_media(sess)
  for gid in [1UL, 2UL] {
    assert_eq(
      relay.on_object_chunk(owner, { ..key, group_id: gid, }, 100UL + gid),
      1,
    )
    relay.on_subgroup_finished(owner, 3UL, gid, false, now_ms=100UL + gid)
    pc.pump_media_out(sess, relay, 100UL + gid)
    let slot = pc.out_uni[gid.to_int() - 1]
    assert_true(slot.recovery is AwaitFin)
    assert_true(
      sender.poll_send(110000L + gid.reinterpret_as_int64() * 20000L) is Some(_),
    )
    assert_true(slot.recovery is FinSent)
    pc.pump_media_out(sess, relay, 100UL + gid)
    assert_true(slot.recovery is Promoted)
    assert_true(trace.streams[slot.quic_sid].promoted)
  }
  assert_false(trace.streams[pc.out_uni[0].quic_sid].promoted)
  assert_true(pc.out_uni[0].recovery is Inactive)
}
