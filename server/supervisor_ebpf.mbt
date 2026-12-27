///|
/// Linux `--dispatch=ebpf` zero-hop `SO_ATTACH_REUSEPORT_EBPF` multi-process launcher:
/// - Binds all `N` workers directly to the external UDP port with `SO_REUSEPORT` (`reuse_port_lb=true`)
/// - Loads `BPF_PROG_TYPE_SK_REUSEPORT` & `BPF_MAP_TYPE_REUSEPORT_SOCKARRAY` directly via `bpf()` syscall
/// - Receives each worker's UDP socket `fd` over an authenticated abstract Unix socket (`SCM_RIGHTS`)
/// - Bypasses `PureCidRouter` and proxy HMAC envelopes completely on both RX and TX paths!

///|
async fn run_multiprocess_cluster_ebpf(
  exe_path : String,
  cfg : LunaCastConfig,
  steering : @driver.EbpfSteering,
  ebpf_sock_name : String,
  local_l2_key : Bytes,
  cid_subkey : Bytes,
  pub_cert_subseed : Bytes,
  mesh_cert_subseed : Bytes,
  mesh_leaf_cert_der : Bytes,
  mesh_ca_cert_der : Bytes,
  on_cluster_ready : (@socket.Addr, Array[Int32]) -> Unit,
  should_stop : () -> Bool,
) -> Unit {
  let num_w = cfg.workers
  let worker_udp_slots : FixedArray[@socket.Addr?] = FixedArray::make(
    num_w,
    None,
  )
  let worker_loop_slots : FixedArray[String?] = FixedArray::make(num_w, None)
  let worker_ebpf_slots : FixedArray[Bool] = FixedArray::make(num_w, false)

  let sup_ctrl_srv = @socket.TcpServer(
    @socket.Addr::parse("127.0.0.1:0"),
    reuse_addr=true,
  )
  defer sup_ctrl_srv.close()
  let sup_ctrl_port = sup_ctrl_srv.addr.port()

  let procs : Array[@process.Process] = Array(capacity=num_w)
  let mut ebpf_draining = false
  let mut stop_sup = false
  defer {
    ebpf_draining = true
    steering.set_draining(true)
    for p in procs {
      p.cancel()
    }
    stop_sup = true
    sup_ctrl_srv.close()
    steering.close()
  }

  let drain_pending_ebpf_fds = fn() -> Unit {
    while true {
      let slot = steering.poll_accept_worker()
      if slot >= 0 && slot < num_w {
        worker_ebpf_slots[slot] = true
      } else {
        break
      }
    }
  }

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      sup_ctrl_srv.run_forever(
        (conn, _peer) => {
          defer conn.close()
          let hs_ok = Some(
            @cascade.perform_loop_server_handshake(
              conn,
              b'\xFF',
              local_l2_key[:],
              timeout_ms=1000,
            ),
          ) catch {
            _ => None
          }
          guard hs_ok is Some(peer_slot) else { return }
          let frame_opt = Some(@cascade.read_loop_frame(conn)) catch {
            _ => None
          }
          guard frame_opt is Some((hdr, _, body)) else { return }
          if hdr.op == @cascade.loop_op_drain_goaway {
            if peer_slot == b'\x00' {
              ebpf_draining = true
              steering.set_draining(true)
            }
          } else if hdr.op == @cascade.loop_op_worker_ready {
            let slot_idx = peer_slot.to_int()
            if slot_idx >= 0 &&
              slot_idx < num_w &&
              parse_worker_ready_pair(body[:], require_loopback_udp=false)
              is Some((u_addr, l_str)) {
              worker_udp_slots[slot_idx] = Some(u_addr)
              worker_loop_slots[slot_idx] = Some(l_str)
            }
          }
        },
        allow_failure=true,
      )
    })

    let cancel_h = worker_graceful_cancel(cfg.drain_grace_ms)
    let spawn_ebpf_slot = async fn(
      w : Int32,
      bind_udp : String,
      fallback_pub_addr : String,
    ) -> @process.Process {
      let w_cluster = if w == 0 {
        cluster_kind_flag(cfg.cluster_kind)
      } else {
        "standalone"
      }
      let child_args : Array[String] = [
        "--role=worker",
        "--dispatch=ebpf",
        "--ebpf-sock=\{ebpf_sock_name}",
        "--secrets-from-stdin",
        "--node-id=\{cfg.node_id}",
        "--workers=\{num_w}",
        "--worker-slot=\{w}",
        "--listen=\{bind_udp}",
        "--loop-listen=127.0.0.1:0",
        "--supervisor-ctrl=127.0.0.1:\{sup_ctrl_port}",
        "--cluster=\{w_cluster}",
        "--mesh-sni=\{cfg.mesh_sni}",
        "--drain-grace-ms=\{cfg.drain_grace_ms}",
        "--imquic-legacy-goaway=\{cfg.imquic_legacy_goaway}",
      ]
      append_worker_tail_args(cfg, w, fallback_pub_addr, child_args)
      let (pipe_in, pipe_writer) = @process.write_to_process()
      let proc = @process.spawn(
        group,
        exe_path[:],
        child_args[:],
        extra_env=build_child_non_secret_env(cfg),
        inherit_env=false,
        stdin=pipe_in,
        cancel_handler=cancel_h,
        no_wait=true,
      )
      let secret_blob = build_child_stdin_secrets(
        cfg, local_l2_key, cid_subkey, pub_cert_subseed, mesh_cert_subseed, mesh_leaf_cert_der,
        mesh_ca_cert_der, w,
      )
      pipe_writer.write(secret_blob) catch {
        _ => ()
      }
      pipe_writer.close()
      proc
    }

    let pids : Array[Int32] = Array(capacity=num_w)
    // Phase 1: Spawn Worker 0 first so `:0` ephemeral ports resolve to a single shared `pub_addr`!
    let p0 = spawn_ebpf_slot(0, cfg.listen_udp, cfg.listen_udp)
    procs.push(p0)
    pids.push(p0.pid)

    let mut w0_ready = false
    for _tick = 0; _tick < 500; _tick = _tick + 1 {
      drain_pending_ebpf_fds()
      if worker_ebpf_slots[0] &&
        worker_udp_slots[0] is Some(_) &&
        worker_loop_slots[0] is Some(_) {
        w0_ready = true
        break
      }
      if (Some(p0.try_wait()) catch { _ => None }) is Some(Some(exit_code)) {
        raise Failure::Failure(
          "ebpf worker slot 0 exited prematurely before ready (code=\{exit_code})",
        )
      }
      @async.sleep(10)
    }
    if !w0_ready {
      raise Failure::Failure(
        "timed out waiting for ebpf worker slot 0 to bind and register SO_REUSEPORT socket",
      )
    }
    let pub_addr = worker_udp_slots[0].unwrap()
    let pub_addr_str = pub_addr.to_string()

    // Phase 2: Spawn remaining media workers `1..num_w-1` onto the exact `pub_addr` reuseport group.
    for w = 1; w < num_w; w = w + 1 {
      let p = spawn_ebpf_slot(w, pub_addr_str, pub_addr_str)
      procs.push(p)
      pids.push(p.pid)
    }

    let mut all_ready = false
    for _tick = 0; _tick < 500; _tick = _tick + 1 {
      drain_pending_ebpf_fds()
      let mut ready_cnt = 0
      for w = 0; w < num_w; w = w + 1 {
        if worker_ebpf_slots[w] &&
          worker_udp_slots[w] is Some(_) &&
          worker_loop_slots[w] is Some(_) {
          ready_cnt += 1
        } else if (Some(procs[w].try_wait()) catch { _ => None })
          is Some(Some(exit_code)) {
          raise Failure::Failure(
            "ebpf worker slot \{w} exited prematurely before ready (code=\{exit_code})",
          )
        }
      }
      if ready_cnt == num_w {
        all_ready = true
        break
      }
      @async.sleep(10)
    }
    if !all_ready {
      raise Failure::Failure(
        "timed out waiting for all \{num_w} ebpf workers to register SO_REUSEPORT sockets",
      )
    }

    let sib_payload = encode_sibling_table_payload(worker_loop_slots)
    for w = 0; w < num_w; w = w + 1 {
      let laddr = worker_loop_slots[w].unwrap()
      if !send_ctrl_to_worker(
          local_l2_key[:],
          laddr,
          @cascade.loop_op_set_siblings,
          sib_payload[:],
        ) {
        raise Failure::Failure(
          "failed to deliver sibling loop table to ebpf worker slot \{w}",
        )
      }
    }
    for w = 0; w < num_w; w = w + 1 {
      steering.set_worker_alive(w, true)
    }
    on_cluster_ready(pub_addr, pids)

    while !should_stop() {
      drain_pending_ebpf_fds()
      for w = 0; w < num_w; w = w + 1 {
        if (Some(procs[w].try_wait()) catch { _ => None }) is Some(Some(_)) {
          steering.set_worker_alive(w, false)
          worker_ebpf_slots[w] = false
          worker_udp_slots[w] = None
          worker_loop_slots[w] = None
          if !ebpf_draining && !stop_sup && !should_stop() {
            @async.sleep(50)
            if (Some(spawn_ebpf_slot(w, pub_addr_str, pub_addr_str)) catch {
                _ => None
              })
              is Some(restarted) {
              procs[w] = restarted
              let mut recovered = false
              for _retry = 0; _retry < 200; _retry = _retry + 1 {
                drain_pending_ebpf_fds()
                if worker_ebpf_slots[w] &&
                  worker_udp_slots[w] is Some(_) &&
                  worker_loop_slots[w] is Some(_) {
                  recovered = true
                  break
                }
                @async.sleep(10)
              }
              if recovered {
                let updated_sib = encode_sibling_table_payload(
                  worker_loop_slots,
                )
                for peer_w = 0; peer_w < num_w; peer_w = peer_w + 1 {
                  if worker_loop_slots[peer_w] is Some(laddr) {
                    ignore(
                      send_ctrl_to_worker(
                        local_l2_key[:],
                        laddr,
                        @cascade.loop_op_set_siblings,
                        updated_sib[:],
                      ),
                    )
                  }
                }
                steering.set_worker_alive(w, true)
              }
            }
          }
        }
      }
      @async.sleep(25)
    }
  })
}
