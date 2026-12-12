///|
/// Core zero-allocation value types, dense `Int32` SlotMap, overflow-safe byte accounting,
/// and `draft-23` / `LOC-05` helpers for LunaCast Relay.
///
/// Hot-path guarantees:
/// - Dense handles (`SlotKey`, `TrackId`, `PeerId`, `SubKey`, `SubRoute`, `ObjLocation`)
///   and `FastObjectRef` are `#valtype` (0 heap allocations, 0 RC headers).
/// - `SlotMap[T]` backs all active tracks and peers with flat arrays + 32-bit generation tags.
/// - All byte accounting runs in `Int64` to eliminate 32-bit signed overflow wraparounds.

///|
/// Sentinel index representing an invalid handle.
pub let invalid_slot : Int32 = -1

///|
/// Generational dense handle preventing ABA access after slot reuse.
#valtype
#derive(Eq, Hash, Debug)
pub(all) struct SlotKey {
  idx : Int32
  gen : UInt32
}

///|
pub fn SlotKey::invalid() -> SlotKey {
  { idx: invalid_slot, gen: 0U, }
}

///|
pub fn SlotKey::is_valid(self : SlotKey) -> Bool {
  self.idx >= 0
}

///|
/// Dense generational handle identifying an active Track inside `RelayEngine`.
#valtype
#derive(Eq, Hash, Debug)
pub(all) struct TrackId {
  key : SlotKey
}

///|
pub fn TrackId::invalid() -> TrackId {
  { key: SlotKey::invalid(), }
}

///|
pub fn TrackId::is_valid(self : TrackId) -> Bool {
  self.key.is_valid()
}

///|
pub fn TrackId::index(self : TrackId) -> Int32 {
  self.key.idx
}

///|
/// Dense generational handle identifying a connected peer session inside `RelayEngine`.
#valtype
#derive(Eq, Hash, Debug)
pub(all) struct PeerId {
  key : SlotKey
}

///|
pub fn PeerId::invalid() -> PeerId {
  { key: SlotKey::invalid(), }
}

///|
pub fn PeerId::is_valid(self : PeerId) -> Bool {
  self.key.is_valid()
}

///|
pub fn PeerId::index(self : PeerId) -> Int32 {
  self.key.idx
}

///|
/// Media classification controlling caching and two-level congestion shedding policy.
#valtype
#derive(Eq, Debug)
pub(all) enum TrackKind {
  Audio
  Video
  Data
}

///|
/// Group scheduling order (`draft-ietf-moq-transport-23` §9.19.8).
#valtype
#derive(Eq, Debug)
pub(all) enum GroupOrder {
  Ascending
  Descending
}

///|
pub fn GroupOrder::from_byte(b : Byte) -> GroupOrder? {
  if b == @wire.group_order_ascending {
    Some(Ascending)
  } else if b == @wire.group_order_descending {
    Some(Descending)
  } else {
    None
  }
}

///|
pub fn GroupOrder::to_byte(self : GroupOrder) -> Byte {
  match self {
    Ascending => @wire.group_order_ascending
    Descending => @wire.group_order_descending
  }
}

///|
/// Optional largest-known object location bundled as a single `#valtype` value.
#valtype
#derive(Eq, Debug)
pub(all) struct ObjLocation {
  present : Bool
  group : UInt64
  object : UInt64
}

///|
pub fn ObjLocation::none() -> ObjLocation {
  { present: false, group: 0UL, object: 0UL, }
}

///|
pub fn ObjLocation::some(group : UInt64, object : UInt64) -> ObjLocation {
  { present: true, group, object, }
}

///|
pub fn ObjLocation::to_tuple(self : ObjLocation) -> (UInt64, UInt64)? {
  if self.present {
    Some((self.group, self.object))
  } else {
    None
  }
}

///|
/// Generational subscription key isolating distinct subscriptions (even from the same Peer
/// to the same Track) and preventing ABA reuse collisions.
#valtype
#derive(Eq, Debug)
pub(all) struct SubKey {
  req_id : UInt64
  track : TrackId
}

///|
/// Bundled per-subscription routing parameters passed into `PeerPacer` on the hot path.
#valtype
#derive(Eq, Debug)
pub(all) struct SubRoute {
  sub : SubKey
  tx_alias : UInt64
  kind : TrackKind
  sub_priority : Byte
  pub_priority : Byte
  group_order : GroupOrder
  delivery_timeout_ms : UInt64
}

///|
/// Hot-path value-type reference for a single MOQT object or object piece.
/// Carries read-only `LocFastMeta` + raw wire property bytes + zero-copy payload view.
#valtype
#derive(Eq, Debug)
pub(all) struct FastObjectRef {
  track_id : TrackId
  delivery : @wire.Delivery
  group_id : UInt64
  subgroup_id : UInt64
  object_id : UInt64
  priority : Byte
  default_priority : Bool
  status : UInt64
  /// Whether this object is the first object published in its Subgroup (`draft-23` §2.2).
  subgroup_first_object : Bool
  /// Whether the upstream Subgroup header advertised `END_OF_GROUP` (`draft-23` §11.3.1).
  subgroup_end_of_group : Bool
  meta : @loc.LocFastMeta
  raw_props : BytesView
  /// Full declared object payload length (`offset + payload.length() == payload_len` on last piece).
  payload_len : Int32
  /// Byte offset of `payload` within the MOQT object (`0` on the first piece).
  offset : Int32
  payload : BytesView
  arrival_ms : UInt64
}

///|
pub fn FastObjectRef::is_first_piece(self : FastObjectRef) -> Bool {
  self.offset == 0
}

///|
pub fn FastObjectRef::is_last_piece(self : FastObjectRef) -> Bool {
  self.offset.to_int64() + self.payload.length().to_int64() >=
  self.payload_len.to_int64()
}

///|
/// Determine whether an object is an independent keyframe join point (`LOC-05` §2.3.2.2).
/// When LOC `Video Frame Marking` is present, strictly trust `meta.is_independent()` so an
/// `Object 0` explicitly marked `Independent=0` is never mistaken for a keyframe; fall back
/// to `(subgroup_id == 0 && object_id == 0)` only when LOC video marking is absent.
pub fn is_keyframe_object(
  meta : @loc.LocFastMeta,
  subgroup_id : UInt64,
  object_id : UInt64,
) -> Bool {
  if meta.has_video_marking() {
    meta.is_independent()
  } else {
    subgroup_id == 0UL && object_id == 0UL
  }
}

///|
/// Overflow-safe 64-bit byte accounting (`a + b + overhead`), clamping negative inputs to 0.
pub fn checked_accounted_bytes(a : Int32, b : Int32, overhead : Int32) -> Int64 {
  let la = if a < 0 { 0L } else { a.to_int64() }
  let lb = if b < 0 { 0L } else { b.to_int64() }
  let lo = if overhead < 0 { 0L } else { overhead.to_int64() }
  la + lb + lo
}

///|
/// Caching mode for one Track.
#valtype
#derive(Eq, Debug)
pub(all) enum CacheMode {
  /// 0 B cache (default for interactive audio tracks).
  Disabled
  /// SFU default for video: keep only the latest keyframe / active group up to track cap.
  KeyframeOnly
  /// Broadcast / DVR window: keep as many recent groups as fit under the track cap.
  Windowed
}

///|
/// Hard memory, queue, and structural DoS limits for one `RelayEngine` worker.
pub(all) struct RelayConfig {
  /// Worker-wide global GroupCache cap in bytes (default 64 MiB).
  global_cache_cap_bytes : Int64
  /// Default per-track cache cap for video tracks in SFU mode (512 KiB + 1 KiB header headroom).
  video_track_cache_cap_bytes : Int32
  /// Optional per-track cache cap for broadcast windowed tracks (default 1 MiB).
  broadcast_track_cache_cap_bytes : Int32
  /// Whether audio tracks allocate cache entries (default false -> 0 B).
  audio_cache_enabled : Bool
  /// Default per-peer downstream pending queue ceiling (default 128 KiB).
  max_pending_bytes_per_peer : Int32
  /// Maximum queued chunks across all streams of one peer (prevents 0-byte chunk CPU/mem DoS).
  max_queued_chunks_per_peer : Int32
  /// Pause new writes at this many outstanding bytes per stream (default 20 KiB).
  stream_write_watermark_bytes : Int32
  /// Mild congestion lag threshold triggering Level 1 LOC shedding (default 150 ms).
  level1_lag_ms : UInt64
  /// Severe congestion lag threshold triggering Level 2 RESET_STREAM (default 450 ms).
  level2_lag_ms : UInt64
  /// Minimum temporal layer ID dropped during Level 1 congestion (default 1).
  level1_drop_min_tid : Byte
  /// Maximum concurrent tracks per worker.
  max_tracks : Int32
  /// Maximum concurrent peers per worker.
  max_peers : Int32
  /// Maximum subscriptions per peer.
  max_subs_per_peer : Int32
  /// Maximum published track aliases bound by a single peer.
  max_published_tracks_per_peer : Int32
  /// Maximum namespace announcements/subscriptions registered per peer.
  max_namespaces_per_peer : Int32
  /// Maximum total namespace entries in `NamespaceTrie`.
  max_trie_entries : Int32
  /// Maximum active downstream subgroup streams tracked per peer.
  max_active_streams_per_peer : Int32
  /// Maximum cached objects kept in a single group.
  max_objects_per_group : Int32
  /// MOQT `draft-23` §3.3.2 `MAX_FILTER_RANGES` budget per subscription (0 disables Range Filters).
  max_filter_ranges : Int32
}

///|
pub fn RelayConfig::default() -> RelayConfig {
  {
    global_cache_cap_bytes: 64L * 1024L * 1024L,
    video_track_cache_cap_bytes: 525_312,
    broadcast_track_cache_cap_bytes: 1_048_576,
    audio_cache_enabled: false,
    max_pending_bytes_per_peer: 131_072,
    max_queued_chunks_per_peer: 1_024,
    stream_write_watermark_bytes: 20_480,
    level1_lag_ms: 150UL,
    level2_lag_ms: 450UL,
    level1_drop_min_tid: b'\x01',
    max_tracks: 16_384,
    max_peers: 16_384,
    max_subs_per_peer: 256,
    max_published_tracks_per_peer: 64,
    max_namespaces_per_peer: 64,
    max_trie_entries: 4_096,
    max_active_streams_per_peer: 128,
    max_objects_per_group: 512,
    max_filter_ranges: 16,
  }
}

///|
/// Dense `Int32`-indexed arena with free list and 32-bit generation tags.
/// Lookup is a single bounds-checked array load + generation compare (no hashing).
pub struct SlotMap[T] {
  priv items : Array[T?]
  priv gens : Array[UInt32]
  priv free : Array[Int32]
  priv mut len : Int32
  priv max_slots : Int32
}

///|
pub fn[T] SlotMap::new(
  capacity~ : Int32 = 16,
  max_slots~ : Int32 = 65_536,
) -> SlotMap[T] {
  let cap = if capacity < 0 { 0 } else { capacity }
  let lim = if max_slots < 0 { 0 } else { max_slots }
  {
    items: Array(capacity=cap),
    gens: Array(capacity=cap),
    free: [],
    len: 0,
    max_slots: lim,
  }
}

///|
pub fn[T] SlotMap::length(self : SlotMap[T]) -> Int32 {
  self.len
}

///|
pub fn[T] SlotMap::capacity_used(self : SlotMap[T]) -> Int32 {
  self.items.length()
}

///|
pub fn[T] SlotMap::is_empty(self : SlotMap[T]) -> Bool {
  self.len == 0
}

///|
/// Allocate a slot and construct its value directly with its final `SlotKey`.
pub fn[T] SlotMap::insert_with(
  self : SlotMap[T],
  build : (SlotKey) -> T,
) -> SlotKey? {
  if self.len >= self.max_slots {
    return None
  }
  match self.free.pop() {
    Some(idx) => {
      let key : SlotKey = { idx, gen: self.gens[idx], }
      self.items[idx] = Some(build(key))
      self.len += 1
      Some(key)
    }
    None => {
      let idx = self.items.length()
      if idx >= self.max_slots {
        return None
      }
      let key : SlotKey = { idx, gen: 1U, }
      self.items.push(Some(build(key)))
      self.gens.push(1U)
      self.len += 1
      Some(key)
    }
  }
}

///|
/// Insert a value and return its generational `SlotKey`, or `None` when `max_slots` is reached.
pub fn[T] SlotMap::insert(self : SlotMap[T], value : T) -> SlotKey? {
  self.insert_with(fn(_) { value })
}

///|
/// Check whether `key` refers to a currently live slot.
pub fn[T] SlotMap::contains(self : SlotMap[T], key : SlotKey) -> Bool {
  if key.idx < 0 || key.idx >= self.items.length() {
    return false
  }
  self.gens[key.idx] == key.gen && self.items[key.idx] is Some(_)
}

///|
/// $O(1)$ hash-free direct array lookup.
pub fn[T] SlotMap::get(self : SlotMap[T], key : SlotKey) -> T? {
  if key.idx < 0 || key.idx >= self.items.length() {
    return None
  }
  if self.gens[key.idx] != key.gen {
    return None
  }
  self.items[key.idx]
}

///|
/// Remove the entry at `key`, advancing its generation tag so stale handles never alias.
pub fn[T] SlotMap::remove(self : SlotMap[T], key : SlotKey) -> T? {
  if key.idx < 0 || key.idx >= self.items.length() {
    return None
  }
  if self.gens[key.idx] != key.gen {
    return None
  }
  match self.items[key.idx] {
    None => None
    Some(v) => {
      self.items[key.idx] = None
      let next_gen = self.gens[key.idx] + 1U
      self.gens[key.idx] = if next_gen == 0U { 1U } else { next_gen }
      self.free.push(key.idx)
      self.len -= 1
      Some(v)
    }
  }
}

///|
/// Iterate over all live `(SlotKey, T)` pairs without allocating an intermediate array.
pub fn[T] SlotMap::each(self : SlotMap[T], f : (SlotKey, T) -> Unit) -> Unit {
  for i = 0; i < self.items.length(); i = i + 1 {
    if self.items[i] is Some(v) {
      f({ idx: i, gen: self.gens[i], }, v)
    }
  }
}

///|
/// Compare two MOQT `Location` values: negative if `a < b`, 0 if equal, positive if `a > b`.
pub fn compare_location(
  a_group : UInt64,
  a_obj : UInt64,
  b_group : UInt64,
  b_obj : UInt64,
) -> Int32 {
  if a_group < b_group {
    -1
  } else if a_group > b_group {
    1
  } else if a_obj < b_obj {
    -1
  } else if a_obj > b_obj {
    1
  } else {
    0
  }
}

///|
/// Resolved absolute range derived from a `draft-23` `LocationFilter` (§9.19.9, Table 6).
#valtype
#derive(Eq, Debug)
pub(all) struct ResolvedRange {
  has_start : Bool
  start_group : UInt64
  start_object : UInt64
  has_end : Bool
  end_group : UInt64
  end_object : UInt64
  end_full_group : Bool
}

///|
pub fn ResolvedRange::all() -> ResolvedRange {
  {
    has_start: false,
    start_group: 0UL,
    start_object: 0UL,
    has_end: false,
    end_group: 0UL,
    end_object: 0UL,
    end_full_group: false,
  }
}

///|
/// Resolve a `LocationFilter` against the track's current `ObjLocation`.
pub fn resolve_location_filter(
  filter : @wire.LocationFilter,
  largest : ObjLocation,
) -> ResolvedRange? {
  if filter.filter_type == @wire.loc_filter_none {
    Some(ResolvedRange::all())
  } else if filter.filter_type == @wire.loc_filter_relative_start {
    let start_group = if !largest.present {
      0UL
    } else if filter.start_group == 0UL {
      if largest.group == 0xFFFF_FFFF_FFFF_FFFFUL {
        largest.group
      } else {
        largest.group + 1UL
      }
    } else {
      let back = filter.start_group - 1UL
      if back >= largest.group {
        0UL
      } else {
        largest.group - back
      }
    }
    Some({
      has_start: true,
      start_group,
      start_object: 0UL,
      has_end: false,
      end_group: 0UL,
      end_object: 0UL,
      end_full_group: false,
    })
  } else if filter.filter_type == @wire.loc_filter_absolute_start {
    Some({
      has_start: true,
      start_group: filter.start_group,
      start_object: filter.start_object,
      has_end: false,
      end_group: 0UL,
      end_object: 0UL,
      end_full_group: false,
    })
  } else if filter.filter_type == @wire.loc_filter_absolute_group_end {
    if 0xFFFF_FFFF_FFFF_FFFFUL - filter.start_group < filter.end_group_delta {
      return None
    }
    let end_group = filter.start_group + filter.end_group_delta
    Some({
      has_start: true,
      start_group: filter.start_group,
      start_object: filter.start_object,
      has_end: true,
      end_group,
      end_object: 0xFFFF_FFFF_FFFF_FFFFUL,
      end_full_group: true,
    })
  } else if filter.filter_type == @wire.loc_filter_absolute_range {
    if 0xFFFF_FFFF_FFFF_FFFFUL - filter.start_group < filter.end_group_delta {
      return None
    }
    let end_group = filter.start_group + filter.end_group_delta
    if end_group == filter.start_group &&
      filter.end_object < filter.start_object {
      return None
    }
    Some({
      has_start: true,
      start_group: filter.start_group,
      start_object: filter.start_object,
      has_end: true,
      end_group,
      end_object: filter.end_object,
      end_full_group: false,
    })
  } else if filter.filter_type == @wire.loc_filter_next_object {
    let (sg, so) = if !largest.present {
      (0UL, 0UL)
    } else if largest.object == 0xFFFF_FFFF_FFFF_FFFFUL {
      if largest.group == 0xFFFF_FFFF_FFFF_FFFFUL {
        (largest.group, largest.object)
      } else {
        (largest.group + 1UL, 0UL)
      }
    } else {
      (largest.group, largest.object + 1UL)
    }
    Some({
      has_start: true,
      start_group: sg,
      start_object: so,
      has_end: false,
      end_group: 0UL,
      end_object: 0UL,
      end_full_group: false,
    })
  } else {
    None
  }
}

///|
/// Check whether `(group_id, object_id)` falls inside `self`.
pub fn ResolvedRange::matches(
  self : ResolvedRange,
  group_id : UInt64,
  object_id : UInt64,
) -> Bool {
  if self.has_start &&
    compare_location(group_id, object_id, self.start_group, self.start_object) <
    0 {
    return false
  }
  if self.has_end {
    if self.end_full_group {
      if group_id > self.end_group {
        return false
      }
    } else if compare_location(
        group_id,
        object_id,
        self.end_group,
        self.end_object,
      ) >
      0 {
      return false
    }
  }
  true
}

///|
/// Check whether `prefix` is a tuple prefix of `full_ns`.
pub fn namespace_has_prefix(
  full_ns : @wire.TrackNamespace,
  prefix : @wire.TrackNamespace,
) -> Bool {
  if prefix.parts.length() > full_ns.parts.length() {
    return false
  }
  for i = 0; i < prefix.parts.length(); i = i + 1 {
    if full_ns.parts[i] != prefix.parts[i] {
      return false
    }
  }
  true
}

///|
/// Canonical binary key encoding for `FullTrackName` used solely on the cold control plane.
pub fn encode_track_key(track : @wire.FullTrackName) -> Bytes {
  let buf = Buffer(capacity=64)
  let parts = track.track_ns.parts
  write_u32_be(buf, parts.length())
  for i = 0; i < parts.length(); i = i + 1 {
    let p = parts[i]
    write_u32_be(buf, p.length())
    buf.write_bytesview(p[:])
  }
  write_u32_be(buf, track.name.length())
  buf.write_bytesview(track.name[:])
  buf.to_bytes()
}

///|
fn write_u32_be(buf : Buffer, v : Int32) -> Unit {
  let u = v.reinterpret_as_uint()
  buf.write_byte(((u >> 24) & 0xFFU).to_byte())
  buf.write_byte(((u >> 16) & 0xFFU).to_byte())
  buf.write_byte(((u >> 8) & 0xFFU).to_byte())
  buf.write_byte((u & 0xFFU).to_byte())
}

///|
/// Monotonic scalar telemetry accumulators held by `RelayEngine` (zero hot-path heap traffic).
/// Absorbs final `PeerPacer` drop counts on `remove_peer` so Prometheus Counters NEVER decrease.
priv struct RelayTelemetryTotals {
  mut cache_hits : UInt64
  mut cache_misses : UInt64
  mut exited_pacer_budget : UInt64
  mut exited_pacer_ttl : UInt64
  mut exited_pacer_stale : UInt64
}

///|
fn RelayTelemetryTotals::new() -> RelayTelemetryTotals {
  {
    cache_hits: 0UL,
    cache_misses: 0UL,
    exited_pacer_budget: 0UL,
    exited_pacer_ttl: 0UL,
    exited_pacer_stale: 0UL,
  }
}
