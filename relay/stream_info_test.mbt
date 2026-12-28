///|
test "MSF event naming takes precedence over media suffixes without claiming custom tracks" {
  for
    name in [
      b"EVENTS", b"event", b"CAPTION", b"captions", b"Transcript", b"chat", b"E2EE-CTRL",
      b"audio-events", b"VIDEO-events", b"events-lc-fec-v1-audio",
    ] {
    let track = mk_track([b"room", b"test", b"publisher"], name)
    assert_true(@relay.is_event_timeline_name(name))
    assert_true(@relay.classify_track_kind_and_cache(track) is (Data, None))
  }
  for
    name in [b"camera-events-extra", b"eventsplus", b"chatcam", b"lectern-avc"] {
    let track = mk_track([b"room", b"test", b"publisher"], name)
    assert_false(@relay.is_event_timeline_name(name))
    assert_true(@relay.classify_track_kind_and_cache(track) is (Video, None))
  }
  let mic = mk_track([b"room", b"test", b"publisher"], b"AuDio-sframe")
  assert_true(
    @relay.classify_track_kind_and_cache(mic) is (Audio, Some(Disabled)),
  )
}

///|
test "only auxiliary event streams carry a lower scheduling hint" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let peer = relay.add_peer().unwrap()
  for
    (track_alias, name, auxiliary) in [
      (1UL, b"events-lc-fec-v1-video", true),
      (2UL, b"e2ee-ctrl", false),
      (3UL, b"custom-data", false),
    ] {
    let track = mk_track([b"room", b"test", b"publisher"], name)
    let tid = if name == b"custom-data" {
      relay
      .register_publisher(publisher, track, track_alias, kind=Data)
      .unwrap()
    } else {
      relay.register_publisher(publisher, track, track_alias).unwrap()
    }
    assert_true(relay.track_stats(tid) is Some({ kind: Data, .. }))
    assert_true(relay.subscribe(peer, track_alias, track) is Ok(..))
    ignore(
      relay.on_object_chunk(
        publisher,
        mk_chunk(track_alias, 1UL, 0UL, 0UL, b"", b"data"),
        100UL,
      ),
    )
    guard relay.poll_peer_next(peer, 101UL)
      is SendSubgroupObject(stream_id=sid, ..) else {
      fail("missing data stream")
    }
    assert_true(
      relay.peer_stream_info(peer, sid)
      is Media(
        kind=Data,
        auxiliary_event~,
        is_keyframe=false,
        is_delta=false,
        ..
      ) &&
      auxiliary_event == auxiliary,
    )
  }
}

///|
test "stream info describes the last emitted object and complete replacement" {
  let relay = @relay.RelayEngine::new()
  let pub_peer = relay.add_peer().unwrap()
  let sub_peer = relay.add_peer().unwrap()
  let track = mk_track([b"room", b"stream-info"], b"video")
  let tid = relay.register_publisher(pub_peer, track, 3UL, kind=Video).unwrap()
  let params : Array[@wire.MessageParam] = [
    { ptype: @wire.param_object_delivery_timeout, value: VarInt(500UL), },
  ]
  assert_true(relay.subscribe(sub_peer, 8UL, track, params~) is Ok(..))
  let delta = mk_loc_video_props(0UL, false, false, b'\x00')
  ignore(
    relay.on_object_chunk(
      pub_peer,
      mk_chunk(3UL, 1UL, 0UL, 0UL, delta, b"first"),
      10UL,
    ),
  )
  guard relay.poll_peer_next(sub_peer, 11UL)
    is SendSubgroupObject(stream_id=old, ..) else {
    fail("missing first stream")
  }
  assert_eq(
    relay.peer_stream_info(sub_peer, old),
    @relay.PeerStreamInfo::Media(
      sub={ req_id: 8UL, track: tid, },
      kind=Video,
      group_id=1UL,
      object_id=0UL,
      is_keyframe=false,
      is_delta=true,
      temporal_id=b'\x00',
      auxiliary_event=false,
      newer_keyframe=false,
      pub_priority=b'\x80',
      arrival_ms=10UL,
      delivery_timeout_ms=500UL,
      last_piece=true,
    ),
  )
  assert_true(relay.peer_stream_info(pub_peer, old) is Missing)
  let kf = mk_loc_video_props(90000UL, true, false, b'\x00')
  let chunk = mk_chunk(3UL, 2UL, 1UL, 9UL, kf, b"abc", priority=b'\x20')
  ignore(relay.on_object_chunk(pub_peer, { ..chunk, payload_len: 6, }, 12UL))
  guard relay.poll_peer_next(sub_peer, 12UL)
    is SendSubgroupObject(stream_id=fresh, ..) else {
    fail("missing keyframe")
  }
  assert_true(
    relay.peer_stream_info(sub_peer, fresh)
    is Media(
      is_keyframe=true,
      group_id=2UL,
      object_id=9UL,
      last_piece=false,
      ..
    ),
  )
  assert_true(
    relay.peer_stream_info(sub_peer, old) is Media(newer_keyframe=false, ..),
  )
  ignore(
    relay.on_object_chunk(
      pub_peer,
      {
        ..chunk,
        payload_len: 6,
        data: b"def"[:],
        properties: b""[:],
        offset: 3,
      },
      13UL,
    ),
  )
  assert_true(
    relay.peer_stream_info(sub_peer, old) is Media(newer_keyframe=false, ..),
  )
  ignore(relay.poll_peer_next(sub_peer, 14UL))
  assert_true(
    relay.peer_stream_info(sub_peer, fresh)
    is Media(
      is_keyframe=true,
      pub_priority=b'\x20',
      arrival_ms=12UL,
      last_piece=true,
      ..
    ),
  )
  assert_true(
    relay.peer_stream_info(sub_peer, old) is Media(newer_keyframe=true, ..),
  )
  relay.on_peer_stream_evicted(sub_peer, old)
  assert_true(relay.peer_stream_info(sub_peer, old) is Missing)
}

///|
test "audio metadata survives FIN until its transport credit drains" {
  let relay = @relay.RelayEngine::new()
  let pub_peer = relay.add_peer().unwrap()
  let sub_peer = relay.add_peer().unwrap()
  let track = mk_track([b"room", b"stream-info"], b"audio")
  ignore(relay.register_publisher(pub_peer, track, 0UL, kind=Audio))
  assert_true(relay.subscribe(sub_peer, 0UL, track, kind_hint=Audio) is Ok(..))
  ignore(
    relay.on_object_chunk(
      pub_peer,
      mk_chunk(0UL, 0UL, 0UL, 0UL, b"", b"sample", priority=b'\x10'),
      10UL,
    ),
  )
  relay.on_subgroup_finished(pub_peer, 0UL, 0UL, false, now_ms=11UL)
  guard relay.poll_peer_next(sub_peer, 12UL)
    is SendSubgroupObject(stream_id=sid, prefix~, payload~, fin=true) else {
    fail("expected audio stream with FIN")
  }
  relay.on_peer_stream_acked(sub_peer, sid, prefix.length())
  assert_eq(relay.peer_audio_drains(sub_peer), 0UL)
  assert_true(
    relay.peer_stream_info(sub_peer, sid)
    is Media(
      kind=Audio,
      is_keyframe=false,
      pub_priority=b'\x10',
      last_piece=true,
      ..
    ),
  )
  relay.on_peer_stream_acked(sub_peer, sid, payload.length())
  assert_eq(relay.peer_audio_drains(sub_peer), 1UL)
  relay.on_peer_stream_acked(sub_peer, sid, payload.length())
  assert_eq(relay.peer_audio_drains(sub_peer), 1UL)
  assert_eq(relay.peer_audio_drains(pub_peer), 0UL)
  assert_true(relay.peer_stream_info(sub_peer, sid) is Missing)
}

///|
test "independent spatial layers, unmarked frames and status objects are not deltas" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let peer = relay.add_peer().unwrap()
  let track = mk_track([b"room", b"classification"], b"video")
  ignore(relay.register_publisher(publisher, track, 3UL, kind=Video).unwrap())
  assert_true(relay.subscribe(peer, 8UL, track) is Ok(..))
  let props = Buffer()
  @loc.encode_loc_properties(props, svc_meta(independent=true, lid=b'\x01'))
  let marked = mk_loc_video_props(0UL, false, false, b'\x00')
  for
    chunk in [
      mk_chunk(3UL, 1UL, 1UL, 1UL, props.to_bytes(), b"enhancement"),
      mk_chunk(3UL, 2UL, 1UL, 1UL, b"", b"unknown"),
      mk_chunk(
        3UL,
        3UL,
        1UL,
        1UL,
        marked,
        b"",
        status=@wire.obj_status_end_of_group,
      ),
      mk_chunk(
        3UL,
        4UL,
        1UL,
        1UL,
        marked,
        b"",
        status=@wire.obj_status_end_of_track,
      ),
    ] {
    ignore(relay.on_object_chunk(publisher, chunk, 10UL))
    guard relay.poll_peer_next(peer, 10UL)
      is SendSubgroupObject(stream_id=sid, ..) else {
      fail("missing video stream")
    }
    assert_true(
      relay.peer_stream_info(peer, sid)
      is Media(is_keyframe=false, is_delta=false, ..),
    )
  }
}

///|
test "a fragmented delta keeps its original arrival and uses the revised timeout at FIN" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let peer = relay.add_peer().unwrap()
  let track = mk_track([b"room", b"fragments"], b"video")
  ignore(relay.register_publisher(publisher, track, 3UL, kind=Video).unwrap())
  assert_true(relay.subscribe(peer, 8UL, track) is Ok(..))
  let mark = mk_loc_video_props(0UL, false, false, b'\x00')
  let chunk = mk_chunk(3UL, 1UL, 0UL, 1UL, mark, b"abc")
  ignore(relay.on_object_chunk(publisher, { ..chunk, payload_len: 6, }, 100UL))
  guard relay.poll_peer_next(peer, 101UL)
    is SendSubgroupObject(stream_id=sid, fin=false, ..) else {
    fail("missing delta prefix")
  }
  assert_true(
    relay.peer_stream_info(peer, sid)
    is Media(is_delta=true, last_piece=false, delivery_timeout_ms=0UL, ..),
  )
  let revision = relay.peer_delivery_revision(peer)
  assert_true(
    relay.update_subscription(peer, 8UL, [
      { ptype: @wire.param_object_delivery_timeout, value: VarInt(500UL), },
    ]),
  )
  assert_true(relay.peer_delivery_revision(peer) != revision)
  ignore(
    relay.on_object_chunk(
      publisher,
      {
        ..chunk,
        payload_len: 6,
        offset: 3,
        properties: b""[:],
        data: b"def"[:],
      },
      105UL,
    ),
  )
  relay.on_subgroup_finished(publisher, 3UL, 1UL, false, now_ms=106UL)
  assert_true(
    relay.poll_peer_next(peer, 107UL)
    is SendSubgroupObject(stream_id=last, fin=true, ..) &&
    last == sid,
  )
  assert_true(
    relay.peer_stream_info(peer, sid)
    is Media(
      is_delta=true,
      last_piece=true,
      arrival_ms=100UL,
      delivery_timeout_ms=500UL,
      ..
    ),
  )
}
