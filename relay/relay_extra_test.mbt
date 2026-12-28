///|
/// Deep protocol-boundary, `MoqtSession` end-to-end integration, delivery timeout,
/// upstream reset propagation, Windowed late-join, and resource-ceiling unit tests.

///|
test "relay integrates end-to-end with MoqtSession publisher and subscriber including Subgroup FIN" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let track = mk_track([b"moqt", b"sess"], b"video")
  ignore(relay.register_publisher(pub_p, track, 0UL, kind=Video))
  guard relay.subscribe(sub_p, 0UL, track) is Ok(tx_alias~, ..) else {
    fail("subscribe failed")
  }

  let rx_sess = @session.MoqtSession::new(Server, transport=NativeQuic)
  let cli_sess = @session.MoqtSession::new(Client, transport=NativeQuic)
  let cli_setup = try! cli_sess.build_setup()
  let srv_setup = try! rx_sess.build_setup()
  rx_sess.on_uni_stream_data(2UL, cli_setup[:], false, fn(_) { () })
  cli_sess.on_uni_stream_data(3UL, srv_setup[:], false, fn(_) { () })

  let pub_msg = @wire.ControlMsg::Publish(
    request_id=0UL,
    track~,
    track_alias=0UL,
    params=[],
    track_properties=[],
  )
  rx_sess.on_bidi_stream_data(
    0UL,
    (try! @wire.encode_control_msg(pub_msg))[:],
    false,
  )
  assert_true(rx_sess.respond_ok(0UL))
  let sub_msg = @wire.ControlMsg::Subscribe(request_id=0UL, track~, params=[])
  assert_true(cli_sess.send_request(0UL, sub_msg))
  let sub_ok = @wire.ControlMsg::SubscribeOk(track_alias=tx_alias, params=[], track_properties=[])
  cli_sess.on_bidi_stream_data(
    0UL,
    (try! @wire.encode_control_msg(sub_ok))[:],
    false,
  )
  ignore(rx_sess.take_events())
  ignore(cli_sess.take_events())

  let loc_p = mk_loc_video_props(90000UL, true, false, b'\x00')
  let sh : @wire.SubgroupHeader = {
    has_properties: true,
    subgroup_id_mode: @wire.Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 0UL,
    group_id: 12UL,
    subgroup_id: 0UL,
    priority: b'\x40',
  }
  relay.on_subgroup_header(pub_p, sh)
  let up = Buffer(capacity=256)
  let w = @wire.SubgroupWriter::new(sh)
  w.write_header(up)
  try! w.write_object(up, 0UL, loc_p[:], b"idr-12")
  try! w.write_object(up, 1UL, b""[:], b"delta-12")
  let up_bytes = up.to_bytes()

  rx_sess.on_uni_stream_data(6UL, up_bytes[:], true, fn(ch) {
    ignore(relay.on_object_chunk(pub_p, ch, 500UL))
  })
  let rx_evts = rx_sess.take_events()
  for i = 0; i < rx_evts.length(); i = i + 1 {
    if rx_evts[i]
      is @session.SubgroupFinished(
        track_alias~,
        group_id~,
        subgroup_id~,
        end_of_group~,
        ..
      ) {
      relay.on_subgroup_finished(
        pub_p,
        track_alias,
        group_id,
        end_of_group,
        subgroup_id~,
        now_ms=500UL,
      )
    }
  }

  let received : Array[(UInt64, UInt64, Bytes, Bytes)] = []
  while true {
    match relay.poll_peer_next(sub_p, 500UL) {
      Idle => break
      SendSubgroupObject(stream_id~, prefix~, payload~, fin~) => {
        let bytes = join_wire_piece(prefix, payload)
        cli_sess.on_uni_stream_data(stream_id, bytes[:], fin, fn(ch) {
          received.push(
            (
              ch.group_id,
              ch.object_id,
              ch.properties.to_owned(),
              ch.data.to_owned(),
            ),
          )
        })
        relay.on_peer_stream_acked(sub_p, stream_id, bytes.length())
      }
      _ => ()
    }
  }
  assert_eq(received, [
    (12UL, 0UL, loc_p, b"idr-12"),
    (12UL, 1UL, b"", b"delta-12"),
  ])
  // Client MoqtSession MUST also observe SubgroupFinished with end_of_group == true!
  let cli_evts = cli_sess.take_events()
  let mut cli_saw_fin_eog = false
  for i = 0; i < cli_evts.length(); i = i + 1 {
    if cli_evts[i] is @session.SubgroupFinished(end_of_group=true, ..) {
      cli_saw_fin_eog = true
    }
  }
  assert_true(cli_saw_fin_eog)
}

///|
test "video drain feedback requires a complete stream on the same subscription" {
  let relay = @relay.RelayEngine::new()
  let src = relay.add_peer().unwrap()
  let dst = relay.add_peer().unwrap()
  for i, kind in [@relay.Video, @relay.Audio] {
    let id = i.to_uint64()
    let tr = mk_track([b"demo"], if i == 0 { b"video" } else { b"audio" })
    let tid = relay.register_publisher(src, tr, id, kind~).unwrap()
    assert_true(relay.subscribe(dst, id, tr) is Ok(..))
    let drains = fn() { relay.subscription_video_drains(dst, id, tid) }
    for group in [1UL, 2UL] {
      let piece = mk_chunk(id, group, 0UL, 0UL, b"", b"data")
      assert_eq(relay.on_object_chunk(src, piece, 10UL), 1)
      relay.on_subgroup_finished(src, id, group, false, now_ms=10UL)
      guard relay.poll_peer_next(dst, 10UL)
        is SendSubgroupObject(stream_id~, prefix~, payload~, fin=true) else {
        fail("expected subgroup with FIN")
      }
      assert_eq(drains(), 0UL)
      relay.on_peer_stream_acked(
        dst,
        stream_id,
        prefix.length() + payload.length() - 1,
      )
      assert_eq(drains(), 0UL)
      if group == 1UL {
        relay.on_peer_stream_evicted(dst, stream_id)
      }
      relay.on_peer_stream_acked(dst, stream_id, 1)
      relay.on_peer_stream_acked(dst, stream_id, 1)
      assert_eq(drains(), if i == 0 && group == 2UL { 1UL } else { 0UL })
      assert_eq(relay.subscription_video_drains(dst, id + 9UL, tid), 0UL)
    }
  }
}

///|
test "relay propagates upstream Subgroup RESET_STREAM to cache and downstream peers" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let track = mk_track([b"rst"], b"vid")
  let tid = relay.register_publisher(pub_p, track, 0UL, kind=Video).unwrap()
  guard relay.subscribe(sub_p, 0UL, track) is Ok(..) else { fail("sub failed") }

  // Send first half of a 2-chunk object -> enters TrackCache inflight & downstream stream.
  let ch0 : @wire.ObjectChunk = {
    delivery: @wire.Subgroup,
    track_alias: 0UL,
    request_id: 0UL,
    group_id: 2UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    priority: b'\x80',
    default_priority: false,
    end_of_group: false,
    status: @wire.obj_status_normal,
    properties: b""[:],
    payload_len: 4000,
    offset: 0,
    data: make_payload(2000, b'\x11')[:],
  }
  assert_eq(relay.on_object_chunk(pub_p, ch0, 10UL), 1)
  assert_true(relay.track_cache_bytes(tid).unwrap() > 0L)
  let mut down_sid = 0UL
  if relay.poll_peer_next(sub_p, 10UL) is SendSubgroupObject(stream_id~, ..) {
    down_sid = stream_id
  }

  // Upstream resets Subgroup (2, 0) -> cache partial freed to 0B and downstream gets ResetStream!
  relay.on_upstream_stream_reset(
    pub_p,
    0UL,
    2UL,
    0UL,
    code=@wire.reset_malformed_track,
  )
  assert_eq(relay.track_cache_bytes(tid), Some(0L))
  assert_eq(
    relay.poll_peer_next(sub_p, 15UL),
    @relay.PacerOp::ResetStream(
      stream_id=down_sid,
      code=@wire.reset_malformed_track,
    ),
  )
}

///|
test "relay enforces OBJECT_DELIVERY_TIMEOUT and SUBGROUP_DELIVERY_TIMEOUT (§5.2)" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let track = mk_track([b"to"], b"vid")
  ignore(relay.register_publisher(pub_p, track, 0UL, kind=Video))

  // Subscribe with OBJECT_DELIVERY_TIMEOUT=80ms, SUBGROUP_DELIVERY_TIMEOUT=50ms -> min=50ms!
  let params : Array[@wire.MessageParam] = [
    { ptype: @wire.param_object_delivery_timeout, value: @wire.VarInt(80UL), },
    { ptype: @wire.param_subgroup_delivery_timeout, value: @wire.VarInt(50UL), },
  ]
  guard relay.subscribe(sub_p, 0UL, track, params~) is Ok(..) else {
    fail("sub failed")
  }
  ignore(
    relay.on_object_chunk(
      pub_p,
      mk_chunk(0UL, 1UL, 0UL, 0UL, b"", make_payload(4000, b'\x01')),
      100UL,
    ),
  )
  let mut sid = 0UL
  if relay.poll_peer_next(sub_p, 100UL) is SendSubgroupObject(stream_id~, ..) {
    sid = stream_id
  }
  // Do NOT ACK sid -> after 60ms (> 50ms timeout), even without a new keyframe, stream resets!
  assert_eq(
    relay.poll_peer_next(sub_p, 160UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid,
      code=@wire.reset_delivery_timeout,
    ),
  )
}

///|
test "relay Windowed mode Late-Join replays multiple cached groups in requested GroupOrder" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let track = mk_track([b"dvr"], b"live")
  ignore(
    relay.register_publisher(pub_p, track, 0UL, kind=Video, cache_mode=Windowed),
  )
  for g = 1UL; g <= 3UL; g = g + 1UL {
    ignore(
      relay.on_object_chunk(
        pub_p,
        mk_chunk(0UL, g, 0UL, 0UL, b"", b"g\{g}"),
        g * 10UL,
      ),
    )
  }

  let sub_desc = relay.add_peer().unwrap()
  guard relay.subscribe(
      sub_desc,
      0UL,
      track,
      params=mk_sub_params(order=Descending),
    )
    is Ok(late_join_objects=n_desc, ..) else {
    fail("sub_desc failed")
  }
  assert_eq(n_desc, 3)
  let got_desc : Array[Bytes] = []
  while true {
    match relay.poll_peer_next(sub_desc, 50UL) {
      Idle => break
      SendSubgroupObject(stream_id~, prefix~, payload~, ..) => {
        got_desc.push(payload.to_owned())
        relay.on_peer_stream_acked(
          sub_desc,
          stream_id,
          prefix.length() + payload.length(),
        )
      }
      _ => ()
    }
  }
  assert_eq(got_desc, [b"g3", b"g2", b"g1"])
}

///|
test "relay location filters RelativeStart(0/1), AbsoluteRange, and NextObject" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let track = mk_track([b"filt"], b"all")
  ignore(relay.register_publisher(pub_p, track, 0UL, kind=Video))
  let p_kf = mk_loc_video_props(1000UL, true, false, b'\x00')
  ignore(
    relay.on_object_chunk(
      pub_p,
      mk_chunk(0UL, 5UL, 0UL, 0UL, p_kf, b"g5o0"),
      10UL,
    ),
  )

  let s_rel0 = relay.add_peer().unwrap()
  guard relay.subscribe(
      s_rel0,
      0UL,
      track,
      params=mk_sub_params(filter={
        filter_type: @wire.loc_filter_relative_start,
        start_group: 0UL,
        start_object: 0UL,
        end_group_delta: 0UL,
        end_object: 0UL,
      }),
    )
    is Ok(late_join_objects=lj0, ..) else {
    fail("rel0 failed")
  }
  assert_eq(lj0, 0)

  let s_rel1 = relay.add_peer().unwrap()
  guard relay.subscribe(
      s_rel1,
      0UL,
      track,
      params=mk_sub_params(filter={
        filter_type: @wire.loc_filter_relative_start,
        start_group: 1UL,
        start_object: 0UL,
        end_group_delta: 0UL,
        end_object: 0UL,
      }),
    )
    is Ok(late_join_objects=lj1, ..) else {
    fail("rel1 failed")
  }
  assert_eq(lj1, 1)

  let s_next = relay.add_peer().unwrap()
  guard relay.subscribe(
      s_next,
      0UL,
      track,
      params=mk_sub_params(filter={
        filter_type: @wire.loc_filter_next_object,
        start_group: 0UL,
        start_object: 0UL,
        end_group_delta: 0UL,
        end_object: 0UL,
      }),
    )
    is Ok(late_join_objects=lj_next, ..) else {
    fail("next failed")
  }
  assert_eq(lj_next, 0)
  // Group 5 Object 1 matches s_rel1 and s_next, skips s_rel0!
  assert_eq(
    relay.on_object_chunk(
      pub_p,
      mk_chunk(0UL, 5UL, 0UL, 1UL, b"", b"g5o1"),
      20UL,
    ),
    2,
  )
}

///|
test "relay enforces max_peers, max_tracks, max_subs_per_peer, and max_namespaces_per_peer" {
  let cfg : @relay.RelayConfig = {
    ..@relay.RelayConfig::default(),
    max_peers: 2,
    max_tracks: 1,
    max_subs_per_peer: 1,
    max_namespaces_per_peer: 1,
  }
  let relay = @relay.RelayEngine::new(config=cfg)
  let p1 = relay.add_peer().unwrap()
  let p2 = relay.add_peer().unwrap()
  assert_eq(relay.add_peer(), None)

  assert_true(relay.publish_namespace(p1, mk_ns([b"a"]), fn(_) { () }))
  assert_false(relay.publish_namespace(p1, mk_ns([b"b"]), fn(_) { () }))

  let t1 = mk_track([b"cap"], b"1")
  let t2 = mk_track([b"cap"], b"2")
  assert_true(relay.register_publisher(p1, t1, 0UL) is Some(_))
  assert_eq(relay.register_publisher(p1, t2, 1UL), None)

  guard relay.subscribe(p2, 0UL, t1) is Ok(..) else { fail("sub1 failed") }
  guard relay.subscribe(p2, 2UL, t1) is Rejected(code~, ..) else {
    fail("expected per-peer sub cap reject")
  }
  assert_eq(code, @wire.req_err_excessive_load)
}

///|
test "relay remove_peer emits PUBLISH_DONE to subscribers and cleans cache/namespaces" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let track = mk_track([b"clean", b"r1"], b"v")
  ignore(relay.publish_namespace(pub_p, mk_ns([b"clean", b"r1"]), fn(_) { () }))
  ignore(relay.subscribe_namespace(sub_p, 0UL, mk_ns([b"clean"]), fn(_) { () }))
  ignore(relay.register_publisher(pub_p, track, 0UL, kind=Video))
  guard relay.subscribe(sub_p, 2UL, track) is Ok(..) else { fail("sub failed") }
  ignore(
    relay.on_object_chunk(
      pub_p,
      mk_chunk(0UL, 1UL, 0UL, 0UL, b"", make_payload(1000, b'\x01')),
      10UL,
    ),
  )

  let notes : Array[@relay.NamespaceNotify] = []
  let downs : Array[@relay.DownstreamControl] = []
  assert_true(
    relay.remove_peer(pub_p, on_notify=fn(n) { notes.push(n) }, on_downstream=fn(
      d,
    ) {
      downs.push(d)
    }),
  )
  assert_eq(notes.length(), 1)
  assert_eq(downs.length(), 1)
  assert_true(relay.remove_peer(sub_p))
  assert_eq(relay.stats().active_peers, 0)
  assert_eq(relay.stats().active_tracks, 0)
  assert_eq(relay.stats().cache_bytes_used, 0L)
}

///|
test "relay resets open downstream Subgroup stream when upstream switches to a continuation stream out-of-order (§11.3.2)" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let track = mk_track([b"ooo"], b"vid")
  ignore(relay.register_publisher(pub_p, track, 0UL, kind=Video))
  guard relay.subscribe(sub_p, 0UL, track) is Ok(..) else { fail("sub failed") }

  relay.on_subgroup_header(pub_p, {
    has_properties: true,
    subgroup_id_mode: @wire.Zero,
    end_of_group: false,
    default_priority: false,
    first_object: true,
    track_alias: 0UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x80',
  })
  assert_eq(
    relay.on_object_chunk(pub_p, mk_chunk(0UL, 1UL, 0UL, 0UL, b"", b"o0"), 10UL),
    1,
  )
  let mut sid1 = 0UL
  if relay.poll_peer_next(sub_p, 10UL)
    is SendSubgroupObject(stream_id~, prefix~, payload~, ..) {
    sid1 = stream_id
    relay.on_peer_stream_acked(
      sub_p,
      stream_id,
      prefix.length() + payload.length(),
    )
  }

  // Upstream opens a continuation Subgroup stream (`first_object=false`) starting at O5 BEFORE old
  // stream's RESET_STREAM arrives -> Relay MUST reset sid1 and open sid2 with FIRST_OBJECT=0!
  relay.on_subgroup_header(pub_p, {
    has_properties: true,
    subgroup_id_mode: @wire.Zero,
    end_of_group: false,
    default_priority: false,
    first_object: false,
    track_alias: 0UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x80',
  })
  assert_eq(
    relay.on_object_chunk(pub_p, mk_chunk(0UL, 1UL, 0UL, 5UL, b"", b"o5"), 20UL),
    1,
  )
  assert_eq(
    relay.poll_peer_next(sub_p, 20UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid1,
      code=@wire.reset_delivery_timeout,
    ),
  )
  guard relay.poll_peer_next(sub_p, 20UL)
    is SendSubgroupObject(stream_id=sid2, prefix=p2, payload=d2, ..) else {
    fail("expected continuation stream")
  }
  assert_true(sid2 != sid1)
  let w2 = join_wire_piece(p2, d2)
  let (h2, _) = (try! @wire.parse_uni_stream_header(w2[:])).unwrap()
  guard h2 is @wire.Subgroup(sh2) else { fail("expected subgroup header") }
  assert_false(sh2.first_object)
}

///|
test "regression: multi-chunk mid-object drop resets stream, out-of-order Group 0 FETCH succeeds, FirstObjectId>0 & Datagram EOG" {
  // 1. P0-5: Multi-chunk object whose first piece already left on wire MUST reset stream when continuation drops!
  let cfg : @relay.RelayConfig = {
    ..@relay.RelayConfig::default(),
    max_pending_bytes_per_peer: 8192,
  }
  let pacer = @relay.PeerPacer::new(config=cfg)
  let tid : @relay.TrackId = { key: { idx: 0, gen: 1U, }, }
  let route : @relay.SubRoute = {
    sub: { req_id: 0UL, track: tid, },
    tx_alias: 1UL,
    kind: Video,
    sub_priority: b'\x80',
    pub_priority: b'\x80',
    group_order: Descending,
    delivery_timeout_ms: 0UL,
  }
  let piece0 = Bytes::make(4000, b'\x11')
  assert_eq(
    pacer.enqueue_routed(
      {
        track_id: tid,
        delivery: @wire.Subgroup,
        group_id: 1UL,
        subgroup_id: 0UL,
        object_id: 0UL,
        priority: b'\x80',
        default_priority: false,
        status: @wire.obj_status_normal,
        subgroup_first_object: true,
        subgroup_end_of_group: false,
        meta: @loc.LocFastMeta::empty(),
        raw_props: b""[:],
        payload_len: 14_000,
        offset: 0,
        payload: piece0[:],
        arrival_ms: 10UL,
      },
      route,
      10UL,
    ),
    Enqueued,
  )
  // Drain piece0 onto the wire (`header_sent == true`, `prev_sent_oid == 0`).
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid0, ..) else {
    fail("expected piece0 send")
  }
  // Inject oversized continuation piece (> 8192 cap) -> DroppedOverCap MUST queue ResetStream(sid0)!
  let huge_piece = Bytes::make(9000, b'\x22')
  assert_eq(
    pacer.enqueue_routed(
      {
        track_id: tid,
        delivery: @wire.Subgroup,
        group_id: 1UL,
        subgroup_id: 0UL,
        object_id: 0UL,
        priority: b'\x80',
        default_priority: false,
        status: @wire.obj_status_normal,
        subgroup_first_object: false,
        subgroup_end_of_group: false,
        meta: @loc.LocFastMeta::empty(),
        raw_props: b""[:],
        payload_len: 14_000,
        offset: 4000,
        payload: huge_piece[:],
        arrival_ms: 11UL,
      },
      route,
      11UL,
    ),
    DroppedOverCap,
  )
  assert_eq(
    pacer.poll_next(11UL),
    ResetStream(stream_id=sid0, code=@wire.reset_delivery_timeout),
  )

  // 2. P0-8: Out-of-order cached `Group 0` + evicted `Group 1` under ascending & descending FETCH!
  let relay_cfg : @relay.RelayConfig = {
    ..@relay.RelayConfig::default(),
    broadcast_track_cache_cap_bytes: 280,
  }
  let relay = @relay.RelayEngine::new(config=relay_cfg)
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let tr = mk_track([b"fetch", b"gap"], b"v")
  ignore(
    relay.register_publisher(pub_p, tr, 0UL, kind=Video, cache_mode=Windowed),
  )
  // Insert Group 1, then Group 2 -> evicts Group 1 (`has_evicted = true, max_evicted_group = 1`),
  // then late-arriving Group 0 (fits alongside Group 2)!
  let p60 = Bytes::make(60, b'\x41')
  ignore(
    relay.on_object_chunk(pub_p, mk_chunk(0UL, 1UL, 0UL, 0UL, b"", p60), 1UL),
  )
  ignore(
    relay.on_object_chunk(pub_p, mk_chunk(0UL, 2UL, 0UL, 0UL, b"", p60), 2UL),
  )
  let p20 = Bytes::make(20, b'\x42')
  ignore(
    relay.on_object_chunk(pub_p, mk_chunk(0UL, 0UL, 0UL, 0UL, b"", p20), 3UL),
  )

  let asc_buf = Buffer()
  let all_flt : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_absolute_start,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  assert_true(
    relay.handle_fetch(sub_p, 0UL, tr, all_flt, descending=false, asc_buf)
    is ServedFromCache(objects_written=2, ..),
  )
  let asc_raw = asc_buf.to_bytes()
  let (_, h_used) = (try! @wire.parse_uni_stream_header(asc_raw[:])).unwrap()
  let fr_asc = @wire.FetchReader::new(0UL, descending=false)
  let asc_statuses : Array[UInt64] = []
  try! fr_asc.feed(asc_raw[h_used:], true, c => asc_statuses.push(c.status))
  assert_true(asc_statuses.contains(@wire.fetch_end_of_unknown_range))

  let desc_buf = Buffer()
  assert_true(
    relay.handle_fetch(sub_p, 2UL, tr, all_flt, descending=true, desc_buf)
    is ServedFromCache(objects_written=2, ..),
  )
  let desc_raw = desc_buf.to_bytes()
  let (_, dh_used) = (try! @wire.parse_uni_stream_header(desc_raw[:])).unwrap()
  let fr_desc = @wire.FetchReader::new(2UL, descending=true)
  let desc_statuses : Array[UInt64] = []
  try! fr_desc.feed(desc_raw[dh_used:], true, c => desc_statuses.push(c.status))
  assert_true(desc_statuses.contains(@wire.fetch_end_of_unknown_range))

  // 3. Overflowing LocationFilter (start_group + end_group_delta > u64::MAX) is rejected!
  let ovf_flt : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_absolute_group_end,
    start_group: 0xFFFF_FFFF_FFFF_FFFFUL,
    start_object: 0UL,
    end_group_delta: 1UL,
    end_object: 0UL,
  }
  assert_true(
    relay.handle_fetch(sub_p, 4UL, tr, ovf_flt, Buffer()) is Error(code=c, ..) &&
    c == @wire.req_err_invalid_range,
  )

  // 4. FirstObjectId mode with first `object_id = 7` + `end_of_group = true` and Datagram `end_of_group = true`!
  let tr2 = mk_track([b"eog", b"preserve"], b"cam")
  ignore(relay.register_publisher(pub_p, tr2, 2UL, kind=Video))
  assert_true(relay.subscribe(sub_p, 10UL, tr2) is Ok(..))
  relay.on_subgroup_header(pub_p, {
    has_properties: true,
    subgroup_id_mode: @wire.FirstObjectId,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 2UL,
    group_id: 5UL,
    subgroup_id: 0UL,
    priority: b'\x80',
  })
  assert_eq(
    relay.on_object_chunk(pub_p, mk_chunk(2UL, 5UL, 7UL, 7UL, b"", b"k7"), 50UL),
    1,
  )
  guard relay.poll_peer_next(sub_p, 50UL)
    is SendSubgroupObject(prefix=pfx7, payload=pay7, ..) else {
    fail("expected Subgroup object")
  }
  let wire7 = join_wire_piece(pfx7, pay7)
  let (uh7, _) = (try! @wire.parse_uni_stream_header(wire7[:])).unwrap()
  guard uh7 is @wire.Subgroup(sh7) else { fail("expected Subgroup header") }
  assert_true(sh7.end_of_group && sh7.first_object && sh7.subgroup_id == 7UL)

  // Datagram with `end_of_group = true` preserves bit 0x02 on output!
  let dg_ch : @wire.ObjectChunk = {
    delivery: @wire.Datagram,
    track_alias: 2UL,
    request_id: 0UL,
    group_id: 6UL,
    subgroup_id: 0UL,
    object_id: 3UL,
    priority: b'\x80',
    default_priority: false,
    end_of_group: true,
    status: @wire.obj_status_normal,
    properties: b""[:],
    payload_len: 3,
    offset: 0,
    data: b"eog"[:],
  }
  assert_eq(relay.on_object_chunk(pub_p, dg_ch, 51UL), 1)
  guard relay.poll_peer_next(sub_p, 51UL) is SendDatagram(dg_out) else {
    fail("expected SendDatagram")
  }
  let out_dg_parsed = (try! @wire.parse_object_datagram(dg_out.to_owned()[:])).unwrap()
  assert_true(out_dg_parsed.end_of_group)

  // 5. `unsubscribe_tracks` cleans up auto-spawned subscriptions!
  let watcher = relay.add_peer().unwrap()
  assert_true(
    relay.subscribe_tracks(watcher, 20UL, { parts: [b"eog"], }) is Ok(..),
  )
  assert_eq(relay.track_subscriber_count(relay.find_track(tr2).unwrap()), 2)
  assert_true(relay.unsubscribe_tracks(watcher, 20UL))
  assert_eq(relay.track_subscriber_count(relay.find_track(tr2).unwrap()), 1)
}

///|
test "Stage A2: TrackProperties persistence, MAX_CACHE_DURATION TTL, .session isolation, and NEW_GROUP_REQUEST dedup" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub1 = relay.add_peer().unwrap()
  let sub2 = relay.add_peer().unwrap()

  // 1. `.session` reserved namespace MUST be rejected on publish/subscribe/fetch (§6.5).
  let ses_tr = mk_track([b".session", b"internal"], b"stats")
  assert_true(relay.register_publisher(pub_p, ses_tr, 0UL) is None)
  assert_false(
    relay.publish_namespace(pub_p, { parts: [b".session"], }, _ => ()),
  )
  assert_true(
    relay.subscribe(sub1, 0UL, ses_tr) is Rejected(code~, ..) &&
    code == @wire.req_err_does_not_exist,
  )

  // 2. Unknown Mandatory Track Property (0x4001) MUST be rejected (§3.6).
  let tr = mk_track([b"room", b"a2"], b"video")
  assert_true(
    relay.register_publisher(pub_p, tr, 1UL, track_properties=[
      BytesPair(0x4001UL, b"x"),
    ])
    is None,
  )

  // 3. Valid Track Properties persist (MAX_CACHE_DURATION=500ms, DYNAMIC_GROUPS=1, VIDEO_CONFIG).
  let props : Array[@wire.KeyValuePair] = [
    IntPair(@wire.prop_max_cache_duration, 500UL),
    BytesPair(@loc.prop_video_config, b"\x01\x64\x00\x1f"),
    IntPair(@wire.prop_dynamic_groups, 1UL),
  ]
  guard relay.register_publisher(
      pub_p,
      tr,
      1UL,
      kind=Video,
      track_properties=props,
      cache_mode=Windowed,
    )
    is Some(tid) else {
    fail("register_publisher failed")
  }
  assert_eq(relay.track_properties(tid).length(), 3)
  assert_true(relay.is_dynamic_groups(tid))

  // Ingest keyframe at t=1000ms.
  let kf_props = Buffer(capacity=16)
  try! @wire.encode_kvps(kf_props, [
    BytesPair(@loc.prop_video_frame_marking, b"\xE0"),
  ])
  ignore(
    relay.on_object_chunk(
      pub_p,
      mk_chunk(1UL, 1UL, 0UL, 0UL, kf_props.to_bytes(), b"idr_frame"),
      1000UL,
    ),
  )

  // Fetch at t=1200ms (age 200ms <= 500ms) hits cache; Fetch at t=2000ms (age 1000ms > 500ms) skips expired!
  let flt : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_absolute_start,
    start_group: 1UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  let ok_buf = Buffer()
  assert_true(
    relay.handle_fetch(sub1, 0UL, tr, flt, now_ms=1200UL, ok_buf)
    is ServedFromCache(objects_written=1, ..),
  )
  let exp_buf = Buffer()
  assert_true(
    relay.handle_fetch(sub1, 2UL, tr, flt, now_ms=2000UL, exp_buf)
    is ServedFromCache(objects_written=0, ..),
  )

  // Range Filter parameter MUST be rejected with INVALID_FILTER when MAX_FILTER_RANGES=0.
  let bad_rf : Array[@wire.MessageParam] = [
    { ptype: @wire.param_subgroup_filter, value: @wire.LenBytes(b"\x00"), },
  ]
  assert_true(
    relay.subscribe(sub1, 4UL, tr, params=bad_rf, now_ms=1200UL)
    is Rejected(code~, ..) &&
    code == @wire.req_err_invalid_filter,
  )

  // 4. Deduplicated NEW_GROUP_REQUEST (§9.19.19): two subscribers ask for new group -> only ONE upstream action until group advances!
  let up_acts : Array[@relay.UpstreamAction] = []
  let ngr_params : Array[@wire.MessageParam] = [
    { ptype: @wire.param_new_group_request, value: @wire.VarInt(0UL), },
  ]
  assert_true(
    relay.subscribe(sub1, 6UL, tr, params=ngr_params, now_ms=1200UL, on_upstream=a => {
      up_acts.push(a)
    })
    is Ok(..),
  )
  assert_true(
    relay.subscribe(sub2, 8UL, tr, params=ngr_params, now_ms=1200UL, on_upstream=a => {
      up_acts.push(a)
    })
    is Ok(..),
  )
  assert_eq(up_acts.length(), 1)
  assert_true(up_acts[0] is RequestNewGroupUpstream(requested_group=2UL, ..))

  // Group advances to 2 -> clears outstanding flag so a later NEW_GROUP_REQUEST forwards again!
  ignore(
    relay.on_object_chunk(
      pub_p,
      mk_chunk(1UL, 2UL, 0UL, 0UL, kf_props.to_bytes(), b"idr_g2"),
      1300UL,
    ),
  )
  assert_true(
    relay.update_subscription(
      sub1,
      6UL,
      [{ ptype: @wire.param_new_group_request, value: @wire.VarInt(3UL), }],
      on_upstream=a => up_acts.push(a),
    ),
  )
  assert_eq(up_acts.length(), 2)
  assert_true(up_acts[1] is RequestNewGroupUpstream(requested_group=3UL, ..))
}

///|
test "Stage A2: PeerPacer cross-track L2 respects priority (never kills speaker) and gates L1 recovery on base_layer_sync" {
  // 1. Cross-track L2 priority test: Speaker (sub_priority=10, group_id=5) vs Background tile (sub_priority=200, group_id=99999).
  let cfg : @relay.RelayConfig = {
    ..@relay.RelayConfig::default(),
    max_pending_bytes_per_peer: 1200,
    stream_write_watermark_bytes: 512,
  }
  let pacer = @relay.PeerPacer::new(config=cfg)
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let spk_tid = relay
    .register_publisher(pub_p, mk_track([b"r"], b"speaker"), 0UL)
    .unwrap()
  let tile_tid = relay
    .register_publisher(pub_p, mk_track([b"r"], b"tile"), 1UL)
    .unwrap()
  let spk_sub : @relay.SubKey = { req_id: 0UL, track: spk_tid, }
  let tile_sub : @relay.SubKey = { req_id: 2UL, track: tile_tid, }
  let spk_route : @relay.SubRoute = {
    sub: spk_sub,
    tx_alias: 0UL,
    kind: Video,
    sub_priority: b'\x0A',
    pub_priority: b'\x80',
    group_order: Descending,
    delivery_timeout_ms: 0UL,
  }
  let tile_route : @relay.SubRoute = {
    sub: tile_sub,
    tx_alias: 1UL,
    kind: Video,
    sub_priority: b'\xC8',
    pub_priority: b'\x80',
    group_order: Descending,
    delivery_timeout_ms: 0UL,
  }
  let kf_meta = try! @loc.LocFastMeta::build(
    marking=Bytes::from_array([@loc.frame_marking_byte0(independent=true)])[:],
  )
  let p500 = Bytes::make(500, b'\x55')
  let spk_obj : @relay.FastObjectRef = {
    track_id: spk_tid,
    delivery: @wire.Subgroup,
    group_id: 5UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    priority: b'\x80',
    default_priority: false,
    status: @wire.obj_status_normal,
    subgroup_first_object: true,
    subgroup_end_of_group: false,
    meta: kf_meta,
    raw_props: b""[:],
    payload_len: 500,
    offset: 0,
    payload: p500[:],
    arrival_ms: 100UL,
  }
  let tile_obj : @relay.FastObjectRef = {
    ..spk_obj,
    track_id: tile_tid,
    group_id: 99_999UL,
    arrival_ms: 101UL,
  }
  assert_eq(pacer.enqueue_routed(spk_obj, spk_route, 100UL), Enqueued)
  assert_eq(pacer.enqueue_routed(tile_obj, tile_route, 101UL), Enqueued)
  // Force over-cap with another speaker object: MUST evict low-priority tile (group 99999), NOT speaker (group 5)!
  let spk_obj2 = { ..spk_obj, object_id: 1UL, subgroup_first_object: false, }
  assert_eq(pacer.enqueue_routed(spk_obj2, spk_route, 102UL), Enqueued)
  // Next polled op must belong to speaker (tx_alias=0), while tile stream was dropped!
  guard pacer.poll_next(102UL) is SendSubgroupObject(payload~, ..) else {
    fail("expected speaker object")
  }
  assert_eq(payload.length(), 500)
  assert_eq(pacer.stats().l2_dropped, 1UL)

  // 2. Level-1 TID up-switch gating (`base_layer_sync` B=1):
  let p2 = @relay.PeerPacer::new(config={
    ..@relay.RelayConfig::default(),
    max_pending_bytes_per_peer: 4096,
    level1_lag_ms: 100UL,
    level1_drop_min_tid: b'\x01',
  })
  let tid1_no_sync = try! @loc.LocFastMeta::build(
    marking=Bytes::from_array([
        @loc.frame_marking_byte0(independent=false, temporal_id=b'\x01'),
      ])[:],
  )
  let tid1_sync = try! @loc.LocFastMeta::build(
    marking=Bytes::from_array([
        @loc.frame_marking_byte0(
          independent=false,
          base_layer_sync=true,
          temporal_id=b'\x01',
        ),
      ])[:],
  )
  // Trigger Level-1 shed on lagged TID=1 frame (`now_ms - arrival_ms = 200 >= 100`).
  let lagged_t1 : @relay.FastObjectRef = {
    ..spk_obj,
    group_id: 10UL,
    object_id: 1UL,
    subgroup_first_object: false,
    meta: tid1_no_sync,
    payload_len: 10,
    payload: b"0123456789"[:],
    arrival_ms: 100UL,
  }
  assert_eq(p2.enqueue_routed(lagged_t1, spk_route, 300UL), DroppedLevel1)
  assert_eq(p2.subscription_active_max_tid(spk_sub), b'\x00')
  // Even when congestion vanishes (lag=0), a non-sync TID=1 frame MUST stay dropped!
  let calm_no_sync = { ..lagged_t1, object_id: 2UL, arrival_ms: 310UL, }
  assert_eq(p2.enqueue_routed(calm_no_sync, spk_route, 310UL), DroppedLevel1)
  // Once an RFC 9626 `base_layer_sync` (B=1) frame arrives under calm load, TID=1 recovers!
  let calm_sync = {
    ..lagged_t1,
    object_id: 3UL,
    meta: tid1_sync,
    arrival_ms: 320UL,
  }
  assert_eq(p2.enqueue_routed(calm_sync, spk_route, 320UL), Enqueued)
  assert_eq(p2.subscription_active_max_tid(spk_sub), b'\x07')

  // 3. Secondary Level-1 drop of a tail `fin_after == true` frame MUST emit `ResetStream` and
  //    reclaim the `OutStreamState` (preventing permanent 64-stream Subgroup exhaustion!).
  let p3 = @relay.PeerPacer::new(config={
    ..@relay.RelayConfig::default(),
    max_pending_bytes_per_peer: 8192,
    level1_lag_ms: 50UL,
    level1_drop_min_tid: b'\x01',
  })
  let kf0 = try! @loc.LocFastMeta::build(
    marking=Bytes::from_array([
        @loc.frame_marking_byte0(independent=true, temporal_id=b'\x00'),
      ])[:],
  )
  let f0 : @relay.FastObjectRef = {
    ..spk_obj,
    group_id: 20UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    subgroup_first_object: true,
    meta: kf0,
    payload_len: 8,
    payload: b"keyframe"[:],
    arrival_ms: 100UL,
  }
  let f1_tail : @relay.FastObjectRef = {
    ..f0,
    object_id: 1UL,
    subgroup_first_object: false,
    meta: tid1_no_sync,
    payload: b"taildrop"[:],
    arrival_ms: 100UL,
  }
  assert_eq(p3.enqueue_routed(f0, spk_route, 105UL), Enqueued)
  assert_eq(p3.enqueue_routed(f1_tail, spk_route, 110UL), Enqueued)
  p3.finish_subgroup(spk_sub, 20UL, 0UL, 110UL)
  // Pop `f0` at t=110ms (opens Subgroup stream with `header_sent = true`), ack immediately.
  match p3.poll_next(110UL) {
    SendSubgroupObject(stream_id~, prefix~, payload~, fin~) => {
      assert_false(fin)
      p3.on_stream_acked(stream_id, prefix.length() + payload.length())
    }
    _ => fail("expected SendSubgroupObject for f0")
  }
  // Poll at t=200ms (`200 - 100 = 100 >= 50` -> `f1_tail` with `fin_after=true` is shed!)
  match p3.poll_next(200UL) {
    ResetStream(code~, ..) => assert_eq(code, @wire.reset_delivery_timeout)
    _ => fail("expected ResetStream when tail fin_after object is L1-dropped")
  }
  assert_eq(p3.stats().active_streams, 0)

  // 4. `TrackCache::purge_expired_groups` MUST physically reclaim `GlobalCacheBudget` bytes!
  let ttl_budget = @relay.GlobalCacheBudget::new(65536L)
  let ttl_cache = @relay.TrackCache::new(
    spk_sub.track,
    Windowed,
    32768,
    32,
    ttl_budget,
  )
  ttl_cache.set_max_cache_duration_ms(200UL)
  assert_true(ttl_cache.insert(f0))
  assert_true(ttl_budget.total_bytes() > 0L)
  assert_eq(ttl_cache.purge_expired_groups(500UL), 1)
  assert_eq(ttl_budget.total_bytes(), 0L)
}

///|
test "Phase 7: same-namespace rebind reuses the already established paused pull" {
  let eng = @relay.RelayEngine::new()
  let up_peer = eng.add_peer().unwrap()
  let sub_peer = eng.add_peer().unwrap()
  let ns_a : @wire.TrackNamespace = { parts: [b"room", b"r1", b"alice"], }
  let ns_b : @wire.TrackNamespace = { parts: [b"room", b"r2", b"eve"], }
  let tr_720 : @wire.FullTrackName = { track_ns: ns_a, name: b"video-720p", }
  let tr_180 : @wire.FullTrackName = { track_ns: ns_a, name: b"video-180p", }
  let tr_other_room : @wire.FullTrackName = { track_ns: ns_b, name: b"video", }

  assert_true(eng.publish_namespace(up_peer, ns_a, _ => ()))
  assert_true(eng.publish_namespace(up_peer, ns_b, _ => ()))
  // The two paused requests must establish upstream availability as well.
  let sub_probe = eng.add_peer().unwrap()
  assert_true(
    eng.subscribe(sub_probe, 10UL, tr_180, params=[
      { ptype: @wire.param_paused, value: @wire.U8(b'\x01'), },
    ])
    is Ok(..),
  )
  assert_true(
    eng.subscribe(sub_probe, 11UL, tr_other_room, params=[
      { ptype: @wire.param_paused, value: @wire.U8(b'\x01'), },
    ])
    is Ok(..),
  )

  // Subscribes `sub_peer` to `tr_720` (opens upstream pull on `tr_720`).
  let mut init_sub_up = 0
  assert_true(
    eng.subscribe(sub_peer, 1UL, tr_720, on_upstream=act => {
      if act is SubscribeUpstream(track~, ..) && track == tr_720 {
        init_sub_up += 1
      }
    })
    is Ok(..),
  )
  assert_eq(init_sub_up, 1)

  // B3: Cross-namespace rebind (`room/r1/alice` -> `room/r2/eve`) MUST be rejected!
  assert_false(eng.rebind_subscription_track(sub_peer, 1UL, tr_other_room))
  assert_eq(eng.subscription_track(sub_peer, 1UL), Some(tr_720))

  // Release the previous pull and reuse the one for the paused viewer.
  let mut saw_unsub_720 = false
  let mut saw_sub_180 = false
  assert_true(
    eng.rebind_subscription_track(sub_peer, 1UL, tr_180, on_upstream=act => {
      match act {
        UnsubscribeUpstream(track~, ..) if track == tr_720 =>
          saw_unsub_720 = true
        SubscribeUpstream(track~, ..) if track == tr_180 => saw_sub_180 = true
        _ => ()
      }
    }),
  )
  assert_true(saw_unsub_720)
  assert_false(saw_sub_180)
  assert_eq(eng.subscription_track(sub_peer, 1UL), Some(tr_180))
}

///|
test "Security regression: reject empty/reserved namespace, block cross-peer publisher hijack, and enforce mute on FETCH" {
  let eng = @relay.RelayEngine::new()
  let pub1 = eng.add_peer().unwrap()
  let pub2 = eng.add_peer().unwrap()
  let sub1 = eng.add_peer().unwrap()
  let internal_p = eng.add_peer(is_internal=true).unwrap()

  // 1. External peer MUST NOT publish empty namespace or reserved `lunacast/v1/*` namespace.
  assert_false(eng.publish_namespace(pub1, { parts: [], }, _ => ()))
  assert_false(
    eng.publish_namespace(
      pub1,
      { parts: [b"lunacast", b"v1", b"room", b"r1"], },
      _ => (),
    ),
  )
  // Internal peer is explicitly permitted to publish system catalog namespaces.
  assert_true(
    eng.publish_namespace(
      internal_p,
      { parts: [b"lunacast", b"v1", b"room", b"r1"], },
      _ => (),
    ),
  )

  // 2. Cross-peer `register_publisher` MUST NOT hijack an active publisher when `allow_replace=false`.
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"sec", b"alice"], },
    name: b"audio",
  }
  assert_true(
    eng.register_publisher(pub1, tr, 10UL, allow_replace=false) is Some(_),
  )
  assert_eq(eng.register_publisher(pub2, tr, 20UL, allow_replace=false), None)
  // Same publisher MAY refresh its own binding.
  assert_true(
    eng.register_publisher(pub1, tr, 11UL, allow_replace=false) is Some(_),
  )

  // 3. Muting a track MUST block `handle_fetch` immediately and appear in `export_muted_tracks`.
  assert_eq(
    eng.on_object_chunk(
      pub1,
      mk_chunk(11UL, 1UL, 0UL, 0UL, b"", b"cached-audio"),
      100UL,
    ),
    0,
  )
  let all_flt : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_absolute_start,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  // Before muting, FETCH succeeds.
  let f_ok = eng.handle_fetch(sub1, 1UL, tr, all_flt, Buffer())
  assert_true(f_ok is @relay.ServedFromCache(..))
  eng.set_track_muted(tr, true)
  assert_true(eng.export_muted_tracks().contains(tr))
  let f_muted = eng.handle_fetch(sub1, 2UL, tr, all_flt, Buffer())
  match f_muted {
    @relay.Error(code~, ..) => assert_eq(code, @wire.req_err_unauthorized)
    _ => fail("expected Error(unauthorized) for muted track")
  }
}

///|
test "1-to-N fan-out shares one materialized Bytes payload and poll_peer_reset_only sheds aged video while rate-limited" {
  let eng = @relay.RelayEngine::new()
  let pub_p = eng.add_peer().unwrap()
  let s1 = eng.add_peer().unwrap()
  let s2 = eng.add_peer().unwrap()
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"r1", b"alice"], },
    name: b"video",
  }
  ignore(eng.register_publisher(pub_p, tr, 1UL, kind=Video))
  ignore(eng.subscribe(s1, 0UL, tr))
  ignore(eng.subscribe(s2, 0UL, tr))

  // Pass a sub-slice (`big_buf[4:12]`) so `RelayEngine` materializes once and shares across cache + N subscribers.
  let big_buf = b"XXXXshared8BYYYY"
  let kf_buf = Buffer(capacity=16)
  let kf_mark = Bytes::from_array([
    @loc.frame_marking_byte0(
      start_of_frame=true,
      end_of_frame=true,
      independent=true,
      discardable=false,
      base_layer_sync=true,
      temporal_id=b'\x00',
    ),
  ])
  try! @loc.encode_loc_properties(
    kf_buf,
    try! @loc.LocFastMeta::build(
      timescale=90_000UL,
      timestamp=0UL,
      marking=kf_mark[:],
    ),
  )
  let kf_props = kf_buf.to_bytes()
  let ch0 : @wire.ObjectChunk = {
    delivery: @wire.Subgroup,
    track_alias: 1UL,
    request_id: 0UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    priority: b'\x80',
    default_priority: false,
    end_of_group: false,
    status: @wire.obj_status_normal,
    properties: kf_props[:],
    payload_len: 8,
    offset: 0,
    data: big_buf[4:12],
  }
  assert_eq(eng.on_object_chunk(pub_p, ch0, 100UL), 2)
  match (eng.poll_peer_next(s1, 100UL), eng.poll_peer_next(s2, 100UL)) {
    (SendSubgroupObject(payload=p1, ..), SendSubgroupObject(payload=p2, ..)) => {
      // Both subscribers receive full-backing views (`start_offset == 0 && len == 8`, NOT pinning 16B `big_buf`!)
      assert_eq(p1.start_offset(), 0)
      assert_eq(p1.data().length(), 8)
      assert_eq(p2.start_offset(), 0)
      assert_eq(p2.data().length(), 8)
      assert_eq(p1.data(), b"shared8B")
    }
    _ => fail("expected SendSubgroupObject on both subscribers")
  }

  // Enqueue a discardable delta frame on group 1, then a new keyframe on group 2 while `s1` is rate-limited
  // (never calling `poll_peer_next`). `poll_peer_reset_only(now_ms=1000)` MUST proactively reset group 1
  // without waiting for 128 KiB buffer exhaustion!
  let dl_buf = Buffer(capacity=16)
  let dl_mark = Bytes::from_array([
    @loc.frame_marking_byte0(
      start_of_frame=true,
      end_of_frame=true,
      independent=false,
      discardable=true,
      base_layer_sync=false,
      temporal_id=b'\x01',
    ),
  ])
  try! @loc.encode_loc_properties(
    dl_buf,
    try! @loc.LocFastMeta::build(
      timescale=90_000UL,
      timestamp=3000UL,
      marking=dl_mark[:],
    ),
  )
  ignore(
    eng.on_object_chunk(
      pub_p,
      mk_chunk(1UL, 1UL, 0UL, 1UL, dl_buf.to_bytes(), b"delta1"),
      120UL,
    ),
  )
  ignore(
    eng.on_object_chunk(
      pub_p,
      mk_chunk(1UL, 2UL, 0UL, 0UL, kf_props, b"idr_group2"),
      150UL,
    ),
  )
  assert_true(eng.poll_peer_reset_only(s1, now_ms=1_500UL) is ResetStream(..))
}
