///|
test "a live catalog subscription delivers catalog metadata to watch" {
  let cli = @wasm_sdk.LunaClient::new()
  let srv = @session.MoqtSession::new(Server, transport=WebTransport)
  let setup = cli.start_handshake()
  let reply = srv.build_setup()
  srv.on_uni_stream_data(2UL, setup[:], false, _ => ())
  cli.on_uni_data(3UL, reply[:], false, now_local_us=1_000_000L)
  assert_true(cli.take_events().contains(Connected))
  ignore(cli.take_actions())
  ignore(srv.take_events())
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"live", b"obs"], },
    name: b"catalog",
  }
  let sid = cli.subscribe_track(tr).unwrap()
  for a in cli.take_actions() {
    if a is WriteStream(stream_id~, data~, fin~) {
      srv.on_bidi_stream_data(stream_id, data[:], fin)
    }
  }
  assert_true(srv.respond_subscribe_ok(sid, 10UL))
  for a in srv.take_actions() {
    if a is @session.WriteStream(stream_id, b, fin) {
      cli.on_bidi_data(stream_id, b[:], fin)
    }
  }
  assert_true(
    cli
    .take_events()
    .contains(SubscribeAccepted(stream_id=sid, track_alias=10UL)),
  )
  let audio = @msf.MsfTrack::audio(
    "audio",
    codec="opus",
    bitrate=48000L,
    samplerate=48000L,
    channel_config="2",
    track_ns="live/obs",
  )
  let snapshot = @msf.encode_catalog_bytes(
    Independent(@msf.MsfCatalog::new([audio])),
  )
  let hdr : @wire.SubgroupHeader = {
    has_properties: false,
    subgroup_id_mode: Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 10UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: b'\x10',
  }
  let b = Buffer()
  @wire.encode_subgroup_header(b, hdr)
  @wire.SubgroupWriter::new(hdr).write_object(b, 0UL, b""[:], snapshot[:])
  cli.on_uni_data(7UL, b.to_bytes()[:], true, now_local_us=1_010_000L)
  let mut updated = false
  for ev in cli.take_events() {
    if ev is CatalogUpdated(tracks) && tracks.length() == 1 {
      updated = true
    }
  }
  assert_true(updated)
}

///|
/// The browser computes lateness from present_at_us again after reordering.
test "arrival lateness and reorder time share one display budget" {
  let ph = @wasm_sdk.SharedSyncPlayhead::new(
    target_buffer_ms=60L,
    max_late_ms=120L,
  )
  ignore(ph.schedule_frame(1_000_000L, 1_000_000L, is_audio=true))
  let schedule = ph.schedule_frame(1_040_000L, 1_200_000L)
  guard schedule is RenderAt(present_at_us~, delay_us~) else {
    fail("the frame is only 100 ms late at arrival")
  }
  assert_eq(delay_us, 0L)
  let submit_time_us = 1_280_000L
  assert_eq(submit_time_us - present_at_us, 180_000L)
}
