///|
/// Bounded per-track `GroupCache` ($O(1)$ ring eviction) and worker-wide `GlobalCacheBudget`
/// ($O(1)$ intrusive doubly-linked LRU across non-empty tracks).
///
/// Protocol & memory invariants:
/// 1. Audio tracks (`CacheMode::Disabled`) allocate 0 B of cache entries and never register.
/// 2. Video SFU tracks (`CacheMode::KeyframeOnly`, default 256 KiB) trust LOC `Independent`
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
fn TrackCache::find_or_insert_group(
  self : TrackCache,
  group_id : UInt64,
) -> GroupBucket {
  let n = self.groups.length()
  if n == 0 {
    let g = GroupBucket::new(group_id)
    ignore(self.groups.push_back(g))
    return g
  }
  let last = self.groups.get(n - 1)
  if last.group_id == group_id {
    return last
  }
  if group_id > last.group_id {
    let g = GroupBucket::new(group_id)
    ignore(self.groups.push_back(g))
    return g
  }
  let mut lo = 0
  let mut hi = n
  while lo < hi {
    let mid = lo + ((hi - lo) >> 1)
    if self.groups.get(mid).group_id < group_id {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  if lo < n && self.groups.get(lo).group_id == group_id {
    return self.groups.get(lo)
  }
  let g = GroupBucket::new(group_id)
  self.groups.insert_at(lo, g)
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
) -> Bool {
  let extra = entry.accounted_bytes - already_accounted
  if extra > 0L && !self.reserve_room(entry.group_id, extra) {
    return false
  }
  let bucket = self.find_or_insert_group(entry.group_id)
  if bucket.objects.length() >= self.max_objects_per_group {
    self.budget.oversize_skipped += 1UL
    return false
  }
  let m = bucket.objects.length()
  let mut insert_at = m
  if m > 0 {
    let last_oid = bucket.objects[m - 1].object_id
    if entry.object_id == last_oid {
      return false
    }
    if entry.object_id < last_oid {
      let mut lo = 0
      let mut hi = m
      while lo < hi {
        let mid = lo + ((hi - lo) >> 1)
        if bucket.objects[mid].object_id < entry.object_id {
          lo = mid + 1
        } else {
          hi = mid
        }
      }
      if lo < m && bucket.objects[lo].object_id == entry.object_id {
        return false
      }
      insert_at = lo
    }
  }
  if insert_at == m {
    bucket.objects.push(entry)
  } else {
    bucket.objects.insert(insert_at, entry)
  }
  if is_keyframe_object(entry.meta, entry.subgroup_id, entry.object_id) {
    bucket.has_keyframe = true
  }
  if !bucket.has_max_known || entry.object_id > bucket.max_known_oid {
    bucket.max_known_oid = entry.object_id
    bucket.has_max_known = true
  }
  bucket.total_bytes += entry.accounted_bytes
  self.bytes_used += extra
  self.budget.total_bytes += extra
  self.sync_lru_membership()
  true
}

///|
/// Feed one MOQT object or streaming object piece into `TrackCache`.
/// Handles single-chunk objects in 0 intermediate copies and multi-chunk objects with strict
/// chunk-by-chunk budget accounting. Status-only markers (`0x3` / `0x4`) update group/track
/// completion metadata instead of being stored as fake 0B normal objects.
pub fn TrackCache::insert(self : TrackCache, obj : FastObjectRef) -> Bool {
  if obj.is_first_piece() {
    if !self.largest.present ||
      compare_location(
        obj.group_id,
        obj.object_id,
        self.largest.group,
        self.largest.object,
      ) >
      0 {
      self.largest = ObjLocation::some(obj.group_id, obj.object_id)
    }
    let is_kf = obj.status == @wire.obj_status_normal &&
      is_keyframe_object(obj.meta, obj.subgroup_id, obj.object_id)
    if is_kf &&
      (!self.has_keyframe || obj.group_id >= self.latest_keyframe_group) {
      self.has_keyframe = true
      self.latest_keyframe_group = obj.group_id
    }
  }

  if self.mode == Disabled || self.cap_bytes <= 0L {
    return false
  }

  // Handle status-only EndOfGroup / EndOfTrack markers cleanly without fake 0B objects.
  if obj.status != @wire.obj_status_normal {
    if obj.status == @wire.obj_status_end_of_group ||
      obj.status == @wire.obj_status_end_of_track {
      for i = 0; i < self.groups.length(); i = i + 1 {
        let g = self.groups.get(i)
        if g.group_id == obj.group_id {
          g.complete = true
          if obj.status == @wire.obj_status_end_of_track {
            g.ended_track = true
          }
          if !g.has_max_known || obj.object_id > g.max_known_oid {
            g.max_known_oid = obj.object_id
            g.has_max_known = true
          }
          break
        }
      }
    }
    return false
  }

  // Fast path: complete single-chunk object.
  if obj.is_first_piece() && obj.is_last_piece() {
    let need = checked_accounted_bytes(
      obj.raw_props.length(),
      obj.payload.length(),
      cached_object_overhead_bytes,
    )
    if !self.reserve_room(obj.group_id, need) {
      return false
    }
    let entry : CachedObject = {
      group_id: obj.group_id,
      subgroup_id: obj.subgroup_id,
      object_id: obj.object_id,
      subgroup_first_object: obj.subgroup_first_object,
      priority: obj.priority,
      is_datagram: obj.delivery == @wire.Datagram,
      meta: obj.meta,
      raw_props: obj.raw_props.to_owned(),
      payload: obj.payload.to_owned(),
      arrival_ms: obj.arrival_ms,
      accounted_bytes: need,
    }
    return self.commit_object(entry, 0L)
  }

  // Multi-chunk streaming path: strictly account only arrived bytes at each step!
  let total_declared = checked_accounted_bytes(
    obj.raw_props.length(),
    obj.payload_len,
    cached_object_overhead_bytes,
  )
  if obj.is_first_piece() &&
    (total_declared > self.cap_bytes || total_declared > self.budget.cap_bytes) {
    self.budget.oversize_skipped += 1UL
    return false
  }

  if obj.is_first_piece() {
    // Deduplicate any stale partial with the exact same (group_id, subgroup_id, object_id).
    let mut k = 0
    while k < self.inflight.length() {
      let s = self.inflight[k]
      if s.group_id == obj.group_id &&
        s.subgroup_id == obj.subgroup_id &&
        s.object_id == obj.object_id {
        self.drop_inflight_at(k)
      } else {
        k += 1
      }
    }
    if self.inflight.length() >= max_streaming_cache_slots {
      self.drop_inflight_at(0)
    }
    let chunk_cost = checked_accounted_bytes(
      obj.raw_props.length(),
      obj.payload.length(),
      cached_object_overhead_bytes,
    )
    if !self.reserve_room(obj.group_id, chunk_cost) {
      return false
    }
    // Allocate only for the arrived slice (never trusting unverified `payload_len` upfront).
    let buf = Buffer(capacity=obj.payload.length())
    buf.write_bytesview(obj.payload)
    self.bytes_used += chunk_cost
    self.budget.total_bytes += chunk_cost
    self.sync_lru_membership()
    self.inflight.push({
      delivery: obj.delivery,
      group_id: obj.group_id,
      subgroup_id: obj.subgroup_id,
      object_id: obj.object_id,
      subgroup_first_object: obj.subgroup_first_object,
      priority: obj.priority,
      meta: obj.meta,
      raw_props: obj.raw_props.to_owned(),
      payload_len: obj.payload_len,
      buf,
      received: obj.payload.length(),
      accounted_bytes: chunk_cost,
      arrival_ms: obj.arrival_ms,
    })
    return false
  }

  // Continuation chunk (`offset > 0`).
  let mut idx = -1
  for i = 0; i < self.inflight.length(); i = i + 1 {
    let s = self.inflight[i]
    if s.group_id == obj.group_id &&
      s.subgroup_id == obj.subgroup_id &&
      s.object_id == obj.object_id {
      idx = i
      break
    }
  }
  if idx < 0 {
    return false
  }
  let slot = self.inflight[idx]
  if obj.offset != slot.received ||
    slot.received.to_int64() + obj.payload.length().to_int64() >
    slot.payload_len.to_int64() {
    self.drop_inflight_at(idx)
    self.budget.oversize_skipped += 1UL
    return false
  }
  let add_cost = checked_accounted_bytes(obj.payload.length(), 0, 0)
  if !self.reserve_room(obj.group_id, add_cost) {
    self.drop_inflight_at(idx)
    return false
  }
  slot.buf.write_bytesview(obj.payload)
  slot.received += obj.payload.length()
  slot.accounted_bytes += add_cost
  self.bytes_used += add_cost
  self.budget.total_bytes += add_cost
  self.sync_lru_membership()

  if slot.received < slot.payload_len {
    return false
  }
  let done = self.inflight.remove(idx)
  let entry : CachedObject = {
    group_id: done.group_id,
    subgroup_id: done.subgroup_id,
    object_id: done.object_id,
    subgroup_first_object: done.subgroup_first_object,
    priority: done.priority,
    is_datagram: done.delivery == @wire.Datagram,
    meta: done.meta,
    raw_props: done.raw_props,
    payload: done.buf.to_bytes(),
    arrival_ms: done.arrival_ms,
    accounted_bytes: done.accounted_bytes,
  }
  let ok = self.commit_object(entry, done.accounted_bytes)
  if !ok {
    self.bytes_used -= done.accounted_bytes
    self.budget.total_bytes -= done.accounted_bytes
    self.sync_lru_membership()
  }
  ok
}

///|
/// Shared range-pruned group traversal (eliminating duplicated asc/desc loops).
fn TrackCache::each_group_in_range(
  self : TrackCache,
  range : ResolvedRange,
  descending : Bool,
  f : (GroupBucket) -> Unit,
) -> Unit {
  let n = self.groups.length()
  if descending {
    let mut gi = n - 1
    while gi >= 0 {
      let g = self.groups.get(gi)
      if (!range.has_start || g.group_id >= range.start_group) &&
        (!range.has_end || g.group_id <= range.end_group) {
        f(g)
      }
      gi -= 1
    }
  } else {
    for gi = 0; gi < n; gi = gi + 1 {
      let g = self.groups.get(gi)
      if range.has_start && g.group_id < range.start_group {
        continue
      }
      if range.has_end && g.group_id > range.end_group {
        break
      }
      f(g)
    }
  }
}

///|
/// Emit cached objects of the newest keyframe-bearing group (for SFU late-join).
pub fn TrackCache::each_latest_keyframe_group(
  self : TrackCache,
  on_obj : (CachedObject) -> Unit,
) -> Int32 {
  let n = self.groups.length()
  if n == 0 {
    return 0
  }
  self.touch()
  let mut idx = n - 1
  while idx >= 0 {
    let g = self.groups.get(idx)
    if g.has_keyframe && !g.objects.is_empty() {
      for i = 0; i < g.objects.length(); i = i + 1 {
        on_obj(g.objects[i])
      }
      return g.objects.length()
    }
    idx -= 1
  }
  0
}

///|
/// Query cached objects falling inside `range`, ordered ascending or descending by Group ID
/// (and ascending by Object ID within each Group).
pub fn TrackCache::query_range(
  self : TrackCache,
  range : ResolvedRange,
  descending : Bool,
  on_obj : (CachedObject) -> Unit,
) -> Int32 {
  if self.groups.is_empty() {
    return 0
  }
  self.touch()
  let mut count = 0
  self.each_group_in_range(range, descending, fn(g) {
    for oi = 0; oi < g.objects.length(); oi = oi + 1 {
      let o = g.objects[oi]
      if range.matches(o.group_id, o.object_id) {
        on_obj(o)
        count += 1
      }
    }
  })
  count
}

///|
/// Encode a compliant `draft-23` Fetch unidirectional stream (§3.2, §11.4).
/// - Rejects relative filters (`0x01`, `0x05`), empty tracks, or `start > largest` with
///   `req_err_invalid_range (0x11)`.
/// - Always writes `FETCH_HEADER` even when 0 objects match (§3.2.1).
/// - Emits `EndOfUnknownRange (0x10C)` over LRU-evicted gaps and emits `EndOfGroup (0x80)` /
///   `EndOfTrack (0x81)` only when the query was NOT clipped before the true end of the group.
pub fn TrackCache::encode_fetch_stream(
  self : TrackCache,
  request_id : UInt64,
  filter : @wire.LocationFilter,
  descending : Bool,
  buf : Buffer,
) -> Int32 raise @wire.WireError {
  if filter.filter_type == @wire.loc_filter_relative_start ||
    filter.filter_type == @wire.loc_filter_next_object {
    raise @wire.WireError(
      @wire.req_err_invalid_range, "FETCH forbids relative LOCATION_FILTER",
    )
  }
  if !self.largest.present {
    raise @wire.WireError(
      @wire.req_err_invalid_range, "FETCH on track with no published objects",
    )
  }
  guard resolve_location_filter(filter, self.largest) is Some(range) else {
    raise @wire.WireError(
      @wire.req_err_invalid_range, "invalid LOCATION_FILTER range for FETCH",
    )
  }
  if range.has_start &&
    compare_location(
      range.start_group,
      range.start_object,
      self.largest.group,
      self.largest.object,
    ) >
    0 {
    raise @wire.WireError(
      @wire.req_err_invalid_range, "FETCH Start Location exceeds Largest Object",
    )
  }

  self.touch()
  // §3.2.1: Always write FETCH_HEADER on valid FETCH, even if 0 objects match.
  @wire.encode_fetch_header(buf, request_id)
  let writer = @wire.FetchWriter::new(descending~)
  let mut written = 0

  // If ascending FETCH begins inside groups evicted by LRU, announce Unknown range (§3.2.2).
  if !descending && self.has_evicted {
    let req_start_group = if range.has_start { range.start_group } else { 0UL }
    if req_start_group <= self.max_evicted_group {
      let mut unknown_end = self.max_evicted_group
      if range.has_end && range.end_group < unknown_end {
        unknown_end = range.end_group
      }
      if !self.groups.is_empty() &&
        self.groups.get(0).group_id <= unknown_end &&
        self.groups.get(0).group_id > 0UL {
        unknown_end = self.groups.get(0).group_id - 1UL
      }
      if req_start_group <= unknown_end {
        let end_oid = if range.has_end &&
          !range.end_full_group &&
          range.end_group == unknown_end {
          range.end_object
        } else {
          @wire.max_varint
        }
        writer.write_end_of_range(
          buf, @wire.fetch_end_of_unknown_range, unknown_end, end_oid,
        )
      }
    }
  }

  let n = self.groups.length()
  let emit_group = fn(g : GroupBucket) -> Unit raise @wire.WireError {
    let mut last_emitted_oid = 0UL
    let mut group_wrote = 0
    for oi = 0; oi < g.objects.length(); oi = oi + 1 {
      let o = g.objects[oi]
      if !range.matches(o.group_id, o.object_id) {
        continue
      }
      let sg_opt : UInt64? = if o.is_datagram {
        None
      } else {
        Some(o.subgroup_id)
      }
      writer.write_object(
        buf,
        o.group_id,
        sg_opt,
        o.object_id,
        o.priority,
        o.raw_props[:],
        o.payload[:],
      )
      last_emitted_oid = o.object_id
      written += 1
      group_wrote += 1
    }
    // Only emit EndOfGroup / EndOfTrack when this group is genuinely complete AND the requested
    // range was NOT clipped before `g.max_known_oid` (prevents false EndOfGroup on partial FETCH).
    if group_wrote > 0 && g.complete && g.has_max_known {
      let unclipped_end = !range.has_end ||
        range.end_group > g.group_id ||
        range.end_full_group ||
        range.end_object >= g.max_known_oid
      if unclipped_end && last_emitted_oid == g.max_known_oid {
        writer.write_end(buf, g.ended_track)
      }
    }
  }

  if descending {
    let mut gi = n - 1
    while gi >= 0 {
      let g = self.groups.get(gi)
      if (!range.has_start || g.group_id >= range.start_group) &&
        (!range.has_end || g.group_id <= range.end_group) {
        emit_group(g)
      }
      gi -= 1
    }
  } else {
    for gi = 0; gi < n; gi = gi + 1 {
      let g = self.groups.get(gi)
      if range.has_start && g.group_id < range.start_group {
        continue
      }
      if range.has_end && g.group_id > range.end_group {
        break
      }
      emit_group(g)
    }
  }
  written
}
