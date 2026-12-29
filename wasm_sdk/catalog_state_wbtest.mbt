///|
test "a contiguous catalog delta retires event classification before a track name is reused" {
  lunacast_in_reset()
  let h = lunacast_client_new(0, 60)
  defer ignore(lunacast_client_free(h))
  let c = get_client(h).unwrap()
  begin_host_session(h)
  let catalog = @msf.room_catalog_track(b"r")
  assert_eq(c.subscribe_room_catalog(b"r"), Some(0UL))
  c.on_bidi_data(
    0UL,
    @wire.encode_control_msg(
      SubscribeOk(track_alias=9UL, params=[], track_properties=[]),
    )[:],
    false,
  )
  ignore(c.take_events())
  assert_true(c.schedule_loc_meta(9UL, 1UL, 0UL, 1UL, b""[:], 100L) is None)
  let raw =
    #|{"version":"draft-02","tracks":[{"name":"topic","isLive":true,"packaging":"eventtimeline","eventType":"chat"}]}
  let snapshot = @msf.encode_catalog_bytes(@msf.decode_catalog(raw))
  c.handle_complete_object(catalog, 2UL, 0UL, 0UL, b""[:], snapshot, 0L)
  assert_eq(lunacast_client_poll_events(h), 1)
  assert_eq(lunacast_out_read_byte(4), 5)
  let body = read_host_output()
  assert_eq(lunacast_out_read_u32(5).reinterpret_as_int(), body.length() - 9)
  assert_eq(body[9], b'[')
  let event = { ..catalog, name: b"topic", }
  assert_true(c.is_known_event_timeline_track(event))
  assert_true(
    c.try_deliver_event_timeline_object(event, 1UL, 0UL, b"\xff"[:], b"[]"),
  )
  assert_true(c.take_events() is [EventTimelineUpdated(records=[], ..)])
  ignore(c.try_deliver_event_timeline_object(event, 1UL, 1UL, b""[:], b"{"))
  assert_eq(c.take_events(), [])
  let remove = @msf.encode_catalog_bytes(
    Delta({
      generated_at_ms: 1L,
      ops: [Remove([{ name: "topic", track_ns: None, }])],
    }),
  )
  c.handle_complete_object(catalog, 2UL, 0UL, 2UL, b""[:], remove, 0L)
  c.handle_complete_object(catalog, 2UL, 0UL, 1UL, b"\xff"[:], b"!", 0L)
  assert_eq(c.take_events(), [])
  assert_true(c.is_known_event_timeline_track(event))
  c.handle_complete_object(catalog, 2UL, 0UL, 1UL, b""[:], remove, 0L)
  assert_eq(c.take_events(), [CatalogUpdated([])])
  assert_false(c.is_known_event_timeline_track(event))
  assert_false(
    c.try_deliver_event_timeline_object(event, 2UL, 0UL, b""[:], b"[]"),
  )
  c.handle_complete_object(catalog, 2UL, 0UL, 2UL, b""[:], remove, 0L)
  assert_eq(c.take_events(), [])
  assert_eq(c.last_catalog_loc, Some((2UL, 1UL)))
}

///|
test "media clock clamps extreme deltas and slews backward without reacting to negative elapsed time" {
  assert_eq(sat_add_i64(i64_max, 1L), i64_max)
  assert_eq(sat_add_i64(i64_min, -1L), i64_min)
  assert_eq(sat_sub_i64(i64_min, 1L), i64_min)
  assert_eq(sat_sub_i64(i64_max, -1L), i64_max)
  assert_eq(sat_abs_i64(i64_min), i64_max)
  let clock = SlewClock::new()
  assert_eq(clock.observe(0L, 10000L), 0L)
  assert_eq(clock.observe(1010000L, 1010000L), -9500L)
  assert_eq(clock.offset_us(), 9500L)
  assert_eq(clock.observe(1000000L, 1000000L), -9500L)
  assert_eq(clock.observe(20000000000000L, 20000000000000L), 0L)
  let p = SharedSyncPlayhead::new()
  p.set_target_buffer_ms(-1L)
  assert_eq(p.schedule_frame(0L, 0L), RenderAt(present_at_us=0L, delay_us=0L))
  p.set_target_buffer_ms(3L)
  assert_eq(
    p.schedule_frame(1L, 1L),
    RenderAt(present_at_us=3001L, delay_us=3000L),
  )
}

///|
test "playhead budgets evict the oldest publisher and metadata falls back on malformed properties" {
  let c = LunaClient::new()
  let empty : @wire.FullTrackName = { track_ns: { parts: [], }, name: b"a", }
  let frame = c.schedule_media(empty, 1UL, 0UL, 1UL, b"\xff"[:], b"m", 7000L)
  assert_eq(frame.timestamp_us, 7000L)
  assert_eq(frame.audio_config, b"")
  assert_eq(c.playheads.length(), 0)
  let p = Buffer()
  @loc.encode_loc_properties(
    p,
    @loc.LocFastMeta::build(timescale=1000000UL, timestamp=0xffffffffffffffffUL),
  )
  assert_eq(
    c.schedule_media(empty, 1UL, 0UL, 2UL, p.to_bytes()[:], b"m", 7001L).timestamp_us,
    i64_max,
  )
  for i in 0..<=128 {
    let tr : @wire.FullTrackName = {
      ..abi_track,
      track_ns: { parts: [@msf.name_bytes(i.to_string()[:])], },
    }
    ignore(c.schedule_media(tr, 1UL, 0UL, 0UL, b""[:], b"v", 1L))
  }
  assert_eq(c.playheads.length(), 128)
  assert_false(c.playheads.contains("0"))
  assert_true(c.playheads.contains("128"))
}
