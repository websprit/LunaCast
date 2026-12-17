///|
fn scheduling_fixture(
  kind~ : @relay.TrackKind = Video,
  key~ : Bool = false,
  temporal_id~ : Byte = b'\x00',
  event~ : Bool = false,
  track~ : @relay.TrackId = @relay.TrackId::invalid(),
  object_id~ : UInt64 = 1UL,
  replaced~ : Bool = true,
  timeout~ : UInt64 = 500UL,
  last~ : Bool = true,
) -> @relay.PeerStreamInfo {
  Media(
    sub={ req_id: 8UL, track, },
    kind~,
    group_id=42UL,
    object_id=if key { 0UL } else { object_id },
    is_keyframe=key,
    is_delta=kind == Video && !key,
    temporal_id~,
    auxiliary_event=event,
    newer_keyframe=replaced,
    pub_priority=b'\x80',
    arrival_ms=1200UL,
    delivery_timeout_ms=timeout,
    last_piece=last,
  )
}

///|
test "QUIC media priority preserves control, audio and base picture precedence" {
  let relay = @relay.RelayEngine::new()
  let peer = relay.add_peer().unwrap()
  let rank = info => media_stream_priority(relay, peer, info)
  assert_eq(rank(Missing), 0)
  assert_eq(rank(scheduling_fixture(kind=Data)), 0)
  let audio = rank(scheduling_fixture(kind=Audio))
  let idr = rank(scheduling_fixture(key=true))
  let delta = rank(scheduling_fixture())
  let event = rank(scheduling_fixture(kind=Data, event=true))
  let t1 = rank(scheduling_fixture(temporal_id=b'\x01'))
  let t2 = rank(scheduling_fixture(temporal_id=b'\x02'))
  assert_true(0 > audio && audio > idr && idr > repair_stream_priority)
  assert_true(
    repair_stream_priority > delta && delta > t1 && t1 > t2 && t2 > event,
  )
}

///|
test "only the subscribed room IDR parity object outranks delta repair" {
  let room = [b"room", b"test", b"publisher"]
  let parity = b"events-lc-idr-v1"
  for
    (parts, name, expected) in [
      (room, parity, -3),
      (room, b"events-lc-idr-v2", -3),
      (room, b"events-lc-idr-v1-sframe", -3),
      (room, b"events-lc-idr-v2-sframe", -3),
      (room, b"events-lc-idr-ack-v1", -8),
      (room, b"events-other", -8),
      ([b"other", b"test", b"publisher"], parity, -8),
      ([b"room", b"test"], parity, -8),
      ([b"room", b"test", b""], parity, -8),
      (room, b"e2ee-ctrl", 0),
    ] {
    let relay = @relay.RelayEngine::new()
    let publisher = relay.add_peer().unwrap()
    let peer = relay.add_peer().unwrap()
    let tr : @wire.FullTrackName = { track_ns: { parts, }, name, }
    let track = relay.register_publisher(publisher, tr, 3UL, kind=Data).unwrap()
    assert_true(relay.subscribe(peer, 8UL, tr) is Ok(..))
    let rank = info => media_stream_priority(relay, peer, info)
    let event = name != b"e2ee-ctrl"
    let first = scheduling_fixture(kind=Data, event~, track~, object_id=0UL)
    assert_eq(rank(first), expected)
    if expected == -3 {
      assert_true(rank(scheduling_fixture(key=true)) > expected)
      assert_true(expected > repair_stream_priority)
      assert_eq(rank(scheduling_fixture(kind=Data, event~, track~)), -8)
      assert_eq(rank(scheduling_fixture(kind=Data, event~, object_id=0UL)), -8)
      assert_eq(media_stream_priority(relay, publisher, first), -8)
    }
  }
}

///|
test "keyframe mode preserves other policies, control, audio and SVC priorities" {
  for
    (value, rank, expire, keyframe) in [
      ("off", false, false, false),
      ("priority", true, false, false),
      ("expire", false, true, false),
      ("both", true, true, false),
      ("keyframe", true, false, true),
      ("unknown", false, false, false),
    ] {
    let policy = MediaPolicy::parse(value)
    assert_eq(policy.rank, rank)
    assert_eq(policy.expire, expire)
    assert_eq(policy.keyframe, keyframe)
  }
  let relay = @relay.RelayEngine::new()
  let peer = relay.add_peer().unwrap()
  let rank = info => media_stream_priority(relay, peer, info, keyframe=true)
  let control = rank(scheduling_fixture(kind=Data))
  let audio = rank(scheduling_fixture(kind=Audio))
  let idr = rank(scheduling_fixture(key=true))
  let delta = rank(scheduling_fixture())
  assert_true(control > audio && audio > keyframe_retry_priority)
  assert_true(keyframe_retry_priority > idr && idr > repair_stream_priority)
  assert_true(repair_stream_priority > delta)
  let t1 = rank(scheduling_fixture(temporal_id=b'\x01'))
  let t2 = rank(scheduling_fixture(temporal_id=b'\x02'))
  assert_true(delta > t1 && t1 > t2)
}

///|
fn keyframe_peer(
  relay : @relay.RelayEngine,
  publisher : @relay.PeerId,
) -> (ActivePeerConn, @driver.QuicPeer, @conn.Sender, @wire.ObjectChunk) raise {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let fixture = RepairTestPeer::new(relay, cert)
  let pc = ActivePeerConn::new(
    fixture.pc.peer_id,
    ws_peers=Map([]),
    policy=MediaPolicy::parse("keyframe"),
  )
  pc.moqt = fixture.pc.moqt
  let sess = fixture.sess
  let sender = fixture.endpoint.conn(sess.cid).unwrap().sender
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"netem", b"sender1"], },
    name: b"video-720p-sframe",
  }
  ignore(relay.register_publisher(publisher, track, 3UL, kind=Video).unwrap())
  assert_true(relay.subscribe(pc.peer_id, 8UL, track) is Ok(..))
  let props = Buffer()
  @wire.encode_kvps(props, [BytesPair(9UL, b"\xe0")])
  let key : @wire.ObjectChunk = {
    delivery: Subgroup,
    track_alias: 3UL,
    request_id: 0UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    priority: b'\x80',
    default_priority: false,
    end_of_group: false,
    status: @wire.obj_status_normal,
    properties: props.to_bytes()[:],
    payload_len: 4,
    offset: 0,
    data: b"data"[:],
  }
  (pc, sess, sender, key)
}

///|
test "a sent IDR beats an older parity loss after audio at the actual MoonQUIC sender" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let (pc, sess, sender, key) = keyframe_peer(relay, publisher)
  let trace = MediaTrace::new()
  pc.media_trace = Some(trace)
  pc.observe_media(sess)
  let parity = sess.open_uni()
  sess.write(parity, b"parity", fin=true)
  sess.set_stream_priority(parity, -3)
  ignore(sender.poll_send(20_000L).unwrap())
  ignore(relay.on_object_chunk(publisher, key, 21UL))
  relay.on_subgroup_finished(publisher, 3UL, 1UL, false, now_ms=21UL)
  pc.pump_media_out(sess, relay, 21UL)
  let sid = pc.out_uni[0].quic_sid
  assert_true(pc.out_uni[0].recovery is AwaitFin)
  pc.pump_media_out(sess, relay, 21UL)
  assert_true(pc.out_uni[0].recovery is AwaitFin)
  let (pn, first) = sender.poll_send(21_000L).unwrap()
  assert_true(first[0] is Stream(id~, fin=true, ..) && id == sid)
  assert_true(pc.out_uni[0].recovery is FinSent)
  // ACK only the three subsequent packets to trigger packet threshold loss
  // of both parity and the completed IDR. Neither is a PTO probe.
  for i in 1..<=3 {
    sess.write(sess.open_uni(), b"later", fin=true)
    ignore(sender.poll_send(21_000L + i.to_int64() * 1000L).unwrap())
  }
  sender.on_ack(
    Ack(largest=pn.reinterpret_as_uint64() + 3UL, delay=0UL, first_range=2UL, ranges=[]),
    60_000L,
  )
  pc.pump_media_out(sess, relay, 60UL)
  assert_true(pc.out_uni[0].recovery is Promoted)
  assert_true(trace.streams[sid].promoted)
  assert_eq(trace.streams[sid].repeats, 0UL)
  let audio = sess.open_uni()
  sess.write(audio, b"live", fin=true)
  sess.set_stream_priority(audio, -1)
  for expected in [audio, sid, parity] {
    let (_, frames) = sender.poll_send(61_000L).unwrap()
    assert_true(frames[0] is Stream(id~, ..) && id == expected)
  }
  assert_eq(trace.streams[sid].repeats, 1UL)
  // A replacement at the output of this pump must demote the old IDR
  // before the next poll, even if none of its bytes have been ACKed.
  ignore(relay.on_object_chunk(publisher, { ..key, group_id: 2UL, }, 62UL))
  relay.on_subgroup_finished(publisher, 3UL, 2UL, false, now_ms=62UL)
  pc.pump_media_out(sess, relay, 62UL)
  assert_true(pc.out_uni[0].recovery is Inactive)
  assert_false(trace.streams[sid].promoted)
  assert_true(sess.buffered(sid) > 0UL)

  // Scheduling does not depend on diagnostics being enabled.
  pc.media_trace = None
  pc.observe_media(sess)
  let next = pc.out_uni[1]
  ignore(sender.poll_send(63_000L).unwrap())
  pc.pump_media_out(sess, relay, 63UL)
  assert_true(next.recovery is Promoted)
  // A following object sharing the same stream excludes it from the
  // retry-only boost, even when the opening object was a keyframe.
  let mixed = { ..key, group_id: 3UL, }
  let dependent = Buffer()
  @wire.encode_kvps(dependent, [BytesPair(9UL, b"\xc0")])
  let delta = { ..mixed, object_id: 1UL, properties: dependent.to_bytes()[:], }
  ignore(relay.on_object_chunk(publisher, mixed, 64UL))
  ignore(relay.on_object_chunk(publisher, delta, 65UL))
  relay.on_subgroup_finished(publisher, 3UL, 3UL, false, now_ms=65UL)
  pc.pump_media_out(sess, relay, 65UL)
  assert_eq(pc.out_uni.length(), 3)
  let shared = pc.out_uni[2]
  assert_true(shared.recovery is Inactive)
  assert_true(shared.fin_written)
  ignore(sender.poll_send(66_000L).unwrap())
  pc.pump_media_out(sess, relay, 66UL)
  assert_true(shared.recovery is Inactive)
}

///|
test "ACK of the last IDR packet or a standalone FIN still prioritizes a lost first fragment" {
  for separate_fin in [false, true] {
    let relay = @relay.RelayEngine::new()
    let publisher = relay.add_peer().unwrap()
    let (pc, sess, sender, key) = keyframe_peer(relay, publisher)
    pc.observe_media(sess)
    let earlier = sess.open_uni()
    sess.write(earlier, b"parity", fin=true)
    sess.set_stream_priority(earlier, -3)
    let (start, _) = sender.poll_send(20_000L).unwrap()
    let length = sender.sched.frame.to_int() * 3 + 40
    let data = Bytes::make(length, b'\x33')
    ignore(
      relay.on_object_chunk(
        publisher,
        { ..key, payload_len: length, data: data[:], },
        21UL,
      ),
    )
    if !separate_fin {
      relay.on_subgroup_finished(publisher, 3UL, 1UL, false, now_ms=21UL)
    }
    pc.pump_media_out(sess, relay, 21UL)
    let slot = pc.out_uni[0]
    let sid = slot.quic_sid
    let mut last = start
    for i in 0..<4 {
      assert_true(slot.recovery is AwaitFin)
      let (pn, frames) = sender
        .poll_send(22_000L + 1000L * i.to_int64())
        .unwrap()
      last = pn
      assert_true(
        frames[0] is Stream(id~, fin~, ..) &&
        id == sid &&
        fin == (i == 3 && !separate_fin),
      )
    }
    if separate_fin {
      assert_true(slot.recovery is AwaitFin)
      relay.on_subgroup_finished(publisher, 3UL, 1UL, false, now_ms=26UL)
      pc.pump_media_out(sess, relay, 26UL)
      assert_true(slot.recovery is AwaitFin)
      let (pn, frames) = sender.poll_send(26_000L).unwrap()
      assert_true(frames[0] is Stream(id~, data=b"", fin=true, ..) && id == sid)
      last = pn
    }
    assert_true(slot.recovery is FinSent)
    sender.on_ack(
      Ack(largest=last.reinterpret_as_uint64(), delay=0UL, first_range=0UL, ranges=[]),
      60_000L,
    )
    pc.pump_media_out(sess, relay, 60UL)
    assert_true(slot.recovery is Promoted)
    let (retry, frames) = sender.poll_send(61_000L).unwrap()
    assert_true(
      frames[0] is Stream(id~, offset=0UL, fin=false, ..) && id == sid,
    )
    // A cumulative late ACK frees the original stream and the retry.
    sender.on_ack(
      Ack(
        largest=retry.reinterpret_as_uint64(),
        delay=0UL,
        first_range=(retry - start).reinterpret_as_uint64(),
        ranges=[],
      ),
      64_000L,
    )
    pc.pump_media_out(sess, relay, 64UL)
    assert_eq(sess.buffered(sid), 0UL)
    assert_true(pc.out_uni.is_empty())
  }
}

///|
test "retire only a fully submitted replaced delta with an elapsed positive deadline" {
  let delta = scheduling_fixture()
  assert_eq(media_stream_expiry(delta), 1700UL)
  assert_eq(media_stream_expiry(scheduling_fixture(kind=Audio)), 0UL)
  assert_eq(media_stream_expiry(scheduling_fixture(kind=Data)), 0UL)
  assert_eq(media_stream_expiry(scheduling_fixture(key=true)), 0UL)
  assert_eq(media_stream_expiry(scheduling_fixture(timeout=0UL)), 0UL)
  assert_eq(media_stream_expiry(scheduling_fixture(last=false)), 1700UL)
  assert_false(replaced_delta(scheduling_fixture(last=false)))
  assert_eq(
    media_stream_expiry(scheduling_fixture(timeout=0xFFFF_FFFF_FFFF_FFFFUL)),
    0UL,
  )
  assert_false(replaced_delta(scheduling_fixture(replaced=false)))
  assert_false(replaced_delta(scheduling_fixture(key=true)))
  assert_true(replaced_delta(delta))
  assert_false(replaced_delta(Missing))
}

///|
test "REQUEST_UPDATE revises deadlines on an already submitted delta" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let peer = relay.add_peer().unwrap()
  let pc = ActivePeerConn::new(peer, ws_peers=Map([]))
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"deadline"], },
    name: b"video",
  }
  ignore(relay.register_publisher(publisher, track, 3UL, kind=Video).unwrap())
  assert_true(relay.subscribe(peer, 8UL, track) is Ok(..))
  // LOC Video Frame Marking, with the I bit set only on the newer group.
  let props = Buffer()
  @wire.encode_kvps(props, [BytesPair(9UL, b"\xc0")])
  let delta : @wire.ObjectChunk = {
    delivery: Subgroup,
    track_alias: 3UL,
    request_id: 0UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    object_id: 1UL,
    priority: b'\x80',
    default_priority: false,
    end_of_group: false,
    status: @wire.obj_status_normal,
    properties: props.to_bytes()[:],
    payload_len: 4,
    offset: 0,
    data: b"data"[:],
  }
  ignore(relay.on_object_chunk(publisher, delta, 100UL))
  relay.on_subgroup_finished(publisher, 3UL, 1UL, false, now_ms=101UL)
  guard relay.poll_peer_next(peer, 101UL)
    is SendSubgroupObject(stream_id=sid, fin=true, ..) else {
    fail("expected a single delta with FIN")
  }
  let info = relay.peer_stream_info(peer, sid)
  let slot : OutUniTrack = {
    pacer_sid: sid,
    quic_sid: 7UL,
    unacked_bytes: 4,
    fin_written: true,
    recovery: Inactive,
    single_delta: delta_candidate(info),
    delta_expiry_ms: media_stream_expiry(info),
  }
  assert_true(slot.single_delta)
  assert_eq(slot.delta_expiry_ms, 0UL)
  let key = Buffer()
  @wire.encode_kvps(key, [BytesPair(9UL, b"\xe0")])
  ignore(
    relay.on_object_chunk(
      publisher,
      { ..delta, group_id: 2UL, object_id: 0UL, properties: key.to_bytes()[:], },
      102UL,
    ),
  )
  ignore(relay.poll_peer_next(peer, 102UL))
  assert_true(replaced_delta(relay.peer_stream_info(peer, sid)))
  assert_false(pc.delivery_timeouts_changed(relay))
  for
    (timeout, now, due) in [
      (500UL, 599UL, false),
      (1500UL, 600UL, false),
      (0UL, 1600UL, false),
      (2000UL, 1600UL, false),
      (1000UL, 1600UL, true),
      (0UL, 1600UL, false),
      (500UL, 1600UL, true),
    ] {
    assert_true(
      relay.update_subscription(peer, 8UL, [
        { ptype: @wire.param_object_delivery_timeout, value: VarInt(timeout), },
      ]),
    )
    let refresh = pc.delivery_timeouts_changed(relay)
    assert_true(refresh)
    assert_eq(slot.delta_due(relay, peer, now, refresh), due)
    assert_false(pc.delivery_timeouts_changed(relay))
    assert_eq(slot.delta_due(relay, peer, now, false), due)
  }
  slot.fin_written = false
  assert_false(slot.delta_due(relay, peer, 1700UL, false))
  slot.fin_written = true
  slot.unacked_bytes = 0
  assert_false(slot.delta_due(relay, peer, 1700UL, false))
}
