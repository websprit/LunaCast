///|
/// Unified LunaCast Worker Runtime (`WorkerRuntime`):
/// - Runs single-core QUIC/WebTransport/MOQT `RelayEngine` worker loop (`workers = 1` -> 0 IPC hops)
/// - Bridges Level 2 intra-node 32-byte Loopback TCP cascade (`127.0.0.1`, domain-separated 256-bit
///   HMAC handshake, single-pull deduplication, zero-reencode keyframe replay, subgroup FIN/RESET)
/// - Bridges Level 3 inter-node Raw QUIC mTLS (`Ask::Required`, `ChaCha20-Poly1305`) cascade with
///   HRW rendezvous worker election, per-origin connection reuse, `ClusterDirectory` discovery,
///   real hop-count forwarding, and strict §7.5 waiter deferral (zero premature `SUBSCRIBE_OK`)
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
  cfg : LunaCastConfig
  cert : @driver.ServerCert
  mesh_cert : @driver.ServerCert
  relay : @relay.RelayEngine
  loop_pub_peer : @relay.PeerId
  loop_sub_peer : @relay.PeerId
  mesh_pub_peer : @relay.PeerId
  conns : Map[Bytes, ActivePeerConn]
  sess_refs : Map[Bytes, @conn.Session[@socket.Addr]]
  mesh_conns : Map[Bytes, ActivePeerConn]
  mesh_sess_refs : Map[Bytes, @conn.Session[@socket.Addr]]
  loop_pulls : @cascade.LoopPullTable
  pending_loop_reqs : @async.Queue[(Byte, UInt32, @wire.FullTrackName)]
  sibling_loops : Array[(Byte, String)]
  sibling_ns_owners : Array[(@wire.TrackNamespace, Byte)]
  priv sibling_sinks : Array[SiblingSubSink]
  pending_mesh_reqs : @async.Queue[(UInt16, String, Byte, @wire.FullTrackName)]
  local_published_ns : Array[@wire.TrackNamespace]
  mut virtual_alias_seq : UInt64
  mut loop_sub_req_seq : UInt64
  mut draining : Bool
  mut drain_target_uri : String
  mut stop_flag : Bool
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
fn encode_ns_body(ns : @wire.TrackNamespace) -> Bytes? {
  Some(@cascade.encode_track_name_body({ track_ns: ns, name: b"_", })) catch {
    _ => None
  }
}

///|
fn decode_ns_body(raw : BytesView) -> @wire.TrackNamespace? {
  let opt = Some(@cascade.decode_track_name_body(raw)) catch { _ => None }
  match opt {
    Some(ft) => Some(ft.track_ns)
    None => None
  }
}

///|
async fn WorkerRuntime::broadcast_to_siblings(
  self : WorkerRuntime,
  op : Byte,
  payload : BytesView,
) -> Unit {
  for entry in self.sibling_loops {
    let (slot, addr_str) = entry
    if slot == self.cfg.worker_slot || addr_str.is_empty() {
      continue
    }
    let addr_opt = Some(@socket.Addr::parse(addr_str[:])) catch { _ => None }
    guard addr_opt is Some(addr) else { continue }
    let conn_opt = @async.with_timeout_opt(500, () => @socket.Tcp::connect(addr)) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    }
    guard conn_opt is Some(tcp) else { continue }
    defer tcp.close()
    let hs_ok = Some(
      @cascade.perform_loop_client_handshake(
        tcp,
        self.cfg.worker_slot,
        self.cfg.cluster_secret[:],
        timeout_ms=500,
      ),
    ) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    }
    if hs_ok is Some(_) {
      let hdr : @cascade.LoopHeader = {
        op,
        flags: b'\x00',
        track_slot: self.cfg.worker_slot.to_uint(),
        group_id: 0UL,
        subgroup_id: 0U,
        object_id: 0U,
        priority: b'\x00',
        status_byte: b'\x00',
        loc_flags16: 0,
        props_len: 0,
        payload_len: 0,
      }
      if (Some(@cascade.encode_loop_frame(hdr, b""[:], payload)) catch {
          _ => None
        })
        is Some(frame) {
        tcp.write(frame) catch {
          e => if @async.is_being_cancelled() { raise e } else { () }
        }
      }
    }
  }
}

///|
/// Build the configured `ClusterDirectory` adapter. Fails closed (raises) on misconfiguration
/// instead of silently downgrading to `StandaloneDirectory`.
async fn build_directory(
  cfg : LunaCastConfig,
) -> (&@cluster.ClusterDirectory, @cluster.StaticGossipDirectory?) {
  match cfg.cluster_kind {
    StandaloneDir =>
      (
        (
          @cluster.StandaloneDirectory::new(local_node=cfg.node_id) :
          &@cluster.ClusterDirectory),
        None,
      )
    EtcdDir => {
      let eps = if cfg.cluster_endpoints.is_empty() {
        ["http://127.0.0.1:2379"]
      } else {
        cfg.cluster_endpoints
      }
      (
        (
          @cluster.EtcdDirectory::new(local_node=cfg.node_id, endpoints=eps) :
          &@cluster.ClusterDirectory),
        None,
      )
    }
    RedisDir => {
      let ep = if cfg.cluster_endpoints.is_empty() {
        "127.0.0.1:6379"
      } else {
        cfg.cluster_endpoints[0]
      }
      (
        (
          @cluster.RedisDirectory::new(
            local_node=cfg.node_id,
            endpoint=ep,
            username=cfg.redis_username,
            password=cfg.redis_password,
          ) : &@cluster.ClusterDirectory),
        None,
      )
    }
    GossipDir => {
      let bind_addr = if cfg.gossip_listen_udp.is_empty() {
        "127.0.0.1:0"
      } else {
        cfg.gossip_listen_udp
      }
      let g = @cluster.StaticGossipDirectory::bind(
        local_node=cfg.node_id,
        bind_addr~,
        seed_peers=cfg.cluster_endpoints,
        secret=cfg.cluster_secret,
      )
      ((g : &@cluster.ClusterDirectory), Some(g))
    }
  }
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

  let clock = @driver.MonotonicClock::start()
  let pending_ns_announces : @async.Queue[@wire.TrackNamespace] = @async.Queue(
    kind=Blocking(internal_queue_cap),
  )
  let pending_ns_withdraws : @async.Queue[@wire.TrackNamespace] = @async.Queue(
    kind=Blocking(internal_queue_cap),
  )
  let mut bound_quic_addr : @socket.Addr? = None
  let mut bound_mesh_addr : @socket.Addr? = None
  let need_mesh = !self.cfg.mesh_listen_udp.is_empty()

  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  let find_pull = fn(tid : @relay.TrackId) {
    self.find_inflight_pull_by_track(tid)
  }

  let push_to_sibling_sinks = fn(
    tr_name : @wire.FullTrackName,
    fobj : @relay.FastObjectRef,
  ) -> Unit {
    let mut i = 0
    while i < self.sibling_sinks.length() {
      let sink = self.sibling_sinks[i]
      if !sink.active {
        ignore(self.sibling_sinks.remove(i))
        continue
      }
      if sink.track == tr_name {
        let frames : Array[Bytes] = []
        if (Some(
            @cascade.encode_object_to_loop_frames(sink.track_slot, fobj, frames),
          ) catch {
            _ => None
          })
          is Some(_) {
          for f in frames {
            ignore(sink.tx_queue.try_put(f) catch { _ => false })
          }
        }
      }
      i += 1
    }
  }

  // Forward subgroup FIN / RESET notifications onto active L2 sibling sinks too.
  let broadcast_subgroup_ctl_to_sinks = fn(
    tr_name : @wire.FullTrackName,
    op : Byte,
    group_id : UInt64,
    subgroup_id : UInt64,
    end_of_group : Bool,
  ) -> Unit {
    if subgroup_id > 0xFFFF_FFFFUL {
      return
    }
    let flags = if end_of_group { @cascade.loop_flag_sg_eog } else { b'\x00' }
    for sink in self.sibling_sinks {
      if sink.active && sink.track == tr_name {
        let hdr : @cascade.LoopHeader = {
          op,
          flags,
          track_slot: sink.track_slot,
          group_id,
          subgroup_id: subgroup_id.to_uint(),
          object_id: 0U,
          priority: b'\x00',
          status_byte: b'\x00',
          loc_flags16: 0,
          props_len: 0,
          payload_len: 0,
        }
        if (Some(@cascade.encode_loop_frame(hdr, b""[:], b""[:])) catch {
            _ => None
          })
          is Some(f) {
          ignore(sink.tx_queue.try_put(f) catch { _ => false })
        }
      }
    }
  }

  let fail_all_cascade_waits = fn(
    tr : @wire.FullTrackName,
    code : UInt64,
    reason : Bytes,
  ) -> Unit {
    let now_us = clock.now_us()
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

  // Deduplicated L2/L3 subscription miss handler: NEVER registers a premature empty TrackHub
  // before the upstream sibling or remote node confirms the track exists (§7.5)!
  let handle_sub_miss = fn(track : @wire.FullTrackName) -> Bool {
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
    let now_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
    let origins = dir.lookup_route_origins(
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
      if dir.get_node(orig.origin_node, now_ms~) is Some(nd) &&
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

  let wake_all_rendezvous = fn(now_us : Int64) -> Unit {
    for cid, pc in self.conns {
      if self.sess_refs.get(cid) is Some(s) {
        pc.tick_rendezvous(
          s,
          self.relay,
          now_us,
          on_local_sub_miss=handle_sub_miss,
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
          on_local_sub_miss=handle_sub_miss,
          find_conn_by_peer=find_conn,
          find_inflight_pull_by_track=find_pull,
        )
      }
    }
  }

  let notify_local_publish = fn(ns : @wire.TrackNamespace) -> Unit {
    wake_all_rendezvous(clock.now_us())
    for existing in self.local_published_ns {
      if existing == ns {
        return
      }
    }
    if self.local_published_ns.length() < 4096 {
      self.local_published_ns.push(ns)
    }
    ignore(pending_ns_announces.try_put(ns) catch { _ => false })
  }

  let cleanup_dead_peer = fn(pc : ActivePeerConn, now_us : Int64) -> Unit {
    pc.fail_all_upstream_pulls(self.relay, now_us, find_conn)
    ignore(
      self.relay.remove_peer(
        pc.peer_id,
        on_notify=note => deliver_ns_notify_to_peer(note, now_us, find_conn),
        on_downstream=dc => {
          deliver_downstream_ctrl_to_peer(dc, now_us, find_conn)
        },
      ),
    )
    for pfx in pc.published_prefixes {
      self.remove_local_ns_if_unused(pfx, pending_ns_withdraws)
    }
    for tr in pc.published_tracks {
      self.remove_local_ns_if_unused(tr.track_ns, pending_ns_withdraws)
    }
  }

  // Graceful OS `SIGTERM` / cancellation handler: mark draining in directory even on cancel!
  defer @async.protect_from_cancel(() => {
    let now_us = clock.now_us()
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

    // Coroutine A: Level 2 Intra-Node Loopback TCP Server (32B pass-through + 256-bit HMAC).
    group.spawn_bg(no_wait=true, () => {
      loop_srv.run_forever(
        (conn, _peer) => {
          defer conn.close()
          let peer_slot_opt = Some(
            @cascade.perform_loop_server_handshake(
              conn,
              self.cfg.worker_slot,
              self.cfg.cluster_secret[:],
            ),
          ) catch {
            e => if @async.is_being_cancelled() { raise e } else { None }
          }
          guard peer_slot_opt is Some(peer_slot) else { return }
          let frame_opt = Some(@cascade.read_loop_frame(conn)) catch {
            e => if @async.is_being_cancelled() { raise e } else { None }
          }
          guard frame_opt is Some((hdr, _props, body)) else { return }

          if hdr.op == @cascade.loop_op_pub_ns {
            if decode_ns_body(body[:]) is Some(ns) {
              self.record_sibling_ns(ns, peer_slot)
            }
          } else if hdr.op == @cascade.loop_op_unpub_ns {
            if decode_ns_body(body[:]) is Some(ns) {
              self.remove_sibling_ns(ns, peer_slot)
            }
          } else if hdr.op == @cascade.loop_op_unsub_track {
            for sink in self.sibling_sinks {
              if sink.peer_slot == peer_slot &&
                sink.track_slot == hdr.track_slot {
                sink.active = false
              }
            }
          } else if hdr.op == @cascade.loop_op_drain_goaway {
            let uri = @cluster.decode_utf8_strict(body[:]) catch { _ => "" }
            ignore(self.trigger_local_goaway(uri, clock.now_us()))
            on_drain_triggered(uri)
          } else if hdr.op == @cascade.loop_op_sub_track {
            let tr_opt = Some(@cascade.decode_track_name_body(body[:])) catch {
              _ => None
            }
            guard tr_opt is Some(tr) else { return }
            if self.sibling_sinks.length() >= max_sibling_sinks {
              return
            }
            let mut local_loop_sub_req : UInt64? = None
            // Support BOTH direct `Publish` tracks AND `PublishNamespace` / L3 rendezvous pulls!
            if self.relay.find_track(tr) is None {
              ignore(handle_sub_miss(tr))
              // If a local `PublishNamespace` publisher exists, subscribe via internal `loop_sub_peer`.
              let lreq = self.alloc_loop_sub_req()
              let mut opened_up = false
              let up_cb = fn(uact : @relay.UpstreamAction) -> Unit {
                if uact
                  is @relay.SubscribeUpstream(
                    peer=up_peer,
                    track_id=tid,
                    track=utr,
                    filter~,
                  ) &&
                  self.find_conn_by_peer(up_peer) is Some((up_conn, up_sess)) {
                  if up_conn.find_inflight_pull(tid) is Some(_) {
                    opened_up = true
                  } else if up_conn.open_app_bidi_stream(up_sess)
                    is Some(srv_bsid) {
                    let req_id = up_conn.moqt.next_request_id()
                    let up_params : Array[@wire.MessageParam] = [
                      {
                        ptype: @wire.param_location_filter,
                        value: @wire.LocFilter(filter),
                      },
                    ]
                    if up_conn.moqt.send_request(
                        srv_bsid,
                        @wire.ControlMsg::Subscribe(
                          request_id=req_id,
                          track=utr,
                          params=up_params,
                        ),
                      ) {
                      let now_us = clock.now_us()
                      up_conn.flush_moqt(up_sess, now_us)
                      opened_up = true
                    }
                  }
                }
              }
              if self.relay.subscribe(
                  self.loop_sub_peer,
                  lreq,
                  tr,
                  on_upstream=up_cb,
                )
                is @relay.Ok(..) {
                local_loop_sub_req = Some(lreq)
                ignore(opened_up)
              } else {
                // Wait briefly for an in-flight L3 rendezvous pull if this worker is the HRW owner.
                for _w = 0
                    _w < 100 && self.relay.find_track(tr) is None
                    _w = _w + 1 {
                  @async.sleep(10)
                }
              }
            }
            defer (if local_loop_sub_req is Some(r) {
              ignore(self.relay.unsubscribe(self.loop_sub_peer, r))
            })

            let has_track = self.relay.find_track(tr) is Some(_)
            let ack_hdr : @cascade.LoopHeader = {
              op: @cascade.loop_op_sub_track,
              flags: if has_track {
                b'\x01'
              } else {
                b'\x00'
              },
              track_slot: hdr.track_slot,
              group_id: 0UL,
              subgroup_id: 0U,
              object_id: 0U,
              priority: b'\x00',
              status_byte: b'\x00',
              loc_flags16: 0,
              props_len: 0,
              payload_len: 0,
            }
            if (Some(@cascade.encode_loop_frame(ack_hdr, b""[:], b""[:])) catch {
                _ => None
              })
              is Some(ack_wire) {
              let ack_ok = Some(conn.write(ack_wire)) catch {
                e => if @async.is_being_cancelled() { raise e } else { None }
              }
              if ack_ok is None || !has_track {
                return
              }
            } else {
              return
            }

            let tx_q : @async.Queue[Bytes] = @async.Queue(
              kind=Blocking(internal_queue_cap),
            )
            let sink : SiblingSubSink = {
              peer_slot,
              track: tr,
              track_slot: hdr.track_slot,
              tx_queue: tx_q,
              active: true,
            }
            // Zero-copy, zero-temp-peer keyframe replay directly from `TrackCache`!
            ignore(
              self.relay.for_each_cached_keyframe(tr, fobj => {
                let out_frames : Array[Bytes] = []
                if (Some(
                    @cascade.encode_object_to_loop_frames(
                      hdr.track_slot,
                      fobj,
                      out_frames,
                    ),
                  ) catch {
                    _ => None
                  })
                  is Some(_) {
                  for f in out_frames {
                    ignore(tx_q.try_put(f) catch { _ => false })
                  }
                }
              }),
            )
            self.sibling_sinks.push(sink)
            defer {
              sink.active = false
              let mut si = 0
              while si < self.sibling_sinks.length() {
                if !self.sibling_sinks[si].active {
                  ignore(self.sibling_sinks.remove(si))
                } else {
                  si += 1
                }
              }
            }
            while !self.stop_flag && sink.active {
              let f_opt = @async.with_timeout_opt(250, () => tx_q.get()) catch {
                e => if @async.is_being_cancelled() { raise e } else { None }
              }
              if f_opt is Some(frame_bytes) {
                let w_ok = Some(conn.write(frame_bytes)) catch {
                  e => if @async.is_being_cancelled() { raise e } else { None }
                }
                if w_ok is None {
                  sink.active = false
                  break
                }
              }
            }
          }
        },
        allow_failure=true,
      )
    })

    // Coroutine B: Level 2 Outbound Puller (connects to sibling loop_addr on `pending_loop_reqs`).
    group.spawn_bg(no_wait=true, () => {
      while !self.stop_flag {
        let req_opt = @async.with_timeout_opt(100, () => {
          self.pending_loop_reqs.get()
        }) catch {
          e => if @async.is_being_cancelled() { raise e } else { None }
        }
        guard req_opt is Some((owner_slot, slot_id, track)) else { continue }
        guard self.lookup_sibling_addr(owner_slot) is Some(addr_str) else {
          ignore(self.loop_pulls.release(track, owner_worker=owner_slot))
          fail_all_cascade_waits(
            track, @wire.req_err_does_not_exist, b"sibling loop address unknown",
          )
          continue
        }
        group.spawn_bg(no_wait=true, () => {
          let mut bound_alias : UInt64? = None
          defer {
            ignore(self.loop_pulls.release(track, owner_worker=owner_slot))
            if bound_alias is Some(va) {
              self.relay.unregister_publisher(self.loop_pub_peer, va, on_downstream=dc => {
                deliver_downstream_ctrl_to_peer(dc, clock.now_us(), find_conn)
              })
            }
          }
          let addr_opt = Some(@socket.Addr::parse(addr_str[:])) catch {
            _ => None
          }
          guard addr_opt is Some(addr) else {
            fail_all_cascade_waits(
              track, @wire.req_err_internal_error, b"invalid sibling address",
            )
            return
          }
          let conn_opt = @async.with_timeout_opt(2000, () => {
            @socket.Tcp::connect(addr)
          }) catch {
            e => if @async.is_being_cancelled() { raise e } else { None }
          }
          guard conn_opt is Some(tcp) else {
            fail_all_cascade_waits(
              track, @wire.req_err_internal_error, b"sibling loopback connect failed",
            )
            return
          }
          defer tcp.close()
          let hs_ok = Some(
            @cascade.perform_loop_client_handshake(
              tcp,
              self.cfg.worker_slot,
              self.cfg.cluster_secret[:],
            ),
          ) catch {
            e => if @async.is_being_cancelled() { raise e } else { None }
          }
          guard hs_ok is Some(_) else {
            fail_all_cascade_waits(
              track, @wire.req_err_internal_error, b"sibling loopback handshake failed",
            )
            return
          }
          let req_body_opt = Some(@cascade.encode_track_name_body(track)) catch {
            _ => None
          }
          guard req_body_opt is Some(req_body) else { return }
          let req_hdr : @cascade.LoopHeader = {
            op: @cascade.loop_op_sub_track,
            flags: b'\x00',
            track_slot: slot_id,
            group_id: 0UL,
            subgroup_id: 0U,
            object_id: 0U,
            priority: b'\x00',
            status_byte: b'\x00',
            loc_flags16: 0,
            props_len: 0,
            payload_len: 0,
          }
          if (Some(@cascade.encode_loop_frame(req_hdr, b""[:], req_body[:])) catch {
              _ => None
            })
            is Some(req_wire) {
            let w_ok = Some(tcp.write(req_wire)) catch {
              e => if @async.is_being_cancelled() { raise e } else { None }
            }
            if w_ok is None {
              fail_all_cascade_waits(
                track, @wire.req_err_internal_error, b"sibling subscribe send failed",
              )
              return
            }
          }

          // Await explicit sibling ACK (`loop_op_sub_track` flags=1) before registering TrackHub (§7.5)!
          let ack_opt = @async.with_timeout_opt(3000, () => {
            @cascade.read_loop_frame(tcp)
          }) catch {
            e => if @async.is_being_cancelled() { raise e } else { None }
          }
          guard ack_opt is Some((ahdr, _, _)) &&
            ahdr.op == @cascade.loop_op_sub_track &&
            ahdr.flags == b'\x01' else {
            fail_all_cascade_waits(
              track, @wire.req_err_does_not_exist, b"sibling track unavailable",
            )
            return
          }
          let v_alias = self.alloc_virtual_alias()
          guard self.relay.register_publisher(
              self.loop_pub_peer,
              track,
              v_alias,
            )
            is Some(tid) else {
            fail_all_cascade_waits(
              track, @wire.req_err_excessive_load, b"local track table full",
            )
            return
          }
          bound_alias = Some(v_alias)
          wake_all_rendezvous(clock.now_us())

          let rx_tracker = @cascade.LoopRxStreamTracker::new()
          while !self.stop_flag {
            let f_opt = Some(@cascade.read_loop_frame(tcp)) catch {
              e => if @async.is_being_cancelled() { raise e } else { None }
            }
            guard f_opt is Some((fhdr, fprops, fpay)) else { break }
            let now_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
            if fhdr.op == @cascade.loop_op_object_slice {
              if (Some(
                  rx_tracker.decode_to_fast_object(
                    tid, fhdr, fprops, fpay, now_ms,
                  ),
                ) catch {
                  _ => None
                })
                is Some(fobj) {
                ignore(self.relay.on_fast_object(fobj, now_ms))
              }
            } else if fhdr.op == @cascade.loop_op_subgroup_fin {
              rx_tracker.clear_subgroup(
                fhdr.track_slot,
                fhdr.group_id,
                fhdr.subgroup_id,
              )
              let eog = (
                  fhdr.flags.to_int() & @cascade.loop_flag_sg_eog.to_int()
                ) !=
                0
              self.relay.on_subgroup_finished(
                self.loop_pub_peer,
                v_alias,
                fhdr.group_id,
                eog,
                subgroup_id=fhdr.subgroup_id.to_uint64(),
                now_ms~,
              )
            } else if fhdr.op == @cascade.loop_op_subgroup_reset {
              rx_tracker.clear_subgroup(
                fhdr.track_slot,
                fhdr.group_id,
                fhdr.subgroup_id,
              )
              self.relay.on_upstream_stream_reset(
                self.loop_pub_peer,
                v_alias,
                fhdr.group_id,
                fhdr.subgroup_id.to_uint64(),
              )
            }
          }
        })
      }
    })

    // Coroutine C: Publish/withdraw announcements to siblings + `ClusterDirectory` sync.
    group.spawn_bg(no_wait=true, allow_failure=true, () => {
      let mut last_sync_ms = 0UL
      let mut last_gossip_pull_ms = 0UL
      while !self.stop_flag {
        // Drain immediate namespace announcements.
        while true {
          let ns_opt = @async.with_timeout_opt(20, () => {
            pending_ns_announces.get()
          }) catch {
            e => if @async.is_being_cancelled() { raise e } else { None }
          }
          guard ns_opt is Some(ns) else { break }
          if encode_ns_body(ns) is Some(nb) {
            self.broadcast_to_siblings(@cascade.loop_op_pub_ns, nb[:])
          }
          let now_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
          ignore(
            dir.publish_route(
              {
                namespace_prefix: ns,
                origin_node: self.cfg.node_id,
                hop_count: b'\x00',
                revision: 0UL,
                lease_until_ms: 0UL,
              },
              ttl_ms=@cluster.default_lease_ttl_ms,
              now_ms~,
            ) catch {
              e => if @async.is_being_cancelled() { raise e } else { false }
            },
          )
        }
        // Drain immediate namespace withdrawals.
        while true {
          let w_opt = pending_ns_withdraws.try_get() catch { _ => None }
          guard w_opt is Some(ns) else { break }
          if encode_ns_body(ns) is Some(nb) {
            self.broadcast_to_siblings(@cascade.loop_op_unpub_ns, nb[:])
          }
          dir.withdraw_route(ns, self.cfg.node_id) catch {
            e => if @async.is_being_cancelled() { raise e } else { () }
          }
        }
        let now_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
        if bound_quic_addr is Some(qaddr) &&
          (last_sync_ms == 0UL || now_ms - last_sync_ms >= 200UL) {
          last_sync_ms = now_ms
          if self.cfg.worker_slot == b'\x00' {
            let pub_uri = if self.cfg.public_uri.is_empty() {
              "moqt://\{qaddr}"
            } else {
              self.cfg.public_uri
            }
            let mesh_str = match bound_mesh_addr {
              Some(ma) => ma.to_string()
              None => ""
            }
            let st : @cluster.NodeStatus = if self.draining {
              Draining
            } else {
              Healthy
            }
            dir.register_or_renew_node(
              {
                node_id: self.cfg.node_id,
                public_uri: pub_uri,
                mesh_addr: mesh_str,
                worker_count: self.cfg.workers.to_byte(),
                status: st,
                revision: 0UL,
                lease_until_ms: 0UL,
              },
              ttl_ms=@cluster.default_lease_ttl_ms,
              now_ms~,
            ) catch {
              e => if @async.is_being_cancelled() { raise e } else { () }
            }
            if gossip_opt is Some(g) &&
              (
                last_gossip_pull_ms == 0UL ||
                now_ms - last_gossip_pull_ms >= 2000UL
              ) {
              last_gossip_pull_ms = now_ms
              g.request_anti_entropy() catch {
                e => if @async.is_being_cancelled() { raise e } else { () }
              }
            }
          }
          ignore(
            dir.sync(now_ms~) catch {
              e => if @async.is_being_cancelled() { raise e } else { [] }
            },
          )
        }
      }
    })

    // Coroutine D: Level 3 Dedicated Raw QUIC mTLS Mesh Server (`--mesh-listen`).
    if need_mesh {
      group.spawn_bg(no_wait=true, () => {
        let mcfg = @cascade.build_mesh_quic_server_config(
          bind_addr=self.cfg.mesh_listen_udp,
          node_id=self.cfg.node_id,
          worker_slot=self.cfg.worker_slot,
          cid_secret~,
          local_cert=self.mesh_cert,
          trusted_peer_certs=trusted_mesh_certs[:],
        )
        @driver.run_quic_udp_server(
          mcfg,
          self.mesh_cert,
          on_ready=maddr => bound_mesh_addr = Some(maddr),
          should_stop=() => self.stop_flag,
          on_drain=(ep, now_us) => {
            let now_ms = (now_us / 1000L).reinterpret_as_uint64()
            let dead : Array[Bytes] = []
            for cid, pc in self.mesh_conns {
              if !ep.conns.contains(cid) || pc.closed {
                dead.push(cid)
              } else if ep.conns.get(cid) is Some(s) {
                pc.moqt.on_timer(now_ms)
                pc.flush_moqt(s, now_us)
                pc.tick_rendezvous(
                  s,
                  self.relay,
                  now_us,
                  on_local_sub_miss=handle_sub_miss,
                  find_conn_by_peer=find_conn,
                  find_inflight_pull_by_track=find_pull,
                )
                pc.pump_media_out(s, self.relay, now_ms)
              }
            }
            for cid in dead {
              if self.mesh_conns.get(cid) is Some(pc) {
                cleanup_dead_peer(pc, now_us)
              }
              self.mesh_conns.remove(cid)
              self.mesh_sess_refs.remove(cid)
            }
          },
          on_session=(sess, now_us) => {
            let pc = match self.mesh_conns.get(sess.cid) {
              Some(c) => c
              None => {
                guard self.relay.add_peer() is Some(pid) else {
                  sess.close(
                    @wire.err_internal_error,
                    b"",
                    now_us,
                    application=true,
                  )
                  return
                }
                let c = ActivePeerConn::new(pid, is_mesh=true)
                self.mesh_conns[sess.cid] = c
                c
              }
            }
            self.mesh_sess_refs[sess.cid] = sess
            pc.on_quic_session_wake(
              sess,
              self.cfg.node_id,
              self.relay,
              now_us,
              on_local_sub_miss=handle_sub_miss,
              on_object_ingested=push_to_sibling_sinks,
              find_conn_by_peer=find_conn,
              find_inflight_pull_by_track=find_pull,
            )
          },
        )
      })
    }

    // Coroutine E: Level 3 Outbound Raw QUIC mTLS Puller (reuses 1 connection per `origin_node`
    // and deduplicates tracks via `MeshPullTable`, zero premature `SUBSCRIBE_OK`).
    let mesh_node_queues : Map[
      UInt16,
      @async.Queue[(UInt16, @wire.FullTrackName)],
    ] = Map([])
    group.spawn_bg(no_wait=true, () => {
      while !self.stop_flag {
        let mreq_opt = @async.with_timeout_opt(100, () => {
          self.pending_mesh_reqs.get()
        }) catch {
          e => if @async.is_being_cancelled() { raise e } else { None }
        }
        guard mreq_opt is Some((origin_node, mesh_ep, hop_count, track)) else {
          continue
        }
        match mesh_node_queues.get(origin_node) {
          Some(nq) =>
            ignore(nq.try_put((origin_node, track)) catch { _ => false })
          None => {
            let nq : @async.Queue[(UInt16, @wire.FullTrackName)] = @async.Queue(
              kind=Blocking(internal_queue_cap),
            )
            ignore(nq.try_put((origin_node, track)) catch { _ => false })
            mesh_node_queues[origin_node] = nq
            group.spawn_bg(no_wait=true, () => {
              defer mesh_node_queues.remove(origin_node)
              let cli_opt = Some(
                @cascade.MeshQuicClient::connect(
                  local_node=self.cfg.node_id,
                  hop_count~,
                  remote_endpoint=mesh_ep,
                  local_cert=self.mesh_cert,
                  trusted_peer_certs=trusted_mesh_certs[:],
                  server_name=self.cfg.mesh_sni,
                ),
              ) catch {
                _ => None
              }
              guard cli_opt is Some(mcli) else {
                while (nq.try_get() catch { _ => None }) is Some((_, tr)) {
                  fail_all_cascade_waits(
                    tr, @wire.req_err_internal_error, b"mesh client connect failed",
                  )
                }
                return
              }
              let u_opt = Some(
                @socket.UdpClient(@socket.Addr::parse(mesh_ep[:])),
              ) catch {
                _ => None
              }
              guard u_opt is Some(udp_cli) else {
                while (nq.try_get() catch { _ => None }) is Some((_, tr)) {
                  fail_all_cascade_waits(
                    tr, @wire.req_err_internal_error, b"mesh UDP dial failed",
                  )
                }
                return
              }
              defer udp_cli.close()
              defer mcli.fail_all_pulls(self.relay, self.mesh_pub_peer, on_sub_error=(
                tr,
                code,
                msg,
              ) => {
                fail_all_cascade_waits(
                  tr,
                  code,
                  @cluster.string_to_utf8_bytes(msg),
                )
              })

              let queued_before_est : Array[(UInt16, @wire.FullTrackName)] = []
              let rbuf = FixedArray::make(65536, b'\x00')
              let on_sub_ok = fn(
                _tr : @wire.FullTrackName,
                _alias : UInt64,
                _largest : @wire.Location?,
              ) {
                wake_all_rendezvous(clock.now_us())
              }
              let on_sub_error = fn(
                tr : @wire.FullTrackName,
                code : UInt64,
                msg : String,
              ) {
                fail_all_cascade_waits(
                  tr,
                  code,
                  @cluster.string_to_utf8_bytes(msg),
                )
              }

              while !self.stop_flag && !mcli.is_closed() {
                while (nq.try_get() catch { _ => None }) is Some(item) {
                  if mcli.is_established() {
                    if !mcli.subscribe_track(item.0, item.1) {
                      fail_all_cascade_waits(
                        item.1,
                        @wire.req_err_internal_error,
                        b"mesh subscribe rejected",
                      )
                    }
                  } else if queued_before_est.length() < 256 {
                    queued_before_est.push(item)
                  }
                }
                let us = clock.now_us()
                mcli.quic_cli.tick(us)
                mcli.step(
                  self.relay,
                  self.mesh_pub_peer,
                  us,
                  on_sub_ok~,
                  on_sub_error~,
                  on_ingested=push_to_sibling_sinks,
                )
                if mcli.is_established() && !queued_before_est.is_empty() {
                  while !queued_before_est.is_empty() {
                    let (onid, tr) = queued_before_est.remove(0)
                    if !mcli.subscribe_track(onid, tr) {
                      fail_all_cascade_waits(
                        tr, @wire.req_err_internal_error, b"mesh subscribe rejected",
                      )
                    }
                  }
                  mcli.step(
                    self.relay,
                    self.mesh_pub_peer,
                    clock.now_us(),
                    on_sub_ok~,
                    on_sub_error~,
                    on_ingested=push_to_sibling_sinks,
                  )
                }
                for pkt in mcli.quic_cli.poll_out(clock.now_us()) {
                  udp_cli.send(pkt) catch {
                    e => if @async.is_being_cancelled() { raise e } else { () }
                  }
                }
                let rx_opt = @async.with_timeout_opt(10, () => {
                  udp_cli.recv(rbuf)
                }) catch {
                  e => if @async.is_being_cancelled() { raise e } else { None }
                }
                if rx_opt is Some(n) && n > 0 {
                  let p = Bytes::from_array(rbuf[:n])
                  mcli.quic_cli.recv(p, clock.now_us()) catch {
                    _ => ()
                  }
                  mcli.step(
                    self.relay,
                    self.mesh_pub_peer,
                    clock.now_us(),
                    on_sub_ok~,
                    on_sub_error~,
                    on_ingested=push_to_sibling_sinks,
                  )
                }
              }
            })
          }
        }
      }
    })

    // Coroutine F: Authenticated Admin / Observability & Graceful Drain HTTP Server (`--admin-http`).
    if admin_srv_opt is Some(asrv) {
      group.spawn_bg(no_wait=true, () => {
        asrv.run_forever(
          (req, body_reader, conn) => {
            handle_admin_request(
              self, dir, clock, req, body_reader, conn, on_drain_triggered,
            )
          },
          allow_failure=true,
          max_connections=32,
        )
      })
    }

    // Wait briefly if `--mesh-listen` was requested so `bound_mesh_addr` is populated before `on_ready`.
    if need_mesh {
      for _w = 0; _w < 50 && bound_mesh_addr is None; _w = _w + 1 {
        @async.sleep(2)
      }
    }

    // Main QUIC/WebTransport + MOQT `RelayEngine` Server Loop (with `SIGTERM` graceful GOAWAY hook)!
    @driver.run_quic_udp_server(
      quic_cfg,
      self.cert,
      on_ready=qaddr => {
        bound_quic_addr = Some(qaddr)
        let a_addr = match admin_srv_opt {
          Some(s) => Some(s.addr)
          None => None
        }
        on_ready({
          node_id: self.cfg.node_id,
          worker_slot: self.cfg.worker_slot,
          quic_addr: qaddr,
          mesh_addr: bound_mesh_addr,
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
              on_local_sub_miss=handle_sub_miss,
              find_conn_by_peer=find_conn,
              find_inflight_pull_by_track=find_pull,
            )
            pc.pump_media_out(s, self.relay, now_ms)
          }
        }
        for cid in dead {
          if self.conns.get(cid) is Some(pc) {
            cleanup_dead_peer(pc, now_us)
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
          on_local_track_published=tr => notify_local_publish(tr.track_ns),
          on_local_track_unpublished=tr => {
            self.remove_local_ns_if_unused(tr.track_ns, pending_ns_withdraws)
          },
          on_local_ns_published=ns => notify_local_publish(ns),
          on_local_ns_unpublished=ns => {
            self.remove_local_ns_if_unused(ns, pending_ns_withdraws)
          },
          on_local_sub_miss=handle_sub_miss,
          on_object_ingested=push_to_sibling_sinks,
          on_subgroup_finished=(tr_name, gid, sgid, eog) => {
            broadcast_subgroup_ctl_to_sinks(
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
