///|
/// The sender has unpublished. Deliver its authoritative namespace snapshot
/// and every probe, but vary delivery of the final one-shot room message.
fn check_room_reconciliation(mode : String) -> Unit raise {
  let src = session_test_worker(b'\x01')
  let dst = session_test_worker(b'\x00')
  let origin = session_test_peer(src)
  let joining = session_test_peer(dst)
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"test", b"alice"], },
    name: b"video-360p",
  }
  let ctx = new_mirror_ctx()
  origin.published_tracks.push(tr)
  origin.req_streams.push((4UL, PubTrack(tr, 1UL)))
  ignore(src.relay.register_publisher(origin.peer_id, tr, 1UL).unwrap())
  src.on_sfu_track_published(origin.peer_id, tr, 1_000_000L)
  let pub_msg = src.pending_room_syncs.try_get().unwrap()
  dst.apply_incoming_room_sync(ctx, b'\x01', pub_msg[:], 1_000_000L)
  assert_eq(dst.rooms.resolve_participant_tracks("test", "alice", ""), [tr])
  if mode == "full" {
    for _ in 0..<internal_queue_cap {
      assert_true(src.pending_room_syncs.try_put(b"queued"))
    }
  }
  src.relay.unregister_publisher(origin.peer_id, 1UL)
  origin.published_tracks.clear()
  origin.req_streams.clear()
  src.on_sfu_track_unpublished(tr, 1100UL, owner=origin.peer_id)
  assert_false(
    src.has_room_source({ room: "test", uid: "alice", name: "video-360p", }),
  )
  assert_eq(src.snapshot_local_room_syncs().length(), 0)
  if mode == "full" {
    for _ in 0..<internal_queue_cap {
      assert_eq(src.pending_room_syncs.try_get(), Some(b"queued"))
    }
  }
  while src.pending_room_syncs.try_get() is Some(raw) {
    dst.apply_incoming_room_sync(ctx, b'\x01', raw[:], 1_100_000L)
  }
  if mode == "delayed" {
    dst.apply_incoming_room_sync(ctx, b'\x01', pub_msg[:], 1_100_100L)
  }
  let deadline = 130_000UL
  for i in 2..<130 {
    let ms = i.to_uint64() * 1000UL
    dst.receive_owner_snapshot(ctx, b'\x01', 0x80000000U, b""[:], ms)
    if dst.check_publish_admission(
        tr,
        4UL,
        joining.stream_grants,
        ms.reinterpret_as_int64() * 1000L,
      )
      is None {
      break
    }
    while dst.pending_room_syncs.try_get() is Some(raw) {
      src.apply_incoming_room_sync(
        ctx,
        b'\x00',
        raw[:],
        ms.reinterpret_as_int64() * 1000L,
      )
    }
    while src.pending_room_syncs.try_get() is Some(raw) {
      dst.apply_incoming_room_sync(
        ctx,
        b'\x01',
        raw[:],
        ms.reinterpret_as_int64() * 1000L,
      )
    }
  }
  assert_false(dst.has_any_sibling_ns(tr.track_ns))
  assert_false(dst.relay.is_publisher_bound(tr))
  let result = dst.check_publish_admission(
    tr,
    4UL,
    joining.stream_grants,
    deadline.reinterpret_as_int64() * 1000L,
  )
  assert_eq(result, None)
  assert_true(
    dst.rooms.resolve_participant_tracks("test", "alice", "").is_empty(),
  )
}

///|
test "ordinary unpublish permits a fresh connection" {
  check_room_reconciliation("normal")
}

///|
test "room reconciliation after sender queue saturation" {
  check_room_reconciliation("full")
}

///|
test "room reconciliation after a delayed replay of an old pub" {
  check_room_reconciliation("delayed")
}

///|
test "a missed unpublish converges via the live publication set without a grant or a probe" {
  let src = session_test_worker(b'\x01')
  let dst = session_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let pid = session_test_peer(src).peer_id
  let send = fn(id : Int64) {
    let raw = src.room_sync_bytes(
      room_publish_sync(
        "test",
        "alice",
        "video",
        @sfu.ParticipantCapabilities::standard(),
        1L,
        publication=id,
      ),
    )
    dst.apply_incoming_room_sync(ctx, b'\x01', raw[:], 1000000L)
  }
  let key = (b'\x01', { room: "test", uid: "alice", name: "video", })
  src.publication_seq = 11L
  src.local_room_tracks[{ room: "test", uid: "alice", name: "audio", }] = (
    pid, 10L,
  )
  send(11L)
  let ids = src.snapshot_live_room_ids()[0]
  dst.apply_incoming_room_sync(ctx, b'\x01', ids[:], 2000000L)
  assert_false(
    dst.has_room_source({ room: "test", uid: "alice", name: "video", }),
  )
  send(11L)
  assert_false(
    dst.has_room_source({ room: "test", uid: "alice", name: "video", }),
  )
  send(12L)
  for _ in 0..<2 {
    src.announce_retired_track(
      { room: "test", uid: "alice", name: "video", },
      11L,
    )
    let raw = src.pending_room_syncs.try_get().unwrap()
    dst.apply_incoming_room_sync(ctx, b'\x01', raw[:], 3000000L)
    dst.apply_incoming_room_sync(ctx, b'\x01', ids[:], 4000000L)
    send(11L)
    assert_eq(dst.sibling_room_tracks.get(key), Some(12L))
  }
}

///|
test "room snapshots cover independent ranges and never infer absence on invalid input" {
  let src = session_test_worker(b'\x01')
  let dst = session_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let pid = session_test_peer(src).peer_id
  for i in 1..<258 {
    src.local_room_tracks[{ room: "test", uid: "alice", name: i.to_string(), }] = (
      pid,
      i.to_int64(),
    )
  }
  src.publication_seq = 260L
  let live = (b'\x01', { room: "test", uid: "alice", name: "live", })
  let stale = (b'\x01', { room: "test", uid: "alice", name: "stale", })
  dst.sibling_room_tracks[live] = 257L
  dst.sibling_room_tracks[stale] = 258L
  let ids = src.snapshot_live_room_ids()
  assert_eq(ids.length(), 2)
  dst.apply_incoming_room_sync(ctx, b'\x01', ids[0][:], 1000000L)
  let invalid = src.room_sync_bytes({
    "op": "live_publications",
    "after": 0,
    "through": 260,
    "live": [2, 1],
  })
  dst.apply_incoming_room_sync(ctx, b'\x01', invalid[:], 2000000L)
  assert_eq(dst.sibling_room_tracks.length(), 2)
  dst.apply_incoming_room_sync(ctx, b'\x01', ids[1][:], 3000000L)
  assert_eq(dst.sibling_room_tracks.get(live), Some(257L))
  assert_eq(dst.sibling_room_tracks.get(stale), None)
}

///|
test "overflow coalesces and replaced worker messages cannot retire a new incarnation" {
  let old = session_test_worker(b'\x01')
  let dst = session_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  old.room_sync_origin = "127.0.0.1:10001"
  dst.register_sibling_loop(b'\x01', old.room_sync_origin)
  old.register_sibling_loop(b'\x00', "127.0.0.1:10000")
  old.pending_sibling_resync.clear()
  for _ in 0..<internal_queue_cap {
    assert_true(old.pending_room_syncs.try_put(b"queued"))
  }
  for i in 1..<10 {
    old.announce_retired_track(
      { room: "test", uid: "alice", name: "video", },
      i.to_int64(),
    )
  }
  assert_eq(old.pending_sibling_resync.length(), 1)
  let raw = old.room_sync_bytes(
    room_publish_sync(
      "test",
      "alice",
      "video",
      @sfu.ParticipantCapabilities::standard(),
      1L,
      publication=7L,
    ),
  )
  dst.apply_incoming_room_sync(ctx, b'\x01', raw[:], 1000000L)
  assert_true(
    dst.has_room_source({ room: "test", uid: "alice", name: "video", }),
  )
  dst.register_sibling_loop(b'\x01', "127.0.0.1:10002")
  dst.apply_incoming_room_sync(ctx, b'\x01', raw[:], 2000000L)
  assert_false(
    dst.has_room_source({ room: "test", uid: "alice", name: "video", }),
  )
  let key = (b'\x01', { room: "test", uid: "alice", name: "video", })
  dst.sibling_room_tracks[key] = 8L
  dst.apply_incoming_room_sync(
    ctx,
    b'\x01',
    old.snapshot_live_room_ids()[0][:],
    3000000L,
  )
  assert_eq(dst.sibling_room_tracks.get(key), Some(8L))
}
