///|
/// Multi-process production launcher (`--role=standalone --workers=N` with `N > 1`):
/// - Spawns `N` OS child processes (`--role=worker --worker-slot=0..N-1`) from `exe_path`
/// - Passes ALL sensitive secrets exclusively via `extra_env` (NEVER exposed in `argv` / `ps aux`)
/// - Wires `127.0.0.1` Loopback TCP mesh + authenticated `PureCidRouter` (`--dispatch=pure`)
/// - Propagates cluster directory, public URI, trusted cert files, WebTransport origin allowlists,
///   and `drain_grace_ms` cleanly to child workers
/// - Handles `SIGTERM` / cancellation gracefully: flips `router.set_draining(true)`, sends `SIGTERM`
///   to workers via `graceful_cancel`, and guarantees full child cleanup via `defer`

///|
fn join_csv(items : ArrayView[String]) -> String {
  let sb = StringBuilder(capacity=items.length() * 24)
  for i = 0; i < items.length(); i = i + 1 {
    if i > 0 {
      sb.write_char(',')
    }
    sb.write_string(items[i])
  }
  sb.to_string()
}

///|
fn cluster_kind_flag(kind : DirectoryKind) -> String {
  match kind {
    StandaloneDir => "standalone"
    EtcdDir => "etcd"
    RedisDir => "redis"
    GossipDir => "gossip"
  }
}

///|
/// Multi-process production launcher (`--role=standalone --workers=N` with `N > 1`).
pub async fn run_multiprocess_cluster(
  exe_path : String,
  cfg : LunaCastConfig,
  on_cluster_ready~ : (@socket.Addr, Array[Int32]) -> Unit = (_, _) => (),
  should_stop~ : () -> Bool = () => false,
) -> Unit {
  if cfg.dispatch == Ebpf && !cfg.ebpf_fallback_pure {
    raise Failure::Failure(
      "--dispatch=ebpf requires Linux kernel SO_ATTACH_REUSEPORT_EBPF; pass --ebpf-fallback=true to use pure dispatcher",
    )
  }
  let num_w = cfg.workers
  let cid_secret = cid_secret_from_cluster_secret(cfg.cluster_secret[:])
  let proxy_auth_key = proxy_auth_key_from_cluster_secret(cfg.cluster_secret[:])

  // Sensitive secrets live ONLY in child environment variables (never on command-line argv!).
  let child_env : Map[String, String] = Map([
    ("LUNACAST_CLUSTER_SECRET", encode_hex_bytes(cfg.cluster_secret[:])),
    ("LUNACAST_CERT_SEED", encode_hex_bytes(cfg.cert_seed[:])),
    ("LUNACAST_ADMIN_TOKEN", cfg.admin_token),
  ])
  if !cfg.redis_password.is_empty() {
    child_env["LUNACAST_REDIS_PASSWORD"] = cfg.redis_password
  }

  // Allocate `N` ephemeral Loopback TCP ports and `N` ephemeral Worker UDP ports cleanly!
  let loop_ports : Array[Int32] = Array(capacity=num_w)
  let udp_ports : Array[Int32] = Array(capacity=num_w)
  let worker_udp_addrs : Array[@socket.Addr] = Array(capacity=num_w)

  let hold_tcp : Array[@socket.TcpServer] = Array(capacity=num_w)
  let hold_udp : Array[@socket.UdpServer] = Array(capacity=num_w)
  for w = 0; w < num_w; w = w + 1 {
    let ts = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
    loop_ports.push(ts.addr.port())
    hold_tcp.push(ts)
    let us = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
    udp_ports.push(us.addr.port())
    worker_udp_addrs.push(us.addr)
    hold_udp.push(us)
  }
  let ret_probe = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  let ret_port = ret_probe.addr.port()
  ret_probe.close()
  for ts in hold_tcp {
    ts.close()
  }
  for us in hold_udp {
    us.close()
  }

  // Authenticated supervisor loopback control port: when Worker 0 receives `POST /drain`,
  // it broadcasts `loop_op_drain_goaway` to slot 255 so the parent `PureCidRouter` immediately
  // stops admitting new `Initial` connections while continuing to route existing `Routed` ones!
  let sup_ctrl_srv = @socket.TcpServer(
    @socket.Addr::parse("127.0.0.1:0"),
    reuse_addr=true,
  )
  defer sup_ctrl_srv.close()
  let sup_ctrl_port = sup_ctrl_srv.addr.port()

  let sib_sb = StringBuilder(capacity=num_w * 24)
  for w = 0; w < num_w; w = w + 1 {
    if w > 0 {
      sib_sb.write_char(',')
    }
    sib_sb.write_string("\{w}@127.0.0.1:\{loop_ports[w]}")
  }
  let sib_arg = sib_sb.to_string()

  let router = @cascade.PureCidRouter::new(
    local_node=cfg.node_id,
    secret=cid_secret,
    worker_addrs=worker_udp_addrs,
    proxy_auth_key~,
  )

  let procs : Array[@process.Process] = Array(capacity=num_w)
  let mut router_draining = false
  let mut stop_router = false
  defer {
    router_draining = true
    router.set_draining(true)
    stop_router = true
    sup_ctrl_srv.close()
    for p in procs {
      p.cancel()
    }
  }

  @async.with_task_group(group => {
    // Supervisor drain listener: syncs Worker 0 `/drain` directly onto `PureCidRouter::set_draining(true)`.
    group.spawn_bg(no_wait=true, () => {
      sup_ctrl_srv.run_forever(
        (conn, _peer) => {
          defer conn.close()
          let hs_ok = Some(
            @cascade.perform_loop_server_handshake(
              conn,
              b'\xFF',
              cfg.cluster_secret[:],
              timeout_ms=1000,
            ),
          ) catch {
            e => if @async.is_being_cancelled() { raise e } else { None }
          }
          guard hs_ok is Some(_) else { return }
          let frame_opt = Some(@cascade.read_loop_frame(conn)) catch {
            e => if @async.is_being_cancelled() { raise e } else { None }
          }
          if frame_opt is Some((hdr, _, _)) &&
            hdr.op == @cascade.loop_op_drain_goaway {
            router_draining = true
            router.set_draining(true)
          }
        },
        allow_failure=true,
      )
    })

    let mut pub_addr_opt : @socket.Addr? = None
    group.spawn_bg(no_wait=true, () => {
      router.run(
        public_bind_addr=cfg.listen_udp,
        return_bind_addr="127.0.0.1:\{ret_port}",
        on_ready=(paddr, _raddr) => pub_addr_opt = Some(paddr),
        should_stop=() => stop_router || should_stop(),
      )
    })
    while pub_addr_opt is None {
      @async.sleep(2)
    }
    let pub_addr = pub_addr_opt.unwrap()

    let pids : Array[Int32] = Array(capacity=num_w)
    let cancel_h = @process.graceful_cancel(timeout=cfg.drain_grace_ms)
    let spawn_slot = async fn(w : Int32) -> @process.Process {
      // Worker 0 owns external ClusterDirectory I/O (`etcd` / `redis` / `gossip`) and replicates
      // remote routes to sibling workers over L2 Loopback, preventing duplicate node_id replay wars!
      let w_cluster = if w == 0 {
        cluster_kind_flag(cfg.cluster_kind)
      } else {
        "standalone"
      }
      let child_args : Array[String] = [
        "--role=worker",
        "--dispatch=pure",
        "--node-id=\{cfg.node_id}",
        "--workers=\{num_w}",
        "--worker-slot=\{w}",
        "--listen=127.0.0.1:\{udp_ports[w]}",
        "--loop-listen=127.0.0.1:\{loop_ports[w]}",
        "--sibling-loops=\{sib_arg}",
        "--supervisor-ctrl=127.0.0.1:\{sup_ctrl_port}",
        "--proxy-return=127.0.0.1:\{ret_port}",
        "--cluster=\{w_cluster}",
        "--mesh-sni=\{cfg.mesh_sni}",
        "--drain-grace-ms=\{cfg.drain_grace_ms}",
      ]
      if !cfg.public_uri.is_empty() {
        child_args.push("--public-uri=\{cfg.public_uri}")
      } else {
        child_args.push("--public-uri=moqt://\{pub_addr}")
      }
      if w == 0 && !cfg.cluster_endpoints.is_empty() {
        child_args.push(
          "--cluster-endpoints=\{join_csv(cfg.cluster_endpoints[:])}",
        )
      }
      if w == 0 && !cfg.gossip_listen_udp.is_empty() {
        child_args.push("--gossip-listen=\{cfg.gossip_listen_udp}")
      }
      if w == 0 && !cfg.redis_username.is_empty() {
        child_args.push("--redis-username=\{cfg.redis_username}")
      }
      if !cfg.trusted_cert_files.is_empty() {
        child_args.push(
          "--trusted-cert-files=\{join_csv(cfg.trusted_cert_files[:])}",
        )
      }
      if !cfg.allowed_origins.is_empty() {
        child_args.push("--allowed-origins=\{join_csv(cfg.allowed_origins[:])}")
      }
      if cfg.require_origin {
        child_args.push("--require-origin=true")
      }
      if w == 0 && !cfg.admin_http.is_empty() {
        child_args.push("--admin-http=\{cfg.admin_http}")
      }
      if w == 0 && !cfg.mesh_listen_udp.is_empty() {
        child_args.push("--mesh-listen=\{cfg.mesh_listen_udp}")
      }
      if cfg.high_throughput {
        child_args.push("--high-throughput")
      }
      @process.spawn(
        group,
        exe_path[:],
        child_args[:],
        extra_env=child_env,
        cancel_handler=cancel_h,
        no_wait=true,
      )
    }

    for w = 0; w < num_w; w = w + 1 {
      let p = spawn_slot(w)
      procs.push(p)
      pids.push(p.pid)
    }

    // Wait briefly until all worker Loopback TCP ports accept connections.
    for w = 0; w < num_w; w = w + 1 {
      let target = @socket.Addr::parse("127.0.0.1:\{loop_ports[w]}")
      for retry = 0; retry < 100; retry = retry + 1 {
        let c_opt = Some(@socket.Tcp::connect(target)) catch {
          e => if @async.is_being_cancelled() { raise e } else { None }
        }
        if c_opt is Some(c) {
          c.close()
          break
        }
        @async.sleep(10)
      }
    }
    on_cluster_ready(pub_addr, pids)

    // Health & self-healing monitor: if a worker crashes while not draining, isolate its slot in
    // `PureCidRouter`, respawn the worker process, and restore traffic once its loopback port binds!
    while !should_stop() {
      for w = 0; w < num_w; w = w + 1 {
        if (Some(procs[w].try_wait()) catch {
            e => if @async.is_being_cancelled() { raise e } else { None }
          })
          is Some(Some(_)) {
          router.set_worker_alive(w.to_byte(), false)
          if !router_draining && !stop_router && !should_stop() {
            @async.sleep(50)
            if (Some(spawn_slot(w)) catch {
                e => if @async.is_being_cancelled() { raise e } else { None }
              })
              is Some(restarted) {
              procs[w] = restarted
              let target = @socket.Addr::parse("127.0.0.1:\{loop_ports[w]}")
              for retry = 0; retry < 50; retry = retry + 1 {
                let c_opt = Some(@socket.Tcp::connect(target)) catch {
                  e => if @async.is_being_cancelled() { raise e } else { None }
                }
                if c_opt is Some(c) {
                  c.close()
                  router.set_worker_alive(w.to_byte(), true)
                  break
                }
                @async.sleep(10)
              }
            }
          }
        }
      }
      @async.sleep(25)
    }
  })
}
