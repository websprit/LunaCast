///|
test "room administration rejects missing peers and saturates the revocation generation" {
  let rm = RoomManager::new()
  assert_true(rm.join_participant("", "a") is Err(_))
  assert_true(rm.set_room_webhook("", "", 0UL) is Err(_))
  assert_false(rm.is_track_muted("r", "missing", "v"))
  let room = "Café会🎤"
  let high = 0x7fffffffffffffffL
  assert_true(rm.join_participant(room, "a", token_generation=high) is Ok(_))
  assert_true(rm.join_participant(room, "a", token_generation=1L) is Ok(_))
  assert_eq(rm.participant_generation(room, "a"), Some(high))
  assert_eq(rm.room_ids(), [room])
  assert_eq(string_to_utf8(room), b"Caf\xc3\xa9\xe4\xbc\x9a\xf0\x9f\x8e\xa4")
  assert_true(rm.upsert_participant_tracks(room, "missing", [], 0UL) is Err(_))
  assert_true(rm.set_track_muted(room, "missing", "v", true, 0UL) is Err(_))
  assert_true(rm.kick_participant(room, "missing", 0UL) is Err(_))
  assert_false(rm.is_track_muted(room, "missing", "v"))
  assert_true(rm.set_track_muted(room, "a", "v", true, 0UL) is Ok(_))
  for _ in 0..<2 {
    assert_true(
      rm.set_track_muted(room, "a", "v", false, 1UL, allow_remote_unmute=true)
      is Ok(_),
    )
    assert_false(rm.is_track_muted(room, "a", "v"))
  }
  assert_true(
    rm.kick_participant(room, "a", 2UL)
    is Ok({ revoke_below_gen: 0x7fffffffffffffffL, .. }),
  )
  assert_false(rm.has_room(room))
  assert_eq(rm.participant_generation(room, "a"), None)
}

///|
test "webhook queue evicts only the oldest event and preserves delivery order" {
  let rm = RoomManager::new()
  for i in 0..<=max_queued_webhooks {
    rm.push_webhook({
      event_type: "track_muted",
      room_id: "r",
      participant_id: "a",
      detail: "mic",
      timestamp_ms: i.to_uint64(),
      webhook_url: "",
    })
  }
  let batch = rm.take_webhooks()
  assert_eq(batch.length(), max_queued_webhooks)
  for i, event in batch {
    assert_eq(event.timestamp_ms, (i + 1).to_uint64())
  }
  assert_eq(rm.take_webhooks().length(), 0)
}

///|
fn metadata_track(name : String, packaging : String) -> @msf.MsfTrack raise {
  @msf.MsfTrack::from_fields(
    Map([
      ("name", Json::string(name)),
      ("packaging", Json::string(packaging)),
      ("isLive", Json::boolean(true)),
    ]),
  )
}

///|
test "room track authorization distinguishes metadata, media and privileged coordination" {
  let rm = RoomManager::new()
  let caps = {
    ..ParticipantCapabilities::standard(),
    can_publish_sources: ["camera"],
  }
  assert_true(source_allowed(caps, metadata_track("camera", "loc")))
  assert_false(source_allowed(caps, metadata_track("audio", "loc")))
  assert_false(source_allowed(caps, metadata_track("info", "other")))
  assert_true(rm.join_participant("r", "p", caps~) is Ok(_))
  assert_true(
    rm.upsert_participant_tracks(
      "r",
      "p",
      [metadata_track("e2ee-ctrl", "loc")],
      1UL,
    )
    is Err(_),
  )
  assert_true(
    rm.auto_register_published_track("r", "p", "events-sframe", caps, 2UL)
    is Some(_),
  )
  let event = rm.rooms["r"].participants["p"].tracks[0]
  assert_eq(event.get_string("eventType"), Some("com.lunacast.events.v1"))
  assert_eq(event.get_string("encryptionScheme"), Some("sframe"))
  assert_eq(event.get_string("cipherSuite"), Some("AES_128_GCM_SHA256_128"))
  assert_true(
    rm.auto_unregister_published_track("r", "p", "absent", 3UL) is None,
  )
  assert_eq(infer_simulcast_video_profile("screen-hevc-720p").3, 12L)
  for name in ["events", "audio", "video", ""] {
    assert_true(
      rm.auto_register_published_track("invalid/", "p", name, caps, 1UL) is None,
    )
  }
  assert_false(rm.has_room("invalid/"))
}

///|
test "hidden recorder is disclosed as recording without leaking its identity" {
  let rm = RoomManager::new()
  let caps = {
    ..ParticipantCapabilities::standard(),
    hidden: true,
    recorder: true,
  }
  assert_true(rm.join_participant("r", "rec", caps~) is Ok(_))
  guard rm.room_summary_json("r") is Some(Object(info)) else {
    fail("missing room")
  }
  assert_eq(info["has_active_recorder"], Json::boolean(true))
  assert_eq(info["participants"], Json::array([]))
  assert_true(
    rm.room_summary_json("r", include_hidden=true)
    is Some(Object({ "participants": Array([_]), .. })),
  )
  assert_true(rm.join_participant("invalid/", "rec", caps~) is Ok(_))
  assert_true(rm.sync_recorder_catalog_marker("invalid/", 1UL) is None)
}

///|
test "simulcast lookup excludes foreign namespaces and other codec families, falling back to inferred rates" {
  let rooms = RoomManager::new()
  let tracks : Array[@msf.MsfTrack] = []
  for
    (name, ns) in [
      ("cam-720p", "room/r/p"),
      ("cam-180p", "room/r/p"),
      ("cam-hevc", "room/r/p"),
      ("cam-360p", "room/r/other"),
    ] {
    let m = metadata_track(name, "loc").fields()
    m["namespace"] = Json::string(ns)
    m["altGroup"] = Json::number(1.0)
    tracks.push(@msf.MsfTrack::from_fields(m))
  }
  assert_true(
    rooms.join_with_tracks(
      "r",
      "p",
      tracks,
      caps=ParticipantCapabilities::standard(),
      now_ms=1UL,
    )
    is Ok(_),
  )
  guard rooms.resolve_alt_group_layers("r", "p", "cam-720p")
    is Some((_, layers)) else {
    fail("missing layers")
  }
  assert_eq(layers.map(l => l.layer_id), ["cam-180p", "cam-720p"])
  assert_eq(layers[0].bitrate_bps, infer_simulcast_video_profile("cam-180p").0)
}
