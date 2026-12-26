///|
/// Replays room synchronization in memory. No sockets, clock sleeps or external clients.
fn replay_room_handoff(overlap : Bool, purge : Bool) -> Unit raise {
  let owner = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      workers=4,
      worker_slot=b'\x00',
      server_mode=Sfu,
      auto_room_catalog=true,
      allow_unauthenticated=true,
    ),
  )
  let ctx = new_mirror_ctx()
  let caps : @sfu.ParticipantCapabilities = {
    can_publish_sources: ["camera"],
    hidden: false,
    recorder: false,
    is_admin: false,
  }
  let frame = @cluster.string_to_utf8_bytes(
    room_publish_sync("call", "alice", "video-360p", caps, 1L).stringify(),
  )
  let removal : Json = {
    "op": Json::string("unpub"),
    "room": Json::string("call"),
    "uid": Json::string("alice"),
    "track": Json::string("video-360p"),
  }
  let gone = @cluster.string_to_utf8_bytes(removal.stringify())
  owner.apply_incoming_room_sync(ctx, b'\x01', frame[:], 1000000L)
  assert_eq(
    owner.rooms.resolve_participant_tracks("call", "alice", "").length(),
    1,
  )
  if overlap {
    owner.apply_incoming_room_sync(ctx, b'\x02', frame[:], 1100000L)
    assert_eq(
      owner.rooms.resolve_participant_tracks("call", "alice", "").length(),
      1,
    )
    assert_eq(owner.sibling_room_tracks.length(), 2)
  }
  if purge {
    owner.purge_restarted_sibling_rooms(b'\x01', 1200UL)
  } else {
    owner.apply_incoming_room_sync(ctx, b'\x01', gone[:], 1200000L)
  }
  let expected = if overlap { 1 } else { 0 }
  let remaining = owner.rooms
    .resolve_participant_tracks("call", "alice", "")
    .length()
  assert_eq(owner.sibling_room_tracks.length(), expected)
  assert_eq(remaining, expected)
  if overlap {
    owner.apply_incoming_room_sync(ctx, b'\x02', gone[:], 1300000L)
    assert_eq(
      owner.rooms.resolve_participant_tracks("call", "alice", "").length(),
      0,
    )
  }
}

///|
test "last owner unpublish removes a track" {
  replay_room_handoff(false, false)
}

///|
test "last owner purge removes a track" {
  replay_room_handoff(false, true)
}

///|
test "old unpublish must preserve a live sibling publication" {
  replay_room_handoff(true, false)
}

///|
test "purge after a worker restart must preserve a live sibling publication" {
  replay_room_handoff(true, true)
}

///|
test "a stale cancellation cannot remove the new instance on the same slot" {
  let rt = session_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let send = fn(op : String, id : Int32) {
    let obj : Json = {
      "op": Json::string(op),
      "room": "test",
      "uid": "alice",
      "track": "audio",
      "gen": 7,
      "publication": Json::number(id.to_double()),
    }
    let raw = @cluster.string_to_utf8_bytes(obj.stringify())
    rt.apply_incoming_room_sync(ctx, b'\x01', raw[:], 1000000L)
  }
  send("pub", 3)
  send("pub", 4)
  send("pub", 3)
  send("unpub", 3)
  send("unpub", 3)
  assert_eq(
    rt.rooms.resolve_participant_tracks("test", "alice", "").length(),
    1,
  )
  send("unpub", 4)
  assert_eq(
    rt.rooms.resolve_participant_tracks("test", "alice", "").length(),
    0,
  )
}

///|
test "overlap with a local publication is advertised even for unchanged MSF" {
  for remote_first in [true, false] {
    let src = session_test_worker(b'\x01')
    let dst = session_test_worker(b'\x00')
    let pc = session_test_peer(src)
    let dc = session_test_peer(dst)
    let tr : @wire.FullTrackName = {
      track_ns: { parts: [b"room", b"test", b"alice"], },
      name: b"video-360p",
    }
    let ctx = new_mirror_ctx()
    pc.published_tracks.push(tr)
    dc.published_tracks.push(tr)
    src.on_sfu_track_published(pc.peer_id, tr, 1_000_000L)
    let raw = src.pending_room_syncs.try_get().unwrap()
    if remote_first {
      dst.apply_incoming_room_sync(ctx, b'\x01', raw[:], 1_100_000L)
    }
    dst.on_sfu_track_published(dc.peer_id, tr, 1_200_000L)
    let local_line = dst.pending_room_syncs.try_get().unwrap()
    assert_eq(dst.snapshot_local_room_syncs(), [local_line])
    if !remote_first {
      dst.apply_incoming_room_sync(ctx, b'\x01', raw[:], 1_300_000L)
    }
    if remote_first {
      dst.purge_restarted_sibling_rooms(b'\x01', 1400UL)
    } else {
      dst.on_sfu_track_unpublished(tr, 1400UL)
    }
    assert_eq(dst.rooms.resolve_participant_tracks("test", "alice", ""), [tr])
    if remote_first {
      dst.on_sfu_track_unpublished(tr, 1500UL)
    } else {
      dst.purge_restarted_sibling_rooms(b'\x01', 1500UL)
    }
    assert_true(dst.pending_room_syncs.try_get() is Some(_))
    assert_true(
      dst.rooms.resolve_participant_tracks("test", "alice", "").is_empty(),
    )
  }
}
