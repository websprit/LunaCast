///|
fn malformed_record(
  read : () -> Unit raise @cluster.ClusterError,
) -> Unit raise {
  let bad = try {
    read()
    false
  } catch {
    @cluster.WireMalformed(reason) => !reason.is_empty()
    e => raise e
  }
  assert_true(bad)
}

///|
fn invalid_record(write : () -> Unit raise @cluster.ClusterError) -> Unit raise {
  let bad = try {
    write()
    false
  } catch {
    @cluster.InvalidConfig(reason) => !reason.is_empty()
    e => raise e
  }
  assert_true(bad)
}

///|
fn modified_byte(raw : Bytes, index : Int32, byte : Byte) -> Bytes {
  Bytes::makei(raw.length(), i => if i == index { byte } else { raw[i] })
}

///|
let snapshot_node : @cluster.NodeRecord = {
  node_id: 2,
  public_uri: "https://node.test/moq",
  mesh_addr: "127.0.0.1:45000",
  worker_count: b'\x02',
  status: Healthy,
  revision: 3UL,
  lease_until_ms: 900UL,
  node_epoch: 4UL,
}

///|
let snapshot_route : @cluster.RouteOrigin = {
  namespace_prefix: { parts: [b"room", b"alpha"], },
  origin_node: 2,
  hop_count: b'\x01',
  revision: 3UL,
  lease_until_ms: 900UL,
  hop_path: [2],
  route_cost: 100U,
  origin_epoch: 4UL,
}

///|
let snapshot_mute : @cluster.TrackMuteRecord = {
  track: { track_ns: { parts: [b"room", b"alpha"], }, name: b"cam", },
  muted: true,
  revision: 3UL,
  lease_until_ms: 900UL,
}

///|
let snapshot_floor : @cluster.SubjectRevocation = {
  subject: "Zoë会🎥",
  revoke_below_gen: 3L,
  revision: 3UL,
  lease_until_ms: 900UL,
}

///|
test "cluster snapshot rejects incomplete node and route records and stale lengths" {
  let node = { ..snapshot_node, status: Dead, }
  let n = @cluster.encode_node_record(node)
  let r = @cluster.encode_route_origin(snapshot_route)
  assert_eq(@cluster.decode_node_record(n[:]), node)
  assert_eq(@cluster.decode_route_origin(r[:]), snapshot_route)
  for end in 0..<n.length() {
    malformed_record(() => ignore(@cluster.decode_node_record(n[:end])))
  }
  for end in 0..<r.length() {
    malformed_record(() => ignore(@cluster.decode_route_origin(r[:end])))
  }
  for (offset, value) in [(0, b'\x00'), (5, b'\xff'), (30, b'\xff'), (32, b'x')] {
    malformed_record(() => {
      ignore(@cluster.decode_node_record(modified_byte(n, offset, value)[:]))
    })
  }
  for offset in [0, 5, 34, 37] {
    malformed_record(() => {
      ignore(@cluster.decode_route_origin(modified_byte(r, offset, b'\xff')[:]))
    })
  }
  malformed_record(() => ignore(@cluster.decode_route_origin((r + b"!")[:])))
  invalid_record(() => {
    ignore(
      @cluster.encode_route_origin({
        ..snapshot_route,
        hop_path: Array::make(17, 2),
      }),
    )
  })
  invalid_record(() => {
    ignore(
      @cluster.encode_route_origin({
        ..snapshot_route,
        namespace_prefix: mk_ns([b""]),
      }),
    )
  })
  let long = String::make(1025, 'x')
  invalid_record(() => {
    ignore(@cluster.encode_node_record({ ..node, mesh_addr: long, }))
  })
  assert_true(@cluster.is_valid_cluster_public_uri(""))
  assert_false(@cluster.is_valid_cluster_public_uri("https://" + long))
  assert_false(@cluster.is_valid_cluster_public_uri("moqt://node\n"))
}

///|
test "cluster policy wire formats reject bad generation, flags, lengths and incomplete UTF-8" {
  let rev = @cluster.encode_subject_revocation(snapshot_floor)
  let muted = @cluster.encode_track_mute_record(snapshot_mute)
  assert_eq(@cluster.decode_subject_revocation(rev[:]), snapshot_floor)
  assert_eq(@cluster.decode_track_mute_record(muted[:]), snapshot_mute)
  for end in 0..<rev.length() {
    malformed_record(() => ignore(@cluster.decode_subject_revocation(rev[:end])))
  }
  for end in 0..<muted.length() {
    malformed_record(() => {
      ignore(@cluster.decode_track_mute_record(muted[:end]))
    })
  }
  for offset in [0, 2, 3, 20] {
    malformed_record(() => {
      ignore(
        @cluster.decode_track_mute_record(
          modified_byte(muted, offset, b'\xff')[:],
        ),
      )
    })
  }
  for offset in [0, 2, 26] {
    malformed_record(() => {
      ignore(
        @cluster.decode_subject_revocation(
          modified_byte(rev, offset, b'\xff')[:],
        ),
      )
    })
  }
  let store = @cluster.ClusterStateStore::new(local_node=1)
  for
    record in [
      { ..snapshot_floor, subject: "", },
      { ..snapshot_floor, revoke_below_gen: 0L, },
    ] {
    invalid_record(() => ignore(@cluster.encode_subject_revocation(record)))
    invalid_record(() => ignore(store.upsert_revocation(record)))
  }
  for
    track in [
      { ..snapshot_mute.track, name: b"", },
      { ..snapshot_mute.track, track_ns: mk_ns([]), },
      { ..snapshot_mute.track, track_ns: mk_ns([b""]), },
    ] {
    let record = { ..snapshot_mute, track, }
    invalid_record(() => ignore(@cluster.encode_track_mute_record(record)))
    if track.name.is_empty() || track.track_ns.parts.is_empty() {
      invalid_record(() => ignore(store.upsert_track_mute(record)))
    }
  }
  for
    bytes in [
      b"\xc3", b"\xc3!", b"\xe4", b"\xe4!\x80", b"\xf0", b"\xf0\x90\x80!",
    ] {
    malformed_record(() => ignore(@cluster.decode_utf8_strict(bytes[:])))
  }
}

///|
test "directory Base64 allows whitespace but rejects partial quartets and internal padding" {
  assert_eq(@cluster.base64_decode(" \n"), b"")
  assert_eq(@cluster.base64_decode("Y W\tJj\nZA=="), b"abcd")
  for
    raw in ["A", "?===", "AA=A", "AA==AA==", "AAA=AAAA", "AA!=", "A!AA", "AAA?"] {
    malformed_record(() => ignore(@cluster.base64_decode(raw[:])))
  }
}

///|
test "partial directory snapshots keep live entries, fence older epochs and enforce capacities" {
  let store = @cluster.ClusterStateStore::new(
    local_node=1,
    max_nodes=0,
    max_routes=0,
    max_policies=0,
    max_pending_deltas=1,
  )
  let n = snapshot_node
  let r = snapshot_route
  store.merge_partial_snapshot(
    [n, { ..n, node_id: 3, lease_until_ms: 1UL, }],
    [r, { ..r, origin_node: 3, lease_until_ms: 1UL, }],
    100UL,
  )
  assert_eq(store.healthy_nodes(100UL), [n])
  assert_eq(store.lookup_route_origins(r.namespace_prefix, 1, 100UL), [r])
  assert_false(store.upsert_node({ ..n, node_epoch: 0UL, }))
  assert_false(store.upsert_node({ ..n, revision: 2UL, }))
  assert_false(store.upsert_route({ ..r, revision: 2UL, }))
  assert_false(store.upsert_route({ ..r, namespace_prefix: mk_ns([]), }))
  assert_false(store.upsert_route({ ..r, hop_path: [1, 2], }))
  assert_false(store.delete_node(2, min_revision=2UL))
  assert_false(store.delete_route(r.namespace_prefix, 2, min_revision=2UL))
  invalid_record(() => ignore(store.upsert_node({ ..n, node_id: 0, })))
  invalid_record(() => {
    ignore(store.upsert_node({ ..n, public_uri: "http://node.test", }))
  })
  invalid_record(() => ignore(store.upsert_route({ ..r, origin_node: 0, })))
  let nodes_full = try {
    ignore(store.upsert_node({ ..n, node_id: 3, }))
    false
  } catch {
    @cluster.CapacityExceeded(_) => true
    e => raise e
  }
  assert_true(nodes_full)
  let routes_full = try {
    ignore(store.upsert_route({ ..r, namespace_prefix: mk_ns([b"overflow"]), }))
    false
  } catch {
    @cluster.CapacityExceeded(_) => true
    e => raise e
  }
  assert_true(routes_full)
  assert_true(store.upsert_route({ ..r, route_cost: 42U, revision: 4UL, }))
  assert_true(store.delete_node(2, min_revision=3UL))
  assert_true(
    store.lookup_route_origins(r.namespace_prefix, 1, 100UL).is_empty(),
  )
}

///|
test "bounded policy store rejects downgrades, evicts earliest finite leases and replays state after overflow" {
  let s = @cluster.ClusterStateStore::new(
    local_node=1,
    max_policies=2,
    max_pending_deltas=1,
  )
  let a = snapshot_floor
  let m = snapshot_mute
  assert_true(s.upsert_revocation(a))
  assert_false(s.upsert_revocation(a))
  assert_false(
    s.upsert_revocation({ ..a, revoke_below_gen: 2L, revision: 5UL, }),
  )
  assert_true(
    s.upsert_revocation({ ..a, revoke_below_gen: 5L, lease_until_ms: 500UL, }),
  )
  assert_eq(s.lookup_revocation(a.subject, 800UL), 5L)
  assert_false(
    s.upsert_revocation({
      ..a,
      revoke_below_gen: 5L,
      revision: 6UL,
      lease_until_ms: 0UL,
    }),
  )
  assert_eq(s.lookup_revocation(a.subject, 999UL), 5L)
  assert_true(s.upsert_track_mute(m))
  assert_false(s.upsert_track_mute(m))
  assert_false(s.upsert_track_mute({ ..m, revision: 2UL, muted: false, }))
  let mic = { ..m.track, name: b"mic", }
  let screen = { ..m.track, name: b"screen", }
  for (subject, track, expiry) in [("b", mic, 200UL), ("c", screen, 600UL)] {
    assert_true(s.upsert_revocation({ ..a, subject, lease_until_ms: expiry, }))
    assert_true(s.upsert_track_mute({ ..m, track, lease_until_ms: expiry, }))
  }
  assert_eq(s.lookup_revocation("b", 100UL), 0L)
  assert_eq(s.lookup_revocation("c", 100UL), 3L)
  assert_false(s.is_track_muted(mic, 100UL))
  assert_true(s.is_track_muted(screen, 100UL))
  assert_true(s.is_track_muted(m.track, 100UL))
  for revision in 4..<32 {
    assert_true(
      s.upsert_track_mute({
        ..m,
        revision: revision.to_uint64(),
        muted: revision % 2 == 1,
      }),
    )
  }
  assert_true(s.deltas_dropped() > 0UL)
  let deltas = s.take_deltas()
  assert_true(
    deltas.any(d => {
      d is SubjectRevoked(rec) &&
      rec.subject == a.subject &&
      rec.revoke_below_gen == 5L
    }),
  )
  assert_true(
    deltas.any(d => d is TrackMuteChanged(rec) && rec.track == screen),
  )
  assert_true(s.take_deltas().is_empty())
}

///|
async test "a late gossip peer receives live routes with original hop costs and remaining leases" {
  let secret = Bytes::make(32, b'\x53')
  let middle = @cluster.StaticGossipDirectory::bind(
    local_node=2,
    bind_addr="127.0.0.1:0",
    seed_peers=[],
    secret~,
  )
  defer middle.close()
  let address = middle.local_addr().to_string()
  let first = @cluster.StaticGossipDirectory::bind(
    local_node=1,
    bind_addr="127.0.0.1:0",
    seed_peers=[address],
    secret~,
  )
  defer first.close()
  let remote = mk_ns([b"room", b"remote"])
  let expired = mk_ns([b"room", b"expired"])
  for (prefix, ttl) in [(remote, 10000UL), (expired, 250UL)] {
    assert_true(
      as_dir(first).publish_route(
        {
          ..snapshot_route,
          namespace_prefix: prefix,
          origin_node: 1,
          hop_count: b'\x00',
          hop_path: [],
        },
        ttl_ms=ttl,
        now_ms=100UL,
      ),
    )
  }
  let mid = as_dir(middle)
  ignore(mid.sync(now_ms=100UL))
  assert_eq(
    mid.lookup_route_origins(remote, exclude_node=2, now_ms=100UL).length(),
    1,
  )
  assert_true(
    mid.publish_route(
      { ..snapshot_route, hop_count: b'\x00', hop_path: [], },
      ttl_ms=5000UL,
      now_ms=100UL,
    ),
  )
  let newcomer = @cluster.StaticGossipDirectory::bind(
    local_node=3,
    bind_addr="127.0.0.1:0",
    seed_peers=[address],
    secret~,
  )
  defer newcomer.close()
  let last = as_dir(newcomer)
  assert_true(last.healthy_routes(exclude_node=3, now_ms=1100UL).is_empty())
  newcomer.request_anti_entropy()
  ignore(mid.sync(now_ms=1100UL))
  ignore(last.sync(now_ms=1100UL))
  let lookup = fn(ns, now_ms) {
    last.lookup_route_origins(ns, exclude_node=3, now_ms~)
  }
  assert_true(lookup(expired, 1100UL).is_empty())
  guard lookup(remote, 1100UL) is [via] &&
    lookup(snapshot_route.namespace_prefix, 1100UL) is [direct] else {
    fail("missing a route after the late join")
  }
  assert_eq(via.origin_node, 1)
  assert_eq(via.hop_count, b'\x01')
  assert_eq(via.hop_path, [1, 2])
  assert_eq(via.lease_until_ms, 10100UL)
  assert_eq(direct.origin_node, 2)
  assert_eq(direct.hop_count, b'\x01')
  assert_eq(direct.hop_path, [2])
  assert_eq(direct.lease_until_ms, 5100UL)
  assert_true(lookup(remote, 10100UL).is_empty())
  assert_true(lookup(snapshot_route.namespace_prefix, 5100UL).is_empty())
}
