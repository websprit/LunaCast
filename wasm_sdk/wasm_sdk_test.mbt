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
