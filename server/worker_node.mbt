///|
/// Unified LunaCast Worker Runtime (`WorkerRuntime`):
/// - Runs single-core QUIC/WebTransport/MOQT `RelayEngine` worker loop (`workers = 1` -> 0 IPC hops)
/// - Bridges Level 2 intra-node 32-byte Loopback TCP cascade (`l2_cascade.mbt`)
/// - Bridges Level 3 inter-node Raw QUIC mTLS cascade & `ClusterDirectory` sync (`l3_mesh.mbt`)
/// - Coordinates authenticated `POST /drain` AND OS `SIGTERM` cancellation graceful `GOAWAY` drain

///|
let max_sibling_sinks : Int32 = 4096

///|
let internal_queue_cap : Int32 = 256

///|
priv struct SiblingSubSink {
  peer_slot : Byte
  track_slot : UInt32
  tx_queue : @async.Queue[Bytes]
  mut queued_frames : Int32
  mut active : Bool
}

///|
priv struct ActiveL2Pull {
  track : @wire.FullTrackName
  tcp : @socket.Tcp
  opened_ms : UInt64
  mut unsub_requested : Bool
}

///|
priv struct ActiveL3Pull {
  track : @wire.FullTrackName
  mut origin_node : UInt16
  opened_ms : UInt64
  candidates : Array[(UInt16, String, Byte)]
  mut next_cand_idx : Int32
}

///|
fn hrw_origin_score(
  track : @wire.FullTrackName,
  origin_node : UInt16,
) -> UInt64 {
  let mut h = 0xCBF2_9CE4_8422_2325UL
  for part in track.track_ns.parts {
    for i = 0; i < part.length(); i = i + 1 {
      h = (h ^ part.unsafe_get(i).to_uint64()) * 0x100_0000_01B3UL
    }
    h = (h ^ 0xFFUL) * 0x100_0000_01B3UL
  }
  for i = 0; i < track.name.length(); i = i + 1 {
    h = (h ^ track.name.unsafe_get(i).to_uint64()) * 0x100_0000_01B3UL
  }
  h = (h ^ origin_node.to_uint64()) * 0x100_0000_01B3UL
  h ^ (h >> 33)
}

///|
/// Rank multi-origin L3 cascade candidates deterministically:
/// 1. Non-Draining (Healthy) nodes strictly before Draining nodes
/// 2. Lower `hop_count` strictly before higher `hop_count`
/// 3. Highest HRW rendezvous score (`hrw_origin_score`) for stable track-to-origin pinning
pub fn rank_l3_route_origins(
  local_node : UInt16,
  track : @wire.FullTrackName,
  origins : Array[@cluster.RouteOrigin],
  get_node : (UInt16) -> @cluster.NodeRecord?,
) -> Array[(UInt16, String, Byte)] {
  let scored : Array[(Bool, Int32, UInt64, UInt16, String, Byte)] = []
  for orig in origins {
    if !@cluster.can_accept_cascade_route(
        local_node,
        orig.origin_node,
        orig.hop_count,
      ) {
      continue
    }
    guard get_node(orig.origin_node) is Some(nd) && !nd.mesh_addr.is_empty() else {
      continue
    }
    let is_draining = nd.status == @cluster.Draining
    let next_hop = if orig.hop_count.to_int() >= 254 {
      b'\xFF'
    } else {
      (orig.hop_count.to_int() + 1).to_byte()
    }
    let hrw = hrw_origin_score(track, orig.origin_node)
    scored.push(
      (
        is_draining,
        orig.hop_count.to_int(),
        hrw,
        orig.origin_node,
        nd.mesh_addr,
        next_hop,
      ),
    )
  }
  // Insertion sort (origin lists per namespace are small, typically 1..16).
  for i = 1; i < scored.length(); i = i + 1 {
    let cur = scored[i]
    let mut j = i - 1
    while j >= 0 {
      let prev = scored[j]
      let better = if cur.0 != prev.0 {
        !cur.0
      } else if cur.1 != prev.1 {
        cur.1 < prev.1
      } else {
        cur.2 > prev.2
      }
      if better {
        scored[j + 1] = prev
        j -= 1
      } else {
        break
      }
    }
    scored[j + 1] = cur
  }
  let out : Array[(UInt16, String, Byte)] = Array(capacity=scored.length())
  for item in scored {
    out.push((item.3, item.4, item.5))
  }
  out
}

///|
priv struct WorkerRunCtx {
  dir : &@cluster.ClusterDirectory
  clock : @driver.MonotonicClock
  pending_ns_announces : @async.Queue[@wire.TrackNamespace]
  pending_ns_withdraws : @async.Queue[@wire.TrackNamespace]
  pending_ext_ns_announces : @async.Queue[@wire.TrackNamespace]
  pending_ext_ns_withdraws : @async.Queue[@wire.TrackNamespace]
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
  priv auth : AuthVerifier
  priv cert : @driver.ServerCert
  priv mesh_cert : @driver.ServerCert
  priv relay : @relay.RelayEngine
  priv loop_pub_peer : @relay.PeerId
  priv loop_sub_peer : @relay.PeerId
  priv mesh_pub_peer : @relay.PeerId
  priv sfu_pub_peer : @relay.PeerId
  priv rooms : @sfu.RoomManager
  priv room_catalog_aliases : Map[String, UInt64]
  priv webhook_queue : @async.Queue[(String, @sfu.WebhookEvent)]
  priv conns : Map[Bytes, ActivePeerConn]
  priv sess_refs : Map[Bytes, @conn.Session[@socket.Addr]]
  priv peer_to_cid : Map[@relay.PeerId, Bytes]
  priv mesh_conns : Map[Bytes, ActivePeerConn]
  priv mesh_sess_refs : Map[Bytes, @conn.Session[@socket.Addr]]
  priv mesh_peer_to_cid : Map[@relay.PeerId, Bytes]
  priv loop_pulls : @cascade.LoopPullTable
  priv active_l2_pulls : Map[Bytes, ActiveL2Pull]
  priv active_l3_pulls : Map[Bytes, ActiveL3Pull]
  priv pending_loop_reqs : @async.Queue[(Byte, UInt32, @wire.FullTrackName)]
  priv sibling_loops : Array[(Byte, String)]
  priv sibling_ns_owners : Array[(@wire.TrackNamespace, Byte)]
  priv sibling_sinks : Map[Bytes, Array[SiblingSubSink]]
  priv mut sibling_sink_count : Int32
  priv l2_ctrl_conns : Map[String, @socket.Tcp]
  priv pending_mesh_reqs : @async.Queue[
    (UInt16, String, Byte, @wire.FullTrackName),
  ]
  priv pending_mesh_unsubs : @async.Queue[(UInt16, @wire.FullTrackName)]
  priv local_published_ns : Array[@wire.TrackNamespace]
  priv mut virtual_alias_seq : UInt64
  priv mut loop_sub_req_seq : UInt64
  priv mut last_cascade_reap_ms : UInt64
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
  guard relay.add_peer() is Some(sfu_pub_peer) else {
    raise Failure::Failure("failed allocating internal sfu_pub_peer")
  }
  let sibling_loops : Array[(Byte, String)] = Array(
    capacity=cfg.sibling_loops.length(),
  )
  for entry in cfg.sibling_loops {
    sibling_loops.push(entry)
  }
  let auth = AuthVerifier::new(
    hs256_secret=cfg.auth_jwt_secret,
    ed25519_pub=cfg.auth_jwt_ed25519_pub,
    required_root=cfg.auth_required_root,
  )
  {
    cfg,
    auth,
    cert,
    mesh_cert,
    relay,
    loop_pub_peer,
    loop_sub_peer,
    mesh_pub_peer,
    sfu_pub_peer,
    rooms: @sfu.RoomManager::new(),
    room_catalog_aliases: Map([]),
    webhook_queue: @async.Queue(kind=Blocking(internal_queue_cap)),
    conns: Map([]),
    sess_refs: Map([]),
    peer_to_cid: Map([]),
    mesh_conns: Map([]),
    mesh_sess_refs: Map([]),
    mesh_peer_to_cid: Map([]),
    loop_pulls: @cascade.LoopPullTable::new(),
    active_l2_pulls: Map([]),
    active_l3_pulls: Map([]),
    pending_loop_reqs: @async.Queue(kind=Blocking(internal_queue_cap)),
    sibling_loops,
    sibling_ns_owners: [],
    sibling_sinks: Map([]),
    sibling_sink_count: 0,
    l2_ctrl_conns: Map([]),
    pending_mesh_reqs: @async.Queue(kind=Blocking(internal_queue_cap)),
    pending_mesh_unsubs: @async.Queue(kind=Blocking(internal_queue_cap)),
    local_published_ns: [],
    virtual_alias_seq: 10_000UL,
    loop_sub_req_seq: 1UL,
    last_cascade_reap_ms: 0UL,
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
pub fn WorkerRuntime::auth_verifier(self : WorkerRuntime) -> AuthVerifier {
  self.auth
}

///|
pub fn WorkerRuntime::room_manager(self : WorkerRuntime) -> @sfu.RoomManager {
  self.rooms
}

///|
/// Return the latest verified `AuthClaims` bound to `peer_id` (used by SFU room governance).
pub fn WorkerRuntime::peer_auth_claims(
  self : WorkerRuntime,
  peer_id : @relay.PeerId,
) -> AuthClaims? {
  match self.peer_to_cid.get(peer_id) {
    Some(cid) =>
      match self.conns.get(cid) {
        Some(pc) => pc.last_claims
        None => None
      }
    None => None
  }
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
/// Return the total count of active outbound L2 + L3 cascade track pulls on this worker.
pub fn WorkerRuntime::active_cascade_pull_count(self : WorkerRuntime) -> Int32 {
  self.active_l2_pulls.length() + self.active_l3_pulls.length()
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
fn WorkerRuntime::has_any_sibling_ns(
  self : WorkerRuntime,
  ns : @wire.TrackNamespace,
) -> Bool {
  for i = 0; i < self.sibling_ns_owners.length(); i = i + 1 {
    if self.sibling_ns_owners[i].0 == ns {
      return true
    }
  }
  false
}

///|
fn extract_ns_suffix(
  sub_prefix : @wire.TrackNamespace,
  full_ns : @wire.TrackNamespace,
) -> @wire.TrackNamespace? {
  if !@cluster.namespace_is_prefix(sub_prefix, full_ns) {
    return None
  }
  let p_len = sub_prefix.parts.length()
  let suffix_parts : Array[Bytes] = Array(
    capacity=full_ns.parts.length() - p_len,
  )
  for i = p_len; i < full_ns.parts.length(); i = i + 1 {
    suffix_parts.push(full_ns.parts[i])
  }
  Some({ parts: suffix_parts, })
}

///|
/// Return deduplicated namespace suffixes matching `sub_prefix` published on sibling workers
/// or remote cluster nodes (used to hydrate initial `SUBSCRIBE_NAMESPACE` snapshots across L2/L3).
fn WorkerRuntime::query_external_ns_suffixes(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  sub_prefix : @wire.TrackNamespace,
  now_ms : UInt64,
) -> Array[@wire.TrackNamespace] {
  let out : Array[@wire.TrackNamespace] = []
  let push_unique = fn(sfx : @wire.TrackNamespace) -> Unit {
    for existing in out {
      if existing == sfx {
        return
      }
    }
    out.push(sfx)
  }
  for entry in self.sibling_ns_owners {
    if extract_ns_suffix(sub_prefix, entry.0) is Some(sfx) {
      push_unique(sfx)
    }
  }
  for
    rns in ctx.dir.lookup_sub_namespaces(
      sub_prefix,
      exclude_node=self.cfg.node_id,
      now_ms~,
    ) {
    if extract_ns_suffix(sub_prefix, rns) is Some(sfx) {
      push_unique(sfx)
    }
  }
  out
}

///|
/// Fan out a live L2 sibling or L3 remote namespace `Announce` / `Done` transition to all
/// connected `SUBSCRIBE_NAMESPACE` peers on this worker.
fn WorkerRuntime::fanout_external_ns_event(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  ns : @wire.TrackNamespace,
  is_announce : Bool,
  now_us : Int64,
) -> Unit {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  // Never emit `NAMESPACE_DONE` if any local, sibling, or remote source still publishes `ns`!
  if !is_announce {
    if self.has_remaining_local_ns(ns) || self.has_any_sibling_ns(ns) {
      return
    }
    let rem = ctx.dir.lookup_sub_namespaces(
      ns,
      exclude_node=self.cfg.node_id,
      now_ms~,
    )
    for rns in rem {
      if rns == ns {
        return
      }
    }
  } else if self.has_remaining_local_ns(ns) {
    // Already announced by local publisher.
    return
  }

  let emit_on_map = fn(
    conn_map : Map[Bytes, ActivePeerConn],
    sess_map : Map[Bytes, @conn.Session[@socket.Addr]],
  ) -> Unit {
    for cid, pc in conn_map {
      if pc.closed {
        continue
      }
      let mut sent_any = false
      for entry in pc.req_streams {
        if entry.1 is SubNamespace(_, sub_prefix) &&
          extract_ns_suffix(sub_prefix, ns) is Some(sfx) {
          let msg = if is_announce {
            @wire.ControlMsg::Namespace(suffix=sfx, params=[])
          } else {
            @wire.ControlMsg::NamespaceDone(suffix=sfx)
          }
          if pc.moqt.send_namespace_msg(entry.0, msg) {
            sent_any = true
          }
        }
      }
      if sent_any {
        if sess_map.get(cid) is Some(s) {
          pc.flush_moqt(s, now_us)
        }
      }
    }
  }
  emit_on_map(self.conns, self.sess_refs)
  emit_on_map(self.mesh_conns, self.mesh_sess_refs)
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
  if self.peer_to_cid.get(target_pid) is Some(cid) {
    if self.conns.get(cid) is Some(pc) && self.sess_refs.get(cid) is Some(s) {
      return Some((pc, s))
    }
  }
  if self.mesh_peer_to_cid.get(target_pid) is Some(cid) {
    if self.mesh_conns.get(cid) is Some(pc) &&
      self.mesh_sess_refs.get(cid) is Some(s) {
      return Some((pc, s))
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
fn WorkerRuntime::has_cascade_consumers(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> Bool {
  if self.relay.has_active_subs(track) {
    return true
  }
  let tkey = @relay.encode_track_key(track)
  if self.sibling_sinks.get(tkey) is Some(arr) {
    for s in arr {
      if s.active {
        return true
      }
    }
  }
  for _, pc in self.conns {
    if !pc.closed {
      for rv in pc.pending_rendezvous {
        if rv.track == track {
          return true
        }
      }
    }
  }
  for _, pc in self.mesh_conns {
    if !pc.closed {
      for rv in pc.pending_rendezvous {
        if rv.track == track {
          return true
        }
      }
    }
  }
  false
}

///|
/// Reclaim idle L2 Loopback and L3 Mesh upstream pulls once all local and sibling consumers detach.
fn WorkerRuntime::reap_idle_cascade_pulls(
  self : WorkerRuntime,
  now_ms : UInt64,
) -> Unit {
  if self.active_l2_pulls.is_empty() && self.active_l3_pulls.is_empty() {
    return
  }
  if now_ms < self.last_cascade_reap_ms ||
    now_ms - self.last_cascade_reap_ms < 50UL {
    return
  }
  self.last_cascade_reap_ms = now_ms
  for _, l2 in self.active_l2_pulls {
    if !l2.unsub_requested &&
      now_ms >= l2.opened_ms &&
      now_ms - l2.opened_ms >= 80UL &&
      !self.has_cascade_consumers(l2.track) {
      l2.unsub_requested = true
      l2.tcp.close()
    }
  }
  let idle_l3 : Array[(Bytes, UInt16, @wire.FullTrackName)] = []
  for tkey, l3 in self.active_l3_pulls {
    if now_ms >= l3.opened_ms &&
      now_ms - l3.opened_ms >= 80UL &&
      !self.has_cascade_consumers(l3.track) {
      idle_l3.push((tkey, l3.origin_node, l3.track))
    }
  }
  for item in idle_l3 {
    let (tkey, onid, tr) = item
    self.active_l3_pulls.remove(tkey)
    ignore(self.pending_mesh_unsubs.try_put((onid, tr)) catch { _ => false })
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
  let tkey = @relay.encode_track_key(track)
  // Fast idempotence guard: if an L2 or L3 pull is already active or in-flight for `track`,
  // NEVER re-acquire `loop_pulls` or push duplicate requests on `tick_rendezvous` retries!
  if self.relay.is_publisher_bound(track) ||
    self.loop_pulls.has_track(track) ||
    self.active_l2_pulls.contains(tkey) ||
    self.active_l3_pulls.contains(tkey) {
    return true
  }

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

  // 2. Check inter-node `ClusterDirectory` origins (Level 3: Raw QUIC mTLS single-pull),
  //    ranked by (non-Draining > lowest hop_count > HRW score) with automatic failover to origins[1..]!
  let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
  let origins = ctx.dir.lookup_route_origins(
    track.track_ns,
    exclude_node=self.cfg.node_id,
    now_ms~,
  )
  let ranked = rank_l3_route_origins(self.cfg.node_id, track, origins, nid => {
    ctx.dir.get_node(nid, now_ms~)
  })
  if !ranked.is_empty() {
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
    let (first_node, first_addr, first_hop) = ranked[0]
    let put_ok = self.pending_mesh_reqs.try_put(
      (first_node, first_addr, first_hop, track),
    ) catch {
      _ => false
    }
    if put_ok {
      self.active_l3_pulls[tkey] = {
        track,
        origin_node: first_node,
        opened_ms: now_ms,
        candidates: ranked,
        next_cand_idx: 1,
      }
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
    self.close_sibling_sinks_for_track(tr)
    self.remove_local_ns_if_unused(tr.track_ns, ctx.pending_ns_withdraws)
  }
}

///|
fn WorkerRuntime::close_l2_ctrl_conns(self : WorkerRuntime) -> Unit {
  let keys : Array[String] = []
  for k, tcp in self.l2_ctrl_conns {
    tcp.close()
    keys.push(k)
  }
  for k in keys {
    self.l2_ctrl_conns.remove(k)
  }
}
