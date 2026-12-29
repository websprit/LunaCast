///|
async fn open_loop_viewer(
  owner : WorkerRuntime,
  addr : @socket.Addr,
  slot~ : Byte = b'\x02',
) -> @socket.Tcp {
  let tcp = @socket.Tcp::connect(addr)
  errdefer tcp.close()
  let remote = @cascade.perform_loop_client_handshake(
    tcp,
    slot,
    effective_l2_secret(owner.cfg)[:],
  )
  assert_eq(remote, owner.cfg.worker_slot)
  tcp
}

///|
async test "only authenticated workers with a valid track and a free sink can start an L2 stream" {
  let owner = fetch_test_worker(b'\x01')
  let ctx = new_mirror_ctx()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let request = sibling_request_frame(repair_test_track, 9U, false)
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(no_wait=true, () => {
        owner.run_l2_loop_server(ctx, listener, _ => ())
      })
      {
        let unauthenticated = @socket.Tcp::connect(listener.addr)
        unauthenticated.close()
      }
      let invalid = encode_l2_ctrl_frame(@cascade.loop_op_sub_track, 9U, b""[:]).unwrap()
      for
        (slot, count, frame) in [
          (b'\xff', 0, request),
          (b'\x02', 0, invalid),
          (b'\x02', max_sibling_sinks, request),
        ] {
        owner.sibling_sink_count = count
        let tcp = open_loop_viewer(owner, listener.addr, slot~)
        defer tcp.close()
        tcp.write(frame)
        assert_true(tcp.read_some() is None)
        assert_true(owner.sibling_sinks.is_empty())
        assert_eq(owner.sibling_sink_count, count)
      }
      owner.sibling_sink_count = 0
      let tcp = open_loop_viewer(owner, listener.addr)
      defer tcp.close()
      tcp.write(request)
      let (ack, props, body) = @cascade.read_loop_frame(tcp)
      assert_eq(ack.op, @cascade.loop_op_sub_track)
      assert_eq(ack.track_slot, 9U)
      assert_eq(ack.flags, b'\x00')
      assert_eq(ack.group_id, 0UL)
      assert_true(props.is_empty() && body.is_empty())
      assert_true(tcp.read_some() is None)
      assert_eq(owner.sibling_sink_count, 0)
      assert_true(owner.sibling_sinks.is_empty())
    })
  })
}

///|
async test "L2 detaches one of two viewers on the same track without interrupting the other's FIN" {
  let owner = fetch_test_worker(b'\x01')
  let ctx = new_mirror_ctx()
  let source = owner.relay.add_peer().unwrap()
  let track = repair_test_track
  let key = @relay.encode_track_key(track)
  assert_true(
    owner.relay.register_publisher(source, track, 9UL, kind=Video) is Some(_),
  )
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(no_wait=true, () => {
        owner.run_l2_loop_server(ctx, listener, _ => ())
      })
      let a = open_loop_viewer(owner, listener.addr)
      defer a.close()
      let b = open_loop_viewer(owner, listener.addr)
      defer b.close()
      for (tcp, slot) in [(a, 12U), (b, 13U)] {
        tcp.write(sibling_request_frame(track, slot, false))
        let (ack, _, _) = @cascade.read_loop_frame(tcp)
        assert_eq(ack.track_slot, slot)
        assert_eq(ack.flags, b'\x01')
      }
      assert_eq(owner.sibling_sink_count, 2)
      a.write(
        encode_l2_ctrl_frame(@cascade.loop_op_unsub_track, 12U, b""[:]).unwrap(),
      )
      assert_true(a.read_some() is None)
      assert_eq(owner.sibling_sinks[key].length(), 1)
      assert_eq(owner.sibling_sinks[key][0].track_slot, 13U)
      owner.broadcast_subgroup_ctl_to_sinks(
        track, @cascade.loop_op_subgroup_fin, 42UL, 2UL, true,
      )
      let (fin, _, _) = @cascade.read_loop_frame(b)
      assert_eq(fin.op, @cascade.loop_op_subgroup_fin)
      assert_eq(fin.track_slot, 13U)
      assert_eq(fin.group_id, 42UL)
      assert_eq(fin.subgroup_id, 2U)
      b.write(
        encode_l2_ctrl_frame(@cascade.loop_op_unsub_track, 13U, b""[:]).unwrap(),
      )
      assert_true(b.read_some() is None)
      assert_true(owner.sibling_sinks.is_empty())
      assert_eq(owner.sibling_sink_count, 0)
    })
  })
}
