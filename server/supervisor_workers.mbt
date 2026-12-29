///|
/// Per-launch secrets and supervision state. A worker becomes routable only
/// after its endpoint and (for SO_REUSEPORT) socket registration are ready
/// and its peers have installed the sibling table.
priv struct WorkerSupervisor {
  exe_path : String
  cfg : LunaCastConfig
  local_l2_key : Bytes
  cid_subkey : Bytes
  pub_cert_subseed : Bytes
  mesh_cert_subseed : Bytes
  mesh_leaf_cert_der : Bytes
  mesh_ca_cert_der : Bytes
  udp_slots : FixedArray[@socket.Addr?]
  loop_slots : FixedArray[String?]
  registered : FixedArray[Bool]
  alive : FixedArray[Bool]
  procs : Array[@process.Process]
  mut draining : Bool
}

///|
priv enum SupervisorIngress {
  Routed(@cascade.PureCidRouter, @socket.Addr, @socket.Addr)
  ReusePort(@driver.EbpfSteering, String)
}

///|
fn WorkerSupervisor::new(
  exe_path : String,
  cfg : LunaCastConfig,
) -> WorkerSupervisor raise {
  let cid_subkey = @cluster.derive_subkey(
    cfg.cluster_secret[:],
    b"lunacast-cid-v1"[:],
  )
  let pub_cert_subseed = @cluster.derive_subkey(
    cfg.cert_seed[:],
    b"lunacast-public-cert-v1"[:],
  )
  let mesh_domain = @cluster.string_to_utf8_bytes(
    "lunacast-mesh-cert-v1:\{cfg.node_id}",
  )
  let mesh_cert_subseed = @cluster.derive_subkey(
    cfg.cert_seed[:],
    mesh_domain[:],
  )
  let mesh_ca_subseed = @cluster.derive_subkey(
    cfg.cert_seed[:],
    b"lunacast-mesh-ca-v1"[:],
  )
  let mesh_sni = if cfg.mesh_sni.is_empty() {
    "localhost"
  } else {
    cfg.mesh_sni
  }
  let (mesh_leaf_cert, mesh_ca_cert_der) = @driver.generate_ca_signed_mesh_cert(
    mesh_ca_subseed[:],
    mesh_cert_subseed[:],
    host=mesh_sni,
    valid_days=90,
  )
  let mesh_leaf_cert_der = mesh_leaf_cert.cert_der()
  let local_l2_key = @driver.crypto_rand(32)
  {
    exe_path,
    cfg,
    local_l2_key,
    cid_subkey,
    pub_cert_subseed,
    mesh_cert_subseed,
    mesh_leaf_cert_der,
    mesh_ca_cert_der,
    udp_slots: FixedArray::make(cfg.workers, None),
    loop_slots: FixedArray::make(cfg.workers, None),
    registered: FixedArray::make(cfg.workers, false),
    alive: FixedArray::make(cfg.workers, false),
    procs: Array(capacity=cfg.workers),
    draining: false,
  }
}

///|
/// A READY report only records the endpoints. Updating the CID router here
/// would immediately open the slot, before sibling discovery has completed.
async fn WorkerSupervisor::control(
  self : WorkerSupervisor,
  mode : SupervisorIngress,
  conn : @socket.Tcp,
) -> Unit {
  let peer = @cascade.perform_loop_server_handshake(
    conn,
    b'\xff',
    self.local_l2_key[:],
    timeout_ms=1000,
  ) catch {
    _ => return
  }
  guard (@async.with_timeout_opt(1000, () => @cascade.read_loop_frame(conn)) catch {
      _ => None
    })
    is Some((hdr, _, body)) else {
    return
  }
  let w = peer.to_int()
  guard w < self.cfg.workers && hdr.track_slot == peer.to_uint() else { return }
  if hdr.op == @cascade.loop_op_drain_goaway && w == 0 {
    self.draining = true
    match mode {
      Routed(router, _, _) => router.set_draining(true)
      ReusePort(steering, _) => steering.set_draining(true)
    }
  } else if hdr.op == @cascade.loop_op_worker_ready &&
    self.udp_slots[w] is None &&
    parse_worker_ready_pair(
      body[:],
      require_loopback_udp=mode is Routed(_, _, _),
    )
    is Some((udp, addr)) {
    self.udp_slots[w] = Some(udp)
    self.loop_slots[w] = Some(addr)
  }
}

///|
fn WorkerSupervisor::poll_registrations(
  self : WorkerSupervisor,
  mode : SupervisorIngress,
) -> Unit {
  if mode is ReusePort(steering, _) {
    while true {
      let w = steering.poll_accept_worker()
      if w < 0 || w >= self.cfg.workers {
        break
      }
      self.registered[w] = true
    }
  }
}

///|
fn WorkerSupervisor::ready(
  self : WorkerSupervisor,
  mode : SupervisorIngress,
  w : Int32,
) -> Bool {
  self.udp_slots[w] is Some(_) &&
  self.loop_slots[w] is Some(_) &&
  (mode is Routed(_, _, _) || self.registered[w])
}

///|
async fn WorkerSupervisor::wait_ready(
  self : WorkerSupervisor,
  mode : SupervisorIngress,
) -> Unit {
  for _ in 0..<500 {
    self.poll_registrations(mode)
    let mut pending = false
    for w, proc in self.procs {
      if proc.try_wait() is Some(code) {
        raise Failure::Failure(
          "worker slot \{w} exited prematurely before ready (code=\{code})",
        )
      }
      if !self.ready(mode, w) {
        pending = true
      }
    }
    if !pending {
      return
    }
    @async.sleep(10)
  }
  raise Failure::Failure(
    "timed out waiting for \{self.procs.length()} workers to report ready",
  )
}

///|
fn WorkerSupervisor::retire(
  self : WorkerSupervisor,
  mode : SupervisorIngress,
  w : Int32,
) -> Unit {
  match mode {
    Routed(router, _, _) => router.set_worker_alive(w.to_byte(), false)
    ReusePort(steering, _) => steering.set_worker_alive(w, false)
  }
  self.alive[w] = false
  self.registered[w] = false
  self.udp_slots[w] = None
  self.loop_slots[w] = None
}

///|
/// Snapshot ready slots before the first write. A different worker may
/// finish starting while a previous table is in flight. Only admit slots
/// included in this table and only after every recipient acknowledges it.
async fn WorkerSupervisor::synchronize(
  self : WorkerSupervisor,
  mode : SupervisorIngress,
) -> Bool {
  let slots = FixedArray::make(self.cfg.workers, None)
  for w in 0..<self.cfg.workers {
    if self.ready(mode, w) {
      slots[w] = self.loop_slots[w]
    }
  }
  let table = encode_sibling_table_payload(slots)
  for w in 0..<self.cfg.workers {
    if slots[w] is Some(addr) &&
      !send_sibling_table(self.local_l2_key[:], w.to_byte(), addr, table[:]) {
      return false
    }
  }
  if self.draining {
    return false
  }
  for w in 0..<self.cfg.workers {
    if slots[w] is Some(_) && !self.alive[w] {
      match mode {
        Routed(router, _, _) =>
          router.update_worker_addr(w.to_byte(), self.udp_slots[w].unwrap())
        ReusePort(steering, _) => steering.set_worker_alive(w, true)
      }
      self.alive[w] = true
    }
  }
  true
}

///|
async fn WorkerSupervisor::spawn_slot(
  self : WorkerSupervisor,
  group : @async.TaskGroup[Unit],
  mode : SupervisorIngress,
  ctrl : @socket.Addr,
  w : Int32,
  public_addr : String,
) -> @process.Process {
  let cfg = self.cfg
  let w_cluster = if w == 0 {
    cluster_kind_flag(cfg.cluster_kind)
  } else {
    "standalone"
  }
  let args = [
    "--role=worker",
    "--secrets-from-stdin",
    "--node-id=\{cfg.node_id}",
    "--workers=\{cfg.workers}",
    "--worker-slot=\{w}",
    "--loop-listen=127.0.0.1:0",
    "--supervisor-ctrl=\{ctrl}",
    "--cluster=\{w_cluster}",
    "--mesh-sni=\{cfg.mesh_sni}",
    "--drain-grace-ms=\{cfg.drain_grace_ms}",
    "--imquic-legacy-goaway=\{cfg.imquic_legacy_goaway}",
  ]
  match mode {
    Routed(_, _, ret_addr) => {
      args.push("--dispatch=pure")
      args.push("--listen=127.0.0.1:0")
      args.push("--proxy-return=\{ret_addr}")
    }
    ReusePort(_, name) => {
      args.push("--dispatch=ebpf")
      args.push("--listen=\{public_addr}")
      args.push("--ebpf-sock=\{name}")
    }
  }
  append_worker_tail_args(cfg, w, public_addr, args)
  let (pipe_in, writer) = @process.write_to_process()
  defer writer.close()
  let proc = @process.spawn(
    group,
    self.exe_path[:],
    args[:],
    extra_env=build_child_non_secret_env(cfg),
    inherit_env=false,
    stdin=pipe_in,
    cancel_handler=worker_graceful_cancel(cfg.drain_grace_ms),
    no_wait=true,
  )
  let secrets = build_child_stdin_secrets(
    cfg,
    self.local_l2_key,
    self.cid_subkey,
    self.pub_cert_subseed,
    self.mesh_cert_subseed,
    self.mesh_leaf_cert_der,
    self.mesh_ca_cert_der,
    w,
  )
  // On an early exit, the next poll reports the child's status.
  writer.write(secrets) catch {
    _ => ()
  }
  proc
}

///|
async fn WorkerSupervisor::serve(
  self : WorkerSupervisor,
  group : @async.TaskGroup[Unit],
  mode : SupervisorIngress,
  on_ready : (@socket.Addr, Array[Int32]) -> Unit,
  should_stop : () -> Bool,
) -> Unit {
  let ctrl = @socket.TcpServer(
    @socket.Addr::parse("127.0.0.1:0"),
    reuse_addr=true,
  )
  group.spawn_bg(no_wait=true, () => {
    ctrl.run_forever((conn, _) => self.control(mode, conn), allow_failure=true)
  })
  let public_addr = match mode {
    Routed(_, addr, _) => addr
    ReusePort(_, _) => {
      // Slot zero selects the port if the requested port is ephemeral.
      self.procs.push(
        self.spawn_slot(group, mode, ctrl.addr, 0, self.cfg.listen_udp),
      )
      self.wait_ready(mode)
      self.udp_slots[0].unwrap()
    }
  }
  let listen = public_addr.to_string()
  for w in self.procs.length()..<self.cfg.workers {
    self.procs.push(self.spawn_slot(group, mode, ctrl.addr, w, listen))
  }
  self.wait_ready(mode)
  if !self.synchronize(mode) {
    raise Failure::Failure(
      "failed to install sibling loop table on all workers",
    )
  }
  on_ready(public_addr, self.procs.map(p => p.pid))
  while !should_stop() {
    self.poll_registrations(mode)
    let mut pending = false
    for w, proc in self.procs {
      if proc.try_wait() is Some(_) {
        self.retire(mode, w)
        if !self.draining && !should_stop() {
          @async.sleep(50)
          if !self.draining && !should_stop() {
            self.procs[w] = self.spawn_slot(group, mode, ctrl.addr, w, listen) catch {
              _ => proc
            }
          }
        }
      } else if !self.alive[w] && self.ready(mode, w) {
        pending = true
      }
    }
    // Retry a missed table or late registration on the next poll.
    if pending && !self.draining && !should_stop() {
      ignore(self.synchronize(mode))
    }
    @async.sleep(25)
  }
}
