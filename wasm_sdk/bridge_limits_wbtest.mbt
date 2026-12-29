///|
test "shared track aliases charge fresh LOC and event streams only to the newest publication" {
  let c = connected_sdk()
  assert_eq(c.publish_event_timeline_track(abi_track, 7UL), Some(0UL))
  assert_eq(c.publish_track(abi_track, 7UL), Some(4UL))
  ignore(c.take_actions())
  ignore(c.publish_loc_frame(7UL, 1UL, 0UL, b"media"[:]))
  ignore(c.publish_event_timeline(7UL, 2UL, 0UL, [], gzip=false))
  let header = c.encode_loc_frame_header(
    7UL,
    3UL,
    1UL,
    None,
    12,
    timestamp_us=30UL,
    omit_video_marking=true,
  )
  assert_true(
    @wire.parse_uni_stream_header(header[:])
    is Some((Subgroup({ track_alias: 7UL, .. }), _)),
  )
  let cont = c.encode_loc_frame_header(
    7UL,
    3UL,
    1UL,
    Some(1UL),
    12,
    timestamp_us=40UL,
    include_subgroup_header=false,
  )
  assert_eq(cont[0], b'\x00')
  assert_eq(c.pub_lanes[0UL], (7UL, 0UL))
  assert_eq(c.pub_lanes[4UL], (7UL, 3UL))
  assert_eq(c.take_actions().length(), 2)
  ignore(c.publish_event_timeline(9UL, 3UL, 0UL, [], gzip=false))
  assert_eq(c.take_actions(), [])
}

///|
test "browser metadata and event encodings agree on late media and audio configuration" {
  lunacast_in_reset()
  let handle = lunacast_client_new(0, 60)
  defer ignore(lunacast_client_free(handle))
  let c = setup_abi_client(handle, false)
  let b = Buffer()
  let config = b"\x11\x90"
  @loc.encode_loc_properties(
    b,
    @loc.LocFastMeta::build(
      timescale=1000000UL,
      timestamp=1000UL,
      audio_level=18,
    ),
    configs={
      audio_config: config[:],
      video_config: b""[:],
      codec_string: b""[:],
    },
  )
  let props = b.to_bytes()
  stage_host_input(props)
  assert_eq(lunacast_client_schedule_loc_meta(handle, 0L, 1L, 0L, 0L, 1000L), 1)
  assert_eq(lunacast_out_read_byte(0) & 8, 8)
  let meta = read_host_output()
  assert_eq(meta[meta.length() - 2:].to_owned(), config)
  let video = Buffer()
  @loc.encode_loc_properties(
    video,
    @loc.LocFastMeta::build(
      timescale=1000000UL,
      timestamp=2000UL,
      marking=b"\x80"[:],
    ),
  )
  stage_host_input(video.to_bytes())
  assert_eq(
    lunacast_client_schedule_loc_meta(handle, 0L, 2L, 0L, 1L, 500000L),
    1,
  )
  assert_eq(lunacast_out_read_byte(10), 2)
  assert_eq(lunacast_out_read_u32(11), 438000U)
  c.handle_complete_object(
    abi_track,
    2UL,
    0UL,
    1UL,
    video.to_bytes()[:],
    b"v",
    500000L,
  )
  c.handle_complete_object(abi_track, 3UL, 0UL, 1UL, props[:], b"a", 500000L)
  assert_eq(lunacast_client_poll_events(handle), 2)
  let out = read_host_output()
  assert_eq(out[4], b'\x06')
  let track_buf = Buffer()
  encode_track_name_le(track_buf, abi_track)
  let flags = 5 + track_buf.length() + 24
  assert_eq(out[flags].to_int() & 4, 4)
  assert_eq(out[out.length() - 6:].to_owned(), b"\x02\x00\x00\x00\x11\x90")
}

///|
test "ABI refuses new streams after GOAWAY, clears input, and recovers a freed handle" {
  lunacast_in_reset()
  lunacast_in_push_u32(0x12345678U, -1)
  lunacast_in_push_u32(0x12345678U, 5)
  assert_eq(take_in_bytes(), b"\x78\x56\x34\x12")
  let h = lunacast_client_new(0, 60)
  defer ignore(lunacast_client_free(h))
  begin_host_session(h)
  let c = get_client(h).unwrap()
  c.on_uni_data(
    3UL,
    @wire.encode_control_msg(Goaway(new_session_uri=b"", timeout_ms=0UL))[:],
    false,
  )
  stage_abi_track()
  assert_eq(lunacast_client_publish_track(h, 7L), -1L)
  stage_abi_track()
  assert_eq(lunacast_client_subscribe_live(h, 1, 100, 500), -1L)
  stage_host_input(b"room")
  assert_eq(lunacast_client_subscribe_room_catalog(h), -1L)
  stage_abi_track()
  assert_eq(lunacast_client_subscribe_event_timeline(h, 0, 0), -1L)
  assert_eq(take_in_bytes(), b"")
  let handles : Array[Int32] = []
  defer (for other in handles {
    ignore(lunacast_client_free(other))
  })
  for _ in 1..<max_wasm_clients {
    let other = lunacast_client_new(0, 60)
    assert_true(other >= 0)
    handles.push(other)
  }
  assert_eq(lunacast_client_new(0, 60), -1)
  let last = handles.pop().unwrap()
  ignore(lunacast_client_free(last))
  let again = lunacast_client_new(0, 60)
  handles.push(again)
  assert_eq(again, last)
}

///|
test "oversized setup input does not leave a partial handshake action" {
  stage_host_input(Bytes::make(65536, 1))
  let h = lunacast_client_new(0, 60)
  defer ignore(lunacast_client_free(h))
  assert_eq(lunacast_client_start_handshake(h), -1)
  assert_eq(lunacast_client_poll_actions(h), 0)
}
