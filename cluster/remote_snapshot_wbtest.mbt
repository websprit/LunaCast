///|
let snapshot_track : @wire.FullTrackName = {
  track_ns: { parts: [b"live", b"303"], },
  name: b"camera",
}

///|
/// Run the same write and read assertions on independent directory backends.
async fn write_remote_snapshot(writer : &ClusterDirectory) -> Unit {
  let node : NodeRecord = {
    node_id: 3,
    public_uri: "https://edge3.example/moq",
    mesh_addr: "127.0.0.1:17003",
    worker_count: b'\x02',
    status: Healthy,
    revision: 1UL,
    lease_until_ms: 0UL,
    node_epoch: 9UL,
  }
  assert_true(writer.mark_node_draining(3, now_ms=1UL) is None)
  writer.register_or_renew_node(node, ttl_ms=0UL, now_ms=10UL)
  assert_true(
    writer.mark_node_draining(3, now_ms=20UL) is Some({ status: Draining, .. }),
  )
  writer.register_or_renew_node(
    { ..node, revision: 0UL, },
    ttl_ms=5000UL,
    now_ms=100UL,
  )
  let route : RouteOrigin = {
    namespace_prefix: snapshot_track.track_ns,
    origin_node: 3,
    hop_count: b'\x00',
    revision: 7UL,
    lease_until_ms: 0UL,
    hop_path: [],
    route_cost: 12U,
    origin_epoch: 9UL,
  }
  assert_false(
    writer.publish_route(
      { ..route, namespace_prefix: { parts: [b"."], }, },
      ttl_ms=0UL,
      now_ms=100UL,
    ),
  )
  assert_true(writer.publish_route(route, ttl_ms=0UL, now_ms=100UL))
  let floor : SubjectRevocation = {
    subject: "attendee",
    revoke_below_gen: 8L,
    revision: 1UL,
    lease_until_ms: 0UL,
  }
  assert_true(writer.publish_revocation(floor, ttl_ms=5000UL, now_ms=100UL))
  // The newest revision may renew the floor but may never lower it.
  ignore(
    writer.publish_revocation(
      { ..floor, revision: 0UL, revoke_below_gen: 3L, },
      ttl_ms=5000UL,
      now_ms=101UL,
    ),
  )
  assert_eq(writer.lookup_revocation("attendee", now_ms=101UL), 8L)
  let mute : TrackMuteRecord = {
    track: snapshot_track,
    muted: false,
    revision: 1UL,
    lease_until_ms: 0UL,
  }
  ignore(writer.publish_track_mute(mute, ttl_ms=5000UL, now_ms=102UL))
  assert_true(
    writer.publish_track_mute(
      { ..mute, revision: 0UL, muted: true, },
      ttl_ms=5000UL,
      now_ms=103UL,
    ),
  )
  assert_true(writer.is_track_muted_in_dir(snapshot_track, now_ms=104UL))
}

///|
async fn check_remote_snapshot(reader : &ClusterDirectory) -> Unit {
  let now_ms = 200UL
  let deltas = reader.sync(now_ms~)
  assert_true(reader.policy_snapshot_complete())
  assert_eq(deltas.length(), 4)
  assert_eq(reader.healthy_nodes(now_ms~).length(), 1)
  assert_eq(reader.healthy_routes(exclude_node=7, now_ms~).length(), 1)
  assert_true(
    reader.get_node(3, now_ms~)
    is Some({ status: Healthy, node_epoch: 9UL, .. }),
  )
  assert_eq(
    reader.pick_goaway_uri(draining_node=7, session_seed=3UL, now_ms~),
    Some("https://edge3.example/moq"),
  )
  assert_eq(
    reader.lookup_sub_namespaces({ parts: [b"live"], }, exclude_node=7, now_ms~),
    [snapshot_track.track_ns],
  )
  assert_eq(
    reader
    .lookup_route_origins(snapshot_track.track_ns, exclude_node=7, now_ms~)
    .length(),
    1,
  )
  assert_eq(reader.lookup_revocation("attendee", now_ms~), 8L)
  assert_true(reader.is_track_muted_in_dir(snapshot_track, now_ms~))
  let end = now_ms + default_policy_ttl_ms
  assert_eq(reader.lookup_revocation("attendee", now_ms=end - 1UL), 8L)
  assert_false(reader.is_track_muted_in_dir(snapshot_track, now_ms=end))
  assert_eq(reader.lookup_revocation("attendee", now_ms=end), 0L)
}

///|
async test "Redis pages a signed snapshot, batches reads and retains state through a partial scan" {
  let values : Map[Bytes, Bytes] = Map([])
  let batch_sizes : Array[Int32] = []
  let mut scan_mode = 0
  let mut drain_ttl = b""
  let mut pages = 0
  with_redis_peer(
    args => {
      match args {
        [b"SET", key, data, ..] => {
          if key == b"t:node:3" && args.length() == 5 {
            assert_eq(args[3], b"PX")
            drain_ttl = args[4]
          }
          values[key] = data
          Some(b"+OK\r\n")
        }
        [b"SCAN", cursor, b"MATCH", b"t:*", b"COUNT", b"256"] => {
          pages += 1
          match scan_mode {
            1 => Some(b"+OK\r\n")
            2 => Some(b"*2\r\n$1\r\n0\r\n*1\r\n$-1\r\n")
            _ =>
              if cursor == b"0" {
                let keys = Array::makei(129, i => {
                  string_to_utf8_bytes("t:absent:\{i}")
                })
                Some(b"*2\r\n$1\r\n9\r\n" + encode_resp_command(keys[:]))
              } else {
                assert_eq(cursor, b"9")
                Some(
                  b"*2\r\n$1\r\n0\r\n" +
                  encode_resp_command(values.keys().to_array()[:]),
                )
              }
          }
        }
        [b"MGET", ..] => {
          if scan_mode == 3 {
            return Some(b"*0\r\n")
          }
          let count = args.length() - 1
          batch_sizes.push(count)
          let buf = Buffer()
          buf.write_string_utf8("*\{count}\r\n")
          for key in args[1:] {
            match values.get(key) {
              None => buf.write_bytesview(b"$-1\r\n"[:])
              Some(data) => {
                buf.write_string_utf8("$\{data.length()}\r\n")
                buf.write_bytesview(data[:])
                buf.write_bytesview(b"\r\n"[:])
              }
            }
          }
          Some(buf.to_bytes())
        }
        [b"DEL", ..] => {
          for key in args[1:] {
            values.remove(key)
          }
          Some(b":1\r\n")
        }
        _ => fail("unexpected Redis command")
      }
    },
    endpoint => {
      let secret = b"directory-fixture"
      let w = RedisDirectory::new(
        local_node=3,
        endpoint~,
        prefix="t",
        auth_secret=secret,
      )
      defer w.close()
      let writer : &ClusterDirectory = w
      let r = RedisDirectory::new(
        local_node=7,
        endpoint~,
        prefix="t",
        auth_secret=secret,
      )
      defer r.close()
      let reader : &ClusterDirectory = r
      write_remote_snapshot(writer)
      assert_eq(values.length(), 4)
      for
        k in [b"t:node:x", b"t:route:x", b"t:revoke:x", b"t:mute:x", b"t:\xff"] {
        values[k] = b"not a directory record"
      }
      values[b"t:revoke:bad"] = seal_directory_value(secret[:], b"bad"[:])
      values[b"t:mute:bad"] = seal_directory_value(secret[:], b"bad"[:])
      check_remote_snapshot(reader)
      assert_eq(pages, 2)
      assert_eq(batch_sizes, [128, 12])
      for mode in 1..<4 {
        scan_mode = mode
        let failed = try {
          ignore(reader.sync(now_ms=210UL))
          false
        } catch {
          WireMalformed(_) => true
          e => raise e
        }
        assert_true(failed)
        assert_false(reader.policy_snapshot_complete())
        assert_true(reader.get_node(3, now_ms=210UL) is Some(_))
        assert_true(reader.is_track_muted_in_dir(snapshot_track, now_ms=210UL))
      }
      scan_mode = 0
      assert_true(
        writer.mark_node_draining(3, now_ms=300UL)
        is Some({ status: Draining, .. }),
      )
      assert_eq(drain_ttl, b"4800")
      ignore(reader.sync(now_ms=301UL))
      assert_true(
        reader.get_node(3, now_ms=301UL) is Some({ status: Draining, .. }),
      )
      assert_eq(reader.full_resync_count(), 1UL)
      writer.remove_node(3)
      ignore(reader.sync(now_ms=302UL))
      assert_true(reader.get_node(3, now_ms=302UL) is None)
      assert_true(
        reader
        .lookup_sub_namespaces({ parts: [], }, exclude_node=7, now_ms=302UL)
        .is_empty(),
      )
      assert_eq(reader.lookup_revocation("attendee", now_ms=302UL), 8L)
      assert_true(reader.is_track_muted_in_dir(snapshot_track, now_ms=302UL))
      values.clear()
      let delta = reader.sync(now_ms=303UL)
      assert_true(delta is [TrackMuteChanged({ muted: false, .. })])
      assert_eq(reader.lookup_revocation("attendee", now_ms=303UL), 0L)
      assert_false(reader.is_track_muted_in_dir(snapshot_track, now_ms=303UL))
    },
  )
}
