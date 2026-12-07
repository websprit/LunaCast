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
  match cfg.validate_runtime_security() {
    Ok(_) => ()
    Err(msg) => raise Failure::Failure(msg)
  }
  let num_w = cfg.workers
  let cid_secret = cid_secret_from_cluster_secret(cfg.cluster_secret[:])
  // Generate a fresh per-boot local L2 key for intra-node loopback TCP & UDP proxy auth,
  // isolating same-host IPC from cross-node `cluster_secret`!
  let local_l2_key = @driver.crypto_rand(32)
  let proxy_auth_key = proxy_auth_key_from_cluster_secret(local_l2_key[:])

  // Least-privilege per-slot environment builder: NEVER expose Admin/Redis/Etcd/Webhook
  // secrets to non-0 workers (only Worker 0 owns Admin HTTP, Directory I/O & Webhooks).
  let build_child_env = fn(slot : Int32) -> Map[String, String] {
    let env : Map[String, String] = Map([
      ("LUNACAST_CLUSTER_SECRET", encode_hex_bytes(cfg.cluster_secret[:])),
      ("LUNACAST_LOCAL_L2_SECRET", encode_hex_bytes(local_l2_key[:])),
      ("LUNACAST_CERT_SEED", encode_hex_bytes(cfg.cert_seed[:])),
    ])
    if slot == 0 {
      env["LUNACAST_ADMIN_TOKEN"] = cfg.admin_token
      if !cfg.redis_password.is_empty() {
        env["LUNACAST_REDIS_PASSWORD"] = cfg.redis_password
      }
      if !cfg.etcd_token.is_empty() {
        env["LUNACAST_ETCD_TOKEN"] = cfg.etcd_token
      }
      if !cfg.webhook_secret.is_empty() {
        env["LUNACAST_WEBHOOK_SECRET_HEX"] = encode_hex_bytes(
          cfg.webhook_secret[:],
        )
      }
    }
    if !cfg.auth_jwt_secret.is_empty() {
      env["LUNACAST_AUTH_JWT_SECRET_HEX"] = encode_hex_bytes(
        cfg.auth_jwt_secret[:],
      )
    }
    if cfg.auth_jwt_ed25519_pub.length() == 32 {
      env["LUNACAST_AUTH_JWT_ED25519_PUB"] = encode_hex_bytes(
        cfg.auth_jwt_ed25519_pub[:],
      )
    }
    if !cfg.auth_required_root.is_empty() {
      env["LUNACAST_AUTH_REQUIRED_ROOT"] = cfg.auth_required_root
    }
    if cfg.auto_room_catalog {
      env["LUNACAST_AUTO_ROOM_CATALOG"] = "true"
    }
    env
  }

  // Zero-TOCTOU port allocation: workers bind `127.0.0.1:0` directly inside their own processes
  // and report their kernel-assigned `(udp_addr, loop_addr)` over the authenticated supervisor
  // control channel (`loop_op_worker_ready`) before `on_cluster_ready` ever fires!
  let placeholder_addr = @socket.Addr::parse("127.0.0.1:9")
  let init_worker_addrs : Array[@socket.Addr] = Array::make(
    num_w, placeholder_addr,
  )
  let worker_udp_slots : FixedArray[@socket.Addr?] = FixedArray::make(
    num_w,
    None,
  )
  let worker_loop_slots : FixedArray[String?] = FixedArray::make(num_w, None)

  // Authenticated supervisor loopback control port: accepts `loop_op_worker_ready` registrations
  // from child workers and `loop_op_drain_goaway` notifications from Worker 0 `/drain`.
  let sup_ctrl_srv = @socket.TcpServer(
    @socket.Addr::parse("127.0.0.1:0"),
    reuse_addr=true,
  )
  defer sup_ctrl_srv.close()
  let sup_ctrl_port = sup_ctrl_srv.addr.port()

  let router = @cascade.PureCidRouter::new(
    local_node=cfg.node_id,
    secret=cid_secret,
    worker_addrs=init_worker_addrs,
    proxy_auth_key~,
  )
  for w = 0; w < num_w; w = w + 1 {
    router.set_worker_alive(w.to_byte(), false)
  }

  let send_ctrl_to_worker = async fn(
    addr_str : String,
    op : Byte,
    payload : BytesView,
  ) -> Bool {
    let addr_opt = Some(@socket.Addr::parse(addr_str[:])) catch { _ => None }
    guard addr_opt is Some(addr) else { return false }
    let conn_opt = @async.with_timeout_opt(1000, () => {
      @socket.Tcp::connect(addr)
    }) catch {
      _ => None
    }
    guard conn_opt is Some(tcp) else { return false }
    defer tcp.close()
    let hs_ok = Some(
      @cascade.perform_loop_client_handshake(
        tcp,
        b'\xFF',
        local_l2_key[:],
        timeout_ms=1000,
      ),
    ) catch {
      _ => None
    }
    guard hs_ok is Some(_) else { return false }
    let hdr : @cascade.LoopHeader = {
      op,
      flags: b'\x00',
      track_slot: 255U,
      group_id: 0UL,
      subgroup_id: 0U,
      object_id: 0U,
      priority: b'\x00',
      status_byte: b'\x00',
      loc_flags16: 0,
      props_len: 0,
      payload_len: 0,
    }
    guard (Some(@cascade.encode_loop_frame(hdr, b""[:], payload)) catch {
        _ => None
      })
      is Some(frame) else {
      return false
    }
    let wrote = try {
      tcp.write(frame)
      true
    } catch {
      _ => false
    }
    wrote
  }

  let build_sibling_table_payload = fn() -> Bytes {
    let sb = StringBuilder(capacity=num_w * 24)
    let mut first = true
    for w = 0; w < num_w; w = w + 1 {
      if worker_loop_slots[w] is Some(laddr) {
        if !first {
          sb.write_char(',')
        }
        first = false
        sb.write_string("\{w}@\{laddr}")
      }
    }
    @cluster.string_to_utf8_bytes(sb.to_string())
  }

  let procs : Array[@process.Process] = Array(capacity=num_w)
  let mut cluster_live = false
  let mut router_draining = false
  let mut stop_router = false
  defer {
    router_draining = true
    router.set_draining(true)
    for p in procs {
      p.cancel()
    }
    stop_router = true
    sup_ctrl_srv.close()
  }

  @async.with_task_group(group => {
    // Supervisor control listener: handles `loop_op_worker_ready` & `loop_op_drain_goaway`.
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
              router_draining = true
              router.set_draining(true)
            }
          } else if hdr.op == @cascade.loop_op_worker_ready {
            let slot_idx = peer_slot.to_int()
            if slot_idx >= 0 && slot_idx < num_w {
              if (Some(@cluster.decode_utf8_strict(body[:])) catch {
                  _ => None
                })
                is Some(pair_str) {
                let mut bar = -1
                let mut idx = 0
                for ch in pair_str {
                  if ch == '|' {
                    bar = idx
                    break
                  }
                  idx += 1
                }
                if bar > 0 && bar + 1 < pair_str.length() {
                  let u_str = pair_str[0:bar]
                  let l_str = pair_str[bar + 1:].to_owned()
                  if is_loopback_bind_addr(u_str.to_owned()) &&
                    is_loopback_bind_addr(l_str) &&
                    (Some(@socket.Addr::parse(u_str)) catch { _ => None })
                    is Some(u_addr) {
                    worker_udp_slots[slot_idx] = Some(u_addr)
                    worker_loop_slots[slot_idx] = Some(l_str)
                    router.update_worker_addr(peer_slot, u_addr)
                    if !cluster_live {
                      router.set_worker_alive(peer_slot, false)
                    }
                  }
                }
              }
            }
          }
        },
        allow_failure=true,
      )
    })

    let mut pub_addr_opt : @socket.Addr? = None
    let mut ret_addr_opt : @socket.Addr? = None
    group.spawn_bg(no_wait=true, () => {
      router.run(
        public_bind_addr=cfg.listen_udp,
        return_bind_addr="127.0.0.1:0",
        on_ready=(paddr, raddr) => {
          pub_addr_opt = Some(paddr)
          ret_addr_opt = Some(raddr)
        },
        should_stop=() => stop_router || should_stop(),
      )
    })
    while pub_addr_opt is None || ret_addr_opt is None {
      @async.sleep(2)
    }
    let pub_addr = pub_addr_opt.unwrap()
    let ret_addr = ret_addr_opt.unwrap()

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
        "--listen=127.0.0.1:0",
        "--loop-listen=127.0.0.1:0",
        "--supervisor-ctrl=127.0.0.1:\{sup_ctrl_port}",
        "--proxy-return=\{ret_addr}",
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
      if w == 0 && !cfg.ws_listen_tcp.is_empty() {
        child_args.push("--ws-listen=\{cfg.ws_listen_tcp}")
      }
      if w == 0 && !cfg.tls_cert_file.is_empty() {
        child_args.push("--tls-cert-file=\{cfg.tls_cert_file}")
      }
      if w == 0 && !cfg.tls_key_file.is_empty() {
        child_args.push("--tls-key-file=\{cfg.tls_key_file}")
      }
      if cfg.enable_debug_http {
        child_args.push("--enable-debug-http=true")
      }
      if cfg.allow_unauthenticated {
        child_args.push("--allow-unauthenticated=true")
      }
      if w == 0 && !cfg.mesh_listen_udp.is_empty() {
        child_args.push("--mesh-listen=\{cfg.mesh_listen_udp}")
      }
      if w == 0 && !cfg.mesh_advertise.is_empty() {
        child_args.push("--mesh-advertise=\{cfg.mesh_advertise}")
      }
      if cfg.high_throughput {
        child_args.push("--high-throughput")
      }
      if cfg.allow_private_webhooks {
        child_args.push("--allow-private-webhooks=true")
      }
      @process.spawn(
        group,
        exe_path[:],
        child_args[:],
        extra_env=build_child_env(w),
        cancel_handler=cancel_h,
        no_wait=true,
      )
    }

    for w = 0; w < num_w; w = w + 1 {
      let p = spawn_slot(w)
      procs.push(p)
      pids.push(p.pid)
    }

    // Wait for explicit `loop_op_worker_ready` registration from ALL `num_w` workers; fail fast
    // if any child exits prematurely or times out so `on_cluster_ready` NEVER misfires!
    let mut all_ready = false
    for _tick = 0; _tick < 500; _tick = _tick + 1 {
      let mut ready_cnt = 0
      for w = 0; w < num_w; w = w + 1 {
        if worker_udp_slots[w] is Some(_) && worker_loop_slots[w] is Some(_) {
          ready_cnt += 1
        } else if (Some(procs[w].try_wait()) catch { _ => None })
          is Some(Some(exit_code)) {
          raise Failure::Failure(
            "worker slot \{w} exited prematurely before ready (code=\{exit_code})",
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
        "timed out waiting for all \{num_w} workers to report ready",
      )
    }

    // Push the complete verified sibling loopback table to every worker before opening traffic!
    let sib_payload = build_sibling_table_payload()
    for w = 0; w < num_w; w = w + 1 {
      let laddr = worker_loop_slots[w].unwrap()
      if !send_ctrl_to_worker(
          laddr,
          @cascade.loop_op_set_siblings,
          sib_payload[:],
        ) {
        raise Failure::Failure(
          "failed to deliver sibling loop table to worker slot \{w}",
        )
      }
    }
    cluster_live = true
    for w = 0; w < num_w; w = w + 1 {
      router.set_worker_alive(w.to_byte(), true)
    }
    on_cluster_ready(pub_addr, pids)

    // Health & self-healing monitor: if a worker crashes while not draining, isolate its slot in
    // `PureCidRouter`, respawn with fresh `:0` ports, and broadcast updated sibling addresses!
    while !should_stop() {
      for w = 0; w < num_w; w = w + 1 {
        if (Some(procs[w].try_wait()) catch { _ => None }) is Some(Some(_)) {
          router.set_worker_alive(w.to_byte(), false)
          worker_udp_slots[w] = None
          worker_loop_slots[w] = None
          if !router_draining && !stop_router && !should_stop() {
            @async.sleep(50)
            if (Some(spawn_slot(w)) catch { _ => None }) is Some(restarted) {
              procs[w] = restarted
              let mut recovered = false
              for _retry = 0; _retry < 200; _retry = _retry + 1 {
                if worker_udp_slots[w] is Some(_) &&
                  worker_loop_slots[w] is Some(_) {
                  recovered = true
                  break
                }
                @async.sleep(10)
              }
              if recovered {
                let updated_sib = build_sibling_table_payload()
                for peer_w = 0; peer_w < num_w; peer_w = peer_w + 1 {
                  if worker_loop_slots[peer_w] is Some(laddr) {
                    ignore(
                      send_ctrl_to_worker(
                        laddr,
                        @cascade.loop_op_set_siblings,
                        updated_sib[:],
                      ),
                    )
                  }
                }
                router.set_worker_alive(w.to_byte(), true)
              }
            }
          }
        }
      }
      @async.sleep(25)
    }
  })
}
