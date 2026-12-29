///|
/// Read and write exactly as a scalar WASM host would, including a final
/// partial little-endian word. No reference to the private output buffer.
fn stage_host_input(data : Bytes) -> Unit {
  lunacast_in_reset()
  for off = 0; off < data.length(); off = off + 4 {
    let mut word = 0U
    let n = if data.length() - off > 4 { 4 } else { data.length() - off }
    for i in 0..<n {
      word = word | (data[off + i].to_uint() << (i * 8))
    }
    lunacast_in_push_u32(word, n)
  }
}

///|
fn read_host_output() -> Bytes {
  Bytes::makei(lunacast_out_len(), i => lunacast_out_read_byte(i).to_byte())
}

///|
fn begin_host_session(handle : Int32) -> Unit raise {
  let size = lunacast_client_start_handshake(handle)
  assert_true(size > 0)
  let setup = read_host_output()
  assert_eq(setup.length(), size)
  assert_eq(lunacast_out_read_byte(-1), -1)
  assert_eq(lunacast_out_read_byte(size), -1)
  assert_eq(lunacast_out_read_u32(size), 0U)
  assert_eq(lunacast_out_read_u32(-1), 0U)
  assert_eq(lunacast_out_read_u32(size - 1), setup[size - 1].to_uint())
  assert_eq(lunacast_client_poll_actions(handle), 1)
  assert_eq(lunacast_out_read_u32(0), 1U)
  assert_eq(lunacast_out_read_byte(4), 1)
  assert_eq(lunacast_out_read_u32(5), size.reinterpret_as_uint())
  assert_eq(read_host_output()[9:].to_owned(), setup)
  assert_eq(lunacast_client_poll_actions(handle), 0)
  assert_eq(lunacast_out_len(), 0)
  stage_host_input(@wire.encode_control_msg(Setup([])))
  assert_eq(lunacast_client_on_uni_data(handle, 3L, 0, 1000L), 1)
  assert_eq(lunacast_client_poll_events(handle), 1)
  assert_eq(read_host_output(), b"\x01\x00\x00\x00\x01")
  assert_eq(lunacast_client_poll_events(handle), 0)
  assert_eq(lunacast_out_len(), 0)
}

///|
fn accept_host_track(handle : Int32, publisher : Bool) -> Unit raise {
  stage_abi_track()
  if publisher {
    assert_eq(lunacast_client_publish_track(handle, 7L), 0L)
  } else {
    assert_eq(lunacast_client_subscribe_live(handle, 0, 1000, 500), 0L)
  }
  assert_eq(lunacast_client_poll_actions(handle), 1)
  assert_eq(lunacast_out_read_byte(4), 2)
  assert_eq(lunacast_out_read_u32(5), 0U)
  assert_eq(
    lunacast_out_read_u32(14).reinterpret_as_int() + 18,
    lunacast_out_len(),
  )
  let reply : @wire.ControlMsg = if publisher {
    RequestOk(params=[], track_properties=[])
  } else {
    SubscribeOk(track_alias=7UL, params=[], track_properties=[])
  }
  stage_host_input(@wire.encode_control_msg(reply))
  assert_eq(lunacast_client_on_bidi_data(handle, 0L, 0), 1)
  assert_eq(lunacast_client_poll_events(handle), 1)
  assert_eq(lunacast_out_read_byte(4), if publisher { 2 } else { 3 })
  if !publisher {
    assert_eq(lunacast_out_read_u32(13), 7U)
  }
}

///|
test "browser ABI negotiates two clients, transports LOC media and retires both tracks" {
  lunacast_out_clear()
  let sender = lunacast_client_new(0, -1)
  let viewer = lunacast_client_new(0, 60)
  defer ignore(lunacast_client_free(sender))
  defer ignore(lunacast_client_free(viewer))
  assert_true(sender != viewer)
  begin_host_session(sender)
  begin_host_session(viewer)
  accept_host_track(sender, true)
  accept_host_track(viewer, false)
  for (index, flags, payload) in [(0, 3, b"keyframe"), (1, 39, b"audio")] {
    let g = index.to_int64() + 1L
    stage_host_input(payload)
    let len = lunacast_client_publish_loc_frame(
      sender,
      7L,
      g,
      0L,
      1000L * g,
      flags,
      64,
      27,
    )
    let frame = read_host_output()
    assert_true(len > payload.length())
    assert_eq(frame.length(), len)
    assert_eq(lunacast_client_poll_actions(sender), 1)
    assert_eq(lunacast_out_read_byte(4), 3)
    assert_eq(lunacast_out_read_byte(5), 1)
    assert_eq(lunacast_out_read_u32(6).reinterpret_as_int(), len)
    assert_eq(read_host_output()[10:].to_owned(), frame)
    let sid = 7L + 4L * index.to_int64()
    stage_host_input(frame[:2].to_owned())
    assert_eq(
      lunacast_client_on_uni_data(viewer, sid, 0, 20000L + g * 1000L),
      1,
    )
    assert_eq(lunacast_client_poll_events(viewer), 0)
    stage_host_input(frame[2:].to_owned())
    assert_eq(
      lunacast_client_on_uni_data(viewer, sid, 1, 20000L + g * 1000L),
      1,
    )
    assert_eq(lunacast_client_poll_events(viewer), 1)
    assert_eq(lunacast_out_read_byte(4), 6)
    let event = read_host_output()
    assert_eq(event[event.length() - payload.length():].to_owned(), payload)
  }
  stage_host_input(b"rotated")
  assert_eq(lunacast_client_rotate_jwt(viewer), 1)
  assert_eq(lunacast_client_update_pause(viewer, 0L, 1, 0), 1)
  assert_eq(lunacast_client_update_pause(viewer, 80L, 0, 1), 0)
  assert_eq(lunacast_client_unsubscribe_track(viewer, 0L), 1)
  assert_eq(lunacast_client_unpublish_track(sender, 0L), 1)
  assert_true(lunacast_client_poll_actions(sender) > 0)
  assert_true(lunacast_client_poll_actions(viewer) > 0)
  assert_eq(lunacast_client_unpublish_track(sender, 4L), 0)
  assert_eq(lunacast_client_unsubscribe_track(viewer, 4L), 0)
}

///|
test "browser ABI header-only LOC path and schedule metadata match staged bytes" {
  lunacast_out_clear()
  let handle = lunacast_client_new(0, 60)
  defer ignore(lunacast_client_free(handle))
  ignore(setup_abi_client(handle, false))
  let audio = b"opus"
  let n = lunacast_client_encode_loc_header(
    handle,
    0L,
    10L,
    0L,
    0L,
    audio.length(),
    123456L,
    44,
    32,
    21,
  )
  let encoded = read_host_output()
  assert_eq(n, encoded.length())
  guard @wire.parse_uni_stream_header(encoded[:]) is Some((Subgroup(h), offset)) else {
    fail("missing subgroup header")
  }
  assert_eq(h.group_id, 10UL)
  assert_eq(h.track_alias, 0UL)
  let mut properties = b""
  let reader = @wire.SubgroupReader::new(h)
  let data = encoded[offset:].to_owned() + audio
  reader.feed(data[:], false, c => properties = c.properties.to_owned())
  let parsed = @loc.parse_loc_properties(properties[:])
  assert_eq(parsed.timestamp, 123456UL)
  assert_eq(parsed.audio_level_dbov(), b'\x15')
  stage_host_input(properties)
  assert_eq(
    lunacast_client_schedule_loc_meta(handle, 0L, 10L, 0L, 0L, 500000L),
    1,
  )
  assert_eq(lunacast_out_read_byte(0) & 2, 2)
  assert_eq(lunacast_out_read_byte(1), 21)
  assert_eq(lunacast_out_read_u32(2), 123456U)
  assert_eq(lunacast_out_read_byte(10), 1)
  assert_eq(
    lunacast_client_schedule_loc_meta(handle, 99L, 10L, 0L, 0L, 500000L),
    0,
  )
  assert_true(
    lunacast_client_encode_loc_header(
      handle, 0L, 10L, 1L, 0L, 1, 124456L, 16, 64, 0,
    ) >
    0,
  )
  let next = read_host_output() + b"v"
  let ids = []
  reader.feed(next[:], true, c => ids.push(c.object_id))
  assert_eq(ids, [1UL])
  let msg = Buffer()
  @wire.encode_datagram_raw(
    msg,
    0UL,
    11UL,
    0UL,
    false,
    b'\x40',
    true,
    false,
    0UL,
    properties[:],
    audio[:],
  )
  stage_host_input(msg.to_bytes())
  assert_eq(lunacast_client_on_datagram(handle, 501000L), 1)
  assert_eq(lunacast_client_poll_events(handle), 1)
  assert_eq(lunacast_out_read_byte(4), 6)
  assert_true(lunacast_client_clock_offset_us(handle) != 0L)
}

///|
test "browser ABI round-trips a compressed event timeline and subscribes to a room catalog" {
  lunacast_out_clear()
  let sender = lunacast_client_new(0, 60)
  let viewer = lunacast_client_new(0, 60)
  defer ignore(lunacast_client_free(sender))
  defer ignore(lunacast_client_free(viewer))
  begin_host_session(sender)
  begin_host_session(viewer)
  accept_host_track(sender, true)
  stage_abi_track()
  assert_eq(lunacast_client_subscribe_event_timeline(viewer, 0, 1000), 0L)
  stage_host_input(
    @wire.encode_control_msg(
      SubscribeOk(track_alias=7UL, params=[], track_properties=[]),
    ),
  )
  assert_eq(lunacast_client_on_bidi_data(viewer, 0L, 0), 1)
  assert_eq(lunacast_client_poll_events(viewer), 1)
  let records : Array[@msf.EventRecord] = [
    {
      index: Wallclock(1750000000123L),
      data: Json::object(Map([("text", Json::string("Café 会 🎬"))])),
    },
  ]
  let raw = @msf.encode_event_timeline_bytes(records)
  stage_host_input(raw)
  assert_eq(lunacast_client_publish_event_timeline(sender, 7L, 1L, 0L, 1), 1)
  assert_eq(lunacast_client_poll_actions(sender), 1)
  assert_eq(lunacast_out_read_byte(4), 3)
  stage_host_input(read_host_output()[10:].to_owned())
  assert_eq(lunacast_client_on_uni_data(viewer, 7L, 1, 8000L), 1)
  assert_eq(lunacast_client_poll_events(viewer), 1)
  assert_eq(lunacast_out_read_byte(4), 10)
  let out = read_host_output()
  assert_eq(out[out.length() - raw.length():].to_owned(), raw)
  stage_host_input(b"invalid")
  assert_eq(lunacast_client_publish_event_timeline(sender, 7L, 2L, 0L, 0), 0)
  stage_host_input(b"sample")
  assert_eq(lunacast_client_subscribe_room_catalog(viewer), 4L)
  stage_host_input(
    @wire.encode_control_msg(
      RequestError(
        error_code=404UL,
        retry_interval_ms=0UL,
        details=[],
        reason=b"unavailable",
      ),
    ),
  )
  assert_eq(lunacast_client_on_bidi_data(viewer, 4L, 1), 1)
  assert_eq(lunacast_client_poll_events(viewer), 1)
  assert_eq(lunacast_out_read_byte(4), 4)
  assert_eq(lunacast_client_on_stop_sending(viewer, 0L, 1L), 1)
  assert_eq(lunacast_client_on_stream_reset(viewer, 0L, 1L), 1)
}

///|
test "browser ABI rejects incomplete track names and consumes staged data on invalid handles" {
  lunacast_out_clear()
  let h = lunacast_client_new(1, 0)
  stage_abi_track()
  let raw = take_in_bytes()
  for end in 0..<raw.length() {
    stage_host_input(raw[:end].to_owned())
    assert_eq(lunacast_client_subscribe_track(h, 0, 0), -1L)
    assert_true(take_in_bytes().is_empty())
  }
  for bad in [b"\x21\x00", raw + b"x", b"\x01\x00\xff\xff"] {
    stage_host_input(bad)
    assert_eq(lunacast_client_publish_track(h, 0L), -1L)
  }
  stage_abi_track()
  assert_eq(lunacast_client_subscribe_live(h, 0, 0, -1), -1L)
  assert_eq(lunacast_client_free(h), 1)
  assert_eq(lunacast_client_free(h), 0)
  assert_eq(lunacast_client_free(-1), 0)
  stage_abi_track()
  assert_eq(lunacast_client_rotate_jwt(h), 0)
  assert_true(take_in_bytes().is_empty())
  assert_eq(lunacast_client_start_handshake(h), -1)
  assert_eq(lunacast_client_poll_actions(h), -1)
  assert_eq(lunacast_client_poll_events(h), -1)
  assert_eq(lunacast_client_on_datagram(h, 0L), 0)
  assert_eq(lunacast_client_on_uni_data(h, 3L, 0, 0L), 0)
  assert_eq(lunacast_client_on_bidi_data(h, 0L, 0), 0)
  assert_eq(lunacast_client_on_stream_reset(h, 0L, 1L), 0)
  assert_eq(lunacast_client_on_stop_sending(h, 0L, 1L), 0)
  assert_eq(lunacast_client_clock_offset_us(h), 0L)
  assert_eq(lunacast_client_subscribe_room_catalog(h), -1L)
  assert_eq(lunacast_client_subscribe_event_timeline(h, 0, 0), -1L)
  assert_eq(lunacast_client_publish_event_timeline(h, 0L, 0L, 0L, 1), 0)
  assert_eq(lunacast_client_publish_loc_frame(h, 0L, 0L, 0L, 0L, 0, 0, 0), -1)
  assert_eq(
    lunacast_client_encode_loc_header(h, 0L, 0L, 0L, 0L, 0, 0L, 0, 0, 0),
    -1,
  )
  assert_eq(lunacast_client_schedule_loc_meta(h, 0L, 0L, 0L, 0L, 0L), 0)
  assert_eq(lunacast_out_len(), 0)
}

///|
test "browser ABI keeps pause updates compatible and preserves targeted group ids" {
  lunacast_out_clear()
  let handle = lunacast_client_new(0, 60)
  defer ignore(lunacast_client_free(handle))
  let cli = get_client(handle).unwrap()
  for (pause, expected) in [(None, 255), (Some(false), 0), (Some(true), 1)] {
    for group in [0UL, 0x1122334455667788UL] {
      cli.pending_events.push(
        PublisherUpdateRequested(
          stream_id=4UL,
          paused=pause,
          request_keyframe=true,
          requested_group=group,
        ),
      )
      assert_eq(lunacast_client_poll_events(handle), 1)
      assert_eq(lunacast_out_read_byte(4), if group == 0UL { 9 } else { 12 })
      assert_eq(lunacast_out_read_u32(5), 4U)
      assert_eq(lunacast_out_read_byte(13), expected)
      assert_eq(lunacast_out_read_byte(14), 1)
      if group == 0UL {
        assert_eq(lunacast_out_len(), 15)
      } else {
        assert_eq(lunacast_out_len(), 23)
        assert_eq(lunacast_out_read_u32(15), 0x55667788U)
        assert_eq(lunacast_out_read_u32(19), 0x11223344U)
      }
    }
  }
}

///|
test "browser ABI distinguishes repair request and response, abort, track end and GOAWAY" {
  lunacast_out_clear()
  let handle = lunacast_client_new(0, 60)
  defer ignore(lunacast_client_free(handle))
  let cli = get_client(handle).unwrap()
  let track = abi_track
  stage_abi_track()
  let tr = take_in_bytes()
  let payload = b"repaired"
  cli.pending_events.push(
    RepairRequested(stream_id=13UL, track~, group_id=9UL, object_id=5UL),
  )
  assert_eq(lunacast_client_poll_events(handle), 1)
  assert_eq(lunacast_out_read_byte(4), 13)
  assert_eq(lunacast_out_read_u32(5), 13U)
  let at = 13 + tr.length()
  assert_eq(read_host_output()[13:at].to_owned(), tr)
  assert_eq(lunacast_out_read_u32(at), 9U)
  assert_eq(lunacast_out_read_u32(at + 8), 5U)
  cli.pending_events.push(
    RepairFrame(
      stream_id=13UL,
      track~,
      group_id=9UL,
      object_id=5UL,
      timestamp_us=1000L,
      payload~,
    ),
  )
  assert_eq(lunacast_client_poll_events(handle), 1)
  assert_eq(lunacast_out_read_byte(4), 14)
  assert_eq(lunacast_out_read_u32(at + 16), 1000U)
  assert_eq(lunacast_out_read_u32(at + 32), 8U)
  assert_eq(read_host_output()[at + 36:].to_owned(), payload)
  cli.pending_events.push(
    SubgroupAborted(track~, group_id=9UL, subgroup_id=7UL, code=5UL),
  )
  cli.pending_events.push(
    TrackEnded(stream_id=4UL, status_code=2UL, reason=b"end"),
  )
  cli.pending_events.push(
    Goaway(new_session_uri=b"moqt://other", timeout_ms=3000UL),
  )
  assert_eq(lunacast_client_poll_events(handle), 3)
  assert_eq(lunacast_out_read_byte(4), 11)
  let ended = 5 + tr.length() + 24
  assert_eq(lunacast_out_read_byte(ended), 8)
  assert_eq(lunacast_out_read_byte(ended + 24), 7)
  assert_eq(lunacast_out_read_u32(ended + 25), 3000U)
  assert_eq(read_host_output()[ended + 37:].to_owned(), b"moqt://other")
  cli.pending_actions.push(CloseSession(code=2UL, reason="会场关闭"))
  assert_eq(lunacast_client_poll_actions(handle), 1)
  assert_eq(lunacast_out_read_byte(4), 6)
  assert_eq(lunacast_out_read_u32(13), 12U)
  assert_eq(
    read_host_output()[17:].to_owned(),
    b"\xe4\xbc\x9a\xe5\x9c\xba\xe5\x85\xb3\xe9\x97\xad",
  )
}
