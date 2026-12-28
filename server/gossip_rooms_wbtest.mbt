///|
test "room catalog federation is explicit and rejects incompatible configurations" {
  let base = LunaCastConfig::default().with_overrides(
    allow_unauthenticated=true,
  )
  assert_false(base.gossip_room_catalog)
  assert_true(
    base.with_overrides(gossip_room_catalog=true).validate_runtime_security()
    is Err(_),
  )
  assert_true(parse_cli_args(["--gossip-room-catalog=maybe"][:]) is Err(_))
  let cfg = base.with_overrides(
    gossip_room_catalog=true,
    cluster_kind=GossipDir,
    cluster_endpoints=["127.0.0.1:7947"],
    mesh_listen_udp="127.0.0.1:4434",
    auto_room_catalog=true,
  )
  assert_true(cfg.validate_runtime_security() is Ok(_))
  for
    invalid in [
      cfg.with_overrides(workers=2),
      cfg.with_overrides(server_mode=Relay),
      cfg.with_overrides(auto_room_catalog=false),
      cfg.with_overrides(mesh_listen_udp=""),
      cfg.with_overrides(cluster_endpoints=[]),
    ] {
    assert_true(invalid.validate_runtime_security() is Err(_))
  }
}

///|
test "gossip never exports hidden, recorder or administrative tracks and honors grant changes" {
  let rooms = GossipRooms::new()
  let key : RoomTrackKey = {
    room: "team",
    uid: "bob",
    name: "video-360p-sframe",
  }
  let caps = @sfu.ParticipantCapabilities::standard()
  rooms.record_publication(key, caps, 2L)
  assert_eq(rooms.announced.get(key), Some(2L))
  rooms.record_publication(key, { ..caps, hidden: true, }, 3L)
  rooms.record_publication(key, { ..caps, recorder: true, }, 4L)
  rooms.record_publication(
    { ..key, name: "e2ee-ctrl", },
    { ..caps, is_admin: true, },
    5L,
  )
  rooms.record_publication({ ..key, room: "team/other", }, caps, 6L)
  assert_true(rooms.announced.is_empty())
}

///|
async test "gossip tracks require a live exact origin and cannot outlive a kick, lease or node epoch" {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      node_id=1,
      allow_unauthenticated=true,
    ),
  )
  let dir = new_mirror_ctx().dir
  let track : RoomTrackKey = { room: "team", uid: "bob", name: "audio", }
  let packet = encode_room_snapshot(
    "team",
    "bob",
    Map([("audio", Json::number(1.0))]),
  )
  let empty = encode_room_snapshot("team", "bob", Map([]))
  let rooms = rt.gossip_rooms
  let node : @cluster.NodeRecord = {
    node_id: 2,
    public_uri: "moqt://localhost:4433",
    mesh_addr: "127.0.0.1:4434",
    worker_count: b'\x01',
    status: Healthy,
    revision: 1UL,
    lease_until_ms: 0UL,
    node_epoch: 7UL,
  }
  dir.register_or_renew_node(node, ttl_ms=10000UL, now_ms=0UL)
  rooms.receive(2, 7UL, 1UL, packet, 0UL)
  assert_true(rt.gossip_visible_tracks(dir, 1UL).is_empty())
  let route : @cluster.RouteOrigin = {
    namespace_prefix: { parts: [b"room", b"team"], },
    origin_node: 2,
    hop_count: b'\x01',
    revision: 1UL,
    lease_until_ms: 0UL,
    hop_path: [2],
    route_cost: 100U,
    origin_epoch: 7UL,
  }
  assert_true(dir.publish_route(route, ttl_ms=10000UL, now_ms=0UL))
  assert_true(rt.gossip_visible_tracks(dir, 2UL).is_empty())
  assert_true(
    dir.publish_route(
      { ..route, namespace_prefix: track.to_track().track_ns, revision: 2UL, },
      ttl_ms=10000UL,
      now_ms=0UL,
    ),
  )
  assert_eq(rt.gossip_visible_tracks(dir, 3UL).get(track), Some(1L))
  assert_true(rt.local_gossip_tracks().is_empty())
  rooms.receive(2, 7UL, 3UL, empty, 4UL)
  rooms.receive(2, 7UL, 2UL, packet, 5UL)
  rooms.receive(2, 6UL, 100UL, packet, 6UL)
  assert_true(rt.gossip_visible_tracks(dir, 7UL).is_empty())
  rooms.receive(2, 7UL, 4UL, packet, 8UL)
  assert_eq(rt.gossip_visible_tracks(dir, 9UL).get(track), Some(1L))
  assert_true(rt.gossip_visible_tracks(dir, 5008UL).is_empty())
  rooms.receive(2, 7UL, 5UL, packet, 5010UL)
  rt.auth.revoke_subject_below(encode_room_revocation_key("team", "bob"), 2L)
  assert_true(rt.gossip_visible_tracks(dir, 5011UL).is_empty())
  rooms.receive(
    2,
    7UL,
    6UL,
    encode_room_snapshot("team", "bob", Map([("audio", Json::number(2.0))])),
    5012UL,
  )
  assert_eq(rt.gossip_visible_tracks(dir, 5013UL).get(track), Some(2L))
  dir.register_or_renew_node(
    { ..node, node_epoch: 8UL, revision: 3UL, },
    ttl_ms=10000UL,
    now_ms=5014UL,
  )
  assert_true(rt.gossip_visible_tracks(dir, 5015UL).is_empty())
  assert_true(rooms.received.is_empty())
}

///|
test "a malformed snapshot cannot erase or extend a valid publisher" {
  let rooms = GossipRooms::new()
  rooms.receive(
    2,
    5UL,
    1UL,
    encode_room_snapshot("team", "bob", Map([("mic", Json::number(1.0))])),
    0UL,
  )
  for
    packet in [
      b"\xff",
      b"[]",
      b"{}",
      b"{",
      encode_room_snapshot("team", "bob", Map([("mic", Json::number(-1.0))])),
      encode_room_snapshot(
        "team",
        "bob",
        Map([("mic/video", Json::number(4.0))]),
      ),
      encode_room_snapshot("team", "bob", Map([("mic", Json::number(1.5))])),
      encode_room_snapshot(
        "team",
        "bob",
        Map([("e2ee-ctrl", Json::number(1.0))]),
      ),
    ] {
    rooms.receive(2, 5UL, 2UL, packet, 40UL)
  }
  assert_eq(rooms.received.length(), 1)
  let kept = rooms.received[(2, "team", "bob")]
  assert_eq(kept.seq, 1UL)
  assert_eq(kept.expires_ms, 5000UL)
}
