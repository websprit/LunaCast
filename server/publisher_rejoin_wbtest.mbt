///|
test "a second connection gets UNAVAILABLE and cannot displace an active owner" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let incumbent = relay.add_peer().unwrap()
  let viewer = RepairTestPeer::new(relay, cert)
  let track = repair_test_track
  let tid = relay.register_publisher(incumbent, track, 11UL).unwrap()
  let msg = @wire.encode_control_msg(
    Publish(request_id=0UL, track~, track_alias=5UL, params=[], track_properties=[]),
  )
  viewer.client.write(0UL, msg, fin=false)
  for pkt in viewer.client.poll_out(30000L) {
    viewer.endpoint.recv(
      pkt,
      @socket.Addr::parse("127.0.0.1:9000"),
      31000L,
      wall=@async.now() / 1000L,
    )
  }
  for ev in viewer.sess.take_events() {
    if ev is @driver.PeerEvent::Readable(0UL, data, fin) {
      viewer.pc.moqt.on_bidi_stream_data(0UL, data[:], fin)
    }
  }
  viewer.dispatch(relay, [viewer])
  while viewer.endpoint.poll_out(100000L) is Some((pkt, _)) {
    viewer.client.recv(pkt, 100000L)
  }
  let raw = viewer.client.read(0UL)
  guard @wire.decode_control_msg(raw[:])
    is Some((RequestError(error_code~, ..), _)) else {
    fail("expected a publish conflict")
  }
  assert_eq(error_code, @wire.req_err_unavailable)
  assert_eq(relay.find_track(track), Some(tid))
  assert_true(viewer.pc.published_tracks.is_empty())
  relay.unregister_publisher(incumbent, 11UL)
  assert_false(relay.is_publisher_bound(track))
}

///|
test "publisher probes require a matching grant, generation and publication instance" {
  let rt = session_test_worker(b'\x00')
  let contender = session_test_peer(rt)
  let grant = contender.stream_grants[0].claims
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let owner = RepairTestPeer::new(rt.relay, cert, auth=rt.auth)
  let pc = owner.pc
  rt.conns[b"owner"] = pc
  rt.sess_refs[b"owner"] = owner.sess
  rt.peer_to_cid[pc.peer_id] = b"owner"
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"test", b"alice"], },
    name: b"video-360p",
  }
  let key : RoomTrackKey = { room: "test", uid: "alice", name: "video-360p", }
  rt.local_room_tracks[key] = (pc.peer_id, 101L)
  pc.req_streams.push((8UL, PubTrack(track, 7UL)))
  assert_true(record_grant_in_list(pc.stream_grants, 8UL, grant))
  let busy = Some((@wire.req_err_unavailable, publication_busy))
  assert_eq(rt.check_publish_admission(track, 4UL, [], 900000L), busy)
  assert_eq(
    rt.check_publish_admission(track, 12UL, contender.stream_grants, 900000L),
    busy,
  )
  for
    other in [
      { ..grant, subject: "mallory", },
      { ..grant, generation: 0L, },
      { ..grant, root: "room/other", },
      { ..grant, root: "", },
    ] {
    let grants = []
    assert_true(record_grant_in_list(grants, 4UL, other))
    assert_eq(rt.check_publish_admission(track, 4UL, grants, 1000000L), busy)
    assert_true(pc.publication_probe_us is None)
  }
  let remote = session_test_worker(b'\x01')
  let ctx = new_mirror_ctx()
  for instance in [100L, 101L] {
    remote.sibling_room_tracks[(b'\x00', key)] = instance
    assert_eq(
      remote.check_publish_admission(
        track,
        4UL,
        contender.stream_grants,
        1000000L,
      ),
      busy,
    )
    let request = remote.pending_room_syncs.try_get().unwrap()
    rt.apply_incoming_room_sync(ctx, b'\x01', request[:], 1000000L)
    assert_eq(
      pc.publication_probe_us,
      if instance == 101L {
        Some(1000000L)
      } else {
        None
      },
    )
  }
  // Exchange an actual liveness probe. An authenticated contender cannot
  // evict a responsive publisher, even when it owns the same account.
  while owner.endpoint.poll_out(1001000L) is Some((pkt, _)) {
    owner.client.recv(pkt, 1002000L)
  }
  for packet in owner.client.poll_out(1060000L) {
    owner.endpoint.recv(
      packet,
      @socket.Addr::parse("127.0.0.1:9000"),
      1061000L,
      wall=@async.now() / 1000L,
    )
  }
  assert_eq(
    rt.check_publish_admission(track, 4UL, contender.stream_grants, 1080000L),
    busy,
  )
  assert_true(pc.publication_probe_us is None)
  assert_false(pc.closed)
  assert_eq(rt.local_room_tracks[key], (pc.peer_id, 101L))
  rt.local_room_tracks.remove(key)
  assert_true(
    rt.check_publish_admission(track, 4UL, contender.stream_grants, 1100000L)
    is None,
  )
}
