///|
async test "Redis preserves explicit route and policy deadlines and saturates implicit leases" {
  let keys = [b"t:node:3", b"t:route:r", b"t:revoke:u", b"t:mute:m"]
  let secret = Bytes::make(32, b'k')
  let mut lease = 300UL
  with_redis_peer(
    args => {
      match args {
        [b"SCAN", ..] =>
          Some(b"*2\r\n$1\r\n0\r\n" + encode_resp_command(keys[:]))
        [b"MGET", ..] => {
          assert_eq(args[1:].to_owned(), keys)
          let records = [
            encode_node_record({ ..lifecycle_node(3), lease_until_ms: lease, }),
            encode_route_origin({ ..lifecycle_route(3), lease_until_ms: lease, }),
            encode_subject_revocation({
              subject: "user",
              revoke_below_gen: 4L,
              revision: 2UL,
              lease_until_ms: lease,
            }),
            encode_track_mute_record({
              track: snapshot_track,
              muted: true,
              revision: 2UL,
              lease_until_ms: lease,
            }),
          ]
          let values = records.map(v => seal_directory_value(secret[:], v[:]))
          Some(encode_resp_command(values[:]))
        }
        _ => fail("unexpected Redis request")
      }
    },
    endpoint => {
      let max = 0xFFFF_FFFF_FFFF_FFFFUL
      for (now_ms, deadline) in [(200UL, 300UL), (max - 10UL, max)] {
        let d = RedisDirectory::new(
          local_node=7,
          endpoint~,
          prefix="t",
          auth_secret=secret,
        )
        defer d.close()
        let reader : &ClusterDirectory = d
        ignore(reader.sync(now_ms~))
        assert_true(reader.policy_snapshot_complete())
        let last = deadline - 1UL
        assert_eq(
          reader.get_node(3, now_ms=last).unwrap().lease_until_ms,
          deadline,
        )
        assert_eq(
          reader.healthy_routes(exclude_node=7, now_ms=last).length(),
          1,
        )
        assert_eq(reader.lookup_revocation("user", now_ms=last), 4L)
        assert_true(reader.is_track_muted_in_dir(snapshot_track, now_ms=last))
        assert_true(reader.get_node(3, now_ms=deadline) is None)
        assert_true(
          reader.healthy_routes(exclude_node=7, now_ms=deadline).is_empty(),
        )
        assert_eq(reader.lookup_revocation("user", now_ms=deadline), 0L)
        assert_false(
          reader.is_track_muted_in_dir(snapshot_track, now_ms=deadline),
        )
        lease = 0UL
      }
    },
  )
}

///|
async test "Redis resolves a hostname once and drops a connection closed before AUTH completes" {
  let by_name = RedisDirectory::new(local_node=1, endpoint="localhost:6379")
  defer by_name.close()
  assert_true(by_name.resolved_addr is None)
  let addr = by_name.resolve_endpoint()
  assert_eq(addr.port(), 6379)
  assert_true(by_name.resolved_addr is Some(_))
  assert_eq(by_name.resolve_endpoint().to_string(), addr.to_string())
  let mut calls = 0
  with_redis_peer(
    args => {
      assert_eq(args, [b"AUTH", b"pw"])
      calls += 1
      None
    },
    endpoint => {
      let d = RedisDirectory::new(local_node=1, endpoint~, password="pw")
      defer d.close()
      let stopped = try {
        ignore(ClusterDirectory::sync(d, now_ms=1UL))
        false
      } catch {
        IoFailure(msg) => msg.contains("AUTH reply")
        e => raise e
      }
      assert_true(stopped)
      assert_eq(calls, 1)
      assert_true(d.conn is None)
    },
  )
}

///|
async test "gossip clock skew never consumes a valid sender sequence" {
  let sender = new_gossip_peer(3)
  defer sender.close()
  let receiver = new_gossip_peer(7)
  defer receiver.close()
  let packet = sender
    .seal_packet(
      gossip_op_node_upsert,
      encode_node_record(lifecycle_node(3))[:],
    )
    .unwrap()
  let now = @async.now()
  for offset in [-2L * gossip_max_clock_skew_ms, 2L * gossip_max_clock_skew_ms] {
    let body = Buffer()
    body.write_bytesview(packet[:15])
    write_u64_be(body, (now + offset).reinterpret_as_uint64())
    body.write_bytesview(packet[gossip_hdr_bytes:packet.length() - 32])
    let unsigned = body.to_bytes()
    let shifted = unsigned + hmac_sha256(sender.secret[:], unsigned[:])
    receiver.handle_gossip_datagram(shifted[:], sender.local_addr(), 1UL, 100UL)
    assert_true(receiver.sender_seqs.is_empty())
    assert_true(receiver.store.nodes.is_empty())
  }
  assert_eq(receiver.replay_drops(), 2UL)
  assert_eq(receiver.auth_failures(), 0UL)
  receiver.handle_gossip_datagram(packet[:], sender.local_addr(), 2UL, 100UL)
  assert_eq(receiver.store.nodes.length(), 1)
  assert_true(receiver.sender_seqs.contains(3))
}
