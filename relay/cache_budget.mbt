///|
/// Worker-wide shared memory ceiling across all active `TrackCache` instances.
/// Uses an $O(1)$ intrusive doubly-linked list over non-empty tracks ordered from LRU (`lru_head`)
/// to MRU (`lru_tail`).
struct GlobalCacheBudget {
  cap_bytes : Int64
  mut total_bytes : Int64
  tracks : Array[TrackCache]
  mut lru_head : Int32
  mut lru_tail : Int32
  mut evicted_groups : UInt64
  mut evicted_objects : UInt64
  mut oversize_skipped : UInt64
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
