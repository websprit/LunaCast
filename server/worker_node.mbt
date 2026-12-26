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
  mut final_status : UInt64?
}

///|
priv struct ActiveL2Pull {
  track : @wire.FullTrackName
  stop_q : @async.Queue[Unit]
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
priv struct WorkerRunCtx {
  dir : &@cluster.ClusterDirectory
  clock : @driver.MonotonicClock
  pending_ns_announces : @async.Queue[@wire.TrackNamespace]
  pending_ns_withdraws : @async.Queue[@wire.TrackNamespace]
  mut bound_quic_addr : @socket.Addr?
  mut bound_mesh_addr : @socket.Addr?
  mut kick_quic_tx : () -> Unit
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
/// Fixed 5-day quantization bucket (`432,000` seconds) ensuring all multi-worker processes derive
/// bit-identical `cert_der` and rotate in lockstep well inside W3C WebTransport's 14-day ceiling!
let public_cert_bucket_sec : Int64 = 432_000L

///|
fn extract_public_cert_san_host(uri : String) -> String {
  if uri.is_empty() {
    return "localhost"
  }
  let rest : StringView = if uri.has_prefix("https://") {
    uri[8:]
  } else if uri.has_prefix("moqt://") {
    uri[7:]
  } else {
    return "localhost"
  }
  let mut end = rest.length()
  for i = 0; i < rest.length(); i = i + 1 {
    let c = rest.code_unit_at(i).to_int()
    if c == 47 || c == 63 || c == 35 {
      end = i
      break
    }
  }
  if end <= 0 {
    return "localhost"
  }
  match parse_host_port_strict(rest[0:end]) {
    Some((host, _)) =>
      if host == "localhost" ||
        host == "127.0.0.1" ||
        host == "[::1]" ||
        host == "0.0.0.0" ||
        host == "[::]" {
        "localhost"
      } else if host.length() > 2 &&
        host.has_prefix("[") &&
        host.has_suffix("]") {
        host[1:host.length() - 1].to_owned()
      } else {
        host
      }
    None => "localhost"
  }
}

///|
/// Derive this node's public client-facing ECDSA P-256 certificate using a domain-separated seed
/// (or pre-derived `public_cert_subseed` on least-privilege workers) and matching `public_uri` SAN.
pub fn derive_public_cert(
  cfg : LunaCastConfig,
  serial_epoch~ : UInt64 = 0UL,
) -> @driver.ServerCert raise {
  let pub_seed = if cfg.public_cert_subseed.length() == 32 {
    cfg.public_cert_subseed
  } else {
    @cluster.derive_subkey(cfg.cert_seed[:], b"lunacast-public-cert-v1"[:])
  }
  let san_host = extract_public_cert_san_host(cfg.public_uri)
  @driver.generate_deterministic_p256_cert(
    pub_seed[:],
    host=san_host,
    valid_days=10,
    serial_epoch~,
  )
}

///|
fn derive_mesh_cert_and_ca(
  cfg : LunaCastConfig,
) -> (@driver.ServerCert, Bytes) raise {
  if cfg.mesh_cert_subseed.length() == 32 && !cfg.mesh_leaf_cert_der.is_empty() {
    let rebuilt = @driver.assemble_mesh_node_cert(
      cfg.mesh_leaf_cert_der,
      cfg.mesh_cert_subseed[:],
    )
    return (rebuilt, cfg.mesh_ca_cert_der)
  }
  let sni = if cfg.mesh_sni.is_empty() { "localhost" } else { cfg.mesh_sni }
  let ca_subseed = @cluster.derive_subkey(
    cfg.cert_seed[:],
    b"lunacast-mesh-ca-v1"[:],
  )
  let mesh_seed = if cfg.mesh_cert_subseed.length() == 32 {
    cfg.mesh_cert_subseed
  } else {
    let domain = @cluster.string_to_utf8_bytes(
      "lunacast-mesh-cert-v1:\{cfg.node_id}",
    )
    @cluster.derive_subkey(cfg.cert_seed[:], domain[:])
  }
  @driver.generate_ca_signed_mesh_cert(
    ca_subseed[:],
    mesh_seed[:],
    host=sni,
    valid_days=90,
  )
}

///|
/// Derive this node's dedicated inter-node Raw QUIC mTLS certificate using a node-scoped
/// domain-separated seed (`lunacast-mesh-cert-v1:<node_id>`) signed by the Cluster Mesh Root CA
/// so distinct nodes never share leaf private keys yet mutually authenticate across K8s pods.
pub fn derive_mesh_cert(cfg : LunaCastConfig) -> @driver.ServerCert raise {
  let (cert, _) = derive_mesh_cert_and_ca(cfg)
  cert
}

///|
/// Derive only the public X.509 DER certificate of this configuration's Cluster Mesh Root CA
/// (`lunacast-mesh-ca-v1`), suitable for cross-domain `--trusted-cert-files` / `trusted_cert_ders`
/// peering without sharing `cert_seed` or any private key.
pub fn derive_mesh_ca_cert_der(cfg : LunaCastConfig) -> Bytes raise {
  let (_, ca_der) = derive_mesh_cert_and_ca(cfg)
  ca_der
}

///|
struct WorkerRuntime {
  cfg : LunaCastConfig
  auth : AuthVerifier
  admission : RoomAdmission
  mut cert : @driver.ServerCert
  public_tls_server : @driver.RotatingTlsServer
  mut cert_last_rotate_ms : UInt64
  mut cert_rotation_seq : UInt64
  mesh_cert : @driver.ServerCert
  mesh_ca_cert_der : Bytes
  relay : @relay.RelayEngine
  loop_pub_peer : @relay.PeerId
  loop_sub_peer : @relay.PeerId
  sfu_pub_peer : @relay.PeerId
  rooms : @sfu.RoomManager
  dynacast : @sfu.DynacastController
  room_speakers : Map[String, @sfu.ActiveSpeakerObserver]
  switcher_watch_by_name : Map[Bytes, Array[ActivePeerConn]]
  switcher_peer_keys : Map[@relay.PeerId, Array[Bytes]]
  switcher_tid_cache : Map[@relay.TrackId, Array[ActivePeerConn]?]
  temporal_rates : Map[@relay.TrackId, TemporalRate]
  audio_speaker_tid_cache : Map[
    @relay.TrackId,
    (@sfu.ActiveSpeakerObserver, String)?,
  ]
  parsed_room_catalogs : Map[String, (UInt64, @msf.MsfCatalog)]
  mut next_control_tick_ms : UInt64
  room_catalog_aliases : Map[String, UInt64]
  room_catalog_empty_since : Map[String, UInt64]
  muted_participant_roles : Map[String, Bool]
  pending_room_syncs : @async.Queue[Bytes]
  webhook_queue : @async.Queue[(String, @sfu.WebhookEvent)]
  agent_dispatched_rooms : Map[String, UInt64]
  active_recorder_peers : Map[(@relay.PeerId, String, String), Int64]
  conns : Map[Bytes, ActivePeerConn]
  sess_refs : Map[Bytes, @driver.QuicPeer]
  peer_to_cid : Map[@relay.PeerId, Bytes]
  mesh_conns : Map[Bytes, ActivePeerConn]
  mesh_sess_refs : Map[Bytes, @driver.QuicPeer]
  mesh_peer_to_cid : Map[@relay.PeerId, Bytes]
  loop_pulls : @cascade.LoopPullTable
  active_l2_pulls : Map[Bytes, ActiveL2Pull]
  sibling_fetches : SiblingFetchLimits
  active_l3_pulls : Map[Bytes, ActiveL3Pull]
  route_leases : RouteLeases
  sibling_pulls : Map[Byte, SiblingPulls]
  cascade_tree : CascadeTreeState
  pending_loop_reqs : @async.Queue[(Byte, UInt32, @wire.FullTrackName)]
  sibling_loops : Array[(Byte, String)]
  sibling_ns_owners : Map[Bytes, (@wire.TrackNamespace, Array[Byte])]
  // Track the publication instance separately from a user's token generation.
  local_room_tracks : Map[RoomTrackKey, (@relay.PeerId, Int64)]
  mut publication_seq : Int64
  mut room_sync_origin : String
  retired_room_tracks : Map[(Byte, RoomTrackKey), Int64]
  sibling_room_tracks : Map[(Byte, RoomTrackKey), Int64]
  sibling_recorders : Array[(Byte, String, String)]
  sibling_sinks : Map[Bytes, Array[SiblingSubSink]]
  mut sibling_sink_count : Int32
  l2_ctrl_conns : Map[String, @socket.Tcp]
  l2_ctrl_locks : Map[String, L2ControlSlot]
  pending_sibling_resync : Map[Byte, String]
  pending_mesh_reqs : @async.Queue[(UInt16, String, Byte, @wire.FullTrackName)]
  pending_mesh_unsubs : @async.Queue[(UInt16, @wire.FullTrackName)]
  local_published_ns : Map[Bytes, @wire.TrackNamespace]
  mut virtual_alias_seq : UInt64
  mut loop_sub_req_seq : UInt64
  mut last_cascade_reap_ms : UInt64
  mut draining : Bool
  mut directory_ready : Bool
  pending_revocations : Map[String, Int64]
  mut drain_target_uri : String
  mut stop_flag : Bool
  mut active_ws_conns : Int32
  ws_peers : Map[@relay.PeerId, ActiveWsPeer]
  /// Monotonic process startup generation fencing stale zombie writes in `ClusterDirectory`.
  node_epoch : UInt64
  /// Short-term L3 failover penalty map (`origin_node -> penalized_until_ms`, capped at 128).
  l3_origin_penalty_until_ms : Map[UInt16, UInt64]
  admin_limiter : AdminRateLimiter
  track_rate_limiter : TrackRateLimiter
  mut cascade_upstream_pulls_total : UInt64
  mut cascade_bytes_total : UInt64
  mut directory_full_resyncs_cached : UInt64
  sub_setup_hist : FixedHistogram8
  first_frame_hist : FixedHistogram8
  sfu_tick_hist : FixedHistogram8
  upstream_setup_hist : FixedHistogram8
  track_pub_start_ms : Map[Bytes, UInt64]
  /// Plan B whole-node metrics cache on Worker 0 (`sibling_slot -> WorkerMetricsSnapshot`).
  sibling_metrics : Map[Byte, WorkerMetricsSnapshot]
}

///|
/// Keep the default per-worker limit unless the operator specifies a
/// node budget. Give each low slot one remainder byte so the sum is exact.
fn LunaCastConfig::relay_config(self : LunaCastConfig) -> @relay.RelayConfig {
  let defaults = @relay.RelayConfig::default()
  if self.node_cache_mib == 0 {
    return defaults
  }
  let bytes = self.node_cache_mib.to_int64() * 1_048_576L
  let count = self.workers.to_int64()
  let extra = if self.worker_slot.to_int().to_int64() < bytes % count {
    1L
  } else {
    0L
  }
  { ..defaults, global_cache_cap_bytes: bytes / count + extra, }
}

///|
pub fn WorkerRuntime::new(cfg : LunaCastConfig) -> WorkerRuntime raise {
  match cfg.validate_runtime_security() {
    Ok(_) => ()
    Err(msg) => raise Failure::Failure(msg)
  }
  let init_bucket = (@async.now() / 1000L / public_cert_bucket_sec).reinterpret_as_uint64()
  let cert = derive_public_cert(cfg)
  let public_tls_server = @driver.RotatingTlsServer::new(cert, alpn=[
    "moqt-23", "h3",
  ])
  let (mesh_cert, mesh_ca_cert_der) = derive_mesh_cert_and_ca(cfg)
  let relay = @relay.RelayEngine::new(config=cfg.relay_config())
  guard relay.add_peer(is_internal=true) is Some(loop_pub_peer) else {
    raise Failure::Failure("failed allocating internal loop_pub_peer")
  }
  guard relay.add_peer(is_internal=true, control_only=true)
    is Some(loop_sub_peer) else {
    raise Failure::Failure("failed allocating internal loop_sub_peer")
  }
  guard relay.add_peer(is_internal=true) is Some(sfu_pub_peer) else {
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
    issuer=cfg.auth_issuer,
    audience=cfg.auth_audience,
  )
  let rand2 = @driver.crypto_rand(2)
  let rand_lo = (rand2.unsafe_get(0).to_uint64() << 8) |
    rand2.unsafe_get(1).to_uint64()
  let wall_ms = (@async.now() & 0xFFFF_FFFF_FFFFL).reinterpret_as_uint64()
  let mut node_epoch = (wall_ms << 16) | rand_lo
  if node_epoch == 0UL {
    node_epoch = 1UL
  }
  {
    cfg,
    auth,
    admission: RoomAdmission::new(cfg~),
    cert,
    public_tls_server,
    cert_last_rotate_ms: 0UL,
    cert_rotation_seq: init_bucket,
    mesh_cert,
    mesh_ca_cert_der,
    relay,
    loop_pub_peer,
    loop_sub_peer,
    sfu_pub_peer,
    rooms: @sfu.RoomManager::new(),
    dynacast: @sfu.DynacastController::new(),
    room_speakers: Map([]),
    switcher_watch_by_name: Map([]),
    switcher_peer_keys: Map([]),
    switcher_tid_cache: Map([]),
    temporal_rates: Map([]),
    audio_speaker_tid_cache: Map([]),
    parsed_room_catalogs: Map([]),
    next_control_tick_ms: 0UL,
    room_catalog_aliases: Map([]),
    room_catalog_empty_since: Map([]),
    muted_participant_roles: Map([]),
    pending_room_syncs: @async.Queue(kind=Blocking(internal_queue_cap)),
    webhook_queue: @async.Queue(kind=Blocking(internal_queue_cap)),
    agent_dispatched_rooms: Map([]),
    active_recorder_peers: Map([]),
    conns: Map([]),
    sess_refs: Map([]),
    peer_to_cid: Map([]),
    mesh_conns: Map([]),
    mesh_sess_refs: Map([]),
    mesh_peer_to_cid: Map([]),
    loop_pulls: @cascade.LoopPullTable::new(),
    active_l2_pulls: Map([]),
    sibling_fetches: SiblingFetchLimits::new(),
    active_l3_pulls: Map([]),
    route_leases: RouteLeases::new(),
    sibling_pulls: Map([]),
    cascade_tree: CascadeTreeState::new(),
    pending_loop_reqs: @async.Queue(kind=Blocking(internal_queue_cap)),
    sibling_loops,
    sibling_ns_owners: Map([]),
    local_room_tracks: Map([]),
    publication_seq: @async.now() * 1000L,
    sibling_room_tracks: Map([]),
    room_sync_origin: "",
    retired_room_tracks: Map([]),
    sibling_recorders: [],
    sibling_sinks: Map([]),
    sibling_sink_count: 0,
    l2_ctrl_conns: Map([]),
    l2_ctrl_locks: Map([]),
    pending_sibling_resync: Map([]),
    pending_mesh_reqs: @async.Queue(kind=Blocking(internal_queue_cap)),
    pending_mesh_unsubs: @async.Queue(kind=Blocking(internal_queue_cap)),
    local_published_ns: Map([]),
    virtual_alias_seq: 10_000UL,
    loop_sub_req_seq: 1UL,
    last_cascade_reap_ms: 0UL,
    draining: false,
    directory_ready: false,
    pending_revocations: Map([]),
    drain_target_uri: "",
    stop_flag: false,
    active_ws_conns: 0,
    ws_peers: Map([]),
    node_epoch,
    l3_origin_penalty_until_ms: Map([]),
    admin_limiter: AdminRateLimiter::new(cfg.admin_rate_limit_rpm),
    track_rate_limiter: TrackRateLimiter::new(cfg.publication_limit()),
    cascade_upstream_pulls_total: 0UL,
    cascade_bytes_total: 0UL,
    directory_full_resyncs_cached: 0UL,
    sub_setup_hist: FixedHistogram8::new(),
    first_frame_hist: FixedHistogram8::new(),
    sfu_tick_hist: FixedHistogram8::new(),
    upstream_setup_hist: FixedHistogram8::new(),
    track_pub_start_ms: Map([]),
    sibling_metrics: Map([]),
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
  if self.peer_to_cid.get(peer_id) is Some(cid) &&
    self.conns.get(cid) is Some(pc) {
    return latest_grant_claims(pc.stream_grants)
  }
  if self.ws_peers.get(peer_id) is Some(wp) {
    return latest_grant_claims(wp.stream_grants)
  }
  None
}

///|
fn WorkerRuntime::deliver_dc_any(
  self : WorkerRuntime,
  dc : @relay.DownstreamControl,
  now_us : Int64,
) -> Unit {
  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  deliver_downstream_ctrl_to_peer(dc, now_us, find_conn, on_ws_dc=ws_dc => {
    let target_peer = match ws_dc {
      @relay.PublishDone(peer~, ..)
      | @relay.PublishStateChanged(peer~, ..)
      | @relay.InitiatePublish(peer~, ..) => peer
    }
    if self.ws_peers.get(target_peer) is Some(wp) {
      (wp.dc_fn)(ws_dc)
    }
  })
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
  now_ms~ : UInt64 = 0UL,
) -> Unit {
  if slot == self.cfg.worker_slot ||
    addr.is_empty() ||
    !is_loopback_bind_addr(addr) {
    return
  }
  for i = 0; i < self.sibling_loops.length(); i = i + 1 {
    if self.sibling_loops[i].0 == slot {
      let old_addr = self.sibling_loops[i].1
      if old_addr == addr {
        return
      }
      self.l2_ctrl_locks.remove(old_addr)
      if self.l2_ctrl_conns.get(old_addr) is Some(old_tcp) {
        old_tcp.close()
        self.l2_ctrl_conns.remove(old_addr)
      }
      // Purge stale namespace & room-track ownership records from a restarted/replaced sibling slot.
      let lost : Array[@wire.TrackNamespace] = []
      for _, (ns, slots) in self.sibling_ns_owners {
        if slots.contains(slot) {
          lost.push(ns)
        }
      }
      for ns in lost {
        self.remove_sibling_ns(ns, slot)
      }
      self.sibling_pulls.remove(slot)
      self.purge_restarted_sibling_rooms(slot, now_ms)
      self.sibling_loops[i] = (slot, addr)
      self.pending_sibling_resync[slot] = addr
      return
    }
  }
  if self.sibling_loops.length() < 256 {
    self.sibling_loops.push((slot, addr))
    self.pending_sibling_resync[slot] = addr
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
  now_ms~ : UInt64 = 0UL,
) -> Unit {
  if owner_slot == self.cfg.worker_slot {
    return
  }
  if !self.sibling_pulls.contains(owner_slot) {
    self.sibling_pulls[owner_slot] = SiblingPulls::new(now_ms)
  }
  let key = lease_key(ns)
  if self.sibling_ns_owners.get(key) is Some((_, slots)) {
    if !slots.contains(owner_slot) {
      slots.push(owner_slot)
    }
  } else if self.sibling_ns_owners.length() < @cluster.default_max_routes {
    self.route_leases.dirty = true
    self.sibling_ns_owners[key] = (ns, [owner_slot])
  }
}

///|
fn WorkerRuntime::remove_sibling_ns(
  self : WorkerRuntime,
  ns : @wire.TrackNamespace,
  owner_slot : Byte,
) -> Unit {
  let key = lease_key(ns)
  guard self.sibling_ns_owners.get(key) is Some((_, slots)) else { return }
  for i, slot in slots {
    if slot == owner_slot {
      ignore(slots.remove(i))
      if slots.is_empty() {
        self.sibling_ns_owners.remove(key)
        self.route_leases.dirty = true
      }
      return
    }
  }
}

///|
fn WorkerRuntime::has_any_sibling_ns(
  self : WorkerRuntime,
  ns : @wire.TrackNamespace,
) -> Bool {
  self.sibling_ns_owners.contains(lease_key(ns))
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
  for _, entry in self.sibling_ns_owners {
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
    sess_map : Map[Bytes, @driver.QuicPeer],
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
  for _, wp in self.ws_peers {
    (wp.ext_ns_fn)(ns, is_announce)
  }
}

///|
fn WorkerRuntime::find_sibling_owner(
  self : WorkerRuntime,
  target_ns : @wire.TrackNamespace,
) -> Byte? {
  for _, (pfx, slots) in self.sibling_ns_owners {
    if @cluster.namespace_is_prefix(pfx, target_ns) {
      return Some(slots[0])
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
  let was_draining = self.draining
  self.draining = true
  self.drain_target_uri = new_uri
  let mut notified = 0
  for cid, pconn in self.conns {
    if self.sess_refs.get(cid) is Some(sess) {
      pconn.send_graceful_drain(sess, new_uri, now_us)
      notified += 1
    }
  }
  if !was_draining {
    notified += self.ws_peers.length()
  }
  notified
}

///|
fn WorkerRuntime::find_conn_by_peer(
  self : WorkerRuntime,
  target_pid : @relay.PeerId,
) -> (ActivePeerConn, @driver.QuicPeer)? {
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
  for _, wp in self.ws_peers {
    for p in wp.published_prefixes {
      if p == ns {
        return true
      }
    }
    for t in wp.published_tracks {
      if t.track_ns == ns {
        return true
      }
    }
  }
  if !self.room_catalog_aliases.is_empty() {
    for rid, _ in self.room_catalog_aliases {
      if self.rooms.has_room(rid) {
        let rid_b = @cluster.string_to_utf8_bytes(rid)
        if (Some(@msf.room_catalog_track(rid_b)) catch { _ => None })
          is Some(ctr) &&
          ctr.track_ns == ns {
          return true
        }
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
  let key = lease_key(ns)
  if self.local_published_ns.contains(key) {
    self.route_leases.dirty = true
    self.local_published_ns.remove(key)
    ignore(withdraw_q.try_put(ns) catch { _ => false })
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
  for _, wp in self.ws_peers {
    let mut i = 0
    while i < wp.pending_rendezvous.length() {
      let rv = wp.pending_rendezvous[i]
      if rv.is_cascade_wait && rv.track == tr {
        ignore(wp.pending_rendezvous.remove(i))
        (wp.cascade_err_fn)(rv.stream_id, code, reason)
      } else {
        i += 1
      }
    }
  }
}
