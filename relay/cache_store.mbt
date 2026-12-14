///|
/// Bounded per-track `GroupCache` ($O(1)$ ring eviction) and worker-wide `GlobalCacheBudget`
/// ($O(1)$ intrusive doubly-linked LRU across non-empty tracks).
///
/// Protocol & memory invariants:
/// 1. Audio tracks (`CacheMode::Disabled`) allocate 0 B of cache entries and never register.
/// 2. Video SFU tracks (`CacheMode::KeyframeOnly`, default 512 KiB) trust LOC `Independent`
///    strictly when present (`LOC-05` §2.3.2.2) and never evict the group keyframe for deltas.
/// 3. Multi-chunk streaming objects are accounted incrementally chunk-by-chunk inside the global
///    and track caps (never pre-allocating `payload_len` upfront outside the budget).
/// 4. `FETCH` enforces `draft-23` §3.2 & §11.4 strictly: rejects relative filters / empty tracks /
///    `start > largest` with `INVALID_RANGE (0x11)`, always writes `FETCH_HEADER` on valid empty
///    ranges, records `EndOfGroup` / `EndOfTrack` markers as group state (never mis-encoding
///    them as normal 0B objects or emitting `EndOfGroup` when the query clipped the group early),
///    and emits `EndOfUnknownRange (0x10C)` over LRU-evicted group prefixes.

///|
/// Conservative per-entry struct accounting added to `raw_props.length() + payload.length()`.
pub let cached_object_overhead_bytes : Int32 = 96

///|
let max_streaming_cache_slots : Int32 = 4

///|
/// Immutable cached copy of a complete normal MOQT object.
pub(all) struct CachedObject {
  group_id : UInt64
  subgroup_id : UInt64
  object_id : UInt64
  subgroup_first_object : Bool
  priority : Byte
  is_datagram : Bool
  meta : @loc.LocFastMeta
  raw_props : Bytes
  payload : Bytes
  arrival_ms : UInt64
  accounted_bytes : Int64
}

///|
/// Budget-accounted in-flight accumulator for a multi-chunk object currently arriving.
priv struct StreamingCacheSlot {
  delivery : @wire.Delivery
  group_id : UInt64
  subgroup_id : UInt64
  object_id : UInt64
  subgroup_first_object : Bool
  priority : Byte
  meta : @loc.LocFastMeta
  raw_props : Bytes
  payload_len : Int32
  buf : Buffer
  mut received : Int32
  mut accounted_bytes : Int64
  arrival_ms : UInt64
}

///|
/// One group of cached objects ordered by ascending `object_id`.
priv struct GroupBucket {
  group_id : UInt64
  objects : Array[CachedObject]
  mut newest_arrival_ms : UInt64
  mut total_bytes : Int64
  mut has_keyframe : Bool
  mut complete : Bool
  mut ended_track : Bool
  mut max_known_oid : UInt64
  mut has_max_known : Bool
}

///|
fn GroupBucket::new(group_id : UInt64) -> GroupBucket {
  {
    group_id,
    objects: [],
    newest_arrival_ms: 0UL,
    total_bytes: 0L,
    has_keyframe: false,
    complete: false,
    ended_track: false,
    max_known_oid: 0UL,
    has_max_known: false,
  }
}

///|
/// $O(1)$ ring buffer of `GroupBucket`s ordered by ascending `group_id` (no `remove(0)` shifts).
priv struct GroupRing {
  mut slots : Array[GroupBucket?]
  mut head : Int32
  mut len : Int32
}

///|
fn GroupRing::new() -> GroupRing {
  { slots: [], head: 0, len: 0, }
}

///|
fn GroupRing::length(self : GroupRing) -> Int32 {
  self.len
}

///|
fn GroupRing::is_empty(self : GroupRing) -> Bool {
  self.len == 0
}

///|
fn GroupRing::phys_idx(self : GroupRing, logical : Int32) -> Int32 {
  let cap = self.slots.length()
  let sum = self.head + logical
  if sum >= cap {
    sum - cap
  } else {
    sum
  }
}

///|
fn GroupRing::get(self : GroupRing, logical : Int32) -> GroupBucket {
  self.slots[self.phys_idx(logical)].unwrap()
}

///|
fn GroupRing::grow_if_full(self : GroupRing) -> Unit {
  let cap = self.slots.length()
  if self.len < cap {
    return
  }
  let new_cap = if cap == 0 { 8 } else { cap * 2 }
  let next : Array[GroupBucket?] = Array(capacity=new_cap)
  for i = 0; i < self.len; i = i + 1 {
    next.push(self.slots[self.phys_idx(i)])
  }
  for i = self.len; i < new_cap; i = i + 1 {
    next.push(None)
  }
  self.slots = next
  self.head = 0
}

///|
fn GroupRing::pop_front(self : GroupRing) -> GroupBucket? {
  if self.len == 0 {
    return None
  }
  let idx = self.head
  let g = self.slots[idx]
  self.slots[idx] = None
  let cap = self.slots.length()
  self.head = if idx + 1 >= cap { 0 } else { idx + 1 }
  self.len -= 1
  g
}

///|
fn GroupRing::push_back(self : GroupRing, g : GroupBucket) -> Int32 {
  self.grow_if_full()
  let pos = self.len
  self.slots[self.phys_idx(pos)] = Some(g)
  self.len += 1
  pos
}

///|
fn GroupRing::insert_at(
  self : GroupRing,
  logical : Int32,
  g : GroupBucket,
) -> Unit {
  if logical == self.len {
    ignore(self.push_back(g))
    return
  }
  self.grow_if_full()
  let mut i = self.len
  while i > logical {
    let dst = self.phys_idx(i)
    let src = self.phys_idx(i - 1)
    self.slots[dst] = self.slots[src]
    i -= 1
  }
  self.slots[self.phys_idx(logical)] = Some(g)
  self.len += 1
}

///|
/// Worker-wide shared memory ceiling across all active `TrackCache` instances.
/// Uses an $O(1)$ intrusive doubly-linked list over non-empty tracks ordered from LRU (`lru_head`)
/// to MRU (`lru_tail`).
pub struct GlobalCacheBudget {
  priv cap_bytes : Int64
  priv mut total_bytes : Int64
  priv tracks : Array[TrackCache]
  priv mut lru_head : Int32
  priv mut lru_tail : Int32
  priv mut evicted_groups : UInt64
  priv mut evicted_objects : UInt64
  priv mut oversize_skipped : UInt64
}

///|
pub fn GlobalCacheBudget::new(cap_bytes : Int64) -> GlobalCacheBudget {
  let cap = if cap_bytes < 0L { 0L } else { cap_bytes }
  {
    cap_bytes: cap,
    total_bytes: 0L,
    tracks: [],
    lru_head: -1,
    lru_tail: -1,
    evicted_groups: 0UL,
    evicted_objects: 0UL,
    oversize_skipped: 0UL,
  }
}

///|
pub fn GlobalCacheBudget::cap_bytes(self : GlobalCacheBudget) -> Int64 {
  self.cap_bytes
}

///|
pub fn GlobalCacheBudget::total_bytes(self : GlobalCacheBudget) -> Int64 {
  self.total_bytes
}

///|
pub fn GlobalCacheBudget::evicted_groups(self : GlobalCacheBudget) -> UInt64 {
  self.evicted_groups
}

///|
pub fn GlobalCacheBudget::evicted_objects(self : GlobalCacheBudget) -> UInt64 {
  self.evicted_objects
}

///|
pub fn GlobalCacheBudget::oversize_skipped(self : GlobalCacheBudget) -> UInt64 {
  self.oversize_skipped
}

///|
pub fn GlobalCacheBudget::registered_tracks(self : GlobalCacheBudget) -> Int32 {
  self.tracks.length()
}

///|
fn GlobalCacheBudget::lru_detach(
  self : GlobalCacheBudget,
  slot : Int32,
) -> Unit {
  if slot < 0 || slot >= self.tracks.length() {
    return
  }
  let node = self.tracks[slot]
  if !node.in_lru {
    return
  }
  let p = node.lru_prev
  let n = node.lru_next
  if p >= 0 {
    self.tracks[p].lru_next = n
  } else {
    self.lru_head = n
  }
  if n >= 0 {
    self.tracks[n].lru_prev = p
  } else {
    self.lru_tail = p
  }
  node.lru_prev = -1
  node.lru_next = -1
  node.in_lru = false
}

///|
fn GlobalCacheBudget::lru_push_mru(
  self : GlobalCacheBudget,
  slot : Int32,
) -> Unit {
  if slot < 0 || slot >= self.tracks.length() {
    return
  }
  let node = self.tracks[slot]
  if node.in_lru {
    if self.lru_tail == slot {
      return
    }
    self.lru_detach(slot)
  }
  node.lru_prev = self.lru_tail
  node.lru_next = -1
  if self.lru_tail >= 0 {
    self.tracks[self.lru_tail].lru_next = slot
  } else {
    self.lru_head = slot
  }
  self.lru_tail = slot
  node.in_lru = true
}

///|
fn GlobalCacheBudget::register(
  self : GlobalCacheBudget,
  cache : TrackCache,
) -> Unit {
  if cache.budget_slot >= 0 {
    return
  }
  cache.budget_slot = self.tracks.length()
  self.tracks.push(cache)
}

///|
fn GlobalCacheBudget::unregister(
  self : GlobalCacheBudget,
  cache : TrackCache,
) -> Unit {
  let slot = cache.budget_slot
  if slot < 0 || slot >= self.tracks.length() {
    return
  }
  self.lru_detach(slot)
  let last_idx = self.tracks.length() - 1
  if slot != last_idx {
    let moved = self.tracks[last_idx]
    let was_in_lru = moved.in_lru
    let prev = moved.lru_prev
    let next = moved.lru_next
    self.tracks[slot] = moved
    moved.budget_slot = slot
    if was_in_lru {
      if prev >= 0 {
        self.tracks[prev].lru_next = slot
      } else {
        self.lru_head = slot
      }
      if next >= 0 {
        self.tracks[next].lru_prev = slot
      } else {
        self.lru_tail = slot
      }
    }
  }
  ignore(self.tracks.pop())
  cache.budget_slot = -1
}

///|
/// $O(1)$-per-eviction global room maker walking the intrusive LRU head directly.
fn GlobalCacheBudget::make_room(
  self : GlobalCacheBudget,
  requester : TrackCache,
  need_bytes : Int64,
) -> Bool {
  if need_bytes > self.cap_bytes {
    return false
  }
  while self.total_bytes + need_bytes > self.cap_bytes {
    let mut victim_slot = self.lru_head
    if victim_slot == requester.budget_slot && victim_slot >= 0 {
      victim_slot = self.tracks[victim_slot].lru_next
    }
    if victim_slot >= 0 {
      let victim = self.tracks[victim_slot]
      if !victim.evict_oldest_unit() {
        self.lru_detach(victim_slot)
      }
    } else if requester.can_evict_own_older_group() {
      if !requester.evict_oldest_group() {
        break
      }
    } else {
      break
    }
  }
  self.total_bytes + need_bytes <= self.cap_bytes
}

///|
/// Per-track bounded ring/keyframe `GroupCache`.
pub struct TrackCache {
  priv track_id : TrackId
  priv mode : CacheMode
  priv cap_bytes : Int64
  priv max_objects_per_group : Int32
  priv budget : GlobalCacheBudget
  priv mut budget_slot : Int32
  priv mut lru_prev : Int32
  priv mut lru_next : Int32
  priv mut in_lru : Bool
  priv groups : GroupRing
  priv inflight : Array[StreamingCacheSlot]
  priv mut bytes_used : Int64
  priv mut largest : ObjLocation
  priv mut latest_keyframe_group : UInt64
  priv mut has_keyframe : Bool
  priv mut has_evicted : Bool
  priv mut max_evicted_group : UInt64
  priv mut max_cache_duration_ms : UInt64
}

///|
pub fn TrackCache::new(
  track_id : TrackId,
  mode : CacheMode,
  cap_bytes : Int32,
  max_objects_per_group : Int32,
  budget : GlobalCacheBudget,
) -> TrackCache {
  let cap = if mode == Disabled || cap_bytes <= 0 {
    0L
  } else {
    cap_bytes.to_int64()
  }
  let max_objs = if max_objects_per_group <= 0 {
    1
  } else {
    max_objects_per_group
  }
  let cache : TrackCache = {
    track_id,
    mode,
    cap_bytes: cap,
    max_objects_per_group: max_objs,
    budget,
    budget_slot: -1,
    lru_prev: -1,
    lru_next: -1,
    in_lru: false,
    groups: GroupRing::new(),
    inflight: [],
    bytes_used: 0L,
    largest: ObjLocation::none(),
    latest_keyframe_group: 0UL,
    has_keyframe: false,
    has_evicted: false,
    max_evicted_group: 0UL,
    max_cache_duration_ms: 0UL,
  }
  if mode != Disabled && cap > 0L {
    budget.register(cache)
  }
  cache
}

///|
pub fn TrackCache::track_id(self : TrackCache) -> TrackId {
  self.track_id
}

///|
pub fn TrackCache::mode(self : TrackCache) -> CacheMode {
  self.mode
}

///|
/// Configure MOQT `MAX_CACHE_DURATION (0x04)` per-object TTL in milliseconds (`0` = unbounded).
pub fn TrackCache::set_max_cache_duration_ms(
  self : TrackCache,
  ms : UInt64,
) -> Unit {
  self.max_cache_duration_ms = ms
}

///|
pub fn TrackCache::max_cache_duration_ms(self : TrackCache) -> UInt64 {
  self.max_cache_duration_ms
}

///|
/// Return `true` when `arrival_ms` has aged past `MAX_CACHE_DURATION` at `now_ms` (§10.3).
pub fn TrackCache::is_object_expired(
  self : TrackCache,
  arrival_ms : UInt64,
  now_ms : UInt64,
) -> Bool {
  self.max_cache_duration_ms > 0UL &&
  now_ms > arrival_ms &&
  now_ms - arrival_ms > self.max_cache_duration_ms
}

///|
/// Reclaim oldest `GroupBucket`s whose newest object has aged past `MAX_CACHE_DURATION` (§10.3),
/// freeing `GlobalCacheBudget` bytes and detaching fully expired tracks from the global LRU list.
pub fn TrackCache::purge_expired_groups(
  self : TrackCache,
  now_ms : UInt64,
) -> Int32 {
  if self.max_cache_duration_ms == 0UL || now_ms == 0UL {
    return 0
  }
  let mut purged = 0
  while !self.groups.is_empty() {
    let front = self.groups.get(0)
    let all_exp = front.objects.is_empty() ||
      self.is_object_expired(front.newest_arrival_ms, now_ms)
    if all_exp {
      if !self.evict_oldest_group() {
        break
      }
      purged += 1
    } else {
      break
    }
  }
  if self.groups.is_empty() {
    self.has_keyframe = false
    self.latest_keyframe_group = 0UL
  }
  purged
}

///|
/// Return `true` when evicted/TTL-purged groups overlap the requested `range`.
pub fn TrackCache::has_evicted_in_range(
  self : TrackCache,
  range : ResolvedRange,
) -> Bool {
  if !self.has_evicted {
    return false
  }
  let req_start = if range.has_start { range.start_group } else { 0UL }
  req_start <= self.max_evicted_group
}

///|
/// A replay may start in the middle of a recording. Earlier groups that
/// never reached this cache can still be fetched from its publisher.
fn TrackCache::starts_before_window(
  self : TrackCache,
  range : ResolvedRange,
  now_ms : UInt64,
) -> Bool {
  if self.mode != Windowed || !range.has_start || self.groups.is_empty() {
    return false
  }
  let first = self.groups.get(0)
  range.start_group < first.group_id &&
  !self.has_evicted_in_range(range) &&
  !self.is_object_expired(first.newest_arrival_ms, now_ms)
}

///|
pub fn TrackCache::bytes_used(self : TrackCache) -> Int64 {
  self.bytes_used
}

///|
pub fn TrackCache::group_count(self : TrackCache) -> Int32 {
  self.groups.length()
}

///|
pub fn TrackCache::has_keyframe(self : TrackCache) -> Bool {
  self.has_keyframe
}

///|
pub fn TrackCache::latest_keyframe_group(self : TrackCache) -> UInt64? {
  if self.has_keyframe {
    Some(self.latest_keyframe_group)
  } else {
    None
  }
}

///|
pub fn TrackCache::largest_obj(self : TrackCache) -> ObjLocation {
  self.largest
}

///|
pub fn TrackCache::largest_location(self : TrackCache) -> (UInt64, UInt64)? {
  self.largest.to_tuple()
}

///|
fn TrackCache::can_evict_own_older_group(self : TrackCache) -> Bool {
  self.groups.length() > 1
}

///|
fn TrackCache::touch(self : TrackCache) -> Unit {
  if self.budget_slot >= 0 && self.bytes_used > 0L {
    self.budget.lru_push_mru(self.budget_slot)
  }
}

///|
fn TrackCache::sync_lru_membership(self : TrackCache) -> Unit {
  if self.budget_slot < 0 {
    return
  }
  if self.bytes_used > 0L {
    self.budget.lru_push_mru(self.budget_slot)
  } else {
    self.budget.lru_detach(self.budget_slot)
  }
}

///|
fn TrackCache::recompute_latest_keyframe(self : TrackCache) -> Unit {
  let mut idx = self.groups.length() - 1
  while idx >= 0 {
    let cand = self.groups.get(idx)
    if cand.has_keyframe && !cand.objects.is_empty() {
      self.has_keyframe = true
      self.latest_keyframe_group = cand.group_id
      return
    }
    idx -= 1
  }
  self.has_keyframe = false
  self.latest_keyframe_group = 0UL
}

///|
fn TrackCache::evict_oldest_group(self : TrackCache) -> Bool {
  match self.groups.pop_front() {
    None => false
    Some(g) => {
      self.bytes_used -= g.total_bytes
      self.budget.total_bytes -= g.total_bytes
      self.budget.evicted_groups += 1UL
      self.budget.evicted_objects += g.objects.length().to_uint64()
      if !self.has_evicted || g.group_id > self.max_evicted_group {
        self.has_evicted = true
        self.max_evicted_group = g.group_id
      }
      if self.groups.is_empty() {
        self.has_keyframe = false
        self.latest_keyframe_group = 0UL
      } else if g.has_keyframe &&
        self.has_keyframe &&
        g.group_id == self.latest_keyframe_group {
        self.recompute_latest_keyframe()
      }
      if self.bytes_used == 0L && self.budget_slot >= 0 {
        self.budget.lru_detach(self.budget_slot)
      }
      true
    }
  }
}

///|
fn TrackCache::drop_inflight_at(self : TrackCache, idx : Int32) -> Unit {
  let slot = self.inflight.remove(idx)
  self.bytes_used -= slot.accounted_bytes
  self.budget.total_bytes -= slot.accounted_bytes
  if self.bytes_used == 0L && self.budget_slot >= 0 {
    self.budget.lru_detach(self.budget_slot)
  }
}

///|
/// Evict one oldest group (or one stale streaming partial if groups are empty).
fn TrackCache::evict_oldest_unit(self : TrackCache) -> Bool {
  if self.evict_oldest_group() {
    return true
  }
  if !self.inflight.is_empty() {
    self.drop_inflight_at(0)
    return true
  }
  false
}

///|
/// Abort any incomplete streaming object for `(group_id, subgroup_id)` (e.g. on upstream RESET).
pub fn TrackCache::abort_subgroup(
  self : TrackCache,
  group_id : UInt64,
  subgroup_id : UInt64,
) -> Unit {
  let mut i = 0
  while i < self.inflight.length() {
    let s = self.inflight[i]
    if s.group_id == group_id && s.subgroup_id == subgroup_id {
      self.drop_inflight_at(i)
    } else {
      i += 1
    }
  }
}

///|
/// Clear all cached groups and in-flight partials, releasing all accounted bytes.
pub fn TrackCache::clear(self : TrackCache) -> Unit {
  while !self.groups.is_empty() {
    ignore(self.evict_oldest_group())
  }
  while !self.inflight.is_empty() {
    self.drop_inflight_at(self.inflight.length() - 1)
  }
  self.has_keyframe = false
  self.latest_keyframe_group = 0UL
}

///|
/// Clear all cached groups and detach from `GlobalCacheBudget`.
pub fn TrackCache::clear_and_unregister(self : TrackCache) -> Unit {
  self.clear()
  self.budget.unregister(self)
}

///|
/// Mark a cached group as complete (e.g. upon receiving `EndOfGroup` status or subgroup FIN).
pub fn TrackCache::mark_group_complete(
  self : TrackCache,
  group_id : UInt64,
  ended_track~ : Bool = false,
) -> Unit {
  for i = 0; i < self.groups.length(); i = i + 1 {
    let g = self.groups.get(i)
    if g.group_id == group_id {
      g.complete = true
      if ended_track {
        g.ended_track = true
      }
      if !g.has_max_known && !g.objects.is_empty() {
        g.max_known_oid = g.objects[g.objects.length() - 1].object_id
        g.has_max_known = true
      }
      return
    }
  }
}

///|
/// Return `true` when `group_id` is currently cached and marked complete (`END_OF_GROUP` / `END_OF_TRACK`).
pub fn TrackCache::is_group_complete(
  self : TrackCache,
  group_id : UInt64,
) -> Bool {
  for i = 0; i < self.groups.length(); i = i + 1 {
    let g = self.groups.get(i)
    if g.group_id == group_id {
      return g.complete
    }
  }
  false
}

///|
fn GroupRing::lower_bound(self : GroupRing, group_id : UInt64) -> Int32 {
  let n = self.length()
  if n == 0 {
    return 0
  }
  let last = self.get(n - 1).group_id
  if last == group_id {
    return n - 1
  }
  if last < group_id {
    return n
  }
  let mut lo = 0
  let mut hi = n - 1
  while lo < hi {
    let mid = lo + ((hi - lo) >> 1)
    if self.get(mid).group_id < group_id {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  lo
}

///|
/// Check the object before reserving any bytes. Even a failed reservation
/// can evict an unrelated track from the shared LRU. Return -1 to reject.
fn TrackCache::insertion_slot(
  self : TrackCache,
  gid : UInt64,
  oid : UInt64,
) -> Int32 {
  let gi = self.groups.lower_bound(gid)
  if gi == self.groups.length() {
    return 0
  }
  let bucket = self.groups.get(gi)
  if bucket.group_id != gid {
    return 0
  }
  let objects = bucket.objects
  let n = objects.length()
  if n >= self.max_objects_per_group {
    self.budget.oversize_skipped += 1UL
    return -1
  }
  if n == 0 || objects[n - 1].object_id < oid {
    return n
  }
  let mut lo = 0
  let mut hi = n - 1
  while lo < hi {
    let mid = lo + ((hi - lo) >> 1)
    if objects[mid].object_id < oid {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  if objects[lo].object_id == oid {
    -1
  } else {
    lo
  }
}

///|
fn TrackCache::find_or_insert_group(
  self : TrackCache,
  group_id : UInt64,
) -> GroupBucket {
  let idx = self.groups.lower_bound(group_id)
  if idx == self.groups.length() {
    let g = GroupBucket::new(group_id)
    ignore(self.groups.push_back(g))
    return g
  }
  let existing = self.groups.get(idx)
  if existing.group_id == group_id {
    return existing
  }
  let g = GroupBucket::new(group_id)
  self.groups.insert_at(idx, g)
  g
}

///|
fn TrackCache::reserve_room(
  self : TrackCache,
  group_id : UInt64,
  add_bytes : Int64,
) -> Bool {
  if add_bytes > self.cap_bytes || add_bytes > self.budget.cap_bytes {
    self.budget.oversize_skipped += 1UL
    return false
  }
  if self.mode == KeyframeOnly {
    if !self.groups.is_empty() {
      let cur_gid = self.groups.get(self.groups.length() - 1).group_id
      if group_id < cur_gid {
        return false
      }
      if group_id > cur_gid {
        while !self.groups.is_empty() {
          ignore(self.evict_oldest_group())
        }
      }
    }
    if self.bytes_used + add_bytes > self.cap_bytes {
      self.budget.oversize_skipped += 1UL
      return false
    }
    if !self.budget.make_room(self, add_bytes) {
      self.budget.oversize_skipped += 1UL
      return false
    }
  } else {
    while self.bytes_used + add_bytes > self.cap_bytes &&
          !self.groups.is_empty() {
      if self.groups.length() == 1 && self.groups.get(0).group_id == group_id {
        break
      }
      ignore(self.evict_oldest_group())
    }
    if self.bytes_used + add_bytes > self.cap_bytes {
      self.budget.oversize_skipped += 1UL
      return false
    }
    if !self.budget.make_room(self, add_bytes) {
      self.budget.oversize_skipped += 1UL
      return false
    }
  }
  true
}

///|
fn TrackCache::commit_object(
  self : TrackCache,
  entry : CachedObject,
  already_accounted : Int64,
  insert_at : Int32,
) -> Unit {
  let extra = entry.accounted_bytes - already_accounted
  let bucket = self.find_or_insert_group(entry.group_id)
  // Reservation may have removed the entire old bucket, never individual
  // objects from it. A recreated bucket starts at index zero.
  if entry.arrival_ms > bucket.newest_arrival_ms {
    bucket.newest_arrival_ms = entry.arrival_ms
  }
  if bucket.objects.is_empty() || insert_at == bucket.objects.length() {
    bucket.objects.push(entry)
  } else {
    bucket.objects.insert(insert_at, entry)
  }
  if is_keyframe_object(entry.meta, entry.subgroup_id, entry.object_id) {
    bucket.has_keyframe = true
    if !self.has_keyframe || entry.group_id >= self.latest_keyframe_group {
      self.has_keyframe = true
      self.latest_keyframe_group = entry.group_id
    }
  }
  if !bucket.has_max_known || entry.object_id > bucket.max_known_oid {
    bucket.max_known_oid = entry.object_id
    bucket.has_max_known = true
  }
  bucket.total_bytes += entry.accounted_bytes
  self.bytes_used += extra
  self.budget.total_bytes += extra
  self.sync_lru_membership()
}
