///|
fn recovery_config() -> LunaCastConfig raise {
  LunaCastConfig::default().with_overrides(
    node_id=12,
    workers=2,
    listen_udp="127.0.0.1:0",
    cluster_secret=Bytes::make(32, b'\x72'),
    cert_seed=Bytes::make(32, b'\x45'),
    allow_unauthenticated=true,
    drain_grace_ms=0,
    server_mode=Relay,
  )
}

///|
async test "dispatcher startup failure respects the fallback policy before any worker starts" {
  for fallback in [false, true] {
    let cfg = recovery_config().with_overrides(
      dispatch=Ebpf,
      ebpf_fallback_pure=fallback,
    )
    // A short local authentication token fails before any kernel operation,
    // even when this test runs on a privileged Linux runner.
    let pool = { ..WorkerSupervisor::new("unused", cfg), local_l2_key: b"", }
    let key = cid_secret_from_cluster_secret(cfg.cluster_secret[:])
    let mut ready = false
    let result = Ok(pool.run_ebpf(key, (_, _) => ready = true, () => true)) catch {
      e => Err(e)
    }
    if fallback {
      assert_true(result is Ok(false))
    } else {
      guard result is Err(Failure::Failure(reason)) else {
        fail("required eBPF dispatch must fail closed")
      }
      assert_true(reason.contains("--ebpf-fallback=true"))
    }
    assert_false(ready)
    assert_true(pool.procs.is_empty())
  }
}

///|
async test "a restarted process must register and synchronize while its healthy sibling stays alive" {
  guard @env.get_env_var("LUNACAST_TEST_WORKER_BIN") is Some(exe) else {
    return
  }
  let cfg = recovery_config()
  let pool = WorkerSupervisor::new(exe, cfg)
  @async.with_timeout(20_000, () => {
    @async.with_task_group(group => {
      let mut announced : Array[Int32]? = None
      let mut done = false
      let serving = group.spawn(() => {
        pool.run_routed(
          cid_secret_from_cluster_secret(cfg.cluster_secret[:]),
          (_, pids) => announced = Some(pids),
          () => done,
        )
      })
      while announced is None {
        @async.sleep(5)
      }
      let before = announced.unwrap()
      assert_eq(before, pool.procs.map(p => p.pid))
      assert_eq(before.length(), 2)
      assert_true(pool.alive[0] && pool.alive[1])
      let victim = pool.procs[1]
      assert_eq(victim.try_wait(), None)
      // Terminate only this fixture's child. The supervising task must
      // observe the OS exit and replace it without cancelling the group.
      let @process.CancellationHandler(terminate) = @process.hard_cancel()
      terminate(victim.pid)
      while pool.procs[1].pid == victim.pid || !pool.alive[1] {
        @async.sleep(5)
      }
      assert_true(victim.try_wait() is Some(_))
      assert_eq(pool.procs[0].pid, before[0])
      assert_true(pool.alive[0])
      assert_eq(pool.procs[0].try_wait(), None)
      assert_eq(pool.procs[1].try_wait(), None)
      assert_true(pool.udp_slots[1] is Some(_))
      assert_true(pool.loop_slots[1] is Some(_))
      done = true
      serving.wait()
    })
  })
}

///|
async test "the optional Linux dispatcher and its configured fallback report one ready cluster" {
  guard @env.get_env_var("LUNACAST_TEST_WORKER_BIN") is Some(exe) else {
    return
  }
  let cfg = recovery_config().with_overrides(
    dispatch=Ebpf,
    ebpf_fallback_pure=true,
    server_mode=Sfu,
    high_throughput=true,
  )
  let mut announced = 0
  let mut bound = false
  @async.with_timeout(20000, () => {
    run_multiprocess_cluster(
      exe,
      cfg,
      on_cluster_ready=(addr, pids) => {
        announced += 1
        bound = addr.port() > 0 &&
          pids.length() == cfg.workers &&
          pids[0] != pids[1]
      },
      should_stop=() => announced > 0,
    )
  })
  assert_eq(announced, 1)
  assert_true(bound)
}

///|
async test "supervisor rejects a child that exits without reporting readiness" {
  let executable = "/usr/bin/false"
  guard @fs.exists(executable[:]) else { return }
  let cfg = recovery_config()
  let mut ready = false
  run_multiprocess_cluster(executable, cfg, on_cluster_ready=(_, _) => {
    ready = true
  }) catch {
    Failure::Failure(reason) => {
      assert_true(
        reason.contains("exited prematurely before ready"),
        msg=reason,
      )
      assert_false(ready)
      return
    }
    e => raise e
  }
  fail("accepted an exited worker")
}

///|
async test "failed or misdirected sibling receipts leave pending slots closed until retry" {
  let cfg = recovery_config()
  let pool = WorkerSupervisor::new("unused", cfg)
  let bind = @socket.Addr::parse("127.0.0.1:0")
  let ctl = @socket.TcpServer(bind)
  defer ctl.close()
  let router = @cascade.PureCidRouter::new(
    local_node=cfg.node_id,
    secret=cid_secret_from_cluster_secret(cfg.cluster_secret[:]),
    worker_addrs=[bind, bind],
  )
  let mode : SupervisorIngress = Routed(router, bind, bind)
  let l0 = @socket.TcpServer(bind)
  defer l0.close()
  let l1 = @socket.TcpServer(bind)
  defer l1.close()
  let listeners = [l0, l1]
  let make_worker = fn(slot : Byte) -> WorkerRuntime raise {
    WorkerRuntime::new({
      ..cfg,
      worker_slot: slot,
      local_l2_secret: pool.local_l2_key,
      supervisor_ctrl_tcp: ctl.addr.to_string(),
    })
  }
  let workers = [make_worker(b'\x00'), make_worker(b'\x01')]
  let ctx = new_mirror_ctx()
  let receive = async fn() {
    let (conn, _) = ctl.accept()
    defer conn.close()
    pool.control(mode, conn)
  }
  @async.with_timeout(8000, () => {
    for fault in ["handshake", "empty", "slot", "endpoint"] {
      @async.with_task_group(group => {
        group.spawn_bg(() => receive())
        let conn = @socket.Tcp::connect(ctl.addr)
        defer conn.close()
        if fault != "handshake" {
          let peer = @cascade.perform_loop_client_handshake(
            conn,
            b'\x00',
            pool.local_l2_key[:],
          )
          assert_eq(peer, b'\xff')
          if fault != "empty" {
            let slot = if fault == "slot" { 1U } else { 0U }
            let body = b"192.0.2.1:80|127.0.0.1:9"
            conn.write(
              encode_l2_ctrl_frame(@cascade.loop_op_worker_ready, slot, body[:]).unwrap(),
            )
          }
        }
      })
      assert_false(pool.ready(mode, 0))
    }
    for w, worker in workers {
      pool.retire(mode, w)
      @async.with_task_group(group => {
        group.spawn_bg(() => receive())
        worker.notify_supervisor_ready(listeners[w].addr, listeners[w].addr)
      })
      assert_true(pool.ready(mode, w))
      assert_false(router.is_trusted_worker_addr(listeners[w].addr))
    }
    for retry in [false, true] {
      @async.with_task_group(group => {
        for w, listener in listeners {
          group.spawn_bg(() => {
            let (tcp, _) = listener.accept()
            defer tcp.close()
            if w == 1 && !retry {
              let source = @cascade.perform_loop_server_handshake(
                tcp,
                b'\x01',
                pool.local_l2_key[:],
              )
              assert_eq(source, b'\xff')
              let (header, _, body) = @cascade.read_loop_frame(tcp)
              assert_eq(body, encode_sibling_table_payload(pool.loop_slots))
              assert_eq(header.flags, sibling_ack_requested)
              tcp.write(encode_l2_ctrl_frame(header.op, 0U, b""[:]).unwrap())
            } else {
              workers[w].handle_l2_loop_conn(ctx, tcp, _ => ())
            }
          })
        }
        assert_eq(pool.synchronize(mode), retry)
      })
      for w, listener in listeners {
        assert_eq(pool.alive[w], retry)
        assert_eq(router.is_trusted_worker_addr(listener.addr), retry)
      }
    }
    assert_eq(
      workers[0].lookup_sibling_addr(b'\x01'),
      Some(l1.addr.to_string()),
    )
    assert_eq(
      workers[1].lookup_sibling_addr(b'\x00'),
      Some(l0.addr.to_string()),
    )
    pool.retire(mode, 1)
    assert_false(pool.ready(mode, 1))
    assert_true(router.is_trusted_worker_addr(l0.addr))
    assert_false(router.is_trusted_worker_addr(l1.addr))
    for w in [1, 0] {
      @async.with_task_group(group => {
        group.spawn_bg(() => receive())
        workers[w].notify_supervisor_drain(b"moqt://next.test"[:])
      })
      assert_eq(pool.draining, w == 0)
      assert_eq(router.is_draining(), w == 0)
    }
  })
}

///|
async test "oversize tables and rejected control connections do not change a worker roster" {
  let key = Bytes::make(32, b'\x70')
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let address = listener.addr.to_string()
  assert_false(
    send_sibling_table(key[:], b'\x01', address, Bytes::make(65536, b'a')[:]),
  )
  @async.with_timeout(5000, () => {
    for reported in [b'\x00', b'\x01'] {
      @async.with_task_group(group => {
        group.spawn_bg(() => {
          let (tcp, _) = listener.accept()
          defer tcp.close()
          let peer = @cascade.perform_loop_server_handshake(
            tcp,
            reported,
            key[:],
          )
          assert_eq(peer, b'\xff')
          // An authentic worker on the wrong slot or EOF before a receipt.
        })
        assert_false(
          send_sibling_table(key[:], b'\x01', address, b"1@127.0.0.1:9"[:]),
        )
      })
    }
  })
}
