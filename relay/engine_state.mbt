///|
/// Core Sans-I/O MoQ Relay engine (`TrackHub` + `RelayEngine`) aligned with
/// `draft-ietf-moq-transport-23` and `draft-ietf-moq-loc-05`.
///
/// Hot-path guarantees:
/// 1. Zero `Map` hash lookups on the media path: `rx_alias < 256` indexes a `FixedArray[TrackId]`
///    in $O(1)$; larger aliases binary-search a bounded flat array (`max_published_tracks_per_peer`).
/// 2. Zero whole-object payload reassembly on forwarding: multi-chunk objects stream straight
///    through `PeerPacer::enqueue_routed` piece-by-piece so `> 128 KiB` keyframes never stall or
///    drop under the 128 KiB per-peer pending ceiling.
/// 3. Zero closures/allocations on `poll_peer_next(peer, now_ms) -> PacerOp`.
/// 4. Complete control plane: reserved `[b"."]` rejection (§2.4.3), strict `uint8` parameter
///    typing, `RequestError` vs `SessionError` separation, `PUBLISH_DONE` with exact `stream_count`
///    (§9.9), `SUBSCRIBE_TRACKS (0x51)` auto-subscription (§9.17), `PAUSED`-aware upstream
///    aggregation, and upstream Subgroup `FIN` / `RESET_STREAM` propagation (§11.3.2).

///|
let fast_rx_alias_slots : Int32 = 256

///|
let max_active_rx_subgroups_per_peer : Int32 = 64

///|
let late_join_slice_bytes : Int32 = 16_384

///|
/// Action emitted when subscriber aggregation opens, closes, or requests a new GOP upstream.
#derive(Eq, Debug)
pub(all) enum UpstreamAction {
  SubscribeUpstream(
    peer~ : PeerId,
    track_id~ : TrackId,
    track~ : @wire.FullTrackName,
    filter~ : @wire.LocationFilter,
  )
  UnsubscribeUpstream(
    peer~ : PeerId,
    track_id~ : TrackId,
    track~ : @wire.FullTrackName,
  )
  /// Deduplicated `NEW_GROUP_REQUEST (0x32)` to trigger a fresh IDR Group upstream (§9.19.19).
  RequestNewGroupUpstream(
    peer~ : PeerId,
    track_id~ : TrackId,
    track~ : @wire.FullTrackName,
    requested_group~ : UInt64,
  )
}

///|
/// Control-plane message to send to a downstream subscriber session.
#derive(Eq, Debug)
pub(all) enum DownstreamControl {
  /// Send `PUBLISH_DONE` on subscription request stream `req_id` (§9.9).
  PublishDone(
    peer~ : PeerId,
    req_id~ : UInt64,
    status_code~ : UInt64,
    stream_count~ : UInt64,
    reason~ : Bytes,
  )
  /// Open a server-initiated `PUBLISH` request carrying `SUBSCRIBE_TRACKS_ID` (§9.17).
  InitiatePublish(
    peer~ : PeerId,
    subscribe_tracks_req_id~ : UInt64,
    sub_req_id~ : UInt64,
    track~ : @wire.FullTrackName,
    tx_alias~ : UInt64,
    largest~ : (UInt64, UInt64)?,
    params~ : Array[@wire.MessageParam],
    track_properties~ : Array[@wire.KeyValuePair],
  )
  /// Forward `PUBLISH_STATE_NOTIFY (0x22)` to downstream subscription `req_id` (§9.8).
  PublishStateChanged(
    peer~ : PeerId,
    req_id~ : UInt64,
    params~ : Array[@wire.MessageParam],
  )
}

///|
/// Namespace discovery notification for `SUBSCRIBE_NAMESPACE` peers.
#derive(Eq, Debug)
pub(all) enum NamespaceNotify {
  Announced(
    peer~ : PeerId,
    request_id~ : UInt64,
    suffix~ : @wire.TrackNamespace,
  )
  Done(peer~ : PeerId, request_id~ : UInt64, suffix~ : @wire.TrackNamespace)
}

///|
/// Result of processing a `SUBSCRIBE` request, cleanly separating session-fatal protocol
/// violations (`Table 20`) from request-level rejections (`Table 21`).
#derive(Eq, Debug)
pub(all) enum SubscribeResult {
  Ok(
    track_id~ : TrackId,
    tx_alias~ : UInt64,
    largest~ : (UInt64, UInt64)?,
    late_join_objects~ : Int32,
    upstream_deduped~ : Bool,
  )
  Rejected(code~ : UInt64, reason~ : String)
  ProtocolError(code~ : UInt64, reason~ : String)
}

///|
/// Result of handling a `FETCH` request against the local `GroupCache`.
#derive(Eq, Debug)
pub(all) enum FetchResult {
  ServedFromCache(track_id~ : TrackId, objects_written~ : Int32)
  CacheMiss(track_id~ : TrackId, upstream_peer~ : PeerId)
  Error(code~ : UInt64, reason~ : String)
}

///|
/// Worker-wide relay metrics snapshot.
pub(all) struct RelayStats {
  active_peers : Int32
  active_tracks : Int32
  total_objects_in : UInt64
  total_bytes_in : UInt64
  total_objects_fanned_out : UInt64
  upstream_dedup_hits : UInt64
  late_join_replays : UInt64
  cache_bytes_used : Int64
  cache_cap_bytes : Int64
  cache_evicted_groups : UInt64
  cache_hits : UInt64
  cache_misses : UInt64
  pacer_dropped_budget : UInt64
  pacer_dropped_ttl : UInt64
  pacer_dropped_stale_group : UInt64
}

///|
/// Per-track telemetry snapshot.
pub(all) struct TrackStats {
  kind : TrackKind
  subscribers : Int32
  objects_in : UInt64
  bytes_in : UInt64
  objects_fanned_out : UInt64
  cache_bytes_used : Int64
  cache_groups : Int32
  has_publisher : Bool
  upstream_subscribed : Bool
}

///|
/// Staged replay slice cursor allowing arbitrarily large cached keyframes (e.g. 200 KiB..1 MiB)
/// to stream into a 128 KiB-bounded `PeerPacer` across multiple drain cycles without overflow.
priv struct StagedReplay {
  group_id : UInt64
  subgroup_id : UInt64
  object_id : UInt64
  subgroup_first_object : Bool
  priority : Byte
  meta : @loc.LocFastMeta
  raw_props : Bytes
  payload : Bytes
  mut next_offset : Int32
}

///|
/// One subscriber entry stored densely inside `TrackHub.subs`.
priv struct SubBinding {
  peer_id : PeerId
  req_id : UInt64
  tx_alias : UInt64
  mut sub_priority : Byte
  group_order : GroupOrder
  mut raw_filter : @wire.LocationFilter
  mut range : ResolvedRange
  mut range_filter : CompiledFilterSet?
  mut paused : Bool
  mut sfu_congestion_paused : Bool
  mut delivery_timeout_ms : UInt64
  staged_replays : Array[StagedReplay]
  mut staged_head : Int32
}

///|
/// Active `SUBSCRIBE_TRACKS` registration held by a peer (§9.17).
priv struct SubTracksEntry {
  peer_id : PeerId
  req_id : UInt64
  prefix : @wire.TrackNamespace
  params : Array[@wire.MessageParam]
  track_filter : CompiledFilterSet?
  spawned_req_ids : Array[UInt64]
}

///|
priv struct PeerSubRef {
  req_id : UInt64
  track_id : TrackId
}

///|
/// Lightweight header/LOC metadata cache for an active upstream Subgroup so multi-chunk objects
/// and non-zero first objects preserve exact `FIRST_OBJECT`, `END_OF_GROUP`, and `LocFastMeta`.
#valtype
priv struct RxSubgroupCtx {
  stream_id : UInt64
  track_alias : UInt64
  group_id : UInt64
  subgroup_id : UInt64
  is_first_obj_mode : Bool
  first_object_flag : Bool
  end_of_group_flag : Bool
  has_seen_obj : Bool
  cur_object_id : UInt64
  cur_meta : @loc.LocFastMeta
}

///|
priv struct TrackHub {
  full_name : @wire.FullTrackName
  track_key : Bytes
  mut kind : TrackKind
  mut default_priority : Byte
  mut default_group_order : GroupOrder
  mut track_properties : Array[@wire.KeyValuePair]
  mut dynamic_groups : Bool
  /// Highest group successfully dispatched before the latest attempt.
  mut prior_new_group : UInt64?
  mut outstanding_new_group_req : UpstreamAction?
  mut latest_video_group : UInt64
  mut last_recovery : (UInt64, UInt64)?
  mut upstream_paused : Bool
  mut muted : Bool
  mut cache : TrackCache
  mut publisher_peer : PeerId
  mut publisher_bound : Bool
  mut upstream_subscribed : Bool
  mut upstream_largest : (UInt64, UInt64)?
  subs : Array[SubBinding]
  mut objects_in : UInt64
  mut bytes_in : UInt64
  mut objects_fanned_out : UInt64
}

///|
/// Per-peer relay state: hash-free `rx_alias -> TrackId` lookup + `PeerPacer`.
priv struct PeerState {
  pacer : PeerPacer
  is_internal : Bool
  rx_alias_fast : FixedArray[TrackId]
  /// Sorted flat array of `(rx_alias, TrackId)` for `rx_alias >= 256` (zero `Map` on hot path).
  rx_alias_extra : Array[(UInt64, TrackId)]
  published_bindings : Array[(UInt64, TrackId)]
  rx_subgroups : Array[RxSubgroupCtx]
  subs : Array[PeerSubRef]
  mut staged_replay_subs : Int32
  mut ns_entries : Int32
  mut next_tx_alias : UInt64
  mut next_server_req_id : UInt64
}

///|
fn PeerState::new(
  config : RelayConfig,
  is_server_side : Bool,
  is_internal : Bool,
) -> PeerState {
  {
    pacer: PeerPacer::new(config~, is_server_side~),
    is_internal,
    rx_alias_fast: FixedArray::make(fast_rx_alias_slots, TrackId::invalid()),
    rx_alias_extra: [],
    published_bindings: [],
    rx_subgroups: [],
    subs: [],
    staged_replay_subs: 0,
    ns_entries: 0,
    next_tx_alias: 0UL,
    next_server_req_id: if is_server_side {
      1UL
    } else {
      0UL
    },
  }
}

///|
fn PeerState::alloc_local_sub_req_id(self : PeerState) -> UInt64 {
  while true {
    let cand = self.next_server_req_id
    self.next_server_req_id += 2UL
    let mut conflict = false
    for i = 0; i < self.subs.length(); i = i + 1 {
      if self.subs[i].req_id == cand {
        conflict = true
        break
      }
    }
    if !conflict {
      return cand
    }
  }
  0UL
}

///|
fn PeerState::bind_rx_alias(
  self : PeerState,
  rx_alias : UInt64,
  track_id : TrackId,
  max_bindings : Int32,
) -> Bool {
  // Check if already bound -> update in place.
  for i = 0; i < self.published_bindings.length(); i = i + 1 {
    if self.published_bindings[i].0 == rx_alias {
      self.published_bindings[i] = (rx_alias, track_id)
      if rx_alias < fast_rx_alias_slots.to_uint64() {
        self.rx_alias_fast[rx_alias.to_int()] = track_id
      } else {
        for j = 0; j < self.rx_alias_extra.length(); j = j + 1 {
          if self.rx_alias_extra[j].0 == rx_alias {
            self.rx_alias_extra[j] = (rx_alias, track_id)
            break
          }
        }
      }
      return true
    }
  }
  if self.published_bindings.length() >= max_bindings {
    return false
  }
  self.published_bindings.push((rx_alias, track_id))
  if rx_alias < fast_rx_alias_slots.to_uint64() {
    self.rx_alias_fast[rx_alias.to_int()] = track_id
  } else {
    // Insert maintaining ascending `rx_alias` order for binary search.
    let mut lo = 0
    let mut hi = self.rx_alias_extra.length()
    while lo < hi {
      let mid = lo + ((hi - lo) >> 1)
      if self.rx_alias_extra[mid].0 < rx_alias {
        lo = mid + 1
      } else {
        hi = mid
      }
    }
    self.rx_alias_extra.insert(lo, (rx_alias, track_id))
  }
  true
}

///|
fn PeerState::unbind_rx_alias(self : PeerState, rx_alias : UInt64) -> Unit {
  if rx_alias < fast_rx_alias_slots.to_uint64() {
    self.rx_alias_fast[rx_alias.to_int()] = TrackId::invalid()
  } else {
    for i = 0; i < self.rx_alias_extra.length(); i = i + 1 {
      if self.rx_alias_extra[i].0 == rx_alias {
        ignore(self.rx_alias_extra.remove(i))
        break
      }
    }
  }
  for i = 0; i < self.published_bindings.length(); i = i + 1 {
    if self.published_bindings[i].0 == rx_alias {
      ignore(self.published_bindings.remove(i))
      break
    }
  }
  let mut k = 0
  while k < self.rx_subgroups.length() {
    if self.rx_subgroups[k].track_alias == rx_alias {
      ignore(self.rx_subgroups.remove(k))
    } else {
      k += 1
    }
  }
}

///|
/// Hash-free $O(1)$ / bounded binary-search lookup on the media hot path (zero `Map` access).
fn PeerState::lookup_rx_track(self : PeerState, rx_alias : UInt64) -> TrackId {
  if rx_alias < fast_rx_alias_slots.to_uint64() {
    return self.rx_alias_fast[rx_alias.to_int()]
  }
  let mut lo = 0
  let mut hi = self.rx_alias_extra.length()
  while lo < hi {
    let mid = lo + ((hi - lo) >> 1)
    let cur = self.rx_alias_extra[mid]
    if cur.0 == rx_alias {
      return cur.1
    } else if cur.0 < rx_alias {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  TrackId::invalid()
}

///|
fn PeerState::upsert_rx_subgroup(self : PeerState, ctx : RxSubgroupCtx) -> Unit {
  for i = 0; i < self.rx_subgroups.length(); i = i + 1 {
    let c = self.rx_subgroups[i]
    if c.track_alias == ctx.track_alias &&
      c.group_id == ctx.group_id &&
      c.subgroup_id == ctx.subgroup_id &&
      c.is_first_obj_mode == ctx.is_first_obj_mode &&
      (
        !ctx.is_first_obj_mode ||
        (ctx.stream_id != 0UL && c.stream_id == ctx.stream_id)
      ) {
      self.rx_subgroups[i] = ctx
      return
    }
  }
  if self.rx_subgroups.length() >= max_active_rx_subgroups_per_peer {
    let mut evict_idx = 0
    for i = 0; i < self.rx_subgroups.length(); i = i + 1 {
      if self.rx_subgroups[i].has_seen_obj {
        evict_idx = i
        break
      }
    }
    ignore(self.rx_subgroups.remove(evict_idx))
  }
  self.rx_subgroups.push(ctx)
}

///|
fn PeerState::find_rx_subgroup_idx(
  self : PeerState,
  track_alias : UInt64,
  group_id : UInt64,
  subgroup_id : UInt64,
) -> Int32 {
  for i = 0; i < self.rx_subgroups.length(); i = i + 1 {
    let c = self.rx_subgroups[i]
    if !c.is_first_obj_mode &&
      c.track_alias == track_alias &&
      c.group_id == group_id &&
      c.subgroup_id == subgroup_id {
      return i
    }
  }
  -1
}

///|
fn PeerState::find_pending_first_obj_subgroup_idx(
  self : PeerState,
  stream_id : UInt64,
  track_alias : UInt64,
  group_id : UInt64,
) -> Int32 {
  for i = 0; i < self.rx_subgroups.length(); i = i + 1 {
    let c = self.rx_subgroups[i]
    if c.is_first_obj_mode &&
      c.stream_id == stream_id &&
      !c.has_seen_obj &&
      c.track_alias == track_alias &&
      c.group_id == group_id {
      return i
    }
  }
  -1
}

///|
/// Single-worker MoQ Relay engine integrating `SlotMap`, `NamespaceTrie`, `GlobalCacheBudget`,
/// `TrackCache`, and per-peer `PeerPacer`.
pub struct RelayEngine {
  priv config : RelayConfig
  priv budget : GlobalCacheBudget
  priv peers : SlotMap[PeerState]
  priv tracks : SlotMap[TrackHub]
  priv track_index : Map[Bytes, TrackId]
  priv expired_keys : Map[TrackId, UInt64]
  priv ns_tracks : Map[Bytes, Array[TrackId]]
  priv ns_trie : NamespaceTrie
  priv sub_tracks : Array[SubTracksEntry]
  priv muted_tracks : Map[Bytes, @wire.FullTrackName]
  priv mut total_objects_in : UInt64
  priv mut total_bytes_in : UInt64
  priv mut total_objects_fanned_out : UInt64
  priv mut upstream_dedup_hits : UInt64
  priv mut late_join_replays : UInt64
  priv mut internal_peer_count : Int32
  priv telemetry : RelayTelemetryTotals
}

///|
pub fn RelayEngine::new(
  config~ : RelayConfig = RelayConfig::default(),
) -> RelayEngine {
  {
    config,
    budget: GlobalCacheBudget::new(config.global_cache_cap_bytes),
    peers: SlotMap::new(capacity=32, max_slots=config.max_peers),
    tracks: SlotMap::new(capacity=32, max_slots=config.max_tracks),
    track_index: Map([]),
    expired_keys: Map([]),
    ns_tracks: Map([]),
    ns_trie: NamespaceTrie::new(max_entries=config.max_trie_entries),
    sub_tracks: [],
    muted_tracks: Map([]),
    total_objects_in: 0UL,
    total_bytes_in: 0UL,
    total_objects_fanned_out: 0UL,
    upstream_dedup_hits: 0UL,
    late_join_replays: 0UL,
    internal_peer_count: 0,
    telemetry: RelayTelemetryTotals::new(),
  }
}

///|
pub fn RelayEngine::stats(self : RelayEngine) -> RelayStats {
  let (drop_budget, drop_ttl, drop_stale) = self.aggregate_pacer_drops()
  {
    active_peers: self.peers.length(),
    active_tracks: self.tracks.length(),
    total_objects_in: self.total_objects_in,
    total_bytes_in: self.total_bytes_in,
    total_objects_fanned_out: self.total_objects_fanned_out,
    upstream_dedup_hits: self.upstream_dedup_hits,
    late_join_replays: self.late_join_replays,
    cache_bytes_used: self.budget.total_bytes(),
    cache_cap_bytes: self.budget.cap_bytes(),
    cache_evicted_groups: self.budget.evicted_groups(),
    cache_hits: self.telemetry.cache_hits,
    cache_misses: self.telemetry.cache_misses,
    pacer_dropped_budget: drop_budget,
    pacer_dropped_ttl: drop_ttl,
    pacer_dropped_stale_group: drop_stale,
  }
}

///|
pub fn RelayEngine::config(self : RelayEngine) -> RelayConfig {
  self.config
}

///|
/// Optional stream credit applies to this peer only. For example,
/// `relay.add_peer(stream_write_watermark_bytes=32_768)` allows a transport
/// that counts unacknowledged bytes to finish a larger object before its
/// first ACK. This does not change peer queue or delivery time limits.
pub fn RelayEngine::add_peer(
  self : RelayEngine,
  is_server_side~ : Bool = true,
  is_internal~ : Bool = false,
  stream_write_watermark_bytes? : Int32,
) -> PeerId? {
  let config = if stream_write_watermark_bytes is Some(n) && n > 0 {
    { ..self.config, stream_write_watermark_bytes: n, }
  } else {
    self.config
  }
  let state = PeerState::new(config, is_server_side, is_internal)
  state.pacer.expired_keys = Some(self.expired_keys)
  match self.peers.insert(state) {
    None => None
    Some(key) => {
      if is_internal {
        self.internal_peer_count += 1
      }
      Some({ key, })
    }
  }
}

///|
/// Count external (non-internal) client peers currently connected to this worker.
pub fn RelayEngine::external_peer_count(self : RelayEngine) -> Int32 {
  let ext = self.peers.length() - self.internal_peer_count
  if ext < 0 {
    0
  } else {
    ext
  }
}

///|
pub fn RelayEngine::peer_stats(
  self : RelayEngine,
  peer : PeerId,
) -> PacerStats? {
  match self.peers.get(peer.key) {
    Some(p) => Some(p.pacer.stats())
    None => None
  }
}

///|
pub fn RelayEngine::track_stats(
  self : RelayEngine,
  track_id : TrackId,
) -> TrackStats? {
  match self.tracks.get(track_id.key) {
    None => None
    Some(hub) =>
      Some({
        kind: hub.kind,
        subscribers: hub.subs.length(),
        objects_in: hub.objects_in,
        bytes_in: hub.bytes_in,
        objects_fanned_out: hub.objects_fanned_out,
        cache_bytes_used: hub.cache.bytes_used(),
        cache_groups: hub.cache.group_count(),
        has_publisher: hub.publisher_peer.is_valid(),
        upstream_subscribed: hub.upstream_subscribed,
      })
  }
}

///|
pub fn RelayEngine::track_cache_bytes(
  self : RelayEngine,
  track_id : TrackId,
) -> Int64? {
  match self.tracks.get(track_id.key) {
    Some(hub) => Some(hub.cache.bytes_used())
    None => None
  }
}

///|
pub fn RelayEngine::track_subscriber_count(
  self : RelayEngine,
  track_id : TrackId,
) -> Int32 {
  match self.tracks.get(track_id.key) {
    Some(hub) => hub.subs.length()
    None => 0
  }
}

///|
/// Return the Track Properties associated with `track_id` (`draft-23` §7.8).
pub fn RelayEngine::track_properties(
  self : RelayEngine,
  track_id : TrackId,
) -> Array[@wire.KeyValuePair] {
  match self.tracks.get(track_id.key) {
    Some(hub) => hub.track_properties.copy()
    None => []
  }
}

///|
/// Return the Track Properties associated with `track` by full name.
pub fn RelayEngine::track_properties_by_name(
  self : RelayEngine,
  track : @wire.FullTrackName,
) -> Array[@wire.KeyValuePair] {
  match self.find_track(track) {
    Some(tid) => self.track_properties(tid)
    None => []
  }
}

///|
/// Return `true` when `track_id` advertised `DYNAMIC_GROUPS = 1` (§10.6).
pub fn RelayEngine::is_dynamic_groups(
  self : RelayEngine,
  track_id : TrackId,
) -> Bool {
  match self.tracks.get(track_id.key) {
    Some(hub) => hub.dynamic_groups
    None => false
  }
}

///|
/// Return `true` when the upstream publisher has reported `PAUSED = 1` via `PUBLISH_STATE_NOTIFY`.
pub fn RelayEngine::is_upstream_paused(
  self : RelayEngine,
  track_id : TrackId,
) -> Bool {
  match self.tracks.get(track_id.key) {
    Some(hub) => hub.upstream_paused
    None => false
  }
}

///|
/// Look up the `FullTrackName` bound to `(peer, req_id)`, if active.
pub fn RelayEngine::subscription_track(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
) -> @wire.FullTrackName? {
  guard self.peers.get(peer.key) is Some(sp) else { return None }
  for i = 0; i < sp.subs.length(); i = i + 1 {
    if sp.subs[i].req_id == req_id {
      if self.tracks.get(sp.subs[i].track_id.key) is Some(hub) {
        return Some(hub.full_name)
      }
      return None
    }
  }
  None
}

///|
/// Count non-paused subscribers currently receiving `track`.
pub fn RelayEngine::active_unpaused_subscribers(
  self : RelayEngine,
  track : @wire.FullTrackName,
) -> Int32 {
  guard self.find_track(track) is Some(tid) else { return 0 }
  guard self.tracks.get(tid.key) is Some(hub) else { return 0 }
  let mut cnt = 0
  for i = 0; i < hub.subs.length(); i = i + 1 {
    if !hub.subs[i].paused && !hub.subs[i].sfu_congestion_paused {
      cnt += 1
    }
  }
  cnt
}

///|
/// Pause or resume a single subscriber's forwarding due to SFU BWE congestion (`layer_index = -1`),
/// orthogonal to client-initiated `PAUSED=1` so Dynacast and bandwidth limits stay exact.
pub fn RelayEngine::set_subscription_congestion_paused(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  track_id : TrackId,
  paused : Bool,
) -> Bool {
  guard self.tracks.get(track_id.key) is Some(hub) else { return false }
  for i = 0; i < hub.subs.length(); i = i + 1 {
    if hub.subs[i].peer_id == peer && hub.subs[i].req_id == req_id {
      if hub.subs[i].sfu_congestion_paused == paused {
        return false
      }
      hub.subs[i].sfu_congestion_paused = paused
      return true
    }
  }
  false
}

///|
/// Dynamically adjust temporal layer cap (`0..7`) for one subscriber's subscription.
pub fn RelayEngine::set_subscription_max_tid(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  track_id : TrackId,
  max_tid : Byte,
) -> Unit {
  guard self.peers.get(peer.key) is Some(sp) else { return }
  sp.pacer.set_subscription_max_tid({ req_id, track: track_id, }, max_tid)
}

///|
/// Dynamically update the effective downstream priority of one subscription (e.g. Active Speaker boost).
pub fn RelayEngine::set_subscription_priority(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  priority : Byte,
) -> Bool {
  guard self.peers.get(peer.key) is Some(sp) else { return false }
  for i = 0; i < sp.subs.length(); i = i + 1 {
    if sp.subs[i].req_id == req_id {
      let tid = sp.subs[i].track_id
      guard self.tracks.get(tid.key) is Some(hub) else { return false }
      for j = 0; j < hub.subs.length(); j = j + 1 {
        if hub.subs[j].peer_id == peer && hub.subs[j].req_id == req_id {
          hub.subs[j].sub_priority = priority
          sp.pacer.update_subscription_priority(
            { req_id, track: tid, },
            priority,
            hub.subs[j].delivery_timeout_ms,
          )
          return true
        }
      }
    }
  }
  false
}

///|
/// Propagate an upstream `PUBLISH_STATE_NOTIFY (0x22)` to `track`'s metadata and all subscribers.
pub fn RelayEngine::on_upstream_publish_state_notify(
  self : RelayEngine,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  on_downstream : (DownstreamControl) -> Unit,
) -> Unit {
  guard self.find_track(track) is Some(tid) else { return }
  guard self.tracks.get(tid.key) is Some(hub) else { return }
  for p in params {
    if p.ptype == @wire.param_largest_object && p.value is @wire.Loc(loc) {
      self.record_upstream_largest(tid, loc.group, loc.object)
    } else if p.ptype == @wire.param_paused && p.value is @wire.U8(v) {
      hub.upstream_paused = v == b'\x01'
    }
  }
  for i = 0; i < hub.subs.length(); i = i + 1 {
    let b = hub.subs[i]
    on_downstream(PublishStateChanged(peer=b.peer_id, req_id=b.req_id, params~))
  }
}

///|
pub fn RelayEngine::find_track(
  self : RelayEngine,
  track : @wire.FullTrackName,
) -> TrackId? {
  let key = encode_track_key(track)
  match self.track_index.get(key) {
    Some(tid) => if self.tracks.contains(tid.key) { Some(tid) } else { None }
    None => None
  }
}

///|
/// Query `TRACK_STATUS` (`draft-23` §9.10) for `track`.
/// Returns `None` if the track does not exist, `Some(None)` if active without objects yet,
/// or `Some(Some((group, object)))` carrying the `LARGEST_OBJECT` coordinate.
pub fn RelayEngine::query_track_status(
  self : RelayEngine,
  track : @wire.FullTrackName,
) -> (UInt64, UInt64)?? {
  guard self.find_track(track) is Some(tid) else { return None }
  guard self.tracks.get(tid.key) is Some(hub) else { return None }
  let cache_loc = hub.cache.largest_location()
  if !hub.publisher_bound && !hub.upstream_subscribed && cache_loc is None {
    return None
  }
  let best = match (cache_loc, hub.upstream_largest) {
    (Some((cg, co)), Some((ug, uo))) =>
      if ug > cg || (ug == cg && uo > co) {
        Some((ug, uo))
      } else {
        Some((cg, co))
      }
    (Some(c), None) => Some(c)
    (None, Some(u)) => Some(u)
    (None, None) => None
  }
  Some(best)
}

///|
/// Shared helper finding the longest-prefix live upstream publisher other than `exclude_peer`.
fn RelayEngine::find_upstream_publisher(
  self : RelayEngine,
  track_ns : @wire.TrackNamespace,
  exclude_peer : PeerId,
) -> PeerId {
  let require_internal = is_system_lunacast_namespace(track_ns)
  let pubs = self.ns_trie.match_publishers(track_ns)
  for i = 0; i < pubs.length(); i = i + 1 {
    if pubs[i] != exclude_peer && self.peers.get(pubs[i].key) is Some(ps) {
      if !require_internal || ps.is_internal {
        return pubs[i]
      }
    }
  }
  PeerId::invalid()
}

///|
fn RelayEngine::default_cache_spec(
  self : RelayEngine,
  kind : TrackKind,
  cache_mode : CacheMode?,
  cache_cap_bytes : Int32?,
) -> (CacheMode, Int32) {
  let mode = match cache_mode {
    Some(m) => m
    None =>
      match kind {
        Audio =>
          if self.config.audio_cache_enabled {
            KeyframeOnly
          } else {
            Disabled
          }
        Video => KeyframeOnly
        Data => KeyframeOnly
      }
  }
  let cap = match cache_cap_bytes {
    Some(c) => c
    None =>
      match mode {
        Disabled => 0
        KeyframeOnly => self.config.video_track_cache_cap_bytes
        Windowed => self.config.broadcast_track_cache_cap_bytes
      }
  }
  (mode, cap)
}

///|
fn RelayEngine::get_or_create_track(
  self : RelayEngine,
  track : @wire.FullTrackName,
  kind : TrackKind,
  default_priority : Byte,
  default_group_order : GroupOrder,
  cache_mode : CacheMode?,
  cache_cap_bytes : Int32?,
) -> TrackId? {
  let track_key = encode_track_key(track)
  match self.track_index.get(track_key) {
    Some(existing) =>
      if self.tracks.get(existing.key) is Some(hub) {
        if !hub.publisher_bound {
          hub.kind = kind
          hub.default_priority = default_priority
          hub.default_group_order = default_group_order
          let (m, cap) = self.default_cache_spec(
            kind, cache_mode, cache_cap_bytes,
          )
          if hub.cache.mode() != m {
            hub.cache.clear_and_unregister()
            hub.cache = TrackCache::new(
              existing,
              m,
              cap,
              self.config.max_objects_per_group,
              self.budget,
            )
          }
        }
        return Some(existing)
      }
    None => ()
  }
  let (mode, cap) = self.default_cache_spec(kind, cache_mode, cache_cap_bytes)
  let max_objs = self.config.max_objects_per_group
  let budget = self.budget
  match
    self.tracks.insert_with(fn(key) {
      let tid : TrackId = { key, }
      let real_cache = TrackCache::new(tid, mode, cap, max_objs, budget)
      {
        full_name: track,
        track_key,
        kind,
        default_priority,
        default_group_order,
        track_properties: [],
        dynamic_groups: false,
        prior_new_group: None,
        outstanding_new_group_req: None,
        latest_video_group: 0UL,
        last_recovery: None,
        upstream_paused: false,
        muted: self.muted_tracks.contains(track_key),
        cache: real_cache,
        publisher_peer: PeerId::invalid(),
        publisher_bound: false,
        upstream_subscribed: false,
        upstream_largest: None,
        subs: [],
        objects_in: 0UL,
        bytes_in: 0UL,
        objects_fanned_out: 0UL,
      }
    }) {
    None => None
    Some(key) => {
      let tid : TrackId = { key, }
      self.track_index.set(track_key, tid)
      self.ns_tracks_add(track.track_ns, tid)
      Some(tid)
    }
  }
}

///|
fn RelayEngine::maybe_gc_track(self : RelayEngine, tid : TrackId) -> Unit {
  guard self.tracks.get(tid.key) is Some(hub) else { return }
  if !hub.publisher_peer.is_valid() &&
    !hub.upstream_subscribed &&
    hub.subs.is_empty() {
    hub.cache.clear_and_unregister()
    self.track_index.remove(hub.track_key)
    self.ns_tracks_remove(hub.full_name.track_ns, tid)
    self.expired_keys.remove(tid)
    ignore(self.tracks.remove(tid.key))
  }
}
