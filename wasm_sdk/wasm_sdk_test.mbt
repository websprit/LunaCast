///|
/// Cross-Target `wasm_sdk` Verification Tests (Native + Wasm-GC):
/// 1. `SlewClock` 500 ppm smooth convergence + 250ms hard snap + `SharedSyncPlayhead` late drop
/// 2. `LunaClient` end-to-end MOQT `draft-23` handshake, JWT `REGISTER`/`USE_ALIAS`,
///    LOC media publishing/decoding, and live MSF room catalog snapshot + delta aggregation

///|
test "SlewClock enforces <=500 ppm drift slewing and SharedSyncPlayhead preserves keyframes" {
  let clk = @wasm_sdk.SlewClock::new()
  assert_eq(clk.observe(1_000_000L, 2_000_000L), 0L)
  assert_eq(clk.offset_us(), 1_000_000L)

  // Introduce +20ms clock drift over 1.02s local time -> 500 ppm caps slew to 510us!
  ignore(clk.observe(2_000_000L, 3_020_000L))
  assert_eq(clk.offset_us(), 1_000_510L)

  // Large 400ms discontinuity (> 250ms hard_snap_us) snaps immediately!
  assert_eq(clk.observe(3_000_000L, 4_400_510L), 0L)
  assert_eq(clk.offset_us(), 1_400_510L)

  // SharedSyncPlayhead drops very late delta frames (>120ms late) but NEVER drops keyframes!
  let ph = @wasm_sdk.SharedSyncPlayhead::new(
    target_buffer_ms=60L,
    max_late_ms=120L,
  )
  ignore(ph.schedule_frame(1_000_000L, 1_000_000L, is_audio=true))
  assert_true(
    ph.schedule_frame(800_000L, 1_050_000L, is_audio=false, is_keyframe=false)
    is DropLate(..),
  )
  assert_true(
    ph.schedule_frame(800_000L, 1_050_000L, is_audio=false, is_keyframe=true)
    is RenderAt(delay_us=0L, ..),
  )
}

///|
test "LunaClient completes MOQT handshake, auto-applies MSF room catalog snapshot+delta, and schedules LOC frames" {
  let cli = @wasm_sdk.LunaClient::new(auth_jwt=b"demo-jwt-token")
  let srv = @session.MoqtSession::new(Server, transport=WebTransport)

  // 1. Handshake
  let c_setup = try! cli.start_handshake()
  let s_setup = try! srv.build_setup()
  srv.on_uni_stream_data(2UL, c_setup[:], false, _ => ())
  cli.on_uni_data(3UL, s_setup[:], false, now_local_us=1_000_000L)
  assert_true(cli.take_events().contains(Connected))
  assert_eq(srv.session_auth_tokens(), [(0UL, b"demo-jwt-token")])
  ignore(cli.take_actions())
  ignore(srv.take_events())

  // 2. Subscribe to room catalog `lunacast/v1/room/team1/catalog`
  let cat_sid = cli.subscribe_room_catalog(b"team1").unwrap()
  for act in cli.take_actions() {
    if act is WriteStream(stream_id~, data~, fin~) {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  assert_true(srv.respond_subscribe_ok(cat_sid, 10UL))
  for a in srv.take_actions() {
    if a is @session.WriteStream(sid, b, fin) {
      cli.on_bidi_data(sid, b[:], fin)
    }
  }
  assert_true(
    cli
    .take_events()
    .contains(SubscribeAccepted(stream_id=cat_sid, track_alias=10UL)),
  )

  // 3. Deliver MSF Catalog snapshot (alice mic) then delta (add bob cam) on alias 10!
  let agg = @msf.CatalogAggregator::new()
  let alice_mic = try! @msf.MsfTrack::audio(
    "mic",
    codec="opus",
    bitrate=48_000L,
    samplerate=48_000L,
    channel_config="2",
    track_ns="room/team1/alice",
  )
  ignore(try! agg.upsert_publisher("alice", [alice_mic], 100L))
  let snap_bytes = @msf.encode_catalog_bytes(
    Independent(try! agg.snapshot(100L)),
  )

  let hdr : @wire.SubgroupHeader = {
    has_properties: false,
    subgroup_id_mode: @wire.Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 10UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x10',
  }
  let sbuf = Buffer(capacity=256)
  @wire.encode_subgroup_header(sbuf, hdr)
  let sw = @wire.SubgroupWriter::new(hdr)
  try! sw.write_object(sbuf, 0UL, b""[:], snap_bytes[:])
  cli.on_uni_data(7UL, sbuf.to_bytes()[:], true, now_local_us=1_010_000L)
  assert_eq(cli.catalog_tracks().length(), 1)
  assert_eq(cli.catalog_tracks()[0].name(), "mic")

  // 4. Publish and decode a LOC video keyframe round-trip through `LunaClient`!
  let vid_tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"team1", b"alice"], },
    name: b"cam",
  }
  let sub_sid = cli.subscribe_track(vid_tr).unwrap()
  for act in cli.take_actions() {
    if act is WriteStream(stream_id~, data~, fin~) {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  assert_true(srv.respond_subscribe_ok(sub_sid, 20UL))
  for a in srv.take_actions() {
    if a is @session.WriteStream(sid, b, fin) {
      cli.on_bidi_data(sid, b[:], fin)
    }
  }
  ignore(cli.take_events())

  let loc_wire = try! cli.publish_loc_frame(
    20UL,
    1UL,
    0UL,
    b"h264-idr-payload"[:],
    timestamp_us=500_000UL,
    is_keyframe=true,
    end_of_group=true,
  )
  cli.on_uni_data(11UL, loc_wire[:], true, now_local_us=2_000_000L)
  let evs = cli.take_events()
  let mut got_frame = false
  for ev in evs {
    if ev is MediaFrame(f) {
      assert_true(f.is_keyframe)
      assert_eq(f.timestamp_us, 500_000L)
      assert_eq(f.payload, b"h264-idr-payload")
      got_frame = true
    }
  }
  assert_true(got_frame)
}

///|
fn stage_in(bytes : BytesView) -> Unit {
  @wasm_sdk.lunacast_in_reset()
  let mut off = 0
  while off < bytes.length() {
    let rem = bytes.length() - off
    let take = if rem >= 4 { 4 } else { rem }
    let mut w = 0U
    for i = 0; i < take; i = i + 1 {
      w = w | (bytes.unsafe_get(off + i).to_uint() << (i * 8))
    }
    @wasm_sdk.lunacast_in_push_u32(w, take)
    off += take
  }
}

///|
fn read_out() -> Bytes {
  let len = @wasm_sdk.lunacast_out_len()
  let buf = Buffer(capacity=len)
  let mut off = 0
  while off < len {
    let w = @wasm_sdk.lunacast_out_read_u32(off)
    let rem = len - off
    let take = if rem >= 4 { 4 } else { rem }
    for i = 0; i < take; i = i + 1 {
      buf.write_byte(((w >> (i * 8)) & 0xFFU).to_byte())
    }
    off += take
  }
  buf.to_bytes()
}

///|
test "Wasm-GC scalar foreign_library ABI drives full MOQT handshake, LOC frame, and TLV poll round-trip" {
  stage_in(b"wasm-abi-jwt"[:])
  let h = @wasm_sdk.lunacast_client_new(0, 60)
  assert_true(h >= 0)

  let setup_len = @wasm_sdk.lunacast_client_start_handshake(h)
  assert_true(setup_len > 0)
  let setup_wire = read_out()
  assert_eq(setup_wire.length(), setup_len)

  // Poll OpenControlStream action (tag=1)
  assert_eq(@wasm_sdk.lunacast_client_poll_actions(h), 1)
  let act_tlv = read_out()
  assert_eq(act_tlv.unsafe_get(4), b'\x01')

  // Complete handshake against server MoqtSession
  let srv = @session.MoqtSession::new(Server, transport=WebTransport)
  srv.on_uni_stream_data(2UL, setup_wire[:], false, _ => ())
  let s_setup = try! srv.build_setup()
  stage_in(s_setup[:])
  assert_eq(@wasm_sdk.lunacast_client_on_uni_data(h, 3L, 0, 1_000_000L), 1)
  assert_eq(@wasm_sdk.lunacast_client_poll_events(h), 1)
  let ev_tlv = read_out()
  // count=1, tag=1 (Connected)
  assert_eq(ev_tlv.unsafe_get(4), b'\x01')

  // Subscribe to `room/r1/alice` / `video` via encoded binary track name
  let tbuf = Buffer(capacity=64)
  tbuf.write_byte(b'\x03')
  tbuf.write_byte(b'\x00')
  for seg in [b"room", b"r1", b"alice"] {
    tbuf.write_byte(seg.length().to_byte())
    tbuf.write_byte(b'\x00')
    tbuf.write_bytesview(seg[:])
  }
  tbuf.write_byte(b'\x05')
  tbuf.write_byte(b'\x00')
  tbuf.write_bytesview(b"video"[:])
  stage_in(tbuf.to_bytes()[:])
  let sub_sid = @wasm_sdk.lunacast_client_subscribe_track(h, 0, 2000)
  assert_true(sub_sid >= 0L)
  assert_eq(@wasm_sdk.lunacast_client_poll_actions(h), 1)
  let sub_act = read_out()
  // Skip [count:4][tag:1][sid:8][fin:1][len:4] = 18 bytes header
  assert_eq(sub_act.unsafe_get(4), b'\x02')
  let sub_wire = sub_act[18:]
  srv.on_bidi_stream_data(sub_sid.reinterpret_as_uint64(), sub_wire, false)
  // Legacy subscribers do not opt into expiration.
  let mut timeout = None
  for ev in srv.take_events() {
    if ev is @session.RequestReceived(msg=@wire.Subscribe(params~, ..), ..) {
      for p in params {
        if p.ptype == @wire.param_object_delivery_timeout {
          timeout = Some(p.value)
        }
      }
    }
  }
  assert_true(timeout is None)
  assert_true(srv.respond_subscribe_ok(sub_sid.reinterpret_as_uint64(), 7UL))
  for a in srv.take_actions() {
    if a is @session.WriteStream(sid, b, fin) {
      stage_in(b[:])
      assert_eq(
        @wasm_sdk.lunacast_client_on_bidi_data(
          h,
          sid.reinterpret_as_int64(),
          if fin {
            1
          } else {
            0
          },
        ),
        1,
      )
    }
  }
  assert_eq(@wasm_sdk.lunacast_client_poll_events(h), 1)
  assert_eq(read_out().unsafe_get(4), b'\x03') // SubscribeAccepted

  // The receiver's media deadline travels independently of rendezvous.
  let live = tbuf.to_bytes().to_array()
  live[live.length() - 1] = b'x'
  stage_in(Bytes::from_array(live)[:])
  let live_sid = @wasm_sdk.lunacast_client_subscribe_live(h, 0, 2000, 200)
  assert_true(live_sid > sub_sid)
  assert_eq(@wasm_sdk.lunacast_client_poll_actions(h), 1)
  srv.on_bidi_stream_data(
    live_sid.reinterpret_as_uint64(),
    read_out()[18:],
    false,
  )
  let mut rendezvous = None
  for ev in srv.take_events() {
    if ev is @session.RequestReceived(msg=@wire.Subscribe(params~, ..), ..) {
      for p in params {
        if p.ptype == @wire.param_object_delivery_timeout {
          timeout = Some(p.value)
        }
        if p.ptype == @wire.param_rendezvous_timeout {
          rendezvous = Some(p.value)
        }
      }
    }
  }
  assert_true(timeout is Some(@wire.VarInt(200UL)))
  assert_true(rendezvous is Some(@wire.VarInt(2000UL)))

  // Publish & receive one LOC keyframe through the Wasm ABI
  stage_in(b"wasm-loc-frame"[:])
  let wlen = @wasm_sdk.lunacast_client_publish_loc_frame(
    h, 7L, 1L, 0L, 500_000L, 3, 0x20, 0,
  )
  assert_true(wlen > 0)
  let loc_wire = read_out()
  assert_eq(@wasm_sdk.lunacast_client_poll_actions(h), 1)
  stage_in(loc_wire[:])
  assert_eq(@wasm_sdk.lunacast_client_on_uni_data(h, 7L, 1, 2_000_000L), 1)
  assert_eq(@wasm_sdk.lunacast_client_poll_events(h), 1)
  let frame_ev = read_out()
  assert_eq(frame_ev.unsafe_get(4), b'\x06') // MediaFrame
  assert_eq(@wasm_sdk.lunacast_client_clock_offset_us(h), 1_500_000L)
  assert_eq(@wasm_sdk.lunacast_client_free(h), 1)
}

///|
test "LunaClient buffers Subgroup stream arriving ahead of SUBSCRIBE_OK and replays on binding" {
  let cli = @wasm_sdk.LunaClient::new()
  let srv = @session.MoqtSession::new(Server, transport=WebTransport)
  let c_setup = try! cli.start_handshake()
  let s_setup = try! srv.build_setup()
  srv.on_uni_stream_data(2UL, c_setup[:], false, _ => ())
  cli.on_uni_data(3UL, s_setup[:], false, now_local_us=1_000L)
  ignore(cli.take_actions())
  ignore(cli.take_events())

  let cat_sid = cli.subscribe_room_catalog(b"race").unwrap()
  for act in cli.take_actions() {
    if act is WriteStream(stream_id~, data~, fin~) {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  assert_true(srv.respond_subscribe_ok(cat_sid, 42UL))
  let sub_ok_actions = srv.take_actions()

  // Simulate QUIC cross-stream reordering: Subgroup uni stream arrives BEFORE SUBSCRIBE_OK!
  let agg = @msf.CatalogAggregator::new()
  let t = try! @msf.MsfTrack::audio(
    "mic",
    codec="opus",
    bitrate=48_000L,
    samplerate=48_000L,
    channel_config="2",
    track_ns="room/race/u1",
  )
  ignore(try! agg.upsert_publisher("u1", [t], 100L))
  let snap = @msf.encode_catalog_bytes(Independent(try! agg.snapshot(100L)))
  let hdr : @wire.SubgroupHeader = {
    has_properties: false,
    subgroup_id_mode: @wire.Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 42UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x10',
  }
  let sbuf = Buffer(capacity=256)
  @wire.encode_subgroup_header(sbuf, hdr)
  let sw = @wire.SubgroupWriter::new(hdr)
  try! sw.write_object(sbuf, 0UL, b""[:], snap[:])
  cli.on_uni_data(7UL, sbuf.to_bytes()[:], true, now_local_us=2_000L)
  assert_eq(cli.catalog_tracks().length(), 0)

  // Now deliver `SUBSCRIBE_OK` -> early Subgroup stream replays automatically!
  for a in sub_ok_actions {
    if a is @session.WriteStream(sid, b, fin) {
      cli.on_bidi_data(sid, b[:], fin)
    }
  }
  assert_eq(cli.catalog_tracks().length(), 1)
  assert_eq(cli.catalog_tracks()[0].name(), "mic")
}

///|
test "Batch 2B: LunaClient enforces §8.8 Auth Alias confirmation, emits DELETE on JWT rotate, and reclaims 65+ reset Subgroup streams" {
  let cli = @wasm_sdk.LunaClient::new(auth_jwt=b"jwt-gen-1")
  let srv = @session.MoqtSession::new(
    Server,
    transport=WebTransport,
    max_auth_token_cache_size=4096UL,
  )
  let c_setup = try! cli.start_handshake()
  let s_setup = try! srv.build_setup()
  srv.on_uni_stream_data(2UL, c_setup[:], false, _ => ())
  cli.on_uni_data(3UL, s_setup[:], false, now_local_us=1_000L)
  ignore(cli.take_actions())
  ignore(cli.take_events())

  // Fire TWO concurrent requests BEFORE receiving the first response:
  // Request 1 (sid=0) sends REGISTER(1); Request 2 (sid=4) MUST send USE_VALUE (not unconfirmed USE_ALIAS)!
  let tr1 : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"x", b"a"], },
    name: b"v1",
  }
  let tr2 : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"x", b"a"], },
    name: b"v2",
  }
  let sid1 = cli.publish_track(tr1, 1UL).unwrap()
  let sid2 = cli.subscribe_track(tr2).unwrap()
  let acts = cli.take_actions()
  // Deliver sid2 FIRST to `srv` (simulating QUIC stream reordering): MUST NOT fail with UNKNOWN_AUTH_TOKEN_ALIAS!
  for a in acts {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == sid2 {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  assert_eq(srv.state(), Established)
  for a in acts {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == sid1 {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  assert_true(srv.respond_ok(sid1))
  assert_true(srv.respond_subscribe_ok(sid2, 9UL))
  for a in srv.take_actions() {
    if a is @session.WriteStream(sid, b, fin) {
      cli.on_bidi_data(sid, b[:], fin)
    }
  }
  ignore(cli.take_events())

  // Rotate JWT -> next request MUST carry `DELETE(1)` + `REGISTER(2)` without overflowing server cache!
  cli.rotate_auth_jwt(b"jwt-gen-2")
  let tr3 : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"x", b"a"], },
    name: b"v3",
  }
  let sid3 = cli.publish_track(tr3, 2UL).unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == sid3 {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  assert_eq(srv.state(), Established)

  // Simulate 70 aborted partial Subgroup streams (> max_data_streams=64):
  // `on_stream_reset` MUST reclaim both `active_data_streams` AND `rx_partial_buffered_bytes`!
  for i = 0; i < 70; i = i + 1 {
    let usid = 11UL + i.to_uint64() * 4UL
    let hdr : @wire.SubgroupHeader = {
      has_properties: false,
      subgroup_id_mode: @wire.Zero,
      end_of_group: false,
      default_priority: false,
      first_object: true,
      track_alias: 9UL,
      group_id: (i + 1).to_uint64(),
      subgroup_id: 0UL,
      priority: b'\x80',
    }
    let partial = Buffer(capacity=64)
    @wire.encode_subgroup_header(partial, hdr)
    let sw = @wire.SubgroupWriter::new(hdr)
    // Declare 65536-byte object, feed only 16 bytes, then reset stream!
    try! sw.write_object_prefix(partial, 0UL, b""[:], 65_536)
    partial.write_bytesview(b"0123456789abcdef"[:])
    cli.on_uni_data(usid, partial.to_bytes()[:], false, now_local_us=5_000L)
    cli.on_stream_reset(usid, code=@wire.reset_delivery_timeout)
    ignore(cli.take_actions())
  }
  assert_eq(cli.active_data_streams(), 0)
  assert_eq(cli.rx_partial_buffered_bytes(), 0)
}

///|
test "Wasm SDK: unpublish_track emits PUBLISH_DONE+FIN and unsubscribe_track cancels subscription cleanly" {
  let cli = @wasm_sdk.LunaClient::new(transport=WebTransport)
  let srv = @session.MoqtSession::new(Server, transport=WebTransport)
  let cli_setup = try! cli.start_handshake()
  ignore(cli.take_actions())
  srv.on_uni_stream_data(2UL, cli_setup[:], false, _ => ())
  let srv_setup = try! srv.build_setup()
  cli.on_uni_data(3UL, srv_setup[:], false)
  ignore(cli.take_actions())
  ignore(cli.take_events())

  // Publish `screen` track and accept on server.
  let screen_tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"meet1", b"alice"], },
    name: b"screen",
  }
  let pub_sid = cli.publish_track(screen_tr, 7UL).unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == pub_sid {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  for ev in srv.take_events() {
    if ev is RequestReceived(stream_id~, ..) {
      assert_true(srv.respond_ok(stream_id))
    }
  }
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  assert_true(cli.take_events().contains(PublishAccepted(stream_id=pub_sid)))

  // Unpublish `screen` -> MUST emit `WriteStream(fin=true)` carrying `PUBLISH_DONE`!
  assert_true(cli.unpublish_track(pub_sid))
  let mut saw_pub_done_fin = false
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == pub_sid && fin {
      saw_pub_done_fin = true
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  assert_true(saw_pub_done_fin)
  let mut srv_saw_done = false
  for ev in srv.take_events() {
    if ev is StreamMessage(stream_id~, msg=@wire.ControlMsg::PublishDone(..)) &&
      stream_id == pub_sid {
      srv_saw_done = true
    }
  }
  assert_true(srv_saw_done)

  // Subscribe then unsubscribe -> MUST emit `ResetStream` on client bidi stream!
  let sub_sid = cli.subscribe_track(screen_tr).unwrap()
  ignore(cli.take_actions())
  assert_true(cli.unsubscribe_track(sub_sid))
  let mut saw_reset = false
  for a in cli.take_actions() {
    if a is ResetStream(stream_id~, ..) && stream_id == sub_sid {
      saw_reset = true
    }
  }
  assert_true(saw_reset)
}

///|
test "LunaClient reassembles catalog updates during SUBSCRIBE and ignores stale snapshots" {
  let cli = @wasm_sdk.LunaClient::new(transport=WebTransport)
  let srv = @session.MoqtSession::new(Server, transport=WebTransport)
  let cli_setup = try! cli.start_handshake()
  ignore(cli.take_actions())
  srv.on_uni_stream_data(2UL, cli_setup[:], false, _ => ())
  let srv_setup = try! srv.build_setup()
  cli.on_uni_data(3UL, srv_setup[:], false)
  ignore(cli.take_actions())
  ignore(cli.take_events())

  let cat_sid = cli.subscribe_room_catalog(b"meet1").unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == cat_sid {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  assert_true(srv.respond_subscribe_ok(cat_sid, 99UL))
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  ignore(cli.take_events())

  let mk_cat_stream = fn(
    group_id : UInt64,
    tracks : Array[@msf.MsfTrack],
  ) -> Bytes {
    let cat = try! @msf.MsfCatalog::new(
      tracks,
      generated_at_ms=group_id.reinterpret_as_int64(),
    )
    let payload = @msf.encode_catalog_bytes(Independent(cat), gzip=false)
    let hdr : @wire.SubgroupHeader = {
      has_properties: false,
      subgroup_id_mode: @wire.Zero,
      end_of_group: true,
      default_priority: false,
      first_object: true,
      track_alias: 99UL,
      group_id,
      subgroup_id: 0UL,
      priority: b'\x10',
    }
    let out = Buffer(capacity=64 + payload.length())
    @wire.encode_subgroup_header(out, hdr)
    let sw = @wire.SubgroupWriter::new(hdr)
    try! sw.write_object(out, 0UL, b""[:], payload[:])
    out.to_bytes()
  }

  let tr_vid = try! @msf.MsfTrack::video(
    "video-720p",
    codec="avc1.420028",
    bitrate=1_200_000L,
    framerate=24.0,
    track_ns="room/meet1/bob",
    width=1280L,
    height=720L,
  )
  let tr_aud = try! @msf.MsfTrack::audio(
    "audio",
    codec="opus",
    bitrate=48_000L,
    samplerate=48_000L,
    channel_config="1",
    track_ns="room/meet1/bob",
  )

  // The first snapshot starts a video SUBSCRIBE. The audio announcement
  // spans two reads while the video SUBSCRIBE_OK is still in flight.
  cli.on_uni_data(7UL, mk_cat_stream(3UL, [tr_vid])[:], true)
  assert_eq(cli.catalog_tracks().length(), 1)
  ignore(cli.take_events())
  let video : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"meet1", b"bob"], },
    name: b"video-720p",
  }
  assert_true(cli.subscribe_track(video) is Some(_))
  let snapshot = mk_cat_stream(6UL, [tr_vid, tr_aud])
  let split = snapshot.find(b"room/meet1/bob"[:]).unwrap()
  // ASCII 'roo' is also a valid subgroup header with an unrelated alias.
  assert_true(
    @wire.parse_uni_stream_header(snapshot[split:]) is Some((Subgroup(_), _)),
  )
  cli.on_uni_data(11UL, snapshot[:split], false)
  assert_true(cli.rx_partial_buffered_bytes() > 0)
  cli.on_uni_data(11UL, snapshot[split:], true)
  let evs6 = cli.take_events()
  assert_eq(evs6.length(), 1)
  guard evs6[0] is CatalogUpdated(tracks6) else {
    fail("expected CatalogUpdated")
  }
  assert_eq(tracks6.length(), 2)
  assert_eq(cli.active_data_streams(), 0)
  assert_eq(cli.rx_partial_buffered_bytes(), 0)

  // Stale out-of-order group 4 (1 track, missing audio) arrives later -> MUST be ignored!
  cli.on_uni_data(15UL, mk_cat_stream(4UL, [tr_vid])[:], true)
  assert_true(cli.take_events().is_empty())

  // Newer group 7 (empty after leave) advances normally!
  cli.on_uni_data(19UL, mk_cat_stream(7UL, [])[:], true)
  let evs7 = cli.take_events()
  assert_eq(evs7.length(), 1)
  guard evs7[0] is CatalogUpdated(tracks7) else {
    fail("expected CatalogUpdated")
  }
  assert_true(tracks7.is_empty())
}

///|
test "LunaClient handles 1-RTT unpublish before REQUEST_OK, tracks exact PUBLISH_DONE stream_count, and acks >8 REQUEST_UPDATEs" {
  let cli = @wasm_sdk.LunaClient::new(transport=WebTransport)
  let srv = @session.MoqtSession::new(Server, transport=WebTransport)
  let cli_setup = try! cli.start_handshake()
  ignore(cli.take_actions())
  srv.on_uni_stream_data(2UL, cli_setup[:], false, _ => ())
  let srv_setup = try! srv.build_setup()
  cli.on_uni_data(3UL, srv_setup[:], false)
  ignore(cli.take_actions())
  ignore(cli.take_events())

  // 1. 1-RTT unpublish BEFORE server `REQUEST_OK` arrives MUST fall back to `ResetStream`!
  let scr_tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"m1", b"alice"], },
    name: b"screen",
  }
  let early_sid = cli.publish_track(scr_tr, 10UL).unwrap()
  ignore(cli.take_actions())
  assert_true(cli.unpublish_track(early_sid))
  let mut saw_early_reset = false
  for a in cli.take_actions() {
    if a is ResetStream(stream_id~, ..) && stream_id == early_sid {
      saw_early_reset = true
    }
  }
  assert_true(saw_early_reset)

  // 2. Accepted publish track acks >8 server `REQUEST_UPDATE`s and reports exact `stream_count=3`.
  let cam_tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"m1", b"alice"], },
    name: b"video-720p",
  }
  let pub_sid = cli.publish_track(cam_tr, 11UL).unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == pub_sid {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  for ev in srv.take_events() {
    if ev is RequestReceived(stream_id~, ..) {
      assert_true(srv.respond_ok(stream_id))
    }
  }
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  ignore(cli.take_events())

  // Server sends 12 `REQUEST_UPDATE`s (> MAX_REQUEST_UPDATES = 8); client MUST ack every one!
  for step = 0; step < 12; step = step + 1 {
    let paused_byte : Byte = if step % 2 == 0 { b'\x00' } else { b'\x01' }
    let upd_rid = srv.send_request_update(pub_sid, [
      { ptype: @wire.param_paused, value: @wire.U8(paused_byte), },
    ])
    assert_true(upd_rid is Some(_))
    for a in srv.take_actions() {
      if a is WriteStream(sid, data, fin) {
        cli.on_bidi_data(sid, data[:], fin)
      }
    }
    for ca in cli.take_actions() {
      if ca is WriteStream(stream_id~, data~, fin~) {
        srv.on_bidi_stream_data(stream_id, data[:], fin)
      }
    }
    ignore(srv.take_events())
  }

  // Emit 3 media Subgroup streams on `track_alias=11`, then `unpublish_track` -> `stream_count == 3UL`!
  for g = 1UL; g <= 3UL; g = g + 1UL {
    ignore(
      try! cli.publish_loc_frame(11UL, g, 0UL, b"idr"[:], is_keyframe=true),
    )
  }
  ignore(cli.take_actions())
  assert_true(cli.unpublish_track(pub_sid))
  for ca in cli.take_actions() {
    if ca is WriteStream(stream_id~, data~, fin~) && stream_id == pub_sid {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  let mut observed_sc : UInt64? = None
  for ev in srv.take_events() {
    if ev
      is StreamMessage(
        stream_id~,
        msg=@wire.ControlMsg::PublishDone(stream_count~, ..),
      ) &&
      stream_id == pub_sid {
      observed_sc = Some(stream_count)
    }
  }
  assert_eq(observed_sc, Some(3UL))
}

///|
test "Round 2: LunaClient separates TrackEnded from RequestRejected, isolates per-publisher SlewClock, and gates post-unpublish/rejected frames" {
  let cli = @wasm_sdk.LunaClient::new(
    transport=WebTransport,
    target_buffer_ms=60L,
  )
  let srv = @session.MoqtSession::new(Server, transport=WebTransport)
  let cli_setup = try! cli.start_handshake()
  ignore(cli.take_actions())
  srv.on_uni_stream_data(2UL, cli_setup[:], false, _ => ())
  let srv_setup = try! srv.build_setup()
  cli.on_uni_data(3UL, srv_setup[:], false)
  ignore(cli.take_actions())
  ignore(cli.take_events())

  // 1. `REQUEST_ERROR(TIMEOUT = 2)` -> `RequestRejected(code=2)`, whereas `PUBLISH_DONE(TRACK_ENDED = 2)` -> `TrackEnded(status_code=2)`!
  let cat_tr : @wire.FullTrackName = {
    track_ns: { parts: [b"lunacast", b"v1", b"room", b"r2"], },
    name: b"catalog",
  }
  let timeout_sid = cli.subscribe_track(cat_tr).unwrap()
  let alice_aud_tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"r2", b"alice"], },
    name: b"audio",
  }
  let bob_vid_tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"r2", b"bob"], },
    name: b"video-720p",
  }
  let sub_alice = cli.subscribe_track(alice_aud_tr).unwrap()
  let sub_bob = cli.subscribe_track(bob_vid_tr).unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  ignore(srv.take_events())
  assert_true(
    srv.respond_error(timeout_sid, @wire.req_err_timeout, reason=b"timed out"),
  )
  assert_true(srv.respond_subscribe_ok(sub_alice, 31UL))
  assert_true(srv.respond_subscribe_ok(sub_bob, 32UL))
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  let init_evs = cli.take_events()
  assert_true(
    init_evs.contains(
      RequestRejected(
        stream_id=timeout_sid,
        code=@wire.req_err_timeout,
        reason=b"timed out",
      ),
    ),
  )

  // 2. Per-publisher `SharedSyncPlayhead` isolation:
  // Alice's audio clock is at 100s (`100_000_000us`), Bob's video clock is at 5s (`5_000_000us`).
  // Bob's delta frame MUST NOT be dropped as `DropLate` due to Alice's clock offset!
  let mk_loc_uni = fn(
    alias_id : UInt64,
    gid : UInt64,
    oid : UInt64,
    ts_us : UInt64,
    is_kf : Bool,
    is_aud : Bool,
  ) -> Bytes {
    let tmp = @wasm_sdk.LunaClient::new()
    if is_aud {
      try! tmp.publish_loc_frame(
        alias_id,
        gid,
        oid,
        b"opus"[:],
        timestamp_us=ts_us,
        is_keyframe=true,
        audio_level_dbov=b'\x20',
      )
    } else {
      try! tmp.publish_loc_frame(
        alias_id,
        gid,
        oid,
        b"h264"[:],
        timestamp_us=ts_us,
        is_keyframe=is_kf,
      )
    }
  }
  cli.on_uni_data(
    7UL,
    mk_loc_uni(31UL, 1UL, 0UL, 100_000_000UL, true, true)[:],
    true,
    now_local_us=10_000_000L,
  )
  cli.on_uni_data(
    11UL,
    mk_loc_uni(32UL, 1UL, 0UL, 5_000_000UL, true, false)[:],
    true,
    now_local_us=10_002_000L,
  )
  cli.on_uni_data(
    15UL,
    mk_loc_uni(32UL, 1UL, 1UL, 5_040_000UL, false, false)[:],
    true,
    now_local_us=10_042_000L,
  )
  let media_evs = cli.take_events()
  let mut bob_delta_rendered = false
  for ev in media_evs {
    if ev is MediaFrame(f) && f.track == bob_vid_tr && !f.is_keyframe {
      assert_true(f.schedule is RenderAt(..))
      bob_delta_rendered = true
    }
  }
  assert_true(bob_delta_rendered)

  // Server gracefully ends Alice's subscription with `PUBLISH_DONE(TRACK_ENDED = 2)` -> `TrackEnded`!
  assert_true(
    srv.send_publish_done(
      sub_alice,
      @wire.pub_done_track_ended,
      1UL,
      reason=b"ended",
    ),
  )
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  let end_evs = cli.take_events()
  assert_true(
    end_evs.contains(
      TrackEnded(
        stream_id=sub_alice,
        status_code=@wire.pub_done_track_ended,
        reason=b"ended",
      ),
    ),
  )

  // 3. Rejected `PUBLISH` (e.g., unauthorized `screen`) MUST prevent `publish_loc_frame` from emitting orphan uni streams!
  let scr_tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"r2", b"charlie"], },
    name: b"screen",
  }
  let pub_sid = cli.publish_track(scr_tr, 55UL).unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == pub_sid {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  ignore(srv.take_events())
  assert_true(
    srv.respond_error(pub_sid, @wire.req_err_unauthorized, reason=b"denied"),
  )
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  ignore(cli.take_events())
  ignore(cli.take_actions())
  ignore(
    try! cli.publish_loc_frame(
      55UL,
      1UL,
      0UL,
      b"orphan-idr"[:],
      is_keyframe=true,
    ),
  )
  assert_true(cli.take_actions().is_empty())
}

///|
test "Round 4 regression: PublisherUpdateRequested (PAUSED + NEW_GROUP_REQUEST), subscription update RequestOk guard, and UTF-8 playhead isolation" {
  let cli = @wasm_sdk.LunaClient::new()
  let srv = @session.MoqtSession::new(Server, transport=WebTransport)
  let cli_setup = try! cli.start_handshake()
  ignore(cli.take_actions())
  srv.on_uni_stream_data(2UL, cli_setup[:], false, _ => ())
  cli.on_uni_data(3UL, try! srv.build_setup()[:], false)
  ignore(srv.take_events())
  ignore(cli.take_actions())
  ignore(cli.take_events())

  // 1. Publish a video track -> initial `RequestOk` emits `PublishAccepted` once.
  let vid_tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"r4", b"alice"], },
    name: b"video-720p",
  }
  let pub_sid = cli.publish_track(vid_tr, 10UL).unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == pub_sid {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  ignore(srv.take_events())
  assert_true(srv.respond_ok(pub_sid))
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  assert_eq(cli.take_events(), [PublishAccepted(stream_id=pub_sid)])

  // 2. Server sends `REQUEST_UPDATE(PAUSED=0, NEW_GROUP_REQUEST=0)` -> `PublisherUpdateRequested`!
  assert_true(
    srv.send_request_update(pub_sid, [
      { ptype: @wire.param_paused, value: @wire.U8(b'\x00'), },
      { ptype: @wire.param_new_group_request, value: @wire.VarInt(0UL), },
    ])
    is Some(_),
  )
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  assert_eq(cli.take_events(), [
    PublisherUpdateRequested(
      stream_id=pub_sid,
      paused=Some(false),
      request_keyframe=true,
      requested_group=0UL,
    ),
  ])
  ignore(cli.take_actions())

  // 3. Subscription `update_subscription_pause` `RequestOk` MUST NOT emit a spurious `PublishAccepted`!
  let sub_tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"r4", b"bob"], },
    name: b"video-180p",
  }
  let sub_sid = cli.subscribe_track(sub_tr).unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == sub_sid {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  ignore(srv.take_events())
  assert_true(srv.respond_subscribe_ok(sub_sid, 22UL))
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  ignore(cli.take_events())
  assert_true(cli.update_subscription_pause(sub_sid, true))
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) && stream_id == sub_sid {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  ignore(srv.take_events())
  assert_true(srv.respond_ok(sub_sid))
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  assert_true(cli.take_events().is_empty())

  // 4. Non-ASCII UTF-8 participant namespaces (`"张三"` vs `"李四"`) MUST isolate `SharedSyncPlayhead`!
  let zs_aud : @wire.FullTrackName = {
    track_ns: {
      parts: [
        b"room", b"\xe4\xbc\x9a\xe8\xae\xae1", b"\xe5\xbc\xa0\xe4\xb8\x89",
      ],
    },
    name: b"audio",
  }
  let ls_vid : @wire.FullTrackName = {
    track_ns: {
      parts: [
        b"room", b"\xe4\xbc\x9a\xe8\xae\xae1", b"\xe6\x9d\x8e\xe5\x9b\x9b",
      ],
    },
    name: b"video-720p",
  }
  let s_zs = cli.subscribe_track(zs_aud).unwrap()
  let s_ls = cli.subscribe_track(ls_vid).unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  ignore(srv.take_events())
  assert_true(srv.respond_subscribe_ok(s_zs, 41UL))
  assert_true(srv.respond_subscribe_ok(s_ls, 42UL))
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  ignore(cli.take_events())

  let tmp_pub = @wasm_sdk.LunaClient::new()
  let zs_pkt = try! tmp_pub.publish_loc_frame(
    41UL,
    1UL,
    0UL,
    b"opus"[:],
    timestamp_us=120_000_000UL,
    is_keyframe=true,
    audio_level_dbov=b'\x25',
  )
  let ls_kf = try! tmp_pub.publish_loc_frame(
    42UL,
    1UL,
    0UL,
    b"h264"[:],
    timestamp_us=3_000_000UL,
    is_keyframe=true,
  )
  let ls_delta = try! tmp_pub.publish_loc_frame(
    42UL,
    1UL,
    1UL,
    b"h264"[:],
    timestamp_us=3_040_000UL,
    is_keyframe=false,
  )
  cli.on_uni_data(7UL, zs_pkt[:], true, now_local_us=20_000_000L)
  cli.on_uni_data(11UL, ls_kf[:], true, now_local_us=20_002_000L)
  cli.on_uni_data(15UL, ls_delta[:], true, now_local_us=20_042_000L)
  let mut saw_ls_delta_render = false
  for ev in cli.take_events() {
    if ev is MediaFrame(f) && f.track == ls_vid && !f.is_keyframe {
      assert_true(f.schedule is RenderAt(..))
      saw_ls_delta_render = true
    }
  }
  assert_true(saw_ls_delta_render)

  // Plan A `schedule_loc_meta` MUST report `is_keyframe == true` for Opus audio objects
  // (`group_id > 0 && object_id == 0`), matching `handle_complete_object` and SFrame AAD!
  let aud_pbuf = Buffer(capacity=24)
  let aud_meta = @loc.LocFastMeta::build(
    timescale=1_000_000UL,
    timestamp=120_020_000UL,
    audio_level=b'\x25',
  )
  @loc.encode_loc_properties(aud_pbuf, aud_meta)
  let aud_sched = cli
    .schedule_loc_meta(41UL, 2UL, 0UL, 0UL, aud_pbuf.to_bytes()[:], 20_020_000L)
    .unwrap()
  assert_true(aud_sched.is_keyframe)
  assert_eq(aud_sched.audio_level_dbov, Some(b'\x25'))

  // RFC 6464 bit 7 (voice activity flag, 0x80) MUST be preserved end-to-end across both
  // `on_uni_data` and Plan A `schedule_loc_meta` so browser speaking indicators work.
  let vad_pkt = try! tmp_pub.publish_loc_frame(
    41UL,
    3UL,
    0UL,
    b"opus-vad"[:],
    timestamp_us=120_040_000UL,
    is_keyframe=true,
    audio_level_dbov=b'\x9E',
  )
  cli.on_uni_data(19UL, vad_pkt[:], true, now_local_us=20_040_000L)
  let mut saw_vad_uni = false
  for ev in cli.take_events() {
    if ev is MediaFrame(f) && f.track == zs_aud && f.group_id == 3UL {
      assert_eq(f.audio_level_dbov, Some(b'\x9E'))
      saw_vad_uni = true
    }
  }
  assert_true(saw_vad_uni)
  let vad_pbuf = Buffer(capacity=24)
  let vad_meta = @loc.LocFastMeta::build(
    timescale=1_000_000UL,
    timestamp=120_060_000UL,
    audio_level=b'\x9E',
  )
  @loc.encode_loc_properties(vad_pbuf, vad_meta)
  let vad_sched = cli
    .schedule_loc_meta(41UL, 4UL, 0UL, 0UL, vad_pbuf.to_bytes()[:], 20_060_000L)
    .unwrap()
  assert_eq(vad_sched.audio_level_dbov, Some(b'\x9E'))
}

///|
test "e2ee_hidden_audio_level_omits_0x0C_and_0x09_and_classifies_audio_via_catalog" {
  let cli = @wasm_sdk.LunaClient::new()
  let srv = @session.MoqtSession::new(Server, transport=WebTransport)
  let c_setup = try! cli.start_handshake()
  let s_setup = try! srv.build_setup()
  srv.on_uni_stream_data(2UL, c_setup[:], false, _ => ())
  cli.on_uni_data(3UL, s_setup[:], false, now_local_us=1_000_000L)
  ignore(cli.take_actions())
  ignore(cli.take_events())
  ignore(srv.take_events())

  // Subscribe to room catalog + Alice's SFrame audio track.
  let cat_sid = cli.subscribe_room_catalog(b"priv").unwrap()
  let aud_track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"priv", b"alice"], },
    name: b"audio-sframe",
  }
  let aud_sid = cli.subscribe_track(aud_track).unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  ignore(srv.take_events())
  assert_true(srv.respond_subscribe_ok(cat_sid, 1UL))
  assert_true(srv.respond_subscribe_ok(aud_sid, 2UL))
  for a in srv.take_actions() {
    if a is WriteStream(sid, data, fin) {
      cli.on_bidi_data(sid, data[:], fin)
    }
  }
  ignore(cli.take_events())

  // Feed an MSF catalog declaring `room/priv/alice/audio-sframe` as Opus SFrame audio.
  let cat = try! @msf.MsfCatalog::new([
    @msf.MsfTrack::audio(
      "audio-sframe",
      track_ns="room/priv/alice",
      codec="opus",
      bitrate=48_000L,
      samplerate=48_000L,
      channel_config="1",
      encryption_scheme="sframe",
      cipher_suite="AES_128_GCM_SHA256_128",
    ),
  ])
  let cat_json = @msf.encode_catalog(cat)
  let cat_buf = Buffer(capacity=cat_json.length() + 32)
  let cat_hdr : @wire.SubgroupHeader = {
    has_properties: false,
    subgroup_id_mode: @wire.Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 1UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x10',
  }
  @wire.encode_subgroup_header(cat_buf, cat_hdr)
  let csw = @wire.SubgroupWriter::new(cat_hdr)
  let cat_bytes = Bytes::from_iter(
    cat_json.iter().map(fn(ch) { ch.to_int().to_byte() }),
  )
  try! csw.write_object(cat_buf, 0UL, b""[:], cat_bytes[:])
  cli.on_uni_data(11UL, cat_buf.to_bytes()[:], true, now_local_us=1_000_000L)
  let cat_evs = cli.take_events()
  assert_true(cat_evs.any(fn(e) { e is CatalogUpdated(_) }))

  // Publish an E2EE privacy-mode audio frame: NO audio_level_dbov, omit_video_marking=true!
  let pub_cli = @wasm_sdk.LunaClient::new()
  let priv_pkt = try! pub_cli.publish_loc_frame(
    2UL,
    5UL,
    0UL,
    b"encrypted-opus"[:],
    timestamp_us=2_000_000UL,
    is_keyframe=true,
    omit_video_marking=true,
    end_of_group=true,
  )
  // Verify wire LOC properties carry ONLY TIMESCALE (0x08) and TIMESTAMP (0x10) — no 0x0C, no 0x09!
  let (uhdr, ulen) = (try! @wire.parse_uni_stream_header(priv_pkt[:])).unwrap()
  guard uhdr is @wire.UniStreamHeader::Subgroup(sh) else {
    fail("expected subgroup header")
  }
  let sgr = @wire.SubgroupReader::new(sh)
  let mut got_props : Bytes = b""
  try! sgr.feed(priv_pkt[ulen:], true, ch => {
    got_props = ch.properties.to_owned()
  })
  let parsed_meta = try! @loc.parse_loc_properties(got_props[:])
  assert_false(parsed_meta.has_audio_level())
  assert_false(parsed_meta.has_video_marking())
  assert_eq(parsed_meta.timestamp_us(), Some(2_000_000UL))

  // Plan A `schedule_loc_meta` MUST return `audio_level_dbov = None` and `is_keyframe = true`
  // while still scheduling on the audio playhead (never dropped as late video!).
  let sched = cli
    .schedule_loc_meta(2UL, 5UL, 0UL, 0UL, got_props[:], 5_000_000L)
    .unwrap()
  assert_eq(sched.audio_level_dbov, None)
  assert_true(sched.is_keyframe)
  assert_true(sched.schedule is RenderAt(..))

  // Full `on_uni_data` path MUST also yield `audio_level_dbov = None` & `is_keyframe = true`.
  cli.on_uni_data(15UL, priv_pkt[:], true, now_local_us=5_020_000L)
  let mut saw_priv = false
  for ev in cli.take_events() {
    if ev is MediaFrame(f) && f.track == aud_track && f.group_id == 5UL {
      assert_eq(f.audio_level_dbov, None)
      assert_true(f.is_keyframe)
      assert_true(f.schedule is RenderAt(..))
      saw_priv = true
    }
  }
  assert_true(saw_priv)
}

///|
test "LunaClient publishes and auto-decodes MSF eventtimeline tracks with 0x7B header and GZIP" {
  let pub_cli = @wasm_sdk.LunaClient::new()
  let sub_cli = @wasm_sdk.LunaClient::new()
  let srv_pub = @session.MoqtSession::new(Server, transport=WebTransport)
  let srv_sub = @session.MoqtSession::new(Server, transport=WebTransport)

  // Complete handshakes for both publisher and subscriber clients.
  srv_pub.on_uni_stream_data(2UL, (try! pub_cli.start_handshake())[:], false, _ => {
    ()
  })
  pub_cli.on_uni_data(3UL, (try! srv_pub.build_setup())[:], false)
  ignore(pub_cli.take_actions())
  ignore(pub_cli.take_events())
  ignore(srv_pub.take_events())

  srv_sub.on_uni_stream_data(2UL, (try! sub_cli.start_handshake())[:], false, _ => {
    ()
  })
  sub_cli.on_uni_data(3UL, (try! srv_sub.build_setup())[:], false)
  ignore(sub_cli.take_actions())
  ignore(sub_cli.take_events())
  ignore(srv_sub.take_events())

  let ev_track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"ai1", b"agent"], },
    name: b"events",
  }
  let hdr_json = b"{\"schema\":\"com.lunacast.agent.v1\"}"
  let pub_sid = pub_cli
    .publish_event_timeline_track(ev_track, 9UL, header_bytes=hdr_json)
    .unwrap()
  for a in pub_cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) {
      srv_pub.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  let mut got_hdr : Bytes? = None
  for ev in srv_pub.take_events() {
    if ev
      is @session.RequestReceived(
        msg=@wire.ControlMsg::Publish(track_properties~, ..),
        ..
      ) {
      got_hdr = @msf.extract_event_timeline_header(track_properties)
    }
  }
  assert_eq(got_hdr, Some(hdr_json))
  assert_true(srv_pub.respond_ok(pub_sid))
  for a in srv_pub.take_actions() {
    if a is WriteStream(sid, data, fin) {
      pub_cli.on_bidi_data(sid, data[:], fin)
    }
  }
  ignore(pub_cli.take_events())

  // Subscriber subscribes to eventtimeline track.
  let sub_sid = sub_cli.subscribe_event_timeline_track(ev_track).unwrap()
  for a in sub_cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) {
      srv_sub.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  assert_true(srv_sub.respond_subscribe_ok(sub_sid, 9UL))
  for a in srv_sub.take_actions() {
    if a is WriteStream(sid, data, fin) {
      sub_cli.on_bidi_data(sid, data[:], fin)
    }
  }
  ignore(sub_cli.take_events())

  // Publisher sends GZIP-compressed eventtimeline object -> subscriber auto-emits EventTimelineUpdated!
  let recs : Array[@msf.EventRecord] = [
    {
      index: Wallclock(1750000000123L),
      data: Json::object(Map([("transcript", Json::string("hello agent"))])),
    },
  ]
  let wire_obj = try! pub_cli.publish_event_timeline(
    9UL,
    1UL,
    0UL,
    recs,
    gzip=true,
  )
  sub_cli.on_uni_data(11UL, wire_obj[:], true)
  let evs = sub_cli.take_events()
  assert_eq(evs.length(), 1)
  assert_eq(
    evs[0],
    EventTimelineUpdated(
      track=ev_track,
      group_id=1UL,
      object_id=0UL,
      records=recs,
    ),
  )
}
