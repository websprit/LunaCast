///|
fn recording_marker(rt : WorkerRuntime, room : String) -> Bool raise {
  let tr = @msf.room_catalog_track(@cluster.string_to_utf8_bytes(room))
  guard rt.relay.latest_cached_object(tr) is Some((_, _, raw)) &&
    @msf.decode_catalog_bytes(raw[:]) is Independent(cat) else {
    fail("No published MSF snapshot for \{room}")
  }
  let markers = cat.tracks().filter(t => t.name() == "recording-status")
  assert_true(markers.length() <= 1)
  if markers is [marker] {
    assert_eq(marker.track_ns(), Some("lunacast/v1/room/\{room}"))
    assert_eq(
      marker.get_string("eventType"),
      Some("com.lunacast.recording.active.v1"),
    )
    return true
  }
  false
}

///|
test "a recorder on the room owner has one visible indicator per room until the last grant closes" {
  let owner = session_test_worker(b'\x00')
  let pc = session_test_peer(owner, recorder=true)
  let first = pc.stream_grants[0].claims
  for
    (sid, root) in [
      (8UL, "room/test/alice"),
      (12UL, "room/other"),
      (16UL, "live/test"),
      (20UL, "room//invalid"),
    ] {
    assert_true(record_grant_in_list(pc.stream_grants, sid, { ..first, root, }))
  }
  owner.tick_sfu_recorders(1000UL)
  assert_eq(owner.active_recorder_peers.length(), 2)
  assert_true(recording_marker(owner, "test"))
  assert_true(recording_marker(owner, "other"))
  assert_true(owner.pending_room_syncs.try_get() is None)
  ignore(pc.remove_req_stream(4UL))
  owner.tick_sfu_recorders(1050UL)
  assert_true(recording_marker(owner, "test"))
  ignore(pc.remove_req_stream(8UL))
  owner.tick_sfu_recorders(1100UL)
  assert_false(owner.rooms.has_active_recorder("test"))
  assert_false(recording_marker(owner, "test"))
  assert_true(recording_marker(owner, "other"))
  pc.closed = true
  owner.tick_sfu_recorders(1200UL)
  assert_false(recording_marker(owner, "other"))
  assert_true(owner.active_recorder_peers.is_empty())
}

///|
test "recorder markers survive one sibling restart and disappear when the last recorder leaves" {
  let owner = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      workers=3,
      worker_slot=b'\x00',
      server_mode=Sfu,
      auto_room_catalog=true,
      auth_jwt_secret=b"session-local-test-fixture-32bytes",
    ),
  )
  let ctx = new_mirror_ctx()
  let sender = session_test_worker(b'\x01')
  let send = fn(slot : Byte, msg : Json, now : Int64) {
    owner.apply_incoming_room_sync(
      ctx,
      slot,
      sender.room_sync_bytes(msg)[:],
      now,
    )
  }
  for
    (slot, uid, addr) in [
      (b'\x01', "alice", "127.0.0.1:12021"),
      (b'\x02', "bob", "127.0.0.1:12022"),
    ] {
    owner.register_sibling_loop(slot, addr)
    sender.room_sync_origin = addr
    send(slot, recorder_join_sync("room", uid, 1L), 1000000L)
    send(slot, recorder_join_sync("room", uid, 1L), 1000500L)
    assert_true(recording_marker(owner, "room"))
  }
  assert_eq(owner.sibling_recorders.length(), 2)
  send(b'\x02', { "op": "rec_leave", "room": "room", "uid": "alice" }, 1010000L)
  assert_true(owner.rooms.has_participant("room", "alice"))
  owner.register_sibling_loop(b'\x02', "127.0.0.1:13022", now_ms=1100UL)
  assert_eq(owner.sibling_recorders, [(b'\x01', "room", "alice")])
  assert_true(recording_marker(owner, "room"))
  // The old worker can no longer restore its retired grant.
  send(b'\x02', recorder_join_sync("room", "bob", 1L), 1200000L)
  assert_false(owner.rooms.has_participant("room", "bob"))
  sender.room_sync_origin = "127.0.0.1:12021"
  send(b'\x01', { "op": "rec_leave", "room": "room", "uid": "alice" }, 1300000L)
  assert_false(recording_marker(owner, "room"))
  assert_true(owner.sibling_recorders.is_empty())
  send(b'\x01', recorder_join_sync("room", "new", 1L), 1400000L)
  assert_true(recording_marker(owner, "room"))
  owner.purge_restarted_sibling_rooms(b'\x01', 1500UL)
  assert_false(recording_marker(owner, "room"))
  assert_false(owner.rooms.has_active_recorder("room"))
}
