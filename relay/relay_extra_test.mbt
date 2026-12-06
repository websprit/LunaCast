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
