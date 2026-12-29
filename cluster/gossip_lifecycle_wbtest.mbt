///|
fn lifecycle_node(id : UInt16) -> NodeRecord {
  {
    node_id: id,
    public_uri: "https://edge.example/moq",
    mesh_addr: "127.0.0.1:8000",
    worker_count: b'\x01',
    status: Healthy,
    revision: 2UL,
    lease_until_ms: 0UL,
    node_epoch: 1UL,
  }
}

///|
fn lifecycle_route(id : UInt16) -> RouteOrigin {
  {
    namespace_prefix: snapshot_track.track_ns,
    origin_node: id,
    hop_count: b'\x00',
    revision: 3UL,
    lease_until_ms: 0UL,
    hop_path: [],
    route_cost: 10U,
    origin_epoch: 1UL,
  }
}

///|
async fn new_gossip_peer(id : UInt16) -> StaticGossipDirectory {
  StaticGossipDirectory::bind(
    local_node=id,
    bind_addr="127.0.0.1:0",
    seed_peers=[""],
    secret=Bytes::make(24, b'a'),
  )
}

///|
async test "gossip validates configuration, envelope size, node identity and sender sequence bounds" {
  for
    (bind_addr, seed_peers, secret) in [
      ("127.0.0.1:0", [], b"short"),
      ("bad", [], Bytes::make(24, b'a')),
      ("127.0.0.1:0", ["bad"], Bytes::make(24, b'a')),
    ] {
    let bad = try {
      StaticGossipDirectory::bind(
        local_node=3,
        bind_addr~,
        seed_peers~,
        secret~,
      ).close()
      false
    } catch {
      InvalidConfig(_) => true
      e => raise e
    }
    assert_true(bad)
  }
  let peer = new_gossip_peer(3)
  defer peer.close()
  let recipient = new_gossip_peer(7)
  defer recipient.close()
  assert_true(
    peer.seal_packet(
      gossip_op_pull,
      Bytes::make(gossip_max_body_bytes + 1, b'a')[:],
    )
    is None,
  )
  let own = recipient.seal_packet(gossip_op_pull, b""[:]).unwrap()
  let pull = peer.seal_packet(gossip_op_pull, b""[:]).unwrap()
  for pkt in [b"short", Bytes::make(60, b'\x00'), own, pull + b"x"] {
    recipient.handle_gossip_datagram(pkt[:], peer.local_addr(), 0UL, 100UL)
  }
  assert_true(recipient.sender_seqs.is_empty())
  assert_true(recipient.peers.is_empty())
  assert_eq(recipient.auth_failures(), 0UL)
  assert_true(accept_gossip_seq(None, 0UL) is None)
  let initial = accept_gossip_seq(None, 1UL)
  let next = accept_gossip_seq(initial, 65UL)
  assert_true(accept_gossip_seq(next, 1UL) is None)
  guard accept_gossip_seq(next, 2UL) is Some(win) else {
    fail("63-packet reordering must be accepted")
  }
  assert_true(accept_gossip_seq(Some(win), 2UL) is None)
  for i in 10..<1034 {
    recipient.sender_seqs[i.to_uint16()] = win
  }
  recipient.handle_gossip_datagram(pull[:], peer.local_addr(), 0UL, 100UL)
  assert_eq(recipient.replay_drops(), 1UL)
  assert_false(recipient.sender_seqs.contains(3))
  assert_true(recipient.store.upsert_node(lifecycle_node(12)))
  ignore(ClusterDirectory::sync(recipient, now_ms=1UL))
  assert_eq(recipient.sender_seqs.length(), 1)
  assert_true(recipient.sender_seqs.contains(12))
  recipient.handle_gossip_datagram(pull[:], peer.local_addr(), 1UL, 100UL)
  assert_true(recipient.sender_seqs.contains(3))
}

///|
async test "a saturated gossip directory keeps existing leases and accepts a later update after expiry" {
  let src = new_gossip_peer(3)
  defer src.close()
  let dst = {
    ..new_gossip_peer(7),
    store: ClusterStateStore::new(local_node=7, max_nodes=1, max_routes=1),
  }
  defer dst.close()
  let old = { ..lifecycle_node(5), lease_until_ms: 100UL, }
  let prior = { ..lifecycle_route(5), lease_until_ms: 100UL, }
  assert_true(dst.store.upsert_node(old))
  assert_true(dst.store.upsert_route(prior))
  let retry = async fn(now : UInt64) {
    for
      (op, body) in [
        (gossip_op_node_upsert, encode_node_record(lifecycle_node(3))),
        (gossip_op_route_upsert, encode_route_origin(lifecycle_route(3))),
      ] {
      let packet = src.seal_packet(op, body[:]).unwrap()
      dst.handle_gossip_datagram(packet[:], src.local_addr(), now, 500UL)
    }
  }
  retry(99UL)
  assert_eq(dst.store.nodes, [old])
  assert_eq(dst.store.routes, [prior])
  ignore(ClusterDirectory::sync(dst, now_ms=100UL))
  retry(101UL)
  assert_eq(dst.store.nodes.length(), 1)
  assert_eq(dst.store.nodes[0].node_id, 3)
  assert_eq(dst.store.routes.length(), 1)
  assert_eq(dst.store.routes[0].origin_node, 3)
  assert_eq(dst.store.routes[0].lease_until_ms, 601UL)
}

///|
async test "gossip pull advertises live entries once, ignores expired policy and fences node removal" {
  let src = new_gossip_peer(3)
  defer src.close()
  let dst = new_gossip_peer(7)
  defer dst.close()
  let request = async fn() {
    let p = dst.seal_packet(gossip_op_pull, b""[:]).unwrap()
    src.handle_gossip_datagram(p[:], dst.local_addr(), 50UL, 100UL)
  }
  // A local cache can contain records that do not fit the gossip wire
  // format. A bad entry must not truncate the rest of a resync.
  src.store.nodes.push({ ..lifecycle_node(4), mesh_addr: "x".repeat(1025), })
  src.store.routes.push({
    ..lifecycle_route(4),
    namespace_prefix: { parts: [], },
  })
  src.store.revocations.push({
    subject: "",
    revoke_below_gen: 4L,
    revision: 8UL,
    lease_until_ms: 0UL,
  })
  src.store.mutes.push({
    track: { ..snapshot_track, name: b"", },
    muted: true,
    revision: 7UL,
    lease_until_ms: 0UL,
  })
  assert_true(src.store.upsert_node(lifecycle_node(3)))
  assert_true(src.store.upsert_route(lifecycle_route(3)))
  for expiry in [0UL, 50UL] {
    let subject = if expiry == 0UL { "active" } else { "stale" }
    assert_true(
      src.store.upsert_revocation({
        subject,
        revoke_below_gen: 10L,
        revision: 2UL,
        lease_until_ms: expiry,
      }),
    )
    let track = if expiry == 0UL {
      snapshot_track
    } else {
      { ..snapshot_track, name: b"stale", }
    }
    assert_true(
      src.store.upsert_track_mute({
        track,
        muted: true,
        revision: 2UL,
        lease_until_ms: expiry,
      }),
    )
  }
  let first = src.tx_seq
  request()
  assert_eq(src.tx_seq - first, 4UL)
  request()
  assert_eq(src.tx_seq - first, 4UL)
  let remote : &ClusterDirectory = dst
  ignore(remote.sync(now_ms=60UL))
  assert_eq(remote.healthy_nodes(now_ms=60UL).length(), 1)
  assert_eq(remote.healthy_routes(exclude_node=7, now_ms=60UL).length(), 1)
  assert_eq(remote.lookup_revocation("active", now_ms=60UL), 10L)
  assert_eq(remote.lookup_revocation("stale", now_ms=60UL), 0L)
  assert_true(remote.is_track_muted_in_dir(snapshot_track, now_ms=60UL))
  for rev in [1UL, 3UL] {
    let body = Buffer()
    body.write_bytesview(b"\x00\x03"[:])
    write_u64_be(body, rev)
    let del = src
      .seal_packet(gossip_op_node_remove, body.to_bytes()[:])
      .unwrap()
    dst.handle_gossip_datagram(del[:], src.local_addr(), 61UL, 100UL)
    assert_eq(remote.get_node(3, now_ms=61UL) is Some(_), rev == 1UL)
  }
  assert_true(remote.healthy_routes(exclude_node=7, now_ms=61UL).is_empty())
  assert_eq(remote.lookup_revocation("active", now_ms=61UL), 10L)
}

///|
async test "gossip and standalone directories emit one unmute at expiry" {
  let peer = new_gossip_peer(3)
  defer peer.close()
  peer.add_peer(peer.local_addr())
  let dirs : Array[&ClusterDirectory] = [
    peer,
    StandaloneDirectory::new(local_node=3),
  ]
  for dir in dirs {
    write_remote_snapshot(dir)
    ignore(dir.sync(now_ms=5102UL))
    assert_eq(dir.lookup_revocation("attendee", now_ms=5102UL), 0L)
    assert_true(dir.is_track_muted_in_dir(snapshot_track, now_ms=5102UL))
    let changes = dir.sync(now_ms=5103UL)
    assert_true(changes is [TrackMuteChanged({ muted: false, .. })])
    assert_false(dir.is_track_muted_in_dir(snapshot_track, now_ms=5103UL))
    assert_true(dir.sync(now_ms=5104UL).is_empty())
  }
}

///|
async test "gossip saturates relative leases and coalesces rapid epoch changes" {
  let src = new_gossip_peer(3)
  defer src.close()
  let dst = new_gossip_peer(7)
  defer dst.close()
  let now = 0xFFFF_FFFF_FFFF_FFF0UL
  let deliver = async fn(op, body : Bytes) {
    let pkt = src.seal_packet(op, body[:]).unwrap()
    dst.handle_gossip_datagram(pkt[:], src.local_addr(), now, 100UL)
  }
  deliver(gossip_op_node_upsert, b"incomplete")
  assert_true(dst.store.nodes.is_empty())
  for epoch in [1UL, 2UL, 3UL] {
    deliver(
      gossip_op_node_upsert,
      encode_node_record({ ..lifecycle_node(3), node_epoch: epoch, }),
    )
  }
  assert_eq(dst.full_resync_count, 1UL)
  deliver(
    gossip_op_route_upsert,
    encode_route_origin({ ..lifecycle_route(3), origin_epoch: 3UL, }),
  )
  deliver(
    gossip_op_revoke_upsert,
    encode_subject_revocation({
      subject: "active",
      revoke_below_gen: 3L,
      revision: 2UL,
      lease_until_ms: 100UL,
    }),
  )
  deliver(
    gossip_op_mute_upsert,
    encode_track_mute_record({
      track: snapshot_track,
      muted: true,
      revision: 2UL,
      lease_until_ms: 100UL,
    }),
  )
  deliver(b'\xff', b"unknown")
  let end = 0xFFFF_FFFF_FFFF_FFFFUL
  assert_eq(dst.store.nodes[0].lease_until_ms, end)
  assert_eq(dst.store.routes[0].lease_until_ms, end)
  assert_eq(dst.store.revocations[0].lease_until_ms, end)
  assert_eq(dst.store.mutes[0].lease_until_ms, end)
  assert_true(dst.store.is_track_muted(snapshot_track, end - 1UL))
  assert_false(dst.store.is_track_muted(snapshot_track, end))
}

///|
test "equal-cost routes use the shorter path and exclude expired or unusable origins" {
  let own = lifecycle_route(1)
  let longer = { ..lifecycle_route(2), hop_path: [2, 8], }
  let shorter = lifecycle_route(3)
  let expired = { ..lifecycle_route(4), lease_until_ms: 2UL, }
  let dead = lifecycle_route(5)
  assert_false(can_accept_cascade_route_v2(1, own))
  assert_false(can_accept_cascade_route_v2(1, longer, max_hops=b'\x01'))
  assert_eq(
    rank_route_candidates(
      [own, longer, shorter, expired, dead],
      1,
      id => {
        let node = lifecycle_node(id)
        if id == 5 {
          Some({ ..node, status: Dead, })
        } else {
          Some(node)
        }
      },
      {},
      1UL,
      2UL,
    ),
    [shorter, longer],
  )
  let store = ClusterStateStore::new(local_node=1, max_policies=1)
  assert_true(store.upsert_node({ ..lifecycle_node(2), lease_until_ms: 3UL, }))
  assert_true(store.upsert_node(lifecycle_node(3)))
  assert_true(store.upsert_route(longer))
  assert_true(store.upsert_route(shorter))
  assert_eq(store.lookup_route_origins(snapshot_track.track_ns, 1, 3UL), [
    shorter,
  ])
  assert_true(store.delete_node(2))
  assert_eq(store.lookup_route_origins(snapshot_track.track_ns, 1, 4UL), [
    shorter,
  ])
  let mute : TrackMuteRecord = {
    track: snapshot_track,
    muted: true,
    revision: 1UL,
    lease_until_ms: 10UL,
  }
  assert_true(store.upsert_track_mute(mute))
  let failed = try {
    store.merge_remote_policies([], [mute, mute], true, 5UL)
    false
  } catch {
    WireMalformed(_) => true
    e => raise e
  }
  assert_true(failed)
  assert_true(store.is_track_muted(snapshot_track, 5UL))
  assert_eq(select_rendezvous_worker(snapshot_track, b'\x00'), b'\x00')
}
