///|
async test "catalog inbox admits authenticated current incarnations once and is disabled by default" {
  let secret = Bytes::make(32, b'\x56')
  let bind = async fn(id : UInt16, key : Bytes, enabled : Bool) {
    StaticGossipDirectory::bind(
      local_node=id,
      bind_addr="127.0.0.1:0",
      seed_peers=[],
      secret=key,
      room_catalog=enabled,
    )
  }
  let peer = bind(2, secret, true)
  defer peer.close()
  let wrong_key = bind(2, Bytes::make(32, b'\x42'), true)
  defer wrong_key.close()
  let recipient = bind(1, secret, true)
  defer recipient.close()
  let disabled = StaticGossipDirectory::bind(
    local_node=3,
    bind_addr="127.0.0.1:0",
    seed_peers=[],
    secret~,
  )
  defer disabled.close()
  let frame = fn(d : StaticGossipDirectory, epoch : UInt64) {
    let body = Buffer()
    write_u64_be(body, epoch)
    body.write_bytesview(b"visible-tracks"[:])
    d.seal_packet(gossip_op_room_snapshot, body.to_bytes()[:]).unwrap()
  }
  let deliver = async fn(target : StaticGossipDirectory, data : Bytes) {
    target.handle_gossip_datagram(
      data[:],
      peer.local_addr(),
      10UL,
      default_lease_ttl_ms,
    )
  }
  deliver(recipient, frame(peer, 7UL))
  assert_true(recipient.take_room_snapshots().is_empty())
  for d in [disabled, recipient] {
    ignore(
      d.store.upsert_node({
        node_id: 2,
        public_uri: "moqt://localhost:4433",
        mesh_addr: "127.0.0.1:4434",
        worker_count: b'\x01',
        status: Healthy,
        revision: 1UL,
        lease_until_ms: 100UL,
        node_epoch: 7UL,
      }),
    )
  }
  deliver(recipient, frame(wrong_key, 7UL))
  deliver(recipient, frame(peer, 6UL))
  let valid = frame(peer, 7UL)
  deliver(disabled, valid)
  deliver(recipient, valid)
  deliver(recipient, valid)
  assert_true(disabled.take_room_snapshots().is_empty())
  let result = recipient.take_room_snapshots()
  assert_eq(result.length(), 1)
  assert_eq(result[0].node_id, 2)
  assert_eq(result[0].node_epoch, 7UL)
  assert_eq(result[0].payload, b"visible-tracks")
  assert_true(recipient.take_room_snapshots().is_empty())
  assert_eq(recipient.auth_failures(), 1UL)
  assert_eq(recipient.replay_drops(), 1UL)
}
