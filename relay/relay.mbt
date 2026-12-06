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
/// 3. Zero closures/allocations on `poll_peer_next(peer, now_ms) -> PacerOp?`.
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
/// Action emitted when subscriber aggregation opens or closes an upstream `SUBSCRIBE`.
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
  mut paused : Bool
  mut delivery_timeout_ms : UInt64
  staged_replays : Array[StagedReplay]
}

///|
/// Active `SUBSCRIBE_TRACKS` registration held by a peer (§9.17).
priv struct SubTracksEntry {
  peer_id : PeerId
  req_id : UInt64
  prefix : @wire.TrackNamespace
  params : Array[@wire.MessageParam]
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
  track_alias : UInt64
  group_id : UInt64
  subgroup_id : UInt64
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
  rx_alias_fast : FixedArray[TrackId]
  /// Sorted flat array of `(rx_alias, TrackId)` for `rx_alias >= 256` (zero `Map` on hot path).
  rx_alias_extra : Array[(UInt64, TrackId)]
  published_bindings : Array[(UInt64, TrackId)]
  rx_subgroups : Array[RxSubgroupCtx]
  subs : Array[PeerSubRef]
  mut ns_entries : Int32
  mut next_tx_alias : UInt64
  mut next_server_req_id : UInt64
}

///|
fn PeerState::new(config : RelayConfig, is_server_side : Bool) -> PeerState {
  {
    pacer: PeerPacer::new(config~, is_server_side~),
    rx_alias_fast: FixedArray::make(fast_rx_alias_slots, TrackId::invalid()),
    rx_alias_extra: [],
    published_bindings: [],
    rx_subgroups: [],
    subs: [],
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
      c.subgroup_id == ctx.subgroup_id {
      self.rx_subgroups[i] = ctx
      return
    }
  }
  if self.rx_subgroups.length() >= max_active_rx_subgroups_per_peer {
    ignore(self.rx_subgroups.remove(0))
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
    if c.track_alias == track_alias &&
      c.group_id == group_id &&
      c.subgroup_id == subgroup_id {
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
  priv ns_trie : NamespaceTrie
  priv sub_tracks : Array[SubTracksEntry]
  priv mut total_objects_in : UInt64
  priv mut total_bytes_in : UInt64
  priv mut total_objects_fanned_out : UInt64
  priv mut upstream_dedup_hits : UInt64
  priv mut late_join_replays : UInt64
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
    ns_trie: NamespaceTrie::new(max_entries=config.max_trie_entries),
    sub_tracks: [],
    total_objects_in: 0UL,
    total_bytes_in: 0UL,
    total_objects_fanned_out: 0UL,
    upstream_dedup_hits: 0UL,
    late_join_replays: 0UL,
  }
}

///|
pub fn RelayEngine::stats(self : RelayEngine) -> RelayStats {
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
  }
}

///|
pub fn RelayEngine::config(self : RelayEngine) -> RelayConfig {
  self.config
}

///|
pub fn RelayEngine::add_peer(
  self : RelayEngine,
  is_server_side~ : Bool = true,
) -> PeerId? {
  match self.peers.insert(PeerState::new(self.config, is_server_side)) {
    None => None
    Some(key) => Some({ key, })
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
/// Shared helper finding the longest-prefix live upstream publisher other than `exclude_peer`.
fn RelayEngine::find_upstream_publisher(
  self : RelayEngine,
  track_ns : @wire.TrackNamespace,
  exclude_peer : PeerId,
) -> PeerId {
  let pubs = self.ns_trie.match_publishers(track_ns)
  for i = 0; i < pubs.length(); i = i + 1 {
    if pubs[i] != exclude_peer && self.peers.contains(pubs[i].key) {
      return pubs[i]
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
    ignore(self.tracks.remove(tid.key))
  }
}

///|
/// Handle `PUBLISH_NAMESPACE`: rejects `[b"."]` and per-peer namespace flood.
pub fn RelayEngine::publish_namespace(
  self : RelayEngine,
  peer : PeerId,
  prefix : @wire.TrackNamespace,
  on_notify : (NamespaceNotify) -> Unit,
) -> Bool {
  if @wire.is_reserved_dot_namespace(prefix) {
    return false
  }
  guard self.peers.get(peer.key) is Some(p) else { return false }
  if p.ns_entries >= self.config.max_namespaces_per_peer {
    return false
  }
  if !self.ns_trie.register_publisher(prefix, peer) {
    return false
  }
  p.ns_entries += 1
  self.ns_trie.match_subscribers(prefix, fn(sub, suffix) {
    if !sub.is_subscribe_tracks && sub.peer != peer {
      on_notify(Announced(peer=sub.peer, request_id=sub.request_id, suffix~))
    }
  })
  true
}

///|
pub fn RelayEngine::unpublish_namespace(
  self : RelayEngine,
  peer : PeerId,
  prefix : @wire.TrackNamespace,
  on_notify : (NamespaceNotify) -> Unit,
) -> Bool {
  if !self.ns_trie.unregister_publisher(prefix, peer) {
    return false
  }
  if self.peers.get(peer.key) is Some(p) && p.ns_entries > 0 {
    p.ns_entries -= 1
  }
  self.ns_trie.match_subscribers(prefix, fn(sub, suffix) {
    if !sub.is_subscribe_tracks && sub.peer != peer {
      on_notify(Done(peer=sub.peer, request_id=sub.request_id, suffix~))
    }
  })
  true
}

///|
/// Handle `SUBSCRIBE_NAMESPACE` (`0x50`): rejects `[b"."]` and emits existing matching suffixes.
pub fn RelayEngine::subscribe_namespace(
  self : RelayEngine,
  peer : PeerId,
  request_id : UInt64,
  prefix : @wire.TrackNamespace,
  on_notify : (NamespaceNotify) -> Unit,
) -> Bool {
  if @wire.is_reserved_dot_namespace(prefix) {
    return false
  }
  guard self.peers.get(peer.key) is Some(p) else { return false }
  if p.ns_entries >= self.config.max_namespaces_per_peer {
    return false
  }
  if !self.ns_trie.register_subscriber(
      prefix,
      peer,
      request_id,
      is_subscribe_tracks=false,
    ) {
    return false
  }
  p.ns_entries += 1
  self.ns_trie.each_published_under(prefix, fn(suffix, pub_peer) {
    if pub_peer != peer {
      on_notify(Announced(peer~, request_id~, suffix~))
    }
  })
  true
}

///|
pub fn RelayEngine::unsubscribe_namespace(
  self : RelayEngine,
  peer : PeerId,
  request_id : UInt64,
  prefix : @wire.TrackNamespace,
) -> Bool {
  let ok = self.ns_trie.unregister_subscriber(prefix, peer, request_id)
  if ok && self.peers.get(peer.key) is Some(p) && p.ns_entries > 0 {
    p.ns_entries -= 1
  }
  ok
}

///|
/// Handle `SUBSCRIBE_TRACKS (0x51)` (`draft-23` §9.17): registers prefix watcher, auto-subscribes
/// to all currently published tracks matching `prefix`, and emits `InitiatePublish` carrying
/// `subscribe_tracks_req_id` (`0x36`). Future matching tracks auto-trigger `InitiatePublish` too.
pub fn RelayEngine::subscribe_tracks(
  self : RelayEngine,
  peer : PeerId,
  request_id : UInt64,
  prefix : @wire.TrackNamespace,
  params~ : Array[@wire.MessageParam] = [],
  now_ms~ : UInt64 = 0UL,
  on_downstream~ : (DownstreamControl) -> Unit = fn(_) { () },
) -> SubscribeResult {
  if @wire.is_reserved_dot_namespace(prefix) {
    return Rejected(
      code=@wire.req_err_does_not_exist,
      reason="reserved '.' namespace is forbidden",
    )
  }
  guard self.peers.get(peer.key) is Some(p) else {
    return Rejected(code=@wire.req_err_internal_error, reason="unknown peer")
  }
  if p.ns_entries >= self.config.max_namespaces_per_peer {
    return Rejected(
      code=@wire.req_err_excessive_load,
      reason="per-peer namespace cap reached",
    )
  }
  // Validate parameters upfront using shared strict parser.
  guard validate_and_parse_params(
      params,
      b'\x80',
      Descending,
      ObjLocation::none(),
      allow_group_order=true,
    )
    is Ok(_) else {
    return ProtocolError(
      code=@wire.err_invalid_parameter,
      reason="invalid SUBSCRIBE_TRACKS parameter",
    )
  }
  if !self.ns_trie.register_subscriber(
      prefix,
      peer,
      request_id,
      is_subscribe_tracks=true,
    ) {
    return ProtocolError(
      code=@wire.err_invalid_request_id,
      reason="duplicate SUBSCRIBE_TRACKS request",
    )
  }
  p.ns_entries += 1
  self.sub_tracks.push({ peer_id: peer, req_id: request_id, prefix, params, })

  // Immediately bind all currently live published tracks under `prefix`.
  let matching_tracks : Array[@wire.FullTrackName] = []
  self.tracks.each(fn(_, hub) {
    if hub.publisher_bound &&
      hub.publisher_peer != peer &&
      namespace_has_prefix(hub.full_name.track_ns, prefix) {
      matching_tracks.push(hub.full_name)
    }
  })
  let mut total_replayed = 0
  for i = 0; i < matching_tracks.length(); i = i + 1 {
    let tr = matching_tracks[i]
    let sub_req_id = p.next_server_req_id
    p.next_server_req_id += 2UL
    if self.subscribe(peer, sub_req_id, tr, params~, now_ms~)
      is Ok(tx_alias~, largest~, late_join_objects~, ..) {
      total_replayed += late_join_objects
      on_downstream(
        InitiatePublish(
          peer~,
          subscribe_tracks_req_id=request_id,
          sub_req_id~,
          track=tr,
          tx_alias~,
          largest~,
        ),
      )
    }
  }
  Ok(
    track_id=TrackId::invalid(),
    tx_alias=0UL,
    largest=None,
    late_join_objects=total_replayed,
    upstream_deduped=true,
  )
}

///|
pub fn RelayEngine::unsubscribe_tracks(
  self : RelayEngine,
  peer : PeerId,
  request_id : UInt64,
) -> Bool {
  for i = 0; i < self.sub_tracks.length(); i = i + 1 {
    let e = self.sub_tracks[i]
    if e.peer_id == peer && e.req_id == request_id {
      ignore(self.sub_tracks.remove(i))
      ignore(self.unsubscribe_namespace(peer, request_id, e.prefix))
      return true
    }
  }
  false
}

///|
/// Register a publisher (`PUBLISH` or confirmed upstream `SUBSCRIBE_OK`) for `track`.
/// Resets stale subscriber group watermarks when a new publisher rebinds from Group 0 and
/// triggers `InitiatePublish` for any matching `SUBSCRIBE_TRACKS` watchers.
pub fn RelayEngine::register_publisher(
  self : RelayEngine,
  peer : PeerId,
  track : @wire.FullTrackName,
  rx_alias : UInt64,
  kind~ : TrackKind = Video,
  default_priority~ : Byte = b'\x80',
  default_group_order~ : GroupOrder = Descending,
  cache_mode? : CacheMode,
  cache_cap_bytes? : Int32,
  now_ms~ : UInt64 = 0UL,
  on_downstream~ : (DownstreamControl) -> Unit = fn(_) { () },
) -> TrackId? {
  if @wire.is_reserved_dot_namespace(track.track_ns) {
    return None
  }
  guard self.peers.get(peer.key) is Some(pub_state) else { return None }
  guard self.get_or_create_track(
      track, kind, default_priority, default_group_order, cache_mode, cache_cap_bytes,
    )
    is Some(tid) else {
    return None
  }
  if !pub_state.bind_rx_alias(
      rx_alias,
      tid,
      self.config.max_published_tracks_per_peer,
    ) {
    self.maybe_gc_track(tid)
    return None
  }
  guard self.tracks.get(tid.key) is Some(hub) else { return None }
  let was_bound = hub.publisher_bound
  let old_pub = hub.publisher_peer
  hub.publisher_peer = peer
  hub.publisher_bound = true
  if old_pub != peer || !was_bound {
    // Clear stale group watermarks on existing subscribers so a fresh publisher starting at
    // Group 0 is never dropped as `DroppedStaleGroup`!
    for i = 0; i < hub.subs.length(); i = i + 1 {
      if self.peers.get(hub.subs[i].peer_id.key) is Some(sp) {
        sp.pacer.reset_track_watermarks(tid)
      }
    }
  }

  // Auto-subscribe any active `SUBSCRIBE_TRACKS` watchers matching `track.track_ns`.
  if !was_bound {
    for i = 0; i < self.sub_tracks.length(); i = i + 1 {
      let st = self.sub_tracks[i]
      if st.peer_id != peer &&
        namespace_has_prefix(track.track_ns, st.prefix) &&
        self.peers.get(st.peer_id.key) is Some(sp) {
        let sub_req_id = sp.next_server_req_id
        sp.next_server_req_id += 2UL
        if self.subscribe(
            st.peer_id,
            sub_req_id,
            track,
            params=st.params,
            now_ms~,
          )
          is Ok(tx_alias~, largest~, ..) {
          on_downstream(
            InitiatePublish(
              peer=st.peer_id,
              subscribe_tracks_req_id=st.req_id,
              sub_req_id~,
              track~,
              tx_alias~,
              largest~,
            ),
          )
        }
      }
    }
  }
  Some(tid)
}

///|
/// Unbind a publisher `rx_alias` and emit `PUBLISH_DONE` (with exact `stream_count`, §9.9)
/// to all downstream subscribers of that track.
pub fn RelayEngine::unregister_publisher(
  self : RelayEngine,
  peer : PeerId,
  rx_alias : UInt64,
  status_code~ : UInt64 = @wire.pub_done_track_ended,
  reason~ : Bytes = b"",
  on_downstream~ : (DownstreamControl) -> Unit = fn(_) { () },
) -> Unit {
  guard self.peers.get(peer.key) is Some(pub_state) else { return }
  let tid = pub_state.lookup_rx_track(rx_alias)
  pub_state.unbind_rx_alias(rx_alias)
  if tid.is_valid() {
    self.terminate_track_publication(
      tid, peer, status_code, reason, on_downstream,
    )
  }
}

///|
fn RelayEngine::terminate_track_publication(
  self : RelayEngine,
  tid : TrackId,
  pub_peer : PeerId,
  status_code : UInt64,
  reason : Bytes,
  on_downstream : (DownstreamControl) -> Unit,
) -> Unit {
  guard self.tracks.get(tid.key) is Some(hub) else { return }
  if hub.publisher_peer != pub_peer {
    return
  }
  hub.publisher_peer = PeerId::invalid()
  hub.publisher_bound = false
  hub.upstream_subscribed = false

  // Emit PUBLISH_DONE with exact per-subscription `stream_count` and detach subscribers cleanly.
  while !hub.subs.is_empty() {
    let b = hub.subs.remove(hub.subs.length() - 1)
    let sub_key : SubKey = { req_id: b.req_id, track: tid, }
    let mut stream_count = 0UL
    if self.peers.get(b.peer_id.key) is Some(sp) {
      stream_count = sp.pacer.clear_subscription(sub_key)
      for i = 0; i < sp.subs.length(); i = i + 1 {
        if sp.subs[i].req_id == b.req_id && sp.subs[i].track_id == tid {
          ignore(sp.subs.remove(i))
          break
        }
      }
    }
    on_downstream(
      PublishDone(
        peer=b.peer_id,
        req_id=b.req_id,
        status_code~,
        stream_count~,
        reason~,
      ),
    )
  }
  self.maybe_gc_track(tid)
}

///|
/// Parsed subscription parameter bundle shared by `SUBSCRIBE`, `SUBSCRIBE_TRACKS`, and `REQUEST_UPDATE`.
priv struct ParsedSubParams {
  sub_priority : Byte
  group_order : GroupOrder
  raw_filter : @wire.LocationFilter
  range : ResolvedRange
  paused : Bool
  delivery_timeout_ms : UInt64
  filter_updated : Bool
}

///|
/// Strict `draft-23` §9.19 parameter parser: `SUBSCRIBER_PRIORITY`, `GROUP_ORDER`, and `PAUSED`
/// MUST carry `U8` values (rejecting wire-illegal `VarInt` encodings).
fn validate_and_parse_params(
  params : Array[@wire.MessageParam],
  init_priority : Byte,
  init_order : GroupOrder,
  largest : ObjLocation,
  init_paused~ : Bool = false,
  init_timeout_ms~ : UInt64 = 0UL,
  init_raw_filter~ : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_none,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  },
  init_range~ : ResolvedRange = ResolvedRange::all(),
  allow_group_order~ : Bool = true,
) -> Result[ParsedSubParams, UInt64] {
  let mut sub_priority = init_priority
  let mut group_order = init_order
  let mut paused = init_paused
  let mut obj_timeout = 0UL
  let mut sg_timeout = 0UL
  let mut has_timeout_param = false
  let mut raw_filter = init_raw_filter
  let mut range = init_range
  let mut filter_updated = false

  for i = 0; i < params.length(); i = i + 1 {
    let p = params[i]
    if p.ptype == @wire.param_subscriber_priority {
      match p.value {
        @wire.U8(v) => sub_priority = v
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_group_order {
      if !allow_group_order {
        // §5.1: group order of an existing subscription cannot be changed.
        return Err(@wire.err_invalid_parameter)
      }
      match p.value {
        @wire.U8(v) =>
          match GroupOrder::from_byte(v) {
            Some(ord) => group_order = ord
            None => return Err(@wire.err_invalid_parameter)
          }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_paused {
      match p.value {
        @wire.U8(v) =>
          if v == b'\x00' {
            paused = false
          } else if v == b'\x01' {
            paused = true
          } else {
            return Err(@wire.err_invalid_parameter)
          }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_location_filter {
      match p.value {
        @wire.LocFilter(lf) =>
          match resolve_location_filter(lf, largest) {
            Some(r) => {
              raw_filter = lf
              range = r
              filter_updated = true
            }
            None =>
              return Err(
                if lf.filter_type > @wire.loc_filter_next_object {
                  @wire.err_invalid_parameter
                } else {
                  @wire.req_err_invalid_range
                },
              )
          }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_object_delivery_timeout {
      match p.value {
        @wire.VarInt(ms) => {
          obj_timeout = ms
          has_timeout_param = true
        }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_subgroup_delivery_timeout {
      match p.value {
        @wire.VarInt(ms) => {
          sg_timeout = ms
          has_timeout_param = true
        }
        _ => return Err(@wire.err_invalid_parameter)
      }
    }
  }

  let delivery_timeout_ms = if has_timeout_param {
    if obj_timeout > 0UL && sg_timeout > 0UL {
      if obj_timeout < sg_timeout {
        obj_timeout
      } else {
        sg_timeout
      }
    } else if obj_timeout > 0UL {
      obj_timeout
    } else {
      sg_timeout
    }
  } else {
    init_timeout_ms
  }

  Ok({
    sub_priority,
    group_order,
    raw_filter,
    range,
    paused,
    delivery_timeout_ms,
    filter_updated,
  })
}

///|
/// Push staged late-join slices for `binding` while keeping `PeerPacer` below half pending cap
/// so even `200 KiB..1 MiB` cached keyframes replay with 0 drops inside the 128 KiB peer ceiling.
fn pump_staged_replays(
  tid : TrackId,
  kind : TrackKind,
  binding : SubBinding,
  sub_peer : PeerState,
  now_ms : UInt64,
) -> Int32 {
  let mut pushed_objects = 0
  let half_cap = sub_peer.pacer.max_pending_bytes / 2
  let route : SubRoute = {
    sub: { req_id: binding.req_id, track: tid, },
    tx_alias: binding.tx_alias,
    kind,
    sub_priority: binding.sub_priority,
    pub_priority: b'\x80',
    group_order: binding.group_order,
    delivery_timeout_ms: binding.delivery_timeout_ms,
  }
  while !binding.staged_replays.is_empty() {
    if sub_peer.pacer.queued_bytes() > half_cap {
      break
    }
    let sr = binding.staged_replays[0]
    let total = sr.payload.length()
    let rem = total - sr.next_offset
    let take = if rem <= late_join_slice_bytes {
      rem
    } else {
      late_join_slice_bytes
    }
    let off = sr.next_offset
    let piece = sr.payload[off:off + take]
    let fast_obj : FastObjectRef = {
      track_id: tid,
      delivery: @wire.Subgroup,
      group_id: sr.group_id,
      subgroup_id: sr.subgroup_id,
      object_id: sr.object_id,
      priority: sr.priority,
      default_priority: false,
      status: @wire.obj_status_normal,
      subgroup_first_object: off == 0 && sr.subgroup_first_object,
      subgroup_end_of_group: false,
      meta: sr.meta,
      raw_props: if off == 0 {
        sr.raw_props[:]
      } else {
        b""[:]
      },
      payload_len: total,
      offset: off,
      payload: piece,
      arrival_ms: now_ms,
    }
    let item_route = { ..route, pub_priority: sr.priority, }
    if sub_peer.pacer.enqueue_routed(fast_obj, item_route, now_ms) != Enqueued {
      break
    }
    if off == 0 {
      pushed_objects += 1
    }
    sr.next_offset += take
    if sr.next_offset >= total {
      ignore(binding.staged_replays.remove(0))
    }
  }
  pushed_objects
}

///|
/// Ensure an upstream `SUBSCRIBE` is active when at least one non-paused subscriber exists.
fn RelayEngine::sync_upstream_subscription(
  self : RelayEngine,
  tid : TrackId,
  hub : TrackHub,
  exclude_peer : PeerId,
  preferred_filter : @wire.LocationFilter,
  on_upstream : (UpstreamAction) -> Unit,
) -> Bool {
  let mut has_active_sub = false
  for i = 0; i < hub.subs.length(); i = i + 1 {
    if !hub.subs[i].paused {
      has_active_sub = true
      break
    }
  }
  if !has_active_sub {
    return false
  }
  if hub.publisher_bound || hub.upstream_subscribed {
    return true
  }
  let upstream = if hub.publisher_peer.is_valid() {
    hub.publisher_peer
  } else {
    self.find_upstream_publisher(hub.full_name.track_ns, exclude_peer)
  }
  if upstream.is_valid() {
    hub.publisher_peer = upstream
    hub.upstream_subscribed = true
    on_upstream(
      SubscribeUpstream(
        peer=upstream,
        track_id=tid,
        track=hub.full_name,
        filter=preferred_filter,
      ),
    )
  }
  false
}

///|
/// Subscribe `peer` to `track` with automatic upstream aggregation, `PAUSED=1` lazy pull,
/// and instant Late-Join (`KeyframeOnly` or `Windowed` multi-group replay, streaming `> 128 KiB`
/// cached keyframes without drops).
pub fn RelayEngine::subscribe(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  track : @wire.FullTrackName,
  params~ : Array[@wire.MessageParam] = [],
  now_ms~ : UInt64 = 0UL,
  kind_hint~ : TrackKind = Video,
  on_upstream~ : (UpstreamAction) -> Unit = fn(_) { () },
) -> SubscribeResult {
  if @wire.is_reserved_dot_namespace(track.track_ns) {
    return Rejected(
      code=@wire.req_err_does_not_exist,
      reason="reserved '.' namespace is forbidden",
    )
  }
  guard self.peers.get(peer.key) is Some(sub_peer) else {
    return Rejected(code=@wire.req_err_internal_error, reason="unknown peer")
  }
  if sub_peer.subs.length() >= self.config.max_subs_per_peer {
    return Rejected(
      code=@wire.req_err_excessive_load,
      reason="per-peer subscription cap reached",
    )
  }
  for i = 0; i < sub_peer.subs.length(); i = i + 1 {
    if sub_peer.subs[i].req_id == req_id {
      return ProtocolError(
        code=@wire.err_invalid_request_id,
        reason="duplicate subscription request id",
      )
    }
  }

  let existing_tid = self.find_track(track)
  let pre_largest = match existing_tid {
    Some(id) =>
      match self.tracks.get(id.key) {
        Some(h) => {
          let c_loc = h.cache.largest_obj()
          match h.upstream_largest {
            Some((ug, uo)) =>
              if !c_loc.present ||
                ug > c_loc.group ||
                (ug == c_loc.group && uo > c_loc.object) {
                ObjLocation::some(ug, uo)
              } else {
                c_loc
              }
            None => c_loc
          }
        }
        None => ObjLocation::none()
      }
    None => ObjLocation::none()
  }
  let def_order = match existing_tid {
    Some(id) =>
      match self.tracks.get(id.key) {
        Some(h) => h.default_group_order
        None => Descending
      }
    None => Descending
  }

  // §9.19: Always validate parameters BEFORE checking track existence so invalid parameters
  // or invalid location ranges fail immediately instead of hanging under `RENDEZVOUS_TIMEOUT`!
  let parsed = match
    validate_and_parse_params(
      params,
      b'\x80',
      def_order,
      pre_largest,
      allow_group_order=true,
    ) {
    Ok(v) => v
    Err(code) =>
      return if code == @wire.req_err_invalid_range {
        Rejected(code~, reason="invalid SUBSCRIBE location range")
      } else {
        ProtocolError(code~, reason="invalid SUBSCRIBE parameter")
      }
  }

  let mut matched_upstream = PeerId::invalid()
  if existing_tid is None {
    matched_upstream = self.find_upstream_publisher(track.track_ns, peer)
    if !matched_upstream.is_valid() {
      return Rejected(
        code=@wire.req_err_does_not_exist,
        reason="no publisher for track namespace",
      )
    }
  }

  let tid = match existing_tid {
    Some(id) => id
    None =>
      match
        self.get_or_create_track(
          track,
          kind_hint,
          b'\x80',
          Descending,
          None,
          None,
        ) {
        Some(id) => id
        None =>
          return Rejected(
            code=@wire.req_err_excessive_load,
            reason="worker track cap reached",
          )
      }
  }
  guard self.tracks.get(tid.key) is Some(hub) else {
    return Rejected(
      code=@wire.req_err_internal_error,
      reason="missing track hub",
    )
  }
  if !hub.publisher_peer.is_valid() && matched_upstream.is_valid() {
    hub.publisher_peer = matched_upstream
  }

  let had_active = hub.publisher_bound ||
    hub.upstream_subscribed ||
    !hub.subs.is_empty()
  let tx_alias = sub_peer.next_tx_alias
  sub_peer.next_tx_alias += 1UL
  let binding : SubBinding = {
    peer_id: peer,
    req_id,
    tx_alias,
    sub_priority: parsed.sub_priority,
    group_order: parsed.group_order,
    raw_filter: parsed.raw_filter,
    range: parsed.range,
    paused: parsed.paused,
    delivery_timeout_ms: parsed.delivery_timeout_ms,
    staged_replays: [],
  }
  hub.subs.push(binding)
  sub_peer.subs.push({ req_id, track_id: tid, })

  // Upstream aggregation: only pull when !paused, and deduplicate across multiple viewers.
  let mut upstream_deduped = false
  if !parsed.paused {
    if had_active && (hub.publisher_bound || hub.upstream_subscribed) {
      upstream_deduped = true
      self.upstream_dedup_hits += 1UL
    } else {
      let already = self.sync_upstream_subscription(
        tid,
        hub,
        peer,
        parsed.raw_filter,
        on_upstream,
      )
      if already && had_active {
        upstream_deduped = true
        self.upstream_dedup_hits += 1UL
      }
    }
  }

  // Late-Join cache replay (`Windowed` replays all matching groups in requested GroupOrder;
  // `KeyframeOnly` replays newest keyframe group; large >64 KiB objects stage cleanly).
  let mut late_join = 0
  if !parsed.paused && hub.cache.group_count() > 0 {
    let route : SubRoute = {
      sub: { req_id, track: tid, },
      tx_alias,
      kind: hub.kind,
      sub_priority: parsed.sub_priority,
      pub_priority: b'\x80',
      group_order: parsed.group_order,
      delivery_timeout_ms: parsed.delivery_timeout_ms,
    }
    let replay_one = fn(cached : CachedObject) -> Unit {
      if !parsed.range.matches(cached.group_id, cached.object_id) {
        return
      }
      if !cached.is_datagram &&
        (
          !binding.staged_replays.is_empty() ||
          cached.payload.length() > late_join_slice_bytes * 2
        ) {
        binding.staged_replays.push({
          group_id: cached.group_id,
          subgroup_id: cached.subgroup_id,
          object_id: cached.object_id,
          subgroup_first_object: cached.subgroup_first_object,
          priority: cached.priority,
          meta: cached.meta,
          raw_props: cached.raw_props,
          payload: cached.payload,
          next_offset: 0,
        })
      } else {
        let fast_obj : FastObjectRef = {
          track_id: tid,
          delivery: if cached.is_datagram {
            @wire.Datagram
          } else {
            @wire.Subgroup
          },
          group_id: cached.group_id,
          subgroup_id: cached.subgroup_id,
          object_id: cached.object_id,
          priority: cached.priority,
          default_priority: false,
          status: @wire.obj_status_normal,
          subgroup_first_object: cached.subgroup_first_object,
          subgroup_end_of_group: false,
          meta: cached.meta,
          raw_props: cached.raw_props[:],
          payload_len: cached.payload.length(),
          offset: 0,
          payload: cached.payload[:],
          arrival_ms: now_ms,
        }
        let r = { ..route, pub_priority: cached.priority, }
        if sub_peer.pacer.enqueue_routed(fast_obj, r, now_ms) == Enqueued {
          late_join += 1
        }
      }
    }
    if hub.cache.mode() == Windowed {
      ignore(
        hub.cache.query_range(
          parsed.range,
          parsed.group_order == Descending,
          replay_one,
        ),
      )
    } else if hub.cache.has_keyframe() {
      ignore(hub.cache.each_latest_keyframe_group(replay_one))
    }
    if !binding.staged_replays.is_empty() {
      late_join += pump_staged_replays(tid, hub.kind, binding, sub_peer, now_ms)
    }
    if late_join > 0 {
      self.late_join_replays += 1UL
    }
  }

  let eff_largest = match (hub.cache.largest_location(), hub.upstream_largest) {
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
  Ok(
    track_id=tid,
    tx_alias~,
    largest=eff_largest,
    late_join_objects=late_join,
    upstream_deduped~,
  )
}

///|
/// Persist `LARGEST_OBJECT` learned from an upstream `SUBSCRIBE_OK` (§7.5) so subsequent
/// downstream subscribers observe an accurate largest location before new media arrives.
pub fn RelayEngine::record_upstream_largest(
  self : RelayEngine,
  tid : TrackId,
  group_id : UInt64,
  object_id : UInt64,
) -> Unit {
  guard self.tracks.get(tid.key) is Some(hub) else { return }
  match hub.upstream_largest {
    Some((g, o)) if g > group_id || (g == group_id && o >= object_id) => ()
    _ => hub.upstream_largest = Some((group_id, object_id))
  }
}

///|
/// Return `true` when `track` already has a confirmed, live upstream publisher (`publisher_bound`).
pub fn RelayEngine::is_publisher_bound(
  self : RelayEngine,
  track : @wire.FullTrackName,
) -> Bool {
  guard self.find_track(track) is Some(tid) else { return false }
  match self.tracks.get(tid.key) {
    Some(hub) => hub.publisher_bound
    None => false
  }
}

///|
/// Return `true` when at least one active downstream subscription remains on `track`.
pub fn RelayEngine::has_active_subs(
  self : RelayEngine,
  track : @wire.FullTrackName,
) -> Bool {
  guard self.find_track(track) is Some(tid) else { return false }
  match self.tracks.get(tid.key) {
    Some(hub) => !hub.subs.is_empty()
    None => false
  }
}

///|
/// Read-only zero-decode iteration over the latest cached keyframe group of `track`
/// (replaces creating a temporary peer + re-encoding/re-decoding MOQT streams for L2 cascade).
pub fn RelayEngine::for_each_cached_keyframe(
  self : RelayEngine,
  track : @wire.FullTrackName,
  now_ms~ : UInt64 = 0UL,
  f : (FastObjectRef) -> Unit,
) -> Int32 {
  guard self.find_track(track) is Some(tid) else { return 0 }
  guard self.tracks.get(tid.key) is Some(hub) else { return 0 }
  if !hub.cache.has_keyframe() {
    return 0
  }
  let mut count = 0
  ignore(
    hub.cache.each_latest_keyframe_group(fn(cached) {
      count += 1
      let fast_obj : FastObjectRef = {
        track_id: tid,
        delivery: if cached.is_datagram {
          @wire.Datagram
        } else {
          @wire.Subgroup
        },
        group_id: cached.group_id,
        subgroup_id: cached.subgroup_id,
        object_id: cached.object_id,
        priority: cached.priority,
        default_priority: false,
        status: @wire.obj_status_normal,
        subgroup_first_object: cached.subgroup_first_object,
        subgroup_end_of_group: false,
        meta: cached.meta,
        raw_props: cached.raw_props[:],
        payload_len: cached.payload.length(),
        offset: 0,
        payload: cached.payload[:],
        arrival_ms: now_ms,
      }
      f(fast_obj)
    }),
  )
  count
}

///|
/// Apply `REQUEST_UPDATE` to an active subscription, enforcing strict `uint8` parameter typing,
/// lazy upstream pull on `PAUSED: 1 -> 0`, and §11.3.2 Subgroup stream reset on `PAUSED: 0 -> 1`.
pub fn RelayEngine::update_subscription(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  params : Array[@wire.MessageParam],
  on_upstream~ : (UpstreamAction) -> Unit = fn(_) { () },
) -> Bool {
  guard self.peers.get(peer.key) is Some(sub_peer) else { return false }
  let mut found_tid = TrackId::invalid()
  for i = 0; i < sub_peer.subs.length(); i = i + 1 {
    if sub_peer.subs[i].req_id == req_id {
      found_tid = sub_peer.subs[i].track_id
      break
    }
  }
  if !found_tid.is_valid() {
    return false
  }
  guard self.tracks.get(found_tid.key) is Some(hub) else { return false }
  for i = 0; i < hub.subs.length(); i = i + 1 {
    let b = hub.subs[i]
    if b.peer_id == peer && b.req_id == req_id {
      let parsed = match
        validate_and_parse_params(
          params,
          b.sub_priority,
          b.group_order,
          hub.cache.largest_obj(),
          init_paused=b.paused,
          init_timeout_ms=b.delivery_timeout_ms,
          init_raw_filter=b.raw_filter,
          init_range=b.range,
          allow_group_order=false,
        ) {
        Ok(v) => v
        Err(_) => return false
      }
      let was_paused = b.paused
      b.sub_priority = parsed.sub_priority
      b.paused = parsed.paused
      b.raw_filter = parsed.raw_filter
      b.range = parsed.range
      b.delivery_timeout_ms = parsed.delivery_timeout_ms
      let sub_key : SubKey = { req_id, track: found_tid, }
      sub_peer.pacer.update_subscription_priority(
        sub_key,
        parsed.sub_priority,
        parsed.delivery_timeout_ms,
      )
      if was_paused && !parsed.paused {
        ignore(
          self.sync_upstream_subscription(
            found_tid,
            hub,
            peer,
            b.raw_filter,
            on_upstream,
          ),
        )
      }
      if parsed.filter_updated {
        b.staged_replays.clear()
      }
      return true
    }
  }
  false
}

///|
/// Cancel one subscription cleanly without affecting any sibling subscription on the same track.
pub fn RelayEngine::unsubscribe(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  on_upstream~ : (UpstreamAction) -> Unit = fn(_) { () },
) -> Bool {
  guard self.peers.get(peer.key) is Some(sub_peer) else { return false }
  let mut ref_idx = -1
  for i = 0; i < sub_peer.subs.length(); i = i + 1 {
    if sub_peer.subs[i].req_id == req_id {
      ref_idx = i
      break
    }
  }
  if ref_idx < 0 {
    return false
  }
  let sub_ref = sub_peer.subs.remove(ref_idx)
  let tid = sub_ref.track_id
  ignore(sub_peer.pacer.clear_subscription({ req_id, track: tid, }))
  if self.tracks.get(tid.key) is Some(hub) {
    for i = 0; i < hub.subs.length(); i = i + 1 {
      if hub.subs[i].peer_id == peer && hub.subs[i].req_id == req_id {
        ignore(hub.subs.remove(i))
        break
      }
    }
    if hub.subs.is_empty() && hub.upstream_subscribed {
      let up = hub.publisher_peer
      hub.upstream_subscribed = false
      if !hub.publisher_bound {
        hub.publisher_peer = PeerId::invalid()
      }
      if up.is_valid() {
        on_upstream(
          UnsubscribeUpstream(peer=up, track_id=tid, track=hub.full_name),
        )
      }
    }
    self.maybe_gc_track(tid)
  }
  true
}

///|
/// Remove a disconnected peer, emitting `PUBLISH_DONE` to downstream subscribers of its tracks,
/// `UnsubscribeUpstream` for orphaned upstream pulls, and `NamespaceNotify::Done` for withdrawn
/// namespaces.
pub fn RelayEngine::remove_peer(
  self : RelayEngine,
  peer : PeerId,
  on_upstream~ : (UpstreamAction) -> Unit = fn(_) { () },
  on_notify~ : (NamespaceNotify) -> Unit = fn(_) { () },
  on_downstream~ : (DownstreamControl) -> Unit = fn(_) { () },
) -> Bool {
  guard self.peers.get(peer.key) is Some(p) else { return false }

  let mut st_i = 0
  while st_i < self.sub_tracks.length() {
    if self.sub_tracks[st_i].peer_id == peer {
      ignore(self.sub_tracks.remove(st_i))
    } else {
      st_i += 1
    }
  }

  self.ns_trie.remove_peer(peer, fn(full_prefix) {
    self.ns_trie.match_subscribers(full_prefix, fn(sub, suffix) {
      if !sub.is_subscribe_tracks && sub.peer != peer {
        on_notify(Done(peer=sub.peer, request_id=sub.request_id, suffix~))
      }
    })
  })

  while !p.subs.is_empty() {
    let req_id = p.subs[p.subs.length() - 1].req_id
    ignore(self.unsubscribe(peer, req_id, on_upstream~))
  }

  let pub_tids : Array[TrackId] = []
  for i = 0; i < p.published_bindings.length(); i = i + 1 {
    pub_tids.push(p.published_bindings[i].1)
  }
  p.published_bindings.clear()
  p.rx_alias_extra.clear()
  for i = 0; i < pub_tids.length(); i = i + 1 {
    self.terminate_track_publication(
      pub_tids[i],
      peer,
      @wire.pub_done_going_away,
      b"publisher disconnected",
      on_downstream,
    )
  }

  ignore(self.peers.remove(peer.key))
  true
}

///|
fn scan_loc_fast_meta(props : BytesView) -> @loc.LocFastMeta {
  if props.length() == 0 {
    return @loc.LocFastMeta::empty()
  }
  @loc.parse_loc_properties(props) catch {
    _ => @loc.LocFastMeta::empty()
  }
}

///|
/// Register upstream `SubgroupHeader` metadata so `FIRST_OBJECT` and `END_OF_GROUP` bits
/// transfer verbatim even when the first object in a Subgroup has `object_id > 0` (`LOC-05` §4.3).
pub fn RelayEngine::on_subgroup_header(
  self : RelayEngine,
  pub_peer : PeerId,
  hdr : @wire.SubgroupHeader,
) -> Unit {
  guard self.peers.get(pub_peer.key) is Some(peer_state) else { return }
  let prev_idx = peer_state.find_rx_subgroup_idx(
    hdr.track_alias,
    hdr.group_id,
    hdr.subgroup_id,
  )
  let switched_upstream_stream = (
      prev_idx >= 0 && peer_state.rx_subgroups[prev_idx].has_seen_obj
    ) ||
    !hdr.first_object
  peer_state.upsert_rx_subgroup({
    track_alias: hdr.track_alias,
    group_id: hdr.group_id,
    subgroup_id: hdr.subgroup_id,
    first_object_flag: hdr.first_object,
    end_of_group_flag: hdr.end_of_group,
    has_seen_obj: false,
    cur_object_id: 0UL,
    cur_meta: @loc.LocFastMeta::empty(),
  })
  // §11.3.2: Even if QUIC reorders a new continuation Subgroup stream ahead of the old stream's
  // RESET_STREAM, never splice objects from a different upstream Subgroup stream onto an open
  // downstream stream!
  if switched_upstream_stream {
    let tid = peer_state.lookup_rx_track(hdr.track_alias)
    if tid.is_valid() && self.tracks.get(tid.key) is Some(hub) {
      for i = 0; i < hub.subs.length(); i = i + 1 {
        let sub = hub.subs[i]
        if self.peers.get(sub.peer_id.key) is Some(sp) {
          sp.pacer.notify_subgroup_gap(
            { req_id: sub.req_id, track: tid, },
            hdr.group_id,
            hdr.subgroup_id,
          )
        }
      }
    }
  }
}

///|
fn RelayEngine::dispatch_object_piece(
  self : RelayEngine,
  tid : TrackId,
  hub : TrackHub,
  obj : FastObjectRef,
  now_ms : UInt64,
) -> Int32 {
  if obj.is_first_piece() {
    hub.objects_in += 1UL
    self.total_objects_in += 1UL
  }
  let plen64 = if obj.payload.length() > 0 {
    obj.payload.length().to_uint64()
  } else {
    0UL
  }
  hub.bytes_in += plen64
  self.total_bytes_in += plen64

  ignore(hub.cache.insert(obj))

  let eff_pub_prio = if obj.default_priority {
    hub.default_priority
  } else {
    obj.priority
  }
  let mut fanned = 0
  let subs = hub.subs
  for i = 0; i < subs.length(); i = i + 1 {
    let sub = subs[i]
    let sub_key : SubKey = { req_id: sub.req_id, track: tid, }
    if sub.paused || !sub.range.matches(obj.group_id, obj.object_id) {
      // §11.3.2: If an open Subgroup stream omits an object due to pause or narrowed filter,
      // notify the pacer so resumption resets and opens a fresh Subgroup stream!
      if obj.is_first_piece() &&
        obj.delivery == @wire.Subgroup &&
        self.peers.get(sub.peer_id.key) is Some(sp) {
        sp.pacer.notify_subgroup_gap(sub_key, obj.group_id, obj.subgroup_id)
      }
      continue
    }
    if self.peers.get(sub.peer_id.key) is Some(sub_peer) {
      let route : SubRoute = {
        sub: sub_key,
        tx_alias: sub.tx_alias,
        kind: hub.kind,
        sub_priority: sub.sub_priority,
        pub_priority: eff_pub_prio,
        group_order: sub.group_order,
        delivery_timeout_ms: sub.delivery_timeout_ms,
      }
      let outcome = sub_peer.pacer.enqueue_routed(obj, route, now_ms)
      if outcome == Enqueued && obj.is_first_piece() {
        fanned += 1
      }
    }
  }
  if fanned > 0 {
    hub.objects_fanned_out += fanned.to_uint64()
    self.total_objects_fanned_out += fanned.to_uint64()
  }
  fanned
}

///|
/// Direct hot-path entry point accepting a pre-resolved `#valtype FastObjectRef`.
pub fn RelayEngine::on_fast_object(
  self : RelayEngine,
  obj : FastObjectRef,
  now_ms : UInt64,
) -> Int32 {
  guard self.tracks.get(obj.track_id.key) is Some(hub) else { return 0 }
  self.dispatch_object_piece(obj.track_id, hub, obj, now_ms)
}

///|
/// Streaming zero-copy hot-path entry point wired straight to `MoqtSession::on_uni_stream_data`
/// and `MoqtSession::on_datagram`. Never reassembles payloads in Relay; forwards each chunk
/// straight through `PeerPacer`.
pub fn RelayEngine::on_object_chunk(
  self : RelayEngine,
  pub_peer : PeerId,
  chunk : @wire.ObjectChunk,
  now_ms : UInt64,
  on_ingested~ : (@wire.FullTrackName, FastObjectRef) -> Unit = (_, _) => (),
) -> Int32 {
  guard self.peers.get(pub_peer.key) is Some(peer_state) else { return 0 }
  let tid = peer_state.lookup_rx_track(chunk.track_alias)
  if !tid.is_valid() {
    return 0
  }
  guard self.tracks.get(tid.key) is Some(hub) else { return 0 }

  let is_first = chunk.is_first()
  let mut sg_first_obj = is_first && chunk.object_id == 0UL
  let mut sg_eog = false
  let mut meta = @loc.LocFastMeta::empty()

  if chunk.delivery == @wire.Subgroup {
    let cidx = peer_state.find_rx_subgroup_idx(
      chunk.track_alias,
      chunk.group_id,
      chunk.subgroup_id,
    )
    if is_first {
      meta = scan_loc_fast_meta(chunk.properties)
      if cidx >= 0 {
        let prev = peer_state.rx_subgroups[cidx]
        sg_first_obj = !prev.has_seen_obj && prev.first_object_flag
        sg_eog = prev.end_of_group_flag
        peer_state.rx_subgroups[cidx] = {
          ..prev,
          has_seen_obj: true,
          cur_object_id: chunk.object_id,
          cur_meta: meta,
        }
      } else {
        // Implicit first object on subgroup when `on_subgroup_header` was not called separately.
        sg_first_obj = true
        peer_state.upsert_rx_subgroup({
          track_alias: chunk.track_alias,
          group_id: chunk.group_id,
          subgroup_id: chunk.subgroup_id,
          first_object_flag: true,
          end_of_group_flag: false,
          has_seen_obj: true,
          cur_object_id: chunk.object_id,
          cur_meta: meta,
        })
      }
    } else if cidx >= 0 &&
      peer_state.rx_subgroups[cidx].cur_object_id == chunk.object_id {
      meta = peer_state.rx_subgroups[cidx].cur_meta
      sg_eog = peer_state.rx_subgroups[cidx].end_of_group_flag
    }
  } else if is_first {
    meta = scan_loc_fast_meta(chunk.properties)
  }

  let obj : FastObjectRef = {
    track_id: tid,
    delivery: chunk.delivery,
    group_id: chunk.group_id,
    subgroup_id: chunk.subgroup_id,
    object_id: chunk.object_id,
    priority: chunk.priority,
    default_priority: chunk.default_priority,
    status: chunk.status,
    subgroup_first_object: sg_first_obj,
    subgroup_end_of_group: sg_eog,
    meta,
    raw_props: chunk.properties,
    payload_len: chunk.payload_len,
    offset: chunk.offset,
    payload: chunk.data,
    arrival_ms: now_ms,
  }
  on_ingested(hub.full_name, obj)
  self.dispatch_object_piece(tid, hub, obj, now_ms)
}

///|
/// Propagate upstream Subgroup `FIN` (`MoqtSession::SubgroupFinished`) to `TrackCache` AND
/// every subscribed `PeerPacer` so downstream Subgroup streams receive FIN and free stream slots!
pub fn RelayEngine::on_subgroup_finished(
  self : RelayEngine,
  pub_peer : PeerId,
  track_alias : UInt64,
  group_id : UInt64,
  end_of_group : Bool,
  subgroup_id~ : UInt64 = 0UL,
  now_ms~ : UInt64 = 0UL,
) -> Unit {
  guard self.peers.get(pub_peer.key) is Some(peer_state) else { return }
  let cidx = peer_state.find_rx_subgroup_idx(track_alias, group_id, subgroup_id)
  if cidx >= 0 {
    ignore(peer_state.rx_subgroups.remove(cidx))
  }
  let tid = peer_state.lookup_rx_track(track_alias)
  if !tid.is_valid() {
    return
  }
  guard self.tracks.get(tid.key) is Some(hub) else { return }
  if end_of_group {
    hub.cache.mark_group_complete(group_id)
  }
  for i = 0; i < hub.subs.length(); i = i + 1 {
    let sub = hub.subs[i]
    if self.peers.get(sub.peer_id.key) is Some(sp) {
      sp.pacer.finish_subgroup(
        { req_id: sub.req_id, track: tid, },
        group_id,
        subgroup_id,
        now_ms,
      )
    }
  }
}

///|
/// Propagate an upstream Subgroup `RESET_STREAM` to `TrackCache` (aborting any partial cache
/// entry) and to every subscribed downstream `PeerPacer` (§11.3.2).
pub fn RelayEngine::on_upstream_stream_reset(
  self : RelayEngine,
  pub_peer : PeerId,
  track_alias : UInt64,
  group_id : UInt64,
  subgroup_id : UInt64,
  code~ : UInt64 = @wire.reset_delivery_timeout,
) -> Unit {
  guard self.peers.get(pub_peer.key) is Some(peer_state) else { return }
  let cidx = peer_state.find_rx_subgroup_idx(track_alias, group_id, subgroup_id)
  if cidx >= 0 {
    ignore(peer_state.rx_subgroups.remove(cidx))
  }
  let tid = peer_state.lookup_rx_track(track_alias)
  if !tid.is_valid() {
    return
  }
  guard self.tracks.get(tid.key) is Some(hub) else { return }
  hub.cache.abort_subgroup(group_id, subgroup_id)
  for i = 0; i < hub.subs.length(); i = i + 1 {
    let sub = hub.subs[i]
    if self.peers.get(sub.peer_id.key) is Some(sp) {
      sp.pacer.abort_subgroup(
        { req_id: sub.req_id, track: tid, },
        group_id,
        subgroup_id,
        code,
      )
    }
  }
}

///|
fn RelayEngine::pump_peer_replays(
  self : RelayEngine,
  peer : PeerId,
  p : PeerState,
  now_ms : UInt64,
) -> Unit {
  for i = 0; i < p.subs.length(); i = i + 1 {
    let tid = p.subs[i].track_id
    let rid = p.subs[i].req_id
    if self.tracks.get(tid.key) is Some(hub) {
      for j = 0; j < hub.subs.length(); j = j + 1 {
        let b = hub.subs[j]
        if b.peer_id == peer &&
          b.req_id == rid &&
          !b.paused &&
          !b.staged_replays.is_empty() {
          ignore(pump_staged_replays(tid, hub.kind, b, p, now_ms))
          break
        }
      }
    }
  }
}

///|
/// Zero-closure, strictly zero-allocation hot-path pull of the next wire action for `peer`.
pub fn RelayEngine::poll_peer_next(
  self : RelayEngine,
  peer : PeerId,
  now_ms : UInt64,
) -> PacerOp {
  guard self.peers.get(peer.key) is Some(p) else { return Idle }
  if p.pacer.queued_bytes() * 2 <= p.pacer.max_pending_bytes {
    self.pump_peer_replays(peer, p, now_ms)
  }
  p.pacer.poll_next(now_ms)
}

///|
/// Callback-based batch drain wrapper over `poll_peer_next`.
pub fn RelayEngine::drain_peer(
  self : RelayEngine,
  peer : PeerId,
  now_ms : UInt64,
  max_ops : Int32,
  on_op : (PacerOp) -> Unit,
) -> Int32 {
  guard self.peers.get(peer.key) is Some(p) else { return 0 }
  let mut emitted = 0
  while emitted < max_ops {
    if p.pacer.queued_bytes() * 2 <= p.pacer.max_pending_bytes {
      self.pump_peer_replays(peer, p, now_ms)
    }
    match p.pacer.poll_next(now_ms) {
      Idle => break
      op => {
        on_op(op)
        emitted += 1
      }
    }
  }
  emitted
}

///|
pub fn RelayEngine::on_peer_stream_acked(
  self : RelayEngine,
  peer : PeerId,
  stream_id : UInt64,
  acked_bytes : Int32,
) -> Unit {
  guard self.peers.get(peer.key) is Some(p) else { return }
  p.pacer.on_stream_acked(stream_id, acked_bytes)
}

///|
/// Serve a `FETCH` request (`draft-23` §3.2) from local `GroupCache`, or report `CacheMiss`.
pub fn RelayEngine::handle_fetch(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  track : @wire.FullTrackName,
  filter : @wire.LocationFilter,
  descending~ : Bool = false,
  buf : Buffer,
) -> FetchResult {
  if @wire.is_reserved_dot_namespace(track.track_ns) {
    return Error(
      code=@wire.req_err_does_not_exist,
      reason="reserved '.' namespace is forbidden",
    )
  }
  if !self.peers.contains(peer.key) {
    return Error(code=@wire.req_err_internal_error, reason="unknown peer")
  }
  // §3.2: Relative filters (0x01, 0x05) are illegal in FETCH regardless of cache hit/miss!
  if filter.filter_type == @wire.loc_filter_relative_start ||
    filter.filter_type == @wire.loc_filter_next_object {
    return Error(
      code=@wire.req_err_invalid_range,
      reason="FETCH forbids relative LOCATION_FILTER",
    )
  }
  guard self.find_track(track) is Some(tid) else {
    let upstream = self.find_upstream_publisher(track.track_ns, peer)
    if upstream.is_valid() {
      return CacheMiss(track_id=TrackId::invalid(), upstream_peer=upstream)
    }
    return Error(
      code=@wire.req_err_does_not_exist,
      reason="unknown track for FETCH",
    )
  }
  guard self.tracks.get(tid.key) is Some(hub) else {
    return Error(code=@wire.req_err_internal_error, reason="missing track hub")
  }
  if hub.cache.mode() == Disabled &&
    hub.publisher_peer.is_valid() &&
    hub.publisher_peer != peer {
    return CacheMiss(track_id=tid, upstream_peer=hub.publisher_peer)
  }
  let res : Result[Int32, @wire.WireError] = Ok(
    hub.cache.encode_fetch_stream(req_id, filter, descending, buf),
  ) catch {
    e => Err(e)
  }
  match res {
    Ok(n) =>
      if n > 0 || hub.publisher_bound {
        ServedFromCache(track_id=tid, objects_written=n)
      } else if hub.publisher_peer.is_valid() && hub.publisher_peer != peer {
        buf.reset()
        CacheMiss(track_id=tid, upstream_peer=hub.publisher_peer)
      } else {
        ServedFromCache(track_id=tid, objects_written=n)
      }
    Err(e) => Error(code=e.code(), reason="FETCH range/filter error")
  }
}
