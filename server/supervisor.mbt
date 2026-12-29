///|
/// Multi-process production launcher (`--role=standalone --workers=N` with `N > 1`):
/// - Spawns `N` OS child processes (`--role=worker --worker-slot=0..N-1`) from `exe_path`
/// - Passes ALL sensitive secrets via one-shot anonymous `stdin` pipe (`inherit_env=false`,
///   zero secrets in `argv` or `/proc/<pid>/environ`, strict per-slot KDF key isolation)
/// - Supports both `--dispatch=ebpf` (Linux kernel `SO_ATTACH_REUSEPORT_EBPF` zero-hop steering)
///   and `--dispatch=pure` (authenticated `PureCidRouter` + `127.0.0.1` Loopback TCP mesh)
/// - Handles `SIGTERM` / cancellation gracefully: flips draining flag, sends `SIGTERM` to workers
///   via `graceful_cancel`, and guarantees full child cleanup via `defer`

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
fn build_child_non_secret_env(cfg : LunaCastConfig) -> Map[String, String] {
  let safe_os_vars = [
    "PATH", "HOME", "TMPDIR", "TMP", "TEMP", "TZ", "LANG", "LC_ALL", "USER", "LOGNAME",
    "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "COMSPEC", "PATHEXT", "USERPROFILE", "APPDATA",
    "LOCALAPPDATA", "SSL_CERT_FILE", "SSL_CERT_DIR",
  ]
  let env : Map[String, String] = Map([])
  env["LUNACAST_AUTH_ISSUER"] = cfg.auth_issuer
  env["LUNACAST_AUTH_AUDIENCE"] = cfg.auth_audience
  for k in safe_os_vars {
    if @env.get_env_var(k) is Some(v) && !v.is_empty() {
      env[k] = v
    }
  }
  if cfg.auth_jwt_ed25519_pub.length() == 32 {
    env["LUNACAST_AUTH_JWT_ED25519_PUB"] = encode_hex_bytes(
      cfg.auth_jwt_ed25519_pub[:],
    )
  }
  if !cfg.auth_required_root.is_empty() {
    env["LUNACAST_AUTH_REQUIRED_ROOT"] = cfg.auth_required_root
  }
  if !cfg.revocation_file.is_empty() {
    env["LUNACAST_REVOCATION_FILE"] = cfg.revocation_file
  }
  if cfg.auto_room_catalog {
    env["LUNACAST_AUTO_ROOM_CATALOG"] = "true"
  }
  env
}

///|
fn build_child_stdin_secrets(
  cfg : LunaCastConfig,
  local_l2_key : Bytes,
  cid_subkey : Bytes,
  pub_cert_subseed : Bytes,
  mesh_cert_subseed : Bytes,
  mesh_leaf_cert_der : Bytes,
  mesh_ca_cert_der : Bytes,
  slot : Int32,
) -> Bytes {
  let sb = StringBuilder(capacity=1536)
  sb.write_string(
    "PUBLIC_CERT_SUBSEED_HEX=\{encode_hex_bytes(pub_cert_subseed[:])}\n",
  )
  sb.write_string(
    "MESH_CERT_SUBSEED_HEX=\{encode_hex_bytes(mesh_cert_subseed[:])}\n",
  )
  sb.write_string(
    "MESH_LEAF_CERT_HEX=\{encode_hex_bytes(mesh_leaf_cert_der[:])}\n",
  )
  sb.write_string("MESH_CA_CERT_HEX=\{encode_hex_bytes(mesh_ca_cert_der[:])}\n")
  if slot == 0 {
    sb.write_string(
      "CLUSTER_SECRET_HEX=\{encode_hex_bytes(cfg.cluster_secret[:])}\n",
    )
    sb.write_string(
      "ADMIN_TOKEN_HEX=\{encode_hex_bytes(@cluster.string_to_utf8_bytes(cfg.admin_token)[:])}\n",
    )
    if !cfg.metrics_token.is_empty() {
      sb.write_string(
        "METRICS_TOKEN_HEX=\{encode_hex_bytes(@cluster.string_to_utf8_bytes(cfg.metrics_token)[:])}\n",
      )
    }
    if !cfg.redis_password.is_empty() {
      sb.write_string(
        "REDIS_PASSWORD_HEX=\{encode_hex_bytes(@cluster.string_to_utf8_bytes(cfg.redis_password)[:])}\n",
      )
    }
    if !cfg.etcd_token.is_empty() {
      sb.write_string(
        "ETCD_TOKEN_HEX=\{encode_hex_bytes(@cluster.string_to_utf8_bytes(cfg.etcd_token)[:])}\n",
      )
    }
    if !cfg.webhook_secret.is_empty() {
      sb.write_string(
        "WEBHOOK_SECRET_HEX=\{encode_hex_bytes(cfg.webhook_secret[:])}\n",
      )
    }
  } else {
    sb.write_string("CID_SUBKEY_HEX=\{encode_hex_bytes(cid_subkey[:])}\n")
  }
  if !cfg.auth_jwt_secret.is_empty() {
    sb.write_string(
      "AUTH_JWT_SECRET_HEX=\{encode_hex_bytes(cfg.auth_jwt_secret[:])}\n",
    )
  }
  // Write a required field last. A short pipe write must not silently omit
  // optional credentials that the parent intended to pass to this worker.
  sb.write_string("LOCAL_L2_SECRET_HEX=\{encode_hex_bytes(local_l2_key[:])}\n")
  @cluster.string_to_utf8_bytes(sb.to_string())
}

///|
fn append_worker_tail_args(
  cfg : LunaCastConfig,
  w : Int32,
  fallback_pub_addr : String,
  child_args : Array[String],
) -> Unit {
  if !cfg.public_uri.is_empty() {
    child_args.push("--public-uri=\{cfg.public_uri}")
  } else if !fallback_pub_addr.has_suffix(":0") {
    child_args.push("--public-uri=moqt://\{fallback_pub_addr}")
  }
  if w == 0 && !cfg.cluster_endpoints.is_empty() {
    child_args.push("--cluster-endpoints=\{join_csv(cfg.cluster_endpoints[:])}")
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
  if cfg.require_origin || !cfg.allowed_origins.is_empty() {
    child_args.push("--require-origin=\{cfg.require_origin}")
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
  if cfg.allow_insecure_transport {
    child_args.push("--allow-insecure-transport=true")
  }
  child_args.push("--cascade-link-cost=\{cfg.cascade_link_cost}")
  if cfg.cascade_reannounce {
    child_args.push("--cascade-reannounce=true")
  }
  child_args.push(
    "--cascade-reannounce-holddown-ms=\{cfg.cascade_reannounce_holddown_ms}",
  )
  child_args.push("--max-rooms-per-node=\{cfg.max_rooms_per_node}")
  child_args.push("--max-client-connections=\{cfg.max_client_connections}")
  child_args.push("--max-ingress-bps=\{cfg.max_ingress_bps}")
  child_args.push(
    "--max-participants-per-room=\{cfg.max_participants_per_room}",
  )
  child_args.push(
    "--max-publish-ops-per-track=\{cfg.max_publish_ops_per_track}",
  )
  child_args.push("--node-cache-mib=\{cfg.node_cache_mib}")
  child_args.push("--max-catalog-bytes=\{cfg.max_catalog_bytes}")
  child_args.push("--admin-rate-limit-rpm=\{cfg.admin_rate_limit_rpm}")
  child_args.push("--quic-engine=\{cfg.quic_engine.name()}")
  if cfg.quic_cc is Some(cc) {
    child_args.push("--quic-cc=\{cc.name()}")
  }
  child_args.push(
    match cfg.server_mode {
      Sfu => "--server-mode=sfu"
      Relay => "--server-mode=relay"
    },
  )
  child_args.push(
    match cfg.log_format {
      Text => "--log-format=text"
      Json => "--log-format=json"
    },
  )
  child_args.push("--wt-max-sessions=\{cfg.wt_max_sessions}")
  if !cfg.agent_dispatch_webhook.is_empty() {
    child_args.push("--agent-dispatch-webhook=\{cfg.agent_dispatch_webhook}")
  }
}

///|
fn parse_worker_ready_pair(
  body : BytesView,
  require_loopback_udp~ : Bool,
) -> (@socket.Addr, String)? {
  guard (Some(@cluster.decode_utf8_strict(body)) catch { _ => None })
    is Some(pair_str) else {
    return None
  }
  guard pair_str.split_once("|") is Some((u_str, loop_addr)) else {
    return None
  }
  // A worker reports bound endpoints. Port zero is valid only before bind.
  guard parse_host_port_strict(loop_addr) is Some((host, Some(_))) &&
    is_loopback_destination(host) else {
    return None
  }
  if require_loopback_udp && !is_loopback_bind_addr(u_str.to_owned()) {
    return None
  }
  guard (Some(@socket.Addr::parse(u_str)) catch { _ => None }) is Some(u_addr) else {
    return None
  }
  if u_addr.port() == 0 {
    return None
  }
  Some((u_addr, loop_addr.to_owned()))
}

///|
fn encode_sibling_table_payload(
  worker_loop_slots : FixedArray[String?],
) -> Bytes {
  let num_w = worker_loop_slots.length()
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

///|
/// SET_SIBLINGS uses a dedicated connection. Wait for a framed receipt from
/// the intended worker so a successful write alone cannot enable admission.
let sibling_ack_requested : Byte = b'\x01'

///|
async fn send_sibling_table(
  key : BytesView,
  slot : Byte,
  addr_str : String,
  table : BytesView,
) -> Bool {
  guard encode_l2_ctrl_frame(
      @cascade.loop_op_set_siblings,
      255U,
      table,
      flags=sibling_ack_requested,
    )
    is Some(frame) else {
    return false
  }
  @async.with_timeout(2000, () => {
    let tcp = @socket.Tcp::connect(@socket.Addr::parse(addr_str[:]))
    defer tcp.close()
    if @cascade.perform_loop_client_handshake(
        tcp,
        b'\xff',
        key,
        timeout_ms=1000,
      ) !=
      slot {
      return false
    }
    tcp.write(frame)
    let (ack, props, body) = @cascade.read_loop_frame(tcp)
    ack.op == @cascade.loop_op_set_siblings &&
    ack.flags == b'\x00' &&
    ack.track_slot == slot.to_uint() &&
    props.is_empty() &&
    body.is_empty()
  }) catch {
    _ => false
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
  match cfg.validate_runtime_security() {
    Ok(_) => ()
    Err(msg) => raise Failure::Failure(msg)
  }
  let pool = WorkerSupervisor::new(exe_path, cfg)
  let cid_secret = cid_secret_from_cluster_secret(cfg.cluster_secret[:])
  if cfg.dispatch == Ebpf &&
    pool.run_ebpf(cid_secret, on_cluster_ready, should_stop) {
    return
  }
  pool.run_routed(cid_secret, on_cluster_ready, should_stop)
}

///|
async fn WorkerSupervisor::run_routed(
  self : WorkerSupervisor,
  cid_secret : @cid.CidSecret,
  on_ready : (@socket.Addr, Array[Int32]) -> Unit,
  should_stop : () -> Bool,
) -> Unit {
  let cfg = self.cfg
  let num_w = cfg.workers
  let proxy_auth_key = proxy_auth_key_from_cluster_secret(self.local_l2_key[:])
  let placeholder_addr = @socket.Addr::parse("127.0.0.1:9")
  let init_worker_addrs : Array[@socket.Addr] = Array::make(
    num_w, placeholder_addr,
  )
  let router = @cascade.PureCidRouter::new(
    local_node=cfg.node_id,
    secret=cid_secret,
    worker_addrs=init_worker_addrs,
    proxy_auth_key~,
  )
  for w = 0; w < num_w; w = w + 1 {
    router.set_worker_alive(w.to_byte(), false)
  }

  with_cid_router(router, cfg.listen_udp, (group, pub_addr, ret_addr) => {
    self.serve(group, Routed(router, pub_addr, ret_addr), on_ready, should_stop)
  })
}

///|
/// A worker starts its drain after receiving SIGTERM. Allow it to finish
/// flushing and reap it before the hard deadline, even for a zero grace time.
fn worker_graceful_cancel(grace_ms : Int32) -> @process.CancellationHandler {
  @process.graceful_cancel(timeout=grace_ms + 500)
}

///|
/// Close admission before reaping the inner group. The router must keep
/// forwarding authenticated traffic in both directions while workers send
/// GOAWAY and DRAIN. The outer group's stop flag runs on every exit path.
async fn with_cid_router(
  router : @cascade.PureCidRouter,
  listen : String,
  serve : async (@async.TaskGroup[Unit], @socket.Addr, @socket.Addr) -> Unit,
) -> Unit {
  @async.with_task_group(outer => {
    let mut stop = false
    defer {
      stop = true
    }
    let mut addresses : (@socket.Addr, @socket.Addr)? = None
    outer.spawn_bg(no_wait=true, () => {
      @async.protect_from_cancel(() => {
        router.run(
          public_bind_addr=listen,
          return_bind_addr="127.0.0.1:0",
          on_ready=(pub_addr, ret_addr) => {
            addresses = Some((pub_addr, ret_addr))
          },
          should_stop=() => stop,
        )
      })
    })
    while addresses is None {
      @async.sleep(2)
    }
    let (pub_addr, ret_addr) = addresses.unwrap()
    @async.with_task_group(workers => {
      defer router.set_draining(true)
      serve(workers, pub_addr, ret_addr)
    })
  })
}
