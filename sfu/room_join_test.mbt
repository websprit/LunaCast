///|
test "refused auto-registration creates neither a room nor an entry in the webhook queue" {
  let rooms = @sfu.RoomManager::new()
  let camera : @sfu.ParticipantCapabilities = {
    ..@sfu.ParticipantCapabilities::standard(),
    can_publish_sources: ["camera"],
  }
  for track in ["screen-1080p", "audio", "e2ee-ctrl"] {
    assert_true(
      rooms.auto_register_published_track(
        "studio", "alice", track, camera, 10UL,
      )
      is None,
    )
    assert_eq(rooms.room_count(), 0)
    assert_eq(rooms.total_participants(), 0)
    assert_true(rooms.take_webhooks().is_empty())
  }
  assert_true(
    rooms.auto_register_published_track(
      "studio", "alice", "video-720p", camera, 20UL,
    )
    is Some(_),
  )
  assert_eq(rooms.take_webhooks().map(event => event.event_type), [
    "room_started", "participant_joined", "tracks_updated",
  ])
  assert_true(
    rooms.auto_register_published_track(
      "studio",
      "alice",
      "video-720p",
      camera,
      30UL,
      token_generation=4L,
    )
    is None,
  )
  assert_true(rooms.take_webhooks().is_empty())
  guard rooms.kick_participant("studio", "alice", 40UL) is Ok(kick) else {
    fail("expected active participant")
  }
  assert_eq(kick.revoke_below_gen, 5L)
}

///|
test "combined room joins reject catalog conflicts and preserve a muted participant on invalid refresh" {
  let rooms = @sfu.RoomManager::new()
  let caps = @sfu.ParticipantCapabilities::standard()
  let audio = @msf.MsfTrack::audio(
    "audio",
    codec="opus",
    bitrate=32000L,
    samplerate=48000L,
    channel_config="1",
  )
  for (room, uid) in [("", "alice"), ("studio", "")] {
    assert_true(rooms.join_with_tracks(room, uid, [audio], caps~) is Err(_))
    assert_eq(rooms.room_count(), 0)
  }
  assert_true(
    rooms.join_with_tracks(
      "studio",
      "alice",
      [audio],
      caps~,
      token_generation=3L,
      now_ms=1UL,
    )
    is Ok(Some(_)),
  )
  assert_true(
    rooms.set_track_muted("studio", "alice", "audio", true, 2UL) is Ok(_),
  )
  let first = rooms.room_summary_json("studio")
  ignore(rooms.take_webhooks())
  assert_true(
    rooms.join_with_tracks("studio", "bob", [audio], caps~, now_ms=3UL)
    is Err(_),
  )
  assert_false(rooms.has_participant("studio", "bob"))
  assert_true(
    rooms.join_with_tracks(
      "studio",
      "alice",
      [audio],
      caps={ ..caps, hidden: true, },
      token_generation=12L,
      now_ms=4UL,
    )
    is Err(_),
  )
  assert_eq(rooms.room_summary_json("studio"), first)
  assert_true(rooms.take_webhooks().is_empty())
  assert_true(
    rooms.join_with_tracks(
      "studio",
      "alice",
      [audio],
      caps~,
      token_generation=2L,
      now_ms=5UL,
    )
    is Ok(None),
  )
  assert_true(rooms.is_track_muted("studio", "alice", "audio"))
  guard rooms.kick_participant("studio", "alice", 6UL) is Ok(kick) else {
    fail("expected previous participant")
  }
  assert_eq(kick.revoke_below_gen, 4L)
}

///|
test "the final catalog delta removes the last participant's tracks and the recording indicator together" {
  let rooms = @sfu.RoomManager::new()
  let caps = { ..@sfu.ParticipantCapabilities::standard(), recorder: true, }
  let audio = @msf.MsfTrack::audio(
    "audio",
    codec="opus",
    bitrate=32000L,
    samplerate=48000L,
    channel_config="1",
    track_ns="room/studio/report",
  )
  assert_true(
    rooms.join_with_tracks("studio", "report", [audio], caps~, now_ms=1UL)
    is Ok(Some(_)),
  )
  let start = rooms.sync_recorder_catalog_marker("studio", 2UL).unwrap()
  let end = rooms.remove_participant("studio", "report", 3UL).unwrap()
  assert_false(rooms.has_room("studio"))
  assert_true(end.group_id > start.group_id)
  guard @msf.decode_catalog_bytes(start.snapshot_json[:]) is Independent(before) &&
    @msf.decode_catalog_bytes(end.snapshot_json[:]) is Independent(after) &&
    @msf.decode_catalog_bytes(end.delta_json.unwrap()[:]) is Delta(delta) else {
    fail("missing final catalog snapshot or delta")
  }
  assert_eq(before.tracks().length(), 2)
  assert_true(after.tracks().is_empty())
  assert_eq(@msf.apply_delta(before, delta).tracks(), after.tracks())
}
