///|
async test "a reset mesh object cannot complete a later subgroup or consume its FIN" {
  let relay = @relay.RelayEngine::new()
  let peer = relay.add_peer().unwrap()
  let c = mesh_node()
  setup_mesh(c)
  c.step(relay, peer, 1_000L)
  let tr = mesh_track(b"camera")
  assert_true(c.subscribe_track(1, tr))
  c.step(relay, peer, 2_000L)
  accept_mesh(c, 0UL, 7UL)
  c.step(relay, peer, 3_000L)
  let unit = fn(gid : UInt64, length : Int32) -> Bytes raise {
    let writer = @wire.SubgroupWriter::new({
      has_properties: true,
      subgroup_id_mode: Zero,
      end_of_group: true,
      default_priority: false,
      first_object: true,
      track_alias: 7UL,
      group_id: gid,
      subgroup_id: 0UL,
      priority: b'\x80',
    })
    let buf = Buffer()
    writer.write_header(buf)
    writer.write_object_prefix(buf, 0UL, b""[:], length)
    buf.write_byte(b'x')
    buf.to_bytes()
  }
  let broken = unit(1UL, 4)
  mesh_input(c, 7UL, broken)
  c.step(relay, peer, 4_000L)
  assert_eq(c.moqt.active_data_streams(), 1)
  assert_true(relay.latest_cached_object(tr) is None)
  c.quic_cli.events.push(Reset(7UL, @wire.reset_delivery_timeout))
  c.quic_cli.events.push(Readable(7UL))
  mesh_input(c, 11UL, unit(2UL, 1), fin=true)
  let groups = []
  let finished = []
  c.step(
    relay,
    peer,
    5_000L,
    on_ingested=(_, obj) => groups.push(obj.group_id),
    on_subgroup_finished=(_, gid, _, _) => finished.push(gid),
  )
  assert_eq(groups, [2UL])
  assert_eq(finished, [2UL])
  assert_eq(c.moqt.active_data_streams(), 0)
  assert_eq(relay.latest_cached_object(tr, now_ms=5UL), Some((2UL, 0UL, b"x")))
  assert_true(c.is_established())
}

///|
async test "mesh rejects exhausted pull slots and refunds the last slot during QUIC shutdown" {
  let relay = @relay.RelayEngine::new()
  let peer = relay.add_peer().unwrap()
  let c = { ..mesh_node(), pull_table: MeshPullTable::new(max_entries=1), }
  setup_mesh(c)
  c.step(relay, peer, 1_000L)
  let audio = mesh_track(b"microphone")
  let video = mesh_track(b"camera")
  assert_true(c.subscribe_track(1, audio))
  assert_false(c.subscribe_track(1, video))
  assert_true(c.subscribe_track(1, audio))
  assert_false(c.unsubscribe_track(1, audio, relay, peer))
  assert_true(c.unsubscribe_track(1, audio, relay, peer))
  assert_eq(c.pull_table.length(), 0)
  c.quic_cli.close(0UL, b"", 2_000L)
  assert_false(c.subscribe_track(1, video))
  assert_eq(c.pull_table.length(), 0)
  assert_true(c.pending_subs.is_empty())
}
