///|
fn scheduling_fixture(
  kind~ : @relay.TrackKind = Video,
  key~ : Bool = false,
  temporal_id~ : Byte = b'\x00',
  event~ : Bool = false,
  replaced~ : Bool = true,
  timeout~ : UInt64 = 500UL,
  last~ : Bool = true,
) -> @relay.PeerStreamInfo {
  Media(
    sub={ req_id: 8UL, track: @relay.TrackId::invalid(), },
    kind~,
    group_id=42UL,
    object_id=if key { 0UL } else { 1UL },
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
  assert_eq(media_stream_priority(Missing), 0)
  assert_eq(media_stream_priority(scheduling_fixture(kind=Data)), 0)
  let audio = media_stream_priority(scheduling_fixture(kind=Audio))
  let idr = media_stream_priority(scheduling_fixture(key=true))
  let delta = media_stream_priority(scheduling_fixture())
  let event = media_stream_priority(scheduling_fixture(kind=Data, event=true))
  let t1 = media_stream_priority(scheduling_fixture(temporal_id=b'\x01'))
  let t2 = media_stream_priority(scheduling_fixture(temporal_id=b'\x02'))
  assert_true(
    0 > audio && audio > repair_stream_priority && repair_stream_priority > idr,
  )
  assert_true(idr > delta && delta > t1 && t1 > t2 && t2 > event)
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
