///|
/// Feed a whole request stream through the authenticated listener and join
/// the reader before checking state. EOF on the sending side ends the loop.
async fn dispatch_l2_frames(
  worker : WorkerRuntime,
  ctx : WorkerRunCtx,
  sender : Byte,
  frames : Array[(Byte, UInt32, Bytes)],
  on_drain~ : (String) -> Unit = _ => (),
) -> Unit {
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let rx = group.spawn(() => {
        let (tcp, _) = listener.accept()
        defer tcp.close()
        worker.handle_l2_loop_conn(ctx, tcp, on_drain)
      })
      let tx = @socket.Tcp::connect(listener.addr)
      defer tx.close()
      let remote = @cascade.perform_loop_client_handshake(
        tx,
        sender,
        effective_l2_secret(worker.cfg)[:],
      )
      assert_eq(remote, worker.cfg.worker_slot)
      let out = Buffer()
      for (op, slot, body) in frames {
        let frame = encode_l2_ctrl_frame(op, slot, body[:]).unwrap()
        out.write_bytesview(frame[:])
      }
      tx.write(out.to_bytes())
      tx.close()
      rx.wait()
    })
  })
}

///|
async test "only the supervisor installs siblings and only approved senders can request a worker drain" {
  let worker = fetch_test_worker(b'\x01')
  let ctx = new_mirror_ctx()
  let drains : Array[String] = []
  let table = b"0@127.0.0.1:9000,1@127.0.0.1:9001,2@127.0.0.1:9002"
  let frames = [
    (@cascade.loop_op_set_siblings, 255U, table),
    (@cascade.loop_op_drain_goaway, 255U, b"moqt://relay.example:443"),
  ]
  dispatch_l2_frames(worker, ctx, b'\x02', frames, on_drain=u => drains.push(u))
  assert_false(worker.is_draining())
  assert_true(worker.sibling_loops.is_empty())
  dispatch_l2_frames(
    worker,
    ctx,
    b'\xff',
    [
      (@cascade.loop_op_set_siblings, 255U, b"broken"),
      (@cascade.loop_op_drain_goaway, 255U, b"not a URI"),
    ],
    on_drain=u => drains.push(u),
  )
  assert_true(drains.is_empty() && worker.sibling_loops.is_empty())
  dispatch_l2_frames(worker, ctx, b'\xff', frames, on_drain=u => drains.push(u))
  assert_eq(worker.sibling_loops, [
    (b'\x00', "127.0.0.1:9000"),
    (b'\x02', "127.0.0.1:9002"),
  ])
  assert_eq(drains, ["moqt://relay.example:443"])
  assert_true(worker.is_draining())
}

///|
async test "L2 announcements honor reserved namespaces, retain other owners and cancel only a matching sink" {
  let worker = fetch_test_worker(b'\x01')
  let ctx = new_mirror_ctx()
  let ns : @wire.TrackNamespace = { parts: [b"room", b"studio"], }
  let reserved : @wire.TrackNamespace = { parts: [b"lunacast", b"v1"], }
  let name = encode_ns_body(ns).unwrap()
  let system_name = encode_ns_body(reserved).unwrap()
  let owner = worker.relay.add_peer().unwrap()
  let claim = announcement_body(owner, name)
  let reply = announcement_body(
    owner,
    @cascade.encode_track_name_body(repair_test_track),
  )
  let sink = add_test_sink(worker)
  dispatch_l2_frames(worker, ctx, b'\x02', [
    (loop_op_announce_owner, 0U, b"\xff"),
    (loop_op_announce_owner, owner.key.idx.reinterpret_as_uint(), claim),
    (loop_op_announce_match, owner.key.idx.reinterpret_as_uint(), reply),
    (@cascade.loop_op_pub_ns, 0U, system_name),
    (@cascade.loop_op_unsub_track, sink.track_slot + 1U, b""),
  ])
  assert_true(worker.has_any_sibling_ns(ns))
  assert_false(worker.has_any_sibling_ns(reserved))
  assert_true(sink.active)
  dispatch_l2_frames(worker, ctx, b'\x00', [
    (@cascade.loop_op_pub_ns, 0U, name),
    (@cascade.loop_op_pub_ns, 0U, system_name),
    (@cascade.loop_op_unsub_track, sink.track_slot, b""),
  ])
  assert_true(sink.active && worker.has_any_sibling_ns(reserved))
  dispatch_l2_frames(worker, ctx, b'\x02', [
    (@cascade.loop_op_unpub_ns, 0U, name),
    (@cascade.loop_op_unpub_ns, 0U, system_name),
    (@cascade.loop_op_unsub_track, sink.track_slot, b""),
  ])
  assert_false(sink.active)
  assert_eq(pop_sink_frames(sink), [b""])
  assert_true(worker.has_any_sibling_ns(ns))
  assert_true(worker.has_any_sibling_ns(reserved))
  dispatch_l2_frames(worker, ctx, b'\x00', [
    (@cascade.loop_op_unpub_ns, 0U, name),
    (@cascade.loop_op_unpub_ns, 0U, system_name),
  ])
  assert_false(worker.has_any_sibling_ns(ns))
  assert_false(worker.has_any_sibling_ns(reserved))
}

///|
async test "the directory mirror applies withdrawals from slot zero only" {
  let worker = fetch_test_worker(b'\x01')
  let ctx = new_mirror_ctx()
  let ns : @wire.TrackNamespace = { parts: [b"live", b"news"], }
  let node = @cluster.encode_node_record({
    node_id: 2,
    public_uri: "moqt://example.org:443",
    mesh_addr: "127.0.0.1:4488",
    worker_count: b'\x01',
    status: Healthy,
    revision: 1UL,
    lease_until_ms: 0UL,
    node_epoch: 1UL,
  })
  let route = @cluster.encode_route_origin({
    namespace_prefix: ns,
    origin_node: 2,
    hop_path: [2],
    hop_count: b'\x00',
    revision: 1UL,
    lease_until_ms: 0UL,
    route_cost: 1U,
    origin_epoch: 1UL,
  })
  let withdraw = (
    @cascade.loop_op_dir_route_withdraw,
    2U,
    encode_ns_body(ns).unwrap(),
  )
  let remove = (@cascade.loop_op_dir_node_remove, 2U, b"")
  dispatch_l2_frames(worker, ctx, b'\x00', [
    (@cascade.loop_op_dir_node_upsert, 2U, node),
    (@cascade.loop_op_dir_route_upsert, 2U, route),
  ])
  dispatch_l2_frames(worker, ctx, b'\x02', [withdraw, remove])
  assert_eq(
    ctx.dir.lookup_route_origins(ns, exclude_node=1, now_ms=0UL).length(),
    1,
  )
  assert_true(ctx.dir.get_node(2, now_ms=0UL) is Some(_))
  dispatch_l2_frames(worker, ctx, b'\x00', [withdraw])
  assert_true(
    ctx.dir.lookup_route_origins(ns, exclude_node=1, now_ms=0UL).is_empty(),
  )
  assert_true(ctx.dir.get_node(2, now_ms=0UL) is Some(_))
  dispatch_l2_frames(worker, ctx, b'\x00', [remove])
  assert_true(ctx.dir.get_node(2, now_ms=0UL) is None)
}

///|
async test "sibling FETCH on an unowned track returns a bounded refusal and releases its slot" {
  let worker = fetch_test_worker(b'\x01')
  let ctx = new_mirror_ctx()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let rx = group.spawn(() => {
        let (tcp, _) = listener.accept()
        defer tcp.close()
        worker.handle_l2_loop_conn(ctx, tcp, _ => ())
      })
      let tx = @socket.Tcp::connect(listener.addr)
      defer tx.close()
      ignore(
        @cascade.perform_loop_client_handshake(
          tx,
          b'\x02',
          effective_l2_secret(worker.cfg)[:],
        ),
      )
      let query = fetch_test_query()
      tx.write(query.sibling_request())
      let answer = read_sibling_fetch_reply(tx, query.request_id)
      assert_true(
        answer is Refused(code, _) && code == @wire.req_err_does_not_exist,
      )
      rx.wait()
      assert_eq(worker.sibling_fetches.inbound, 0)
    })
  })
}
