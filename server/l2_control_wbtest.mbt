///|
async test "L2 control evicts stalled writers, backs off, and releases the lock on cancellation" {
  let cfg = LunaCastConfig::default().with_overrides(
    workers=2,
    cluster_secret=Bytes::make(32, b'\x51'),
    allow_unauthenticated=true,
  )
  let sender = WorkerRuntime::new(cfg)
  defer sender.close_l2_ctrl_conns()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let addr = listener.addr.to_string()
  let mut handshakes = 0
  let ping = encode_l2_ctrl_frame(@cascade.loop_op_ping, 0U, b""[:]).unwrap()
  // Exceed the loopback send buffer while the authenticated peer stops reading.
  let batch = Bytes::make(16 * 1024 * 1024, b'\x00')
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      listener.run_forever(
        (tcp, _) => {
          ignore(
            @cascade.perform_loop_server_handshake(
              tcp,
              b'\x01',
              effective_l2_secret(cfg)[:],
            ),
          )
          handshakes += 1
          @async.sleep(10_000)
        },
        allow_failure=false,
      )
    })
    assert_true(sender.write_l2_ctrl_frames(addr, ping))
    assert_true(sender.l2_ctrl_conns.contains(addr))
    let result = @async.with_timeout_opt(5000, () => {
      // Fill OS loopback send/receive buffers (Windows autotuning can buffer >16 MiB
      // before applying backpressure) until the stalled write times out and evicts.
      let mut ok = true
      for _ in 0..<16 {
        ok = sender.write_l2_ctrl_frames(addr, batch)
        if !ok {
          break
        }
      }
      ok
    })
    assert_eq(result, Some(false))
    assert_false(sender.l2_ctrl_conns.contains(addr))
    for _ in 0..<20 {
      assert_false(sender.write_l2_ctrl_frames(addr, ping))
    }
    assert_eq(handshakes, 1)
    // Skip the remainder of the backoff. The next send must re-authenticate.
    sender.l2_ctrl_locks[addr].retry_us = 0L
    assert_true(sender.write_l2_ctrl_frames(addr, ping))
    assert_eq(handshakes, 2)
    let cancelled = @async.with_timeout_opt(20, () => {
      while sender.write_l2_ctrl_frames(addr, batch) {
        continue
      }
    })
    assert_true(cancelled is None)
    assert_false(sender.l2_ctrl_conns.contains(addr))
    let recovered = @async.with_timeout_opt(3000, () => {
      sender.write_l2_ctrl_frames(addr, ping)
    })
    assert_eq(recovered, Some(true))
    assert_eq(handshakes, 3)
  })
}

///|
async test "L2 control sends one-shot policy, room and drain broadcasts through backoff in order" {
  let cfg = LunaCastConfig::default().with_overrides(
    workers=2,
    cluster_secret=Bytes::make(32, b'\x52'),
    allow_unauthenticated=true,
  )
  let sender = WorkerRuntime::new(cfg)
  defer sender.close_l2_ctrl_conns()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let addr = listener.addr.to_string()
  sender.register_sibling_loop(b'\x01', addr)
  let ping = encode_l2_ctrl_frame(@cascade.loop_op_ping, 0U, b""[:]).unwrap()
  let updates = [
    @cascade.loop_op_auth_revoke, @cascade.loop_op_track_mute, @cascade.loop_op_room_sync,
    @cascade.loop_op_drain_goaway,
  ]
  let received : Array[Byte] = []
  let mut accepts = 0
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      listener.run_forever(
        (tcp, _) => {
          accepts += 1
          if accepts == 1 {
            // Simulate a peer restarting before the first handshake.
            return
          }
          ignore(
            @cascade.perform_loop_server_handshake(
              tcp,
              b'\x01',
              effective_l2_secret(cfg)[:],
            ),
          )
          for _ in 0..<(updates.length() + 1) {
            let (hdr, _, _) = @cascade.read_loop_frame(tcp)
            received.push(hdr.op)
          }
        },
        allow_failure=false,
      )
    })
    assert_false(sender.write_l2_ctrl_frames(addr, ping))
    let slot = sender.l2_ctrl_locks[addr]
    assert_true(slot.retry_us > 0L)
    for op in updates {
      // Hold the retry deadline open for each case, even on slow CI hosts.
      slot.retry_us = slot.clock.now_us() + 30_000_000L
      assert_false(sender.write_l2_ctrl_frames(addr, ping))
      sender.broadcast_to_siblings(op, b"control"[:])
      assert_eq(slot.retry_us, 0L)
      assert_true(sender.l2_ctrl_conns.contains(addr))
    }
    assert_true(sender.write_l2_ctrl_frames(addr, ping))
    for _ in 0..<500 {
      if received.length() == updates.length() + 1 {
        break
      }
      @async.sleep(2)
    }
    assert_eq(accepts, 2)
    assert_eq(received, [..updates, @cascade.loop_op_ping])
    // Re-sending the same table preserves the idle connection. A replacement
    // at a new endpoint must never inherit the old socket or retry deadline.
    sender.register_sibling_loop(b'\x01', addr)
    assert_true(sender.l2_ctrl_conns.contains(addr))
    let next = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
    defer next.close()
    sender.register_sibling_loop(b'\x01', next.addr.to_string())
    assert_false(sender.l2_ctrl_conns.contains(addr))
    assert_false(sender.l2_ctrl_locks.contains(addr))
    assert_eq(sender.pending_sibling_resync[b'\x01'], next.addr.to_string())
  })
}

///|
async test "L2 restart replay retries current policy after a failed handshake" {
  let cfg = LunaCastConfig::default().with_overrides(
    workers=2,
    cluster_secret=Bytes::make(32, b'\x59'),
    allow_unauthenticated=true,
  )
  let sender = WorkerRuntime::new(cfg)
  defer sender.close_l2_ctrl_conns()
  let receiver = WorkerRuntime::new(cfg.with_overrides(worker_slot=b'\x01'))
  let ctx = new_mirror_ctx()
  let target = new_mirror_ctx()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let addr = listener.addr.to_string()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"meeting", b"alice"], },
    name: b"audio",
  }
  sender.register_sibling_loop(b'\x01', addr)
  sender.auth.revoke_subject_below("alice", 2L)
  let mut attempts = 0
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      listener.run_forever(
        (tcp, _) => {
          attempts += 1
          if attempts > 1 {
            receiver.handle_l2_loop_conn(target, tcp, _ => ())
          }
        },
        allow_failure=false,
      )
    })
    sender.resync_one_sibling(ctx)
    assert_eq(sender.pending_sibling_resync.get(b'\x01'), Some(addr))
    let link = sender.l2_ctrl_locks[addr]
    link.retry_us = link.clock.now_us() + 30_000_000L
    sender.auth.revoke_subject_below("alice", 3L)
    sender.relay.set_track_muted(track, true)
    sender.resync_one_sibling(ctx)
    assert_eq(attempts, 1)
    link.retry_us = 0L
    sender.resync_one_sibling(ctx)
    assert_eq(sender.pending_sibling_resync.length(), 0)
    for _ in 0..<500 {
      if receiver.relay.is_track_muted(track) {
        break
      }
      @async.sleep(2)
    }
    assert_eq(attempts, 2)
    assert_eq(receiver.auth.export_subject_revocations(), [("alice", 3L)])
    assert_true(receiver.relay.is_track_muted(track))
    group.return_immediately(())
  })
}
