///|
/// Unified LunaCast Worker Runtime (`WorkerRuntime`):
/// - Runs single-core QUIC/WebTransport/MOQT `RelayEngine` worker loop (`workers = 1` -> 0 IPC hops)
/// - Bridges Level 2 intra-node 32-byte Loopback TCP cascade (`l2_cascade.mbt`)
/// - Bridges Level 3 inter-node Raw QUIC mTLS cascade & `ClusterDirectory` sync (`l3_mesh.mbt`)
/// - Coordinates authenticated `POST /drain` AND OS `SIGTERM` cancellation graceful `GOAWAY` drain

///|
let max_sibling_sinks : Int32 = 256

///|
let internal_queue_cap : Int32 = 256

///|
priv struct SiblingSubSink {
  peer_slot : Byte
  track : @wire.FullTrackName
  track_slot : UInt32
  tx_queue : @async.Queue[Bytes]
  mut active : Bool
}

///|
priv struct WorkerRunCtx {
  dir : &@cluster.ClusterDirectory
  clock : @driver.MonotonicClock
  pending_ns_announces : @async.Queue[@wire.TrackNamespace]
  pending_ns_withdraws : @async.Queue[@wire.TrackNamespace]
  mut bound_quic_addr : @socket.Addr?
  mut bound_mesh_addr : @socket.Addr?
}

///|
pub(all) struct WorkerReadyInfo {
  node_id : UInt16
  worker_slot : Byte
  quic_addr : @socket.Addr
  mesh_addr : @socket.Addr?
  loop_addr : @socket.Addr
  admin_addr : @socket.Addr?
  cert_sha256_hex : String
  cert_der : Bytes
  mesh_cert_der : Bytes
}

///|
/// Derive this node's public client-facing ECDSA P-256 certificate using a domain-separated seed.
pub fn derive_public_cert(cfg : LunaCastConfig) -> @driver.ServerCert raise {
  let pub_seed = @cluster.derive_subkey(
    cfg.cert_seed[:],
    b"lunacast-public-cert-v1"[:],
  )
  @driver.generate_deterministic_p256_cert(
    pub_seed[:],
    host="localhost",
    valid_days=10,
  )
}

///|
/// Derive this node's dedicated inter-node Raw QUIC mTLS certificate using a distinct domain-separated
/// seed (isolated from the public ingress certificate) and configured `mesh_sni`.
pub fn derive_mesh_cert(cfg : LunaCastConfig) -> @driver.ServerCert raise {
  let mesh_seed = @cluster.derive_subkey(
    cfg.cert_seed[:],
    b"lunacast-mesh-cert-v1"[:],
  )
  let sni = if cfg.mesh_sni.is_empty() { "localhost" } else { cfg.mesh_sni }
  @driver.generate_mesh_mtls_cert(mesh_seed[:], host=sni, valid_days=10)
}

///|
pub struct WorkerRuntime {
  priv cfg : LunaCastConfig
  priv cert : @driver.ServerCert
  priv mesh_cert : @driver.ServerCert
  priv relay : @relay.RelayEngine
  priv loop_pub_peer : @relay.PeerId
  priv loop_sub_peer : @relay.PeerId
  priv mesh_pub_peer : @relay.PeerId
  priv conns : Map[Bytes, ActivePeerConn]
  priv sess_refs : Map[Bytes, @conn.Session[@socket.Addr]]
  priv mesh_conns : Map[Bytes, ActivePeerConn]
  priv mesh_sess_refs : Map[Bytes, @conn.Session[@socket.Addr]]
  priv loop_pulls : @cascade.LoopPullTable
  priv pending_loop_reqs : @async.Queue[(Byte, UInt32, @wire.FullTrackName)]
  priv sibling_loops : Array[(Byte, String)]
  priv sibling_ns_owners : Array[(@wire.TrackNamespace, Byte)]
  priv sibling_sinks : Array[SiblingSubSink]
  priv pending_mesh_reqs : @async.Queue[
    (UInt16, String, Byte, @wire.FullTrackName),
  ]
  priv local_published_ns : Array[@wire.TrackNamespace]
  priv mut virtual_alias_seq : UInt64
  priv mut loop_sub_req_seq : UInt64
  priv mut draining : Bool
  priv mut drain_target_uri : String
  priv mut stop_flag : Bool
}

///|
pub fn WorkerRuntime::new(cfg : LunaCastConfig) -> WorkerRuntime raise {
  let cert = derive_public_cert(cfg)
  let mesh_cert = derive_mesh_cert(cfg)
  let relay = @relay.RelayEngine::new()
  guard relay.add_peer() is Some(loop_pub_peer) else {
    raise Failure::Failure("failed allocating internal loop_pub_peer")
  }
  guard relay.add_peer() is Some(loop_sub_peer) else {
    raise Failure::Failure("failed allocating internal loop_sub_peer")
  }
  guard relay.add_peer() is Some(mesh_pub_peer) else {
    raise Failure::Failure("failed allocating internal mesh_pub_peer")
  }
  let sibling_loops : Array[(Byte, String)] = Array(
    capacity=cfg.sibling_loops.length(),
  )
  for entry in cfg.sibling_loops {
    sibling_loops.push(entry)
  }
  {
    cfg,
    cert,
    mesh_cert,
    relay,
    loop_pub_peer,
    loop_sub_peer,
    mesh_pub_peer,
    conns: Map([]),
    sess_refs: Map([]),
    mesh_conns: Map([]),
    mesh_sess_refs: Map([]),
    loop_pulls: @cascade.LoopPullTable::new(),
    pending_loop_reqs: @async.Queue(kind=Blocking(internal_queue_cap)),
    sibling_loops,
    sibling_ns_owners: [],
    sibling_sinks: [],
    pending_mesh_reqs: @async.Queue(kind=Blocking(internal_queue_cap)),
    local_published_ns: [],
    virtual_alias_seq: 10_000UL,
    loop_sub_req_seq: 1UL,
    draining: false,
    drain_target_uri: "",
    stop_flag: false,
  }
}

///|
pub fn WorkerRuntime::cert(self : WorkerRuntime) -> @driver.ServerCert {
  self.cert
}

///|
pub fn WorkerRuntime::mesh_cert(self : WorkerRuntime) -> @driver.ServerCert {
  self.mesh_cert
}

///|
pub fn WorkerRuntime::relay(self : WorkerRuntime) -> @relay.RelayEngine {
  self.relay
}

///|
pub fn WorkerRuntime::is_draining(self : WorkerRuntime) -> Bool {
  self.draining
}

///|
pub fn WorkerRuntime::stop(self : WorkerRuntime) -> Unit {
  self.stop_flag = true
}

///|
pub fn WorkerRuntime::register_sibling_loop(
  self : WorkerRuntime,
  slot : Byte,
  addr : String,
) -> Unit {
  if slot == self.cfg.worker_slot {
    return
  }
  for i = 0; i < self.sibling_loops.length(); i = i + 1 {
    if self.sibling_loops[i].0 == slot {
      self.sibling_loops[i] = (slot, addr)
      return
    }
  }
  if self.sibling_loops.length() < 256 {
    self.sibling_loops.push((slot, addr))
  }
}

///|
fn WorkerRuntime::alloc_virtual_alias(self : WorkerRuntime) -> UInt64 {
  let a = self.virtual_alias_seq
  self.virtual_alias_seq += 1UL
  a
}

///|
fn WorkerRuntime::alloc_loop_sub_req(self : WorkerRuntime) -> UInt64 {
  let r = self.loop_sub_req_seq
  self.loop_sub_req_seq += 1UL
  r
}

///|
fn WorkerRuntime::record_sibling_ns(
  self : WorkerRuntime,
  ns : @wire.TrackNamespace,
  owner_slot : Byte,
) -> Unit {
  if owner_slot == self.cfg.worker_slot {
    return
  }
  for i = 0; i < self.sibling_ns_owners.length(); i = i + 1 {
    let (cur_ns, cur_slot) = self.sibling_ns_owners[i]
    if cur_slot == owner_slot && cur_ns == ns {
      return
    }
  }
  if self.sibling_ns_owners.length() < 4096 {
    self.sibling_ns_owners.push((ns, owner_slot))
  }
}

///|
fn WorkerRuntime::remove_sibling_ns(
  self : WorkerRuntime,
  ns : @wire.TrackNamespace,
  owner_slot : Byte,
) -> Unit {
  let mut i = 0
  while i < self.sibling_ns_owners.length() {
    let (cur_ns, cur_slot) = self.sibling_ns_owners[i]
    if cur_slot == owner_slot && cur_ns == ns {
      ignore(self.sibling_ns_owners.remove(i))
    } else {
      i += 1
    }
  }
}

///|
fn WorkerRuntime::find_sibling_owner(
  self : WorkerRuntime,
  target_ns : @wire.TrackNamespace,
) -> Byte? {
  for i = 0; i < self.sibling_ns_owners.length(); i = i + 1 {
    let (pfx, slot) = self.sibling_ns_owners[i]
    if @cluster.namespace_is_prefix(pfx, target_ns) {
      return Some(slot)
    }
  }
  None
}

///|
fn WorkerRuntime::lookup_sibling_addr(
  self : WorkerRuntime,
  slot : Byte,
) -> String? {
  for i = 0; i < self.sibling_loops.length(); i = i + 1 {
    if self.sibling_loops[i].0 == slot {
      return Some(self.sibling_loops[i].1)
    }
  }
  None
}

///|
/// Immediately send MOQT `GOAWAY(new_uri)` + WebTransport `DRAIN_WEBTRANSPORT_SESSION` across all
/// active connections on this worker!
pub fn WorkerRuntime::trigger_local_goaway(
  self : WorkerRuntime,
  new_uri : String,
  now_us : Int64,
) -> Int32 {
  self.draining = true
  self.drain_target_uri = new_uri
  let mut notified = 0
  for cid, pconn in self.conns {
    if self.sess_refs.get(cid) is Some(sess) {
      pconn.send_graceful_drain(sess, new_uri, now_us)
      notified += 1
    }
  }
  notified
}

///|
fn WorkerRuntime::find_conn_by_peer(
  self : WorkerRuntime,
  target_pid : @relay.PeerId,
) -> (ActivePeerConn, @conn.Session[@socket.Addr])? {
  for cid, pc in self.conns {
    if pc.peer_id == target_pid {
      if self.sess_refs.get(cid) is Some(s) {
        return Some((pc, s))
      }
    }
  }
  for cid, pc in self.mesh_conns {
    if pc.peer_id == target_pid {
      if self.mesh_sess_refs.get(cid) is Some(s) {
        return Some((pc, s))
      }
    }
  }
  None
}

///|
fn WorkerRuntime::find_inflight_pull_by_track(
  self : WorkerRuntime,
  tid : @relay.TrackId,
) -> (ActivePeerConn, UInt64)? {
  for _, pc in self.conns {
    if pc.find_inflight_pull(tid) is Some(bsid) {
      return Some((pc, bsid))
    }
  }
  for _, pc in self.mesh_conns {
    if pc.find_inflight_pull(tid) is Some(bsid) {
      return Some((pc, bsid))
    }
  }
  None
}

///|
fn WorkerRuntime::has_remaining_local_ns(
  self : WorkerRuntime,
  ns : @wire.TrackNamespace,
) -> Bool {
  for _, pc in self.conns {
    if pc.closed {
      continue
    }
    for p in pc.published_prefixes {
      if p == ns {
        return true
      }
    }
    for t in pc.published_tracks {
      if t.track_ns == ns {
        return true
      }
    }
  }
  false
}

///|
fn WorkerRuntime::remove_local_ns_if_unused(
  self : WorkerRuntime,
  ns : @wire.TrackNamespace,
  withdraw_q : @async.Queue[@wire.TrackNamespace],
) -> Unit {
  if self.has_remaining_local_ns(ns) {
    return
  }
  let mut i = 0
  while i < self.local_published_ns.length() {
    if self.local_published_ns[i] == ns {
      ignore(self.local_published_ns.remove(i))
      ignore(withdraw_q.try_put(ns) catch { _ => false })
      return
    }
    i += 1
  }
}

///|
fn WorkerRuntime::fail_all_cascade_waits(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  tr : @wire.FullTrackName,
  code : UInt64,
  reason : Bytes,
) -> Unit {
  let now_us = ctx.clock.now_us()
  for cid, pc in self.conns {
    if self.sess_refs.get(cid) is Some(s) {
      pc.fail_cascade_wait(s, tr, code, reason, now_us)
    }
  }
  for cid, pc in self.mesh_conns {
    if self.mesh_sess_refs.get(cid) is Some(s) {
      pc.fail_cascade_wait(s, tr, code, reason, now_us)
    }
  }
}

///|
/// Deduplicated L2/L3 subscription miss handler: NEVER registers a premature empty TrackHub
/// before the upstream sibling or remote node confirms the track exists (§7.5)!
fn WorkerRuntime::handle_sub_miss(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  track : @wire.FullTrackName,
) -> Bool {
  // 1. Check intra-node sibling workers first (Level 2: 32B Loopback TCP, 0 crypto).
  let target_sibling = self.find_sibling_owner(track.track_ns)
  if target_sibling is Some(owner_slot) && owner_slot != self.cfg.worker_slot {
    if self.loop_pulls.acquire(track, owner_slot) is Some((slot_id, is_first)) {
      if is_first {
        ignore(
          self.pending_loop_reqs.try_put((owner_slot, slot_id, track)) catch {
            _ => false
          },
        )
      }
      return true
    }
  }

  // 2. Check inter-node `ClusterDirectory` origins (Level 3: Raw QUIC mTLS single-pull).
  let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
  let origins = ctx.dir.lookup_route_origins(
    track.track_ns,
    exclude_node=self.cfg.node_id,
    now_ms~,
  )
  if !origins.is_empty() {
    let orig = origins[0]
    if !@cluster.can_accept_cascade_route(
        self.cfg.node_id,
        orig.origin_node,
        orig.hop_count,
      ) {
      return false
    }
    // HRW Rendezvous Worker election: when running multi-worker (`workers > 1`), only the
    // designated rendezvous worker pulls cross-node; siblings pull from it over L2 Loopback!
    if self.cfg.workers > 1 {
      let rw = @cluster.select_rendezvous_worker(
        track,
        self.cfg.workers.to_byte(),
      )
      if rw != self.cfg.worker_slot && self.lookup_sibling_addr(rw) is Some(_) {
        if self.loop_pulls.acquire(track, rw) is Some((slot_id, is_first)) {
          if is_first {
            ignore(
              self.pending_loop_reqs.try_put((rw, slot_id, track)) catch {
                _ => false
              },
            )
          }
          return true
        }
      }
    }
    if ctx.dir.get_node(orig.origin_node, now_ms~) is Some(nd) &&
      !nd.mesh_addr.is_empty() {
      let next_hop = if orig.hop_count.to_int() >= 254 {
        b'\xFF'
      } else {
        (orig.hop_count.to_int() + 1).to_byte()
      }
      ignore(
        self.pending_mesh_reqs.try_put(
          (orig.origin_node, nd.mesh_addr, next_hop, track),
        ) catch {
          _ => false
        },
      )
      return true
    }
  }
  false
}

///|
fn WorkerRuntime::wake_all_rendezvous(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_us : Int64,
) -> Unit {
  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  let find_pull = fn(tid : @relay.TrackId) {
    self.find_inflight_pull_by_track(tid)
  }
  for cid, pc in self.conns {
    if self.sess_refs.get(cid) is Some(s) {
      pc.tick_rendezvous(
        s,
        self.relay,
        now_us,
        on_local_sub_miss=tr => self.handle_sub_miss(ctx, tr),
        find_conn_by_peer=find_conn,
        find_inflight_pull_by_track=find_pull,
      )
    }
  }
  for cid, pc in self.mesh_conns {
    if self.mesh_sess_refs.get(cid) is Some(s) {
      pc.tick_rendezvous(
        s,
        self.relay,
        now_us,
        on_local_sub_miss=tr => self.handle_sub_miss(ctx, tr),
        find_conn_by_peer=find_conn,
        find_inflight_pull_by_track=find_pull,
      )
    }
  }
}

///|
fn WorkerRuntime::notify_local_publish(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  ns : @wire.TrackNamespace,
) -> Unit {
  self.wake_all_rendezvous(ctx, ctx.clock.now_us())
  for existing in self.local_published_ns {
    if existing == ns {
      return
    }
  }
  if self.local_published_ns.length() < 4096 {
    self.local_published_ns.push(ns)
  }
  ignore(ctx.pending_ns_announces.try_put(ns) catch { _ => false })
}

///|
fn WorkerRuntime::cleanup_dead_peer(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  pc : ActivePeerConn,
  now_us : Int64,
) -> Unit {
  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  pc.fail_all_upstream_pulls(self.relay, now_us, find_conn)
  ignore(
    self.relay.remove_peer(
      pc.peer_id,
      on_notify=note => deliver_ns_notify_to_peer(note, now_us, find_conn),
      on_downstream=dc => deliver_downstream_ctrl_to_peer(dc, now_us, find_conn),
    ),
  )
  for pfx in pc.published_prefixes {
    self.remove_local_ns_if_unused(pfx, ctx.pending_ns_withdraws)
  }
  for tr in pc.published_tracks {
    self.remove_local_ns_if_unused(tr.track_ns, ctx.pending_ns_withdraws)
  }
}

///|
/// Run this worker's complete event loop (QUIC/WebTransport media server + L2 Loopback TCP server &
/// puller + optional L3 Raw QUIC mTLS mesh server & puller + ClusterDirectory control coroutine +
/// optional authenticated Admin HTTP server + OS `SIGTERM` graceful `GOAWAY` drain).
pub async fn WorkerRuntime::run(
  self : WorkerRuntime,
  on_ready~ : (WorkerReadyInfo) -> Unit = _ => (),
  on_drain_triggered~ : (String) -> Unit = _ => (),
  shared_dir? : &@cluster.ClusterDirectory,
) -> Unit {
  if self.cfg.dispatch == Ebpf && !self.cfg.ebpf_fallback_pure {
    raise Failure::Failure(
      "--dispatch=ebpf requires Linux kernel CAP_BPF SO_ATTACH_REUSEPORT_EBPF; pass --ebpf-fallback=true to use pure dispatcher",
    )
  }

  let trusted_mesh_certs = load_trusted_peer_certs(
    self.cfg,
    self.mesh_cert.cert_der,
  )
  let (dir, gossip_opt) : (
    &@cluster.ClusterDirectory,
    @cluster.StaticGossipDirectory?,
  ) = match shared_dir {
    Some(d) => (d, None)
    None => build_directory(self.cfg)
  }
  defer (if gossip_opt is Some(g) { g.close() })

  let cid_secret = cid_secret_from_cluster_secret(self.cfg.cluster_secret[:])
  let proxy_auth_key = proxy_auth_key_from_cluster_secret(
    self.cfg.cluster_secret[:],
  )
  let proxy_ret_opt : @socket.Addr? = if self.cfg.proxy_return_udp.is_empty() {
    None
  } else {
    Some(@socket.Addr::parse(self.cfg.proxy_return_udp[:]))
  }

  let base_qcfg = if self.cfg.high_throughput {
    @driver.QuicServerConfig::high_throughput(
      bind_addr=self.cfg.listen_udp,
      node_id=self.cfg.node_id,
      worker_slot=self.cfg.worker_slot,
      cid_secret~,
    )
  } else {
    @driver.QuicServerConfig::default(
      bind_addr=self.cfg.listen_udp,
      node_id=self.cfg.node_id,
      worker_slot=self.cfg.worker_slot,
      cid_secret~,
    )
  }
  let quic_cfg : @driver.QuicServerConfig = {
    ..base_qcfg,
    alpn: ["moqt-23", "h3"],
    proxy_return_addr: proxy_ret_opt,
    proxy_auth_key: if proxy_ret_opt is Some(_) {
      proxy_auth_key
    } else {
      b""
    },
  }

  let loop_srv = @socket.TcpServer(
    @socket.Addr::parse(self.cfg.loop_listen_tcp[:]),
    reuse_addr=true,
  )
  defer loop_srv.close()
  let loop_bound_addr = loop_srv.addr

  let admin_srv_opt : @http.Server? = if self.cfg.admin_http.is_empty() {
    None
  } else {
    Some(
      @http.Server(@socket.Addr::parse(self.cfg.admin_http[:]), reuse_addr=true),
    )
  }
  defer (if admin_srv_opt is Some(asrv) { asrv.close() })

  let ctx : WorkerRunCtx = {
    dir,
    clock: @driver.MonotonicClock::start(),
    pending_ns_announces: @async.Queue(kind=Blocking(internal_queue_cap)),
    pending_ns_withdraws: @async.Queue(kind=Blocking(internal_queue_cap)),
    bound_quic_addr: None,
    bound_mesh_addr: None,
  }
  let need_mesh = !self.cfg.mesh_listen_udp.is_empty()
  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  let find_pull = fn(tid : @relay.TrackId) {
    self.find_inflight_pull_by_track(tid)
  }

  // Graceful OS `SIGTERM` / cancellation handler: mark draining in directory even on cancel!
  defer @async.protect_from_cancel(() => {
    let now_us = ctx.clock.now_us()
    let now_ms = (now_us / 1000L).reinterpret_as_uint64()
    if !self.draining {
      self.draining = true
      ignore(
        dir.mark_node_draining(self.cfg.node_id, now_ms~) catch {
          _ => None
        },
      )
    }
  })

  @async.with_task_group(group => {
    // Watchdog to close auxiliary listeners on stop.
    group.spawn_bg(no_wait=true, () => {
      while !self.stop_flag {
        @async.sleep(20)
      }
      loop_srv.close()
      if admin_srv_opt is Some(asrv) {
        asrv.close()
      }
    })

    // Coroutine A: Level 2 Intra-Node Loopback TCP Server.
    group.spawn_bg(no_wait=true, () => {
      self.run_l2_loop_server(ctx, loop_srv, on_drain_triggered)
    })

    // Coroutine B: Level 2 Outbound Loopback Puller.
    group.spawn_bg(no_wait=true, () => self.run_l2_loop_puller(ctx, group))

    // Coroutine C: Sibling announcements + `ClusterDirectory` sync.
    group.spawn_bg(no_wait=true, allow_failure=true, () => {
      self.run_directory_sync_loop(ctx, gossip_opt)
    })

    // Coroutine D: Level 3 Dedicated Raw QUIC mTLS Mesh Server (`--mesh-listen`).
    if need_mesh {
      group.spawn_bg(no_wait=true, () => {
        self.run_l3_mesh_server(ctx, cid_secret, trusted_mesh_certs)
      })
    }

    // Coroutine E: Level 3 Outbound Raw QUIC mTLS Puller.
    group.spawn_bg(no_wait=true, () => {
      self.run_l3_mesh_puller(ctx, group, trusted_mesh_certs)
    })

    // Coroutine F: Authenticated Admin / Observability & Graceful Drain HTTP Server (`--admin-http`).
    if admin_srv_opt is Some(asrv) {
      group.spawn_bg(no_wait=true, () => {
        asrv.run_forever(
          (req, body_reader, conn) => {
            handle_admin_request(
              self,
              dir,
              ctx.clock,
              req,
              body_reader,
              conn,
              on_drain_triggered,
            )
          },
          allow_failure=true,
          max_connections=32,
        )
      })
    }

    // Wait briefly if `--mesh-listen` was requested so `bound_mesh_addr` is populated before `on_ready`.
    if need_mesh {
      for _w = 0; _w < 50 && ctx.bound_mesh_addr is None; _w = _w + 1 {
        @async.sleep(2)
      }
    }

    // Main QUIC/WebTransport + MOQT `RelayEngine` Server Loop (with `SIGTERM` graceful GOAWAY hook)!
    @driver.run_quic_udp_server(
      quic_cfg,
      self.cert,
      on_ready=qaddr => {
        ctx.bound_quic_addr = Some(qaddr)
        let a_addr = match admin_srv_opt {
          Some(s) => Some(s.addr)
          None => None
        }
        on_ready({
          node_id: self.cfg.node_id,
          worker_slot: self.cfg.worker_slot,
          quic_addr: qaddr,
          mesh_addr: ctx.bound_mesh_addr,
          loop_addr: loop_bound_addr,
          admin_addr: a_addr,
          cert_sha256_hex: self.cert.sha256_hex,
          cert_der: self.cert.cert_der,
          mesh_cert_der: self.mesh_cert.cert_der,
        })
      },
      should_stop=() => self.stop_flag,
      on_shutdown=(_ep, now_us) => {
        let now_ms = (now_us / 1000L).reinterpret_as_uint64()
        let target_uri = if !self.drain_target_uri.is_empty() {
          self.drain_target_uri
        } else {
          dir
          .pick_goaway_uri(
            draining_node=self.cfg.node_id,
            session_seed=now_ms,
            now_ms~,
          )
          .unwrap_or("")
        }
        ignore(self.trigger_local_goaway(target_uri, now_us))
        on_drain_triggered(target_uri)
      },
      on_drain=(ep, now_us) => {
        let now_ms = (now_us / 1000L).reinterpret_as_uint64()
        let now_ms_i64 = now_us / 1000L
        let dead : Array[Bytes] = []
        for cid, pc in self.conns {
          if !ep.conns.contains(cid) || pc.closed {
            dead.push(cid)
            continue
          }
          if ep.conns.get(cid) is Some(s) {
            if pc.is_wt && pc.wt is Some(wt_srv) {
              if wt_srv.expire_early_streams(now_ms_i64) > 0 {
                pc.flush_wt(s, now_us)
              }
            }
            pc.moqt.on_timer(now_ms)
            pc.flush_moqt(s, now_us)
            pc.tick_rendezvous(
              s,
              self.relay,
              now_us,
              on_local_sub_miss=tr => self.handle_sub_miss(ctx, tr),
              find_conn_by_peer=find_conn,
              find_inflight_pull_by_track=find_pull,
            )
            pc.pump_media_out(s, self.relay, now_ms)
          }
        }
        for cid in dead {
          if self.conns.get(cid) is Some(pc) {
            self.cleanup_dead_peer(ctx, pc, now_us)
          }
          self.conns.remove(cid)
          self.sess_refs.remove(cid)
        }
      },
      on_session=(sess, now_us) => {
        let pc = match self.conns.get(sess.cid) {
          Some(c) => c
          None => {
            if self.draining {
              sess.close(
                @wire.err_goaway_timeout,
                b"",
                now_us,
                application=true,
              )
              return
            }
            guard self.relay.add_peer() is Some(pid) else {
              sess.close(
                @wire.err_internal_error,
                b"",
                now_us,
                application=true,
              )
              return
            }
            let c = ActivePeerConn::new(
              pid,
              is_mesh=false,
              allowed_origins=self.cfg.allowed_origins,
              require_origin=self.cfg.require_origin,
            )
            self.conns[sess.cid] = c
            c
          }
        }
        self.sess_refs[sess.cid] = sess
        pc.on_quic_session_wake(
          sess,
          self.cfg.node_id,
          self.relay,
          now_us,
          on_local_track_published=tr => {
            self.notify_local_publish(ctx, tr.track_ns)
          },
          on_local_track_unpublished=tr => {
            self.remove_local_ns_if_unused(
              tr.track_ns,
              ctx.pending_ns_withdraws,
            )
          },
          on_local_ns_published=ns => self.notify_local_publish(ctx, ns),
          on_local_ns_unpublished=ns => {
            self.remove_local_ns_if_unused(ns, ctx.pending_ns_withdraws)
          },
          on_local_sub_miss=tr => self.handle_sub_miss(ctx, tr),
          on_object_ingested=(tr, fobj) => self.push_to_sibling_sinks(tr, fobj),
          on_subgroup_finished=(tr_name, gid, sgid, eog) => {
            self.broadcast_subgroup_ctl_to_sinks(
              tr_name, @cascade.loop_op_subgroup_fin, gid, sgid, eog,
            )
          },
          find_conn_by_peer=find_conn,
          find_inflight_pull_by_track=find_pull,
        )
      },
    )
  })
}
