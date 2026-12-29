///|
test "a delayed sibling publication cannot restore a revoked member or replace a rejoin" {
  let owner = session_test_worker(b'\x00')
  let source = session_test_worker(b'\x01')
  let ctx = new_mirror_ctx()
  let key : RoomTrackKey = { room: "test", uid: "alice", name: "audio", }
  let slot = source.cfg.worker_slot
  let push = fn(id : Int64, gen : Int64) {
    let data = source.room_sync_bytes(
      room_publish_sync(
        key.room,
        key.uid,
        key.name,
        @sfu.ParticipantCapabilities::standard(),
        gen,
        publication=id,
      ),
    )
    owner.apply_incoming_room_sync(ctx, slot, data[:], 1_000_000L)
  }
  push(7L, 1L)
  assert_true(owner.rooms.has_participant("test", "alice"))
  let subject = encode_room_revocation_key("test", "alice")
  assert_eq(owner.enforce_local_subject_revocation(subject, 3L, 1_010_000L), 0)
  assert_false(owner.rooms.has_participant("test", "alice"))
  push(7L, 1L)
  assert_false(owner.rooms.has_participant("test", "alice"))
  assert_false(owner.has_room_source(key))
  push(8L, 3L)
  assert_eq(owner.rooms.participant_generation("test", "alice"), Some(3L))
  push(9L, 2L)
  assert_eq(owner.sibling_room_tracks.get((slot, key)), Some(8L))
  assert_true(owner.has_room_source(key))
  source.announce_retired_track(key, 8L)
  let msg = source.pending_room_syncs.try_get().unwrap()
  owner.apply_incoming_room_sync(ctx, slot, msg[:], 1_030_000L)
  assert_false(owner.has_room_source(key))
  owner.purge_restarted_sibling_rooms(slot, 1040UL)
  assert_true(owner.retired_room_tracks.is_empty())
  push(1L, 4L)
  assert_eq(owner.rooms.participant_generation("test", "alice"), Some(4L))
}

///|
test "room sync drops incomplete, wrong-slot and disabled messages before changing local state" {
  let rt = session_test_worker(b'\x00')
  let sibling = session_test_worker(b'\x01')
  let ctx = new_mirror_ctx()
  let valid = sibling.room_sync_bytes(
    room_publish_sync(
      "test",
      "alice",
      "video",
      @sfu.ParticipantCapabilities::standard(),
      1L,
      publication=1L,
    ),
  )
  for slot in [b'\x00', b'\x02'] {
    rt.apply_incoming_room_sync(ctx, slot, valid[:], 1000L)
  }
  for raw in [b"\xff", b"not json", b"[]", b"{}"] {
    rt.apply_incoming_room_sync(ctx, b'\x01', raw[:], 1000L)
  }
  let bad : Array[Json] = [
    { "op": "pub", "uid": "alice", "track": "x" },
    { "op": "pub", "uid": "alice", "room": "test" },
    { "op": "unpub", "uid": "alice", "room": "test" },
    {
      "op": "pub",
      "uid": "alice",
      "room": "test",
      "track": "x",
      "publication": "bad",
    },
    {
      "op": "probe_pub",
      "uid": "alice",
      "room": "test",
      "track": "x",
      "publication": 1,
      "owner": 1,
      "gen": 2,
    },
  ]
  for obj in bad {
    let msg = sibling.room_sync_bytes(obj)
    rt.apply_incoming_room_sync(ctx, b'\x01', msg[:], 1000L)
  }
  let other = session_test_worker(b'\x00', mode=Relay)
  let no_catalog = WorkerRuntime::new(
    lifecycle_config().with_overrides(workers=2, auto_room_catalog=false),
  )
  for worker in [other, no_catalog] {
    worker.apply_incoming_room_sync(ctx, b'\x01', valid[:], 1000L)
    assert_true(worker.sibling_room_tracks.is_empty())
    assert_true(worker.rooms.room_ids().is_empty())
  }
  assert_true(rt.sibling_room_tracks.is_empty())
  assert_true(rt.rooms.room_ids().is_empty())
  assert_true(rt.pending_room_syncs.try_get() is None)
}

///|
test "recorder presence never replaces a regular member and leaves its last catalog clean" {
  let owner = session_test_worker(b'\x00')
  let src = session_test_worker(b'\x01')
  let ctx = new_mirror_ctx()
  assert_false(owner.join_room_recorder("", "u", 1L, 0UL))
  assert_true(owner.rooms.join_participant("r", "alex") is Ok(_))
  let join = fn(uid : String) {
    let msg = src.room_sync_bytes(recorder_join_sync("r", uid, 1L))
    owner.apply_incoming_room_sync(ctx, b'\x01', msg[:], 1_000_000L)
  }
  join("alex")
  assert_true(owner.sibling_recorders.is_empty())
  join("rec")
  assert_eq(owner.sibling_recorders.length(), 1)
  assert_true(recording_marker(owner, "r"))
  ignore(owner.rooms.remove_participant("r", "alex", 1100UL))
  owner.purge_restarted_sibling_rooms(b'\x01', 1200UL)
  assert_false(owner.rooms.has_room("r"))
  assert_false(recording_marker(owner, "r"))
}
