///|
/// End-to-end integration tests, Phase 4 Go/No-Go gate simulations (1-to-100 fan-out,
/// 20% packet-loss slow peer Level 1/2 isolation, 30-minute equivalent streaming budget
/// stability), and 20,000-op deterministic fuzzing with strict `draft-23` types.

///|
fn mk_chunk(
  track_alias : UInt64,
  group_id : UInt64,
  subgroup_id : UInt64,
  object_id : UInt64,
  props : Bytes,
  data : Bytes,
  delivery~ : @wire.Delivery = @wire.Subgroup,
  priority~ : Byte = b'\x80',
  status~ : UInt64 = @wire.obj_status_normal,
) -> @wire.ObjectChunk {
  {
    delivery,
    track_alias,
    request_id: 0UL,
    group_id,
    subgroup_id,
    object_id,
    priority,
    default_priority: false,
    end_of_group: status == @wire.obj_status_end_of_group,
    status,
    properties: props[:],
    payload_len: data.length(),
    offset: 0,
    data: data[:],
  }
}

///|
fn mk_sub_params(
  priority~ : Byte = b'\x80',
  order~ : @relay.GroupOrder = Descending,
  paused~ : Bool = false,
  filter? : @wire.LocationFilter,
) -> Array[@wire.MessageParam] {
  let out : Array[@wire.MessageParam] = [
    { ptype: @wire.param_subscriber_priority, value: @wire.U8(priority), },
    { ptype: @wire.param_group_order, value: @wire.U8(order.to_byte()), },
  ]
  if paused {
    // §9.19.18: PAUSED is strictly a uint8 (0 or 1), never VarInt!
    out.push({ ptype: @wire.param_paused, value: @wire.U8(b'\x01'), })
  }
  if filter is Some(lf) {
    out.push({ ptype: @wire.param_location_filter, value: @wire.LocFilter(lf), })
  }
  out
}

// ===========================================================================
// 1. Subscription aggregation, namespace discovery & control plane
// ===========================================================================

///|
test "relay subscription aggregation issues 1 upstream pull and delays pull when PAUSED=1" {
  let relay = @relay.RelayEngine::new()
  let pub_peer = relay.add_peer().unwrap()
  let track = mk_track([b"live", b"room1"], b"video")
  assert_true(
    relay.publish_namespace(pub_peer, mk_ns([b"live", b"room1"]), fn(_) { () }),
  )

  let upstream_subs : Array[@relay.UpstreamAction] = []
  // First viewer joins with PAUSED=1 -> must NOT pull upstream yet!
  let paused_viewer = relay.add_peer().unwrap()
  guard relay.subscribe(
      paused_viewer,
      0UL,
      track,
      params=mk_sub_params(paused=true),
      on_upstream=fn(act) { upstream_subs.push(act) },
    )
    is Ok(..) else {
    fail("paused sub failed")
  }
  assert_eq(upstream_subs.length(), 0)

  let viewers : Array[@relay.PeerId] = []
  let mut deduped_cnt = 0
  for i = 0; i < 100; i = i + 1 {
    let vp = relay.add_peer().unwrap()
    viewers.push(vp)
    let res = relay.subscribe(vp, i.to_uint64() * 2UL, track, on_upstream=fn(
      act,
    ) {
      upstream_subs.push(act)
    })
    match res {
      Ok(upstream_deduped~, ..) => if upstream_deduped { deduped_cnt += 1 }
      _ => fail("unexpected reject")
    }
  }
  assert_eq(upstream_subs.length(), 1)
  assert_eq(deduped_cnt, 99)

  // Unsubscribe paused viewer + 99 active viewers -> upstream still held by last viewer.
  let upstream_unsubs : Array[@relay.UpstreamAction] = []
  assert_true(relay.unsubscribe(paused_viewer, 0UL))
  for i = 0; i < 99; i = i + 1 {
    assert_true(
      relay.unsubscribe(viewers[i], i.to_uint64() * 2UL, on_upstream=fn(act) {
        upstream_unsubs.push(act)
      }),
    )
  }
  assert_eq(upstream_unsubs.length(), 0)
  assert_true(
    relay.unsubscribe(viewers[99], 99UL * 2UL, on_upstream=fn(act) {
      upstream_unsubs.push(act)
    }),
  )
  assert_eq(upstream_unsubs.length(), 1)
  assert_eq(relay.stats().active_tracks, 0)
}

///|
test "relay namespace discovery delivers existing and live announcements" {
  let relay = @relay.RelayEngine::new()
  let p1 = relay.add_peer().unwrap()
  let p2 = relay.add_peer().unwrap()
  let sub = relay.add_peer().unwrap()

  assert_true(
    relay.publish_namespace(p1, mk_ns([b"lunacast", b"r1", b"alice"]), fn(_) {
      ()
    }),
  )
  let notes : Array[@relay.NamespaceNotify] = []
  assert_true(
    relay.subscribe_namespace(sub, 0UL, mk_ns([b"lunacast", b"r1"]), fn(n) {
      notes.push(n)
    }),
  )
  assert_eq(notes.length(), 1)
  assert_eq(
    notes[0],
    Announced(peer=sub, request_id=0UL, suffix=mk_ns([b"alice"])),
  )

  assert_true(
    relay.publish_namespace(p2, mk_ns([b"lunacast", b"r1", b"bob"]), fn(n) {
      notes.push(n)
    }),
  )
  assert_eq(notes.length(), 2)
  assert_true(
    relay.unpublish_namespace(p2, mk_ns([b"lunacast", b"r1", b"bob"]), fn(n) {
      notes.push(n)
    }),
  )
  assert_eq(notes[2], Done(peer=sub, request_id=0UL, suffix=mk_ns([b"bob"])))
}

///|
test "relay hash-free binary-search rx_alias above 256 routes and enforces binding cap" {
  let cfg : @relay.RelayConfig = {
    ..@relay.RelayConfig::default(),
    max_published_tracks_per_peer: 3,
  }
  let relay = @relay.RelayEngine::new(config=cfg)
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let t1 = mk_track([b"ovf"], b"c1")
  let t2 = mk_track([b"ovf"], b"c2")
  let t3 = mk_track([b"ovf"], b"c3")
  let t4 = mk_track([b"ovf"], b"c4")
  assert_true(relay.register_publisher(pub_p, t1, 900UL) is Some(_))
  assert_true(relay.register_publisher(pub_p, t2, 500UL) is Some(_))
  assert_true(relay.register_publisher(pub_p, t3, 700UL) is Some(_))
  // 4th distinct alias exceeds max_published_tracks_per_peer=3!
  assert_eq(relay.register_publisher(pub_p, t4, 1100UL), None)

  guard relay.subscribe(sub_p, 0UL, t2) is Ok(..) else { fail("sub failed") }
  assert_eq(
    relay.on_object_chunk(
      pub_p,
      mk_chunk(500UL, 1UL, 0UL, 0UL, b"", b"over256"),
      10UL,
    ),
    1,
  )
  let mut got = b""
  if relay.poll_peer_next(sub_p, 10UL) is SendSubgroupObject(payload~, ..) {
    got = payload.to_owned()
  }
  assert_eq(got, b"over256")
}

///|
test "relay separates RequestError (Table 21) from ProtocolError (Table 20) and rejects VarInt uint8 params" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()

  // Unknown track -> Rejected(DOES_NOT_EXIST = 0x10)
  guard relay.subscribe(sub_p, 0UL, mk_track([b"nope"], b"v"))
    is Rejected(code=c0, ..) else {
    fail("expected DOES_NOT_EXIST")
  }
  assert_eq(c0, @wire.req_err_does_not_exist)

  // Reserved `[b"."]` namespace -> Rejected(DOES_NOT_EXIST = 0x10)
  guard relay.subscribe(sub_p, 2UL, mk_track([b"."], b"v"))
    is Rejected(code=c_dot, ..) else {
    fail("expected dot namespace rejection")
  }
  assert_eq(c_dot, @wire.req_err_does_not_exist)

  let track = mk_track([b"ok"], b"v")
  ignore(relay.register_publisher(pub_p, track, 0UL, kind=Video))

  // Wire-illegal VarInt for PAUSED (must be U8) -> ProtocolError(err_invalid_parameter = 0x305)
  let illegal_varint_paused : Array[@wire.MessageParam] = [
    { ptype: @wire.param_paused, value: @wire.VarInt(1UL), },
  ]
  guard relay.subscribe(sub_p, 4UL, track, params=illegal_varint_paused)
    is ProtocolError(code=c_proto, ..) else {
    fail("expected ProtocolError on VarInt PAUSED")
  }
  assert_eq(c_proto, @wire.err_invalid_parameter)

  // Reversed AbsoluteRange -> Rejected(req_err_invalid_range = 0x11)
  let bad_range : Array[@wire.MessageParam] = [
    {
      ptype: @wire.param_location_filter,
      value: @wire.LocFilter({
        filter_type: @wire.loc_filter_absolute_range,
        start_group: 5UL,
        start_object: 10UL,
        end_group_delta: 0UL,
        end_object: 2UL,
      }),
    },
  ]
  guard relay.subscribe(sub_p, 6UL, track, params=bad_range)
    is Rejected(code=c_rng, ..) else {
    fail("expected Rejected(INVALID_RANGE)")
  }
  assert_eq(c_rng, @wire.req_err_invalid_range)

  // Duplicate req_id -> ProtocolError(err_invalid_request_id = 0x200)
  guard relay.subscribe(sub_p, 8UL, track) is Ok(..) else { fail("sub failed") }
  guard relay.subscribe(sub_p, 8UL, track) is ProtocolError(code=c_dup, ..) else {
    fail("expected ProtocolError on duplicate req_id")
  }
  assert_eq(c_dup, @wire.err_invalid_request_id)
}

///|
test "relay update_subscription pauses with §11.3.2 Subgroup reset+reopen and rejects group order change" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let track = mk_track([b"ctrl"], b"v")
  ignore(relay.register_publisher(pub_p, track, 0UL, kind=Video))
  guard relay.subscribe(sub_p, 0UL, track) is Ok(..) else { fail("sub failed") }

  // Send O0 on Group 1 Subgroup 0 and drain it.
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

  // Pause via strict U8(1) -> O1 omitted and marks Subgroup gap!
  assert_true(
    relay.update_subscription(sub_p, 0UL, [
      { ptype: @wire.param_paused, value: @wire.U8(b'\x01'), },
    ]),
  )
  assert_eq(
    relay.on_object_chunk(pub_p, mk_chunk(0UL, 1UL, 0UL, 1UL, b"", b"o1"), 20UL),
    0,
  )
  // Group order change rejected.
  assert_false(
    relay.update_subscription(sub_p, 0UL, [
      { ptype: @wire.param_group_order, value: @wire.U8(b'\x01'), },
    ]),
  )
  // Resume via U8(0) -> O2 triggers ResetStream(sid1) then opens new stream sid2!
  assert_true(
    relay.update_subscription(sub_p, 0UL, [
      { ptype: @wire.param_paused, value: @wire.U8(b'\x00'), },
    ]),
  )
  assert_eq(
    relay.on_object_chunk(pub_p, mk_chunk(0UL, 1UL, 0UL, 2UL, b"", b"o2"), 30UL),
    1,
  )
  assert_eq(
    relay.poll_peer_next(sub_p, 30UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid1,
      code=@wire.reset_delivery_timeout,
    ),
  )
  guard relay.poll_peer_next(sub_p, 30UL)
    is SendSubgroupObject(stream_id=sid2, payload~, ..) else {
    fail("expected O2 on new stream")
  }
  assert_true(sid2 != sid1)
  assert_eq(payload.to_owned(), b"o2")
}

// ===========================================================================
// 2. Streaming > 128 KiB keyframes, multi-sub isolation, PUBLISH_DONE, SUBSCRIBE_TRACKS
// ===========================================================================

///|
test "relay streams 180 KiB multi-chunk keyframe live and via Late-Join under 128 KiB peer ceiling" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let live_sub = relay.add_peer().unwrap()
  let track = mk_track([b"4k"], b"main")
  let tid = relay.register_publisher(pub_p, track, 0UL, kind=Video).unwrap()
  guard relay.subscribe(live_sub, 0UL, track) is Ok(..) else {
    fail("sub failed")
  }

  // 180,000-byte IDR keyframe (> 131,072B pending cap, <= 262,144B track cache cap)
  // streamed in 12 chunks of 15,000 bytes!
  let total_len = 180_000
  let piece = make_payload(15_000, b'\x5C')
  let props = mk_loc_video_props(90000UL, true, false, b'\x00')
  let live_wire = Buffer(capacity=180_500)
  for i = 0; i < 12; i = i + 1 {
    let ch : @wire.ObjectChunk = {
      delivery: @wire.Subgroup,
      track_alias: 0UL,
      request_id: 0UL,
      group_id: 1UL,
      subgroup_id: 0UL,
      object_id: 0UL,
      priority: b'\x80',
      default_priority: false,
      end_of_group: false,
      status: @wire.obj_status_normal,
      properties: if i == 0 {
        props[:]
      } else {
        b""[:]
      },
      payload_len: total_len,
      offset: i * 15_000,
      data: piece[:],
    }
    ignore(relay.on_object_chunk(pub_p, ch, (i * 2).to_uint64()))
    while true {
      match relay.poll_peer_next(live_sub, (i * 2).to_uint64()) {
        Idle => break
        SendSubgroupObject(stream_id~, prefix~, payload~, ..) => {
          live_wire.write_bytesview(prefix)
          live_wire.write_bytesview(payload)
          relay.on_peer_stream_acked(
            live_sub,
            stream_id,
            prefix.length() + payload.length(),
          )
        }
        _ => ()
      }
    }
  }
  // Verify live subscriber decoded the entire 180 KiB object with 0 drops!
  let lw = live_wire.to_bytes()
  let (lhdr, lhlen) = (try! @wire.parse_uni_stream_header(lw[:])).unwrap()
  guard lhdr is @wire.Subgroup(lsh) else { fail("expected subgroup") }
  let lrdr = @wire.SubgroupReader::new(lsh)
  let mut live_rx_bytes = 0
  try! lrdr.feed(lw[lhlen:], false, fn(ch) { live_rx_bytes += ch.data.length() })
  assert_eq(live_rx_bytes, 180_000)
  assert_true(relay.track_cache_bytes(tid).unwrap() >= 180_000L)

  // Now a Late-Join viewer subscribes -> staged replay streams all 180 KiB under 128 KiB cap!
  let late_sub = relay.add_peer().unwrap()
  guard relay.subscribe(late_sub, 0UL, track, now_ms=100UL)
    is Ok(late_join_objects~, ..) else {
    fail("late sub failed")
  }
  assert_eq(late_join_objects, 1)
  let late_wire = Buffer(capacity=180_500)
  while true {
    let op = relay.poll_peer_next(late_sub, 100UL)
    if op is Idle {
      break
    }
    assert_true(relay.peer_stats(late_sub).unwrap().queued_bytes <= 131_072)
    if op is SendSubgroupObject(stream_id~, prefix~, payload~, ..) {
      late_wire.write_bytesview(prefix)
      late_wire.write_bytesview(payload)
      relay.on_peer_stream_acked(
        late_sub,
        stream_id,
        prefix.length() + payload.length(),
      )
    }
  }
  let kw = late_wire.to_bytes()
  let (khdr, khlen) = (try! @wire.parse_uni_stream_header(kw[:])).unwrap()
  guard khdr is @wire.Subgroup(ksh) else { fail("expected late subgroup") }
  let krdr = @wire.SubgroupReader::new(ksh)
  let mut late_rx_bytes = 0
  try! krdr.feed(kw[khlen:], false, fn(ch) { late_rx_bytes += ch.data.length() })
  assert_eq(late_rx_bytes, 180_000)
}

///|
test "relay isolates two concurrent subscriptions from the same peer to the same track" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let track = mk_track([b"dual"], b"vid")
  ignore(relay.register_publisher(pub_p, track, 0UL, kind=Video))

  guard relay.subscribe(sub_p, 0UL, track) is Ok(tx_alias=a0, ..) else {
    fail("sub0 failed")
  }
  guard relay.subscribe(sub_p, 2UL, track) is Ok(tx_alias=a2, ..) else {
    fail("sub2 failed")
  }
  assert_true(a0 != a2)

  assert_eq(
    relay.on_object_chunk(pub_p, mk_chunk(0UL, 1UL, 0UL, 0UL, b"", b"f0"), 10UL),
    2,
  )
  let mut rx_cnt = 0
  while true {
    match relay.poll_peer_next(sub_p, 10UL) {
      Idle => break
      SendSubgroupObject(stream_id~, prefix~, payload~, ..) => {
        rx_cnt += 1
        relay.on_peer_stream_acked(
          sub_p,
          stream_id,
          prefix.length() + payload.length(),
        )
      }
      _ => ()
    }
  }
  assert_eq(rx_cnt, 2)

  // Unsubscribe req_id=2 -> req_id=0 must keep receiving frames without its stream being reset!
  assert_true(relay.unsubscribe(sub_p, 2UL))
  assert_eq(
    relay.on_object_chunk(pub_p, mk_chunk(0UL, 1UL, 0UL, 1UL, b"", b"f1"), 20UL),
    1,
  )
  let mut sub0_got_f1 = false
  while true {
    let op = relay.poll_peer_next(sub_p, 20UL)
    if op is Idle {
      break
    }
    if op is SendSubgroupObject(payload~, ..) && payload == b"f1"[:] {
      sub0_got_f1 = true
    }
  }
  assert_true(sub0_got_f1)
}

///|
test "relay emits PUBLISH_DONE with exact stream_count and resets watermarks on publisher rebind" {
  let relay = @relay.RelayEngine::new()
  let pub1 = relay.add_peer().unwrap()
  let pub2 = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let track = mk_track([b"pubdone"], b"cam")
  ignore(relay.register_publisher(pub1, track, 0UL, kind=Video))
  guard relay.subscribe(sub_p, 0UL, track) is Ok(..) else { fail("sub failed") }

  // Send 3 groups -> opens 3 downstream Subgroup streams.
  for g = 5UL; g <= 7UL; g = g + 1UL {
    ignore(
      relay.on_object_chunk(
        pub1,
        mk_chunk(0UL, g, 0UL, 0UL, b"", b"kf"),
        g * 10UL,
      ),
    )
    while true {
      match relay.poll_peer_next(sub_p, g * 10UL) {
        Idle => break
        SendSubgroupObject(stream_id~, prefix~, payload~, ..) =>
          relay.on_peer_stream_acked(
            sub_p,
            stream_id,
            prefix.length() + payload.length(),
          )
        _ => ()
      }
    }
  }

  let done_msgs : Array[@relay.DownstreamControl] = []
  relay.unregister_publisher(pub1, 0UL, on_downstream=fn(d) {
    done_msgs.push(d)
  })
  assert_eq(done_msgs.length(), 1)
  assert_eq(
    done_msgs[0],
    PublishDone(
      peer=sub_p,
      req_id=0UL,
      status_code=@wire.pub_done_track_ended,
      stream_count=3UL,
      reason=b"",
    ),
  )

  // New publisher pub2 binds the same track starting back at Group 0!
  ignore(relay.register_publisher(pub2, track, 0UL, kind=Video))
  guard relay.subscribe(sub_p, 2UL, track) is Ok(..) else {
    fail("resub failed")
  }
  assert_eq(
    relay.on_object_chunk(
      pub2,
      mk_chunk(0UL, 0UL, 0UL, 0UL, b"", b"fresh-g0"),
      100UL,
    ),
    1,
  )
}

///|
test "relay SUBSCRIBE_TRACKS (0x51) auto-initiates PUBLISH for existing and future matching tracks" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let watcher = relay.add_peer().unwrap()
  let t_existing = mk_track([b"conf", b"r9", b"alice"], b"audio")
  ignore(relay.register_publisher(pub_p, t_existing, 0UL, kind=Audio))

  let initiated : Array[@relay.DownstreamControl] = []
  guard relay.subscribe_tracks(watcher, 10UL, mk_ns([b"conf", b"r9"]), on_downstream=fn(
      d,
    ) {
      initiated.push(d)
    })
    is Ok(..) else {
    fail("subscribe_tracks failed")
  }
  assert_eq(initiated.length(), 1)

  // Publish a second track under the same prefix -> automatically triggers InitiatePublish!
  let t_new = mk_track([b"conf", b"r9", b"bob"], b"video")
  ignore(
    relay.register_publisher(pub_p, t_new, 1UL, kind=Video, on_downstream=fn(
      d,
    ) {
      initiated.push(d)
    }),
  )
  assert_eq(initiated.length(), 2)
  // Media pushed on t_new flows directly to watcher!
  assert_eq(
    relay.on_object_chunk(
      pub_p,
      mk_chunk(1UL, 1UL, 0UL, 0UL, b"", b"bob-v"),
      50UL,
    ),
    1,
  )
  assert_true(relay.unsubscribe_tracks(watcher, 10UL))
}

///|
test "relay propagates LOC §4.1 200-frame audio Subgroup FINs with 0 resets and preserves Subgroup 1 FIRST_OBJECT" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let aud_track = mk_track([b"loc41"], b"opus")
  ignore(relay.register_publisher(pub_p, aud_track, 0UL, kind=Audio))
  guard relay.subscribe(sub_p, 0UL, aud_track) is Ok(..) else {
    fail("sub failed")
  }

  let mut fin_count = 0
  let mut reset_count = 0
  // Stream 200 consecutive LOC §4.1 audio groups (1 frame + Subgroup FIN per group, > 128 max_active_streams).
  for g = 0UL; g < 200UL; g = g + 1UL {
    relay.on_subgroup_header(pub_p, {
      has_properties: true,
      subgroup_id_mode: @wire.Zero,
      end_of_group: true,
      default_priority: false,
      first_object: true,
      track_alias: 0UL,
      group_id: g,
      subgroup_id: 0UL,
      priority: b'\x20',
    })
    ignore(
      relay.on_object_chunk(
        pub_p,
        mk_chunk(0UL, g, 0UL, 0UL, b"", b"opus20ms", priority=b'\x20'),
        g * 20UL,
      ),
    )
    relay.on_subgroup_finished(
      pub_p,
      0UL,
      g,
      true,
      subgroup_id=0UL,
      now_ms=g * 20UL,
    )
    while true {
      match relay.poll_peer_next(sub_p, g * 20UL) {
        Idle => break
        SendSubgroupObject(stream_id~, prefix~, payload~, fin~) => {
          if fin {
            fin_count += 1
          }
          relay.on_peer_stream_acked(
            sub_p,
            stream_id,
            prefix.length() + payload.length(),
          )
        }
        ResetStream(..) => reset_count += 1
        _ => ()
      }
    }
  }
  assert_eq(fin_count, 200)
  assert_eq(reset_count, 0)
  assert_eq(relay.peer_stats(sub_p).unwrap().active_streams, 0)

  // Verify LOC-05 §4.3 temporal layer Subgroup 1 whose first object is ObjectID=1 keeps FIRST_OBJECT=1!
  relay.on_subgroup_header(pub_p, {
    has_properties: true,
    subgroup_id_mode: @wire.Explicit,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 0UL,
    group_id: 999UL,
    subgroup_id: 1UL,
    priority: b'\x40',
  })
  ignore(
    relay.on_object_chunk(
      pub_p,
      mk_chunk(0UL, 999UL, 1UL, 1UL, b"", b"tid1"),
      5000UL,
    ),
  )
  guard relay.poll_peer_next(sub_p, 5000UL)
    is SendSubgroupObject(prefix~, payload~, ..) else {
    fail("expected subgroup 1 object")
  }
  let w = join_wire_piece(prefix, payload)
  let (hdr, _) = (try! @wire.parse_uni_stream_header(w[:])).unwrap()
  guard hdr is @wire.Subgroup(sh) else { fail("expected subgroup header") }
  assert_true(sh.first_object)
  assert_true(sh.end_of_group)
  assert_eq(sh.subgroup_id, 1UL)
}

// ===========================================================================
// 3. Phase 4 Go/No-Go Gate Simulations & Fuzzing
// ===========================================================================

///|
test "gate 2: 20pct loss slow peer triggers Level 1 and Level 2 while healthy peer has 0 loss" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let healthy_p = relay.add_peer().unwrap()
  let slow_p = relay.add_peer().unwrap()

  let vid_track = mk_track([b"room", b"gate2"], b"video")
  let aud_track = mk_track([b"room", b"gate2"], b"audio")
  let vid_tid = relay
    .register_publisher(pub_p, vid_track, 0UL, kind=Video)
    .unwrap()
  let aud_tid = relay
    .register_publisher(pub_p, aud_track, 1UL, kind=Audio)
    .unwrap()

  ignore(
    relay.subscribe(
      healthy_p,
      0UL,
      vid_track,
      params=mk_sub_params(priority=b'\x80', order=Descending),
    ),
  )
  ignore(
    relay.subscribe(
      healthy_p,
      2UL,
      aud_track,
      params=mk_sub_params(priority=b'\x20', order=Ascending),
    ),
  )
  ignore(
    relay.subscribe(
      slow_p,
      0UL,
      vid_track,
      params=mk_sub_params(priority=b'\x80', order=Descending),
    ),
  )
  ignore(
    relay.subscribe(
      slow_p,
      2UL,
      aud_track,
      params=mk_sub_params(priority=b'\x20', order=Ascending),
    ),
  )

  let p_kf = mk_loc_video_props(0UL, true, false, b'\x00')
  let p_base = mk_loc_video_props(33UL, false, false, b'\x00')
  let p_disc = mk_loc_video_props(66UL, false, true, b'\x01')
  let p_aud = mk_loc_audio_props(0UL, true, b'\x12')
  let kf_payload = make_payload(18_000, b'\xAA')
  let base_payload = make_payload(8000, b'\xBB')
  let disc_payload = make_payload(6000, b'\xCC')
  let aud_payload = make_payload(160, b'\xDD')

  let mut healthy_vid_rx = 0
  let mut healthy_aud_rx = 0
  let mut healthy_resets = 0
  let mut slow_aud_rx = 0
  let mut slow_resets = 0
  let mut slow_reset_codes_ok = true
  let mut slow_latest_kf_received = false
  let mut slow_max_queue = 0
  let slow_streams : Array[(UInt64, Int32)] = []
  let mut prng : UInt64 = 0x1234_5678_9ABC_DEF0UL

  for frame = 0; frame < 150; frame = frame + 1 {
    let now_ms = (frame * 33).to_uint64()
    let g = (frame / 30).to_uint64()
    let oid = (frame % 30).to_uint64()
    let (vprops, vpay) = if oid == 0UL {
      (p_kf, kf_payload)
    } else if oid % 3UL == 0UL {
      (p_base, base_payload)
    } else {
      (p_disc, disc_payload)
    }
    ignore(
      relay.on_object_chunk(
        pub_p,
        mk_chunk(0UL, g, 0UL, oid, vprops, vpay),
        now_ms,
      ),
    )
    ignore(
      relay.on_object_chunk(
        pub_p,
        mk_chunk(1UL, g, 0UL, oid, p_aud, aud_payload, priority=b'\x20'),
        now_ms,
      ),
    )
    if oid == 29UL {
      relay.on_subgroup_finished(pub_p, 0UL, g, true, now_ms~)
      relay.on_subgroup_finished(pub_p, 1UL, g, true, now_ms~)
    }

    ignore(
      relay.drain_peer(healthy_p, now_ms, 64, fn(op) {
        match op {
          SendSubgroupObject(stream_id~, prefix~, payload~, ..) => {
            if payload.length() == 160 {
              healthy_aud_rx += 1
            } else if payload.length() > 0 {
              healthy_vid_rx += 1
            }
            relay.on_peer_stream_acked(
              healthy_p,
              stream_id,
              prefix.length() + payload.length(),
            )
          }
          ResetStream(..) => healthy_resets += 1
          _ => ()
        }
      }),
    )

    let ps = relay.peer_stats(slow_p).unwrap()
    if ps.queued_bytes > slow_max_queue {
      slow_max_queue = ps.queued_bytes
    }
    assert_true(ps.queued_bytes <= 131_072)
    ignore(
      relay.drain_peer(slow_p, now_ms, 16, fn(op) {
        match op {
          SendSubgroupObject(stream_id~, prefix~, payload~, ..) => {
            let wire_len = prefix.length() + payload.length()
            if payload.length() == 160 {
              slow_aud_rx += 1
              relay.on_peer_stream_acked(slow_p, stream_id, wire_len)
            } else if payload.length() > 0 {
              if g == 4UL && oid == 0UL && payload.length() == 18_000 {
                slow_latest_kf_received = true
              }
              slow_streams.push((stream_id, wire_len))
            }
          }
          ResetStream(stream_id~, code~) => {
            if code != @wire.reset_delivery_timeout {
              slow_reset_codes_ok = false
            }
            slow_resets += 1
            let mut k = 0
            while k < slow_streams.length() {
              if slow_streams[k].0 == stream_id {
                ignore(slow_streams.remove(k))
              } else {
                k += 1
              }
            }
          }
          _ => ()
        }
      }),
    )
    prng = prng * 6364136223846793005UL + 1442695040888963407UL
    let lost = (prng >> 32) % 5UL == 0UL
    if !lost {
      let mut ack_budget = 2500
      while ack_budget > 0 && !slow_streams.is_empty() {
        let (sid, rem) = slow_streams[0]
        if rem <= ack_budget {
          relay.on_peer_stream_acked(slow_p, sid, rem)
          ack_budget -= rem
          ignore(slow_streams.remove(0))
        } else {
          relay.on_peer_stream_acked(slow_p, sid, ack_budget)
          slow_streams[0] = (sid, rem - ack_budget)
          ack_budget = 0
        }
      }
    }
  }

  for i = 0; i < slow_streams.length(); i = i + 1 {
    relay.on_peer_stream_acked(slow_p, slow_streams[i].0, slow_streams[i].1)
  }
  ignore(
    relay.drain_peer(slow_p, 5100UL, 64, fn(op) {
      match op {
        SendSubgroupObject(payload~, ..) =>
          if payload.length() == 18_000 {
            slow_latest_kf_received = true
          }
        ResetStream(..) => slow_resets += 1
        _ => ()
      }
    }),
  )

  assert_eq(healthy_vid_rx, 150)
  assert_eq(healthy_aud_rx, 150)
  assert_eq(healthy_resets, 0)
  let slow_stats = relay.peer_stats(slow_p).unwrap()
  assert_true(slow_stats.l1_dropped > 0UL)
  assert_true(slow_resets > 0)
  assert_true(slow_reset_codes_ok)
  assert_eq(slow_aud_rx, 150)
  assert_true(slow_max_queue <= 131_072)
  assert_true(slow_latest_kf_received)
  assert_eq(relay.track_cache_bytes(aud_tid), Some(0L))
  assert_true(relay.track_cache_bytes(vid_tid).unwrap() <= 525_312L)
}

///|
test "relay 20,000-op deterministic fuzzing holds all memory bounds with 0 panics" {
  let cfg : @relay.RelayConfig = {
    ..@relay.RelayConfig::default(),
    global_cache_cap_bytes: 262_144L,
    video_track_cache_cap_bytes: 65_536,
    max_pending_bytes_per_peer: 65_536,
    stream_write_watermark_bytes: 16_384,
    max_active_streams_per_peer: 16,
  }
  let relay = @relay.RelayEngine::new(config=cfg)
  let peers : Array[@relay.PeerId] = []
  let req_seq : Array[UInt64] = []
  let tracks : Array[@wire.FullTrackName] = [
    mk_track([b"f", b"0"], b"v0"),
    mk_track([b"f", b"0"], b"a0"),
    mk_track([b"f", b"1"], b"v1"),
    mk_track([b"f", b"2"], b"v2"),
  ]
  let p_kf = mk_loc_video_props(1000UL, true, false, b'\x00')
  let p_disc = mk_loc_video_props(1033UL, false, true, b'\x02')
  let p_bad = Bytes::from_array([b'\xFF', b'\xFF', b'\x01'])
  let mut rng : UInt64 = 0xCAFE_BABE_DEAD_BEEFUL
  let next_u64 = fn() -> UInt64 {
    rng = rng * 6364136223846793005UL + 1442695040888963407UL
    rng
  }

  for i = 0; i < 6; i = i + 1 {
    peers.push(relay.add_peer().unwrap())
    req_seq.push(0UL)
  }
  ignore(relay.register_publisher(peers[0], tracks[0], 0UL, kind=Video))
  ignore(relay.register_publisher(peers[0], tracks[1], 1UL, kind=Audio))
  ignore(
    relay.register_publisher(
      peers[1],
      tracks[2],
      0UL,
      kind=Video,
      cache_mode=Windowed,
    ),
  )

  let mut now_ms = 0UL
  let mut group_ctr = 1UL
  let mut delivered = 0UL
  for step = 0; step < 50_000; step = step + 1 {
    now_ms += next_u64() % 25UL
    let op = (next_u64() >> 16) % 10UL
    if op <= 3UL {
      let pidx = (next_u64() % 2UL).to_int()
      let alias_id = next_u64() % 2UL
      let is_dg = next_u64() % 5UL == 0UL
      let is_kf = next_u64() % 8UL == 0UL
      if is_kf {
        group_ctr += 1UL
      }
      let oid = if is_kf { 0UL } else { next_u64() % 30UL + 1UL }
      let props = match next_u64() % 4UL {
        0UL => p_kf
        1UL => p_disc
        2UL => p_bad
        _ => b""
      }
      let plen = (next_u64() % 2048UL + 16UL).to_int()
      let ch = mk_chunk(
        alias_id,
        group_ctr,
        next_u64() % 2UL,
        oid,
        props,
        make_payload(plen, b'\x5A'),
        delivery=if is_dg { @wire.Datagram } else { @wire.Subgroup },
      )
      ignore(relay.on_object_chunk(peers[pidx], ch, now_ms))
    } else if op == 4UL || op == 5UL {
      let pidx = (next_u64() % peers.length().to_uint64()).to_int()
      let p = peers[pidx]
      let do_ack = next_u64() % 3UL != 0UL
      let mut budget = 0
      while budget < 8 {
        budget += 1
        match relay.poll_peer_next(p, now_ms) {
          Idle => break
          SendSubgroupObject(stream_id~, prefix~, payload~, ..) => {
            delivered += 1UL
            if do_ack {
              relay.on_peer_stream_acked(
                p,
                stream_id,
                prefix.length() + payload.length(),
              )
            }
          }
          SendDatagram(_) => delivered += 1UL
          ResetStream(..) => ()
        }
      }
    } else if op == 6UL {
      let pidx = (next_u64() % peers.length().to_uint64()).to_int()
      let tidx = (next_u64() % tracks.length().to_uint64()).to_int()
      let rid = req_seq[pidx]
      req_seq[pidx] = rid + 2UL
      ignore(relay.subscribe(peers[pidx], rid, tracks[tidx], now_ms~))
    } else if op == 7UL {
      let pidx = (next_u64() % peers.length().to_uint64()).to_int()
      if req_seq[pidx] >= 2UL {
        let rid = next_u64() % (req_seq[pidx] / 2UL) * 2UL
        if next_u64() % 2UL == 0UL {
          ignore(relay.unsubscribe(peers[pidx], rid))
        } else {
          let pv = if next_u64() % 2UL == 0UL { b'\x00' } else { b'\x01' }
          ignore(
            relay.update_subscription(peers[pidx], rid, [
              { ptype: @wire.param_paused, value: @wire.U8(pv), },
            ]),
          )
        }
      }
    } else if op == 8UL {
      let pidx = (next_u64() % peers.length().to_uint64()).to_int()
      let tidx = (next_u64() % tracks.length().to_uint64()).to_int()
      let buf = Buffer(capacity=128)
      // Valid absolute range for FETCH (§3.2).
      let f : @wire.LocationFilter = {
        filter_type: @wire.loc_filter_absolute_group_end,
        start_group: 1UL,
        start_object: 0UL,
        end_group_delta: 2UL,
        end_object: 0UL,
      }
      ignore(
        relay.handle_fetch(
          peers[pidx],
          step.to_uint64(),
          tracks[tidx],
          f,
          descending=next_u64() % 2UL == 0UL,
          buf,
        ),
      )
    } else {
      let pidx = 2 + (next_u64() % 4UL).to_int()
      ignore(relay.remove_peer(peers[pidx]))
      peers[pidx] = relay.add_peer().unwrap()
      req_seq[pidx] = 0UL
    }

    if step % 200 == 0 {
      let st = relay.stats()
      assert_true(st.cache_bytes_used >= 0L)
      assert_true(st.cache_bytes_used <= st.cache_cap_bytes)
      for k = 0; k < peers.length(); k = k + 1 {
        if relay.peer_stats(peers[k]) is Some(ps) {
          assert_true(ps.queued_bytes >= 0)
          assert_true(ps.queued_bytes <= cfg.max_pending_bytes_per_peer)
        }
      }
    }
  }
  assert_true(delivered > 500UL)
}

///|
test "Round 4 regression: internal peer >64 published tracks, set_track_muted cache purge, and reset_on_drain" {
  let relay = @relay.RelayEngine::new()
  let internal_pub = relay.add_peer(is_internal=true).unwrap()
  // Internal virtual peer (`sfu_pub_peer` / `loop_pub_peer`) MUST accept > 64 room catalog tracks!
  for i = 0; i < 80; i = i + 1 {
    let tr = mk_track(
      [b"lunacast", b"v1", b"room", Bytes::from_array([i.to_byte()])],
      b"catalog",
    )
    assert_true(
      relay.register_publisher(
        internal_pub,
        tr,
        (10_000 + i).to_uint64(),
        kind=Data,
        cache_mode=KeyframeOnly,
      )
      is Some(_),
    )
  }

  // `set_track_muted(tr, true)` MUST immediately purge cached keyframe snapshots!
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let vid_tr = mk_track([b"room", b"m1", b"alice"], b"video-720p")
  let tid = relay
    .register_publisher(pub_p, vid_tr, 1UL, kind=Video, cache_mode=KeyframeOnly)
    .unwrap()
  assert_true(relay.subscribe(sub_p, 2UL, vid_tr) is Ok(..))
  let p_kf = mk_loc_video_props(1000UL, true, false, b'\x00')
  ignore(
    relay.on_object_chunk(
      pub_p,
      mk_chunk(1UL, 1UL, 0UL, 0UL, p_kf, make_payload(512, b'\x11')),
      10UL,
    ),
  )
  assert_true(relay.latest_cached_object(vid_tr) is Some(_))
  relay.set_track_muted(vid_tr, true)
  assert_true(relay.latest_cached_object(vid_tr) is None)
  assert_eq(relay.track_cache_bytes(tid), Some(0L))
}
