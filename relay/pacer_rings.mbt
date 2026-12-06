///|
/// Bounded `#valtype` Ring Buffers for `PeerPacer` (`relay/pacer_rings.mbt`):
/// - `ResetRing`: $O(1)$ bounded ring of pending `RESET_STREAM` frames
/// - `ChunkRing`: $O(1)$ per-Subgroup stream ring buffer with zero steady-state heap allocations

///|
#valtype
priv struct PendingReset {
  stream_id : UInt64
  code : UInt64
}

///|
/// Bounded $O(1)$ ring buffer of `PendingReset`s (no unbounded growth, no `remove(0)`).
priv struct ResetRing {
  mut slots : Array[PendingReset]
  mut head : Int32
  mut len : Int32
  max_cap : Int32
}

///|
fn ResetRing::new(max_cap : Int32) -> ResetRing {
  let cap = if max_cap < 8 { 8 } else { max_cap }
  { slots: [], head: 0, len: 0, max_cap: cap, }
}

///|
fn ResetRing::length(self : ResetRing) -> Int32 {
  self.len
}

///|
fn ResetRing::push(self : ResetRing, item : PendingReset) -> Unit {
  let cap = self.slots.length()
  for i = 0; i < self.len; i = i + 1 {
    let idx = if self.head + i >= cap {
      self.head + i - cap
    } else {
      self.head + i
    }
    if self.slots[idx].stream_id == item.stream_id {
      return
    }
  }
  if self.len >= self.max_cap {
    ignore(self.pop_front())
  }
  let cur_cap = self.slots.length()
  if self.len == cur_cap {
    let next_cap = if cur_cap == 0 {
      16
    } else if cur_cap * 2 > self.max_cap {
      self.max_cap
    } else {
      cur_cap * 2
    }
    let next : Array[PendingReset] = Array(capacity=next_cap)
    for i = 0; i < self.len; i = i + 1 {
      let idx = if self.head + i >= cur_cap {
        self.head + i - cur_cap
      } else {
        self.head + i
      }
      next.push(self.slots[idx])
    }
    let empty : PendingReset = { stream_id: 0UL, code: 0UL, }
    for i = self.len; i < next_cap; i = i + 1 {
      next.push(empty)
    }
    self.slots = next
    self.head = 0
  }
  let new_cap = self.slots.length()
  let tail = if self.head + self.len >= new_cap {
    self.head + self.len - new_cap
  } else {
    self.head + self.len
  }
  self.slots[tail] = item
  self.len += 1
}

///|
fn ResetRing::pop_front(self : ResetRing) -> PendingReset {
  let cap = self.slots.length()
  let item = self.slots[self.head]
  self.head = if self.head + 1 >= cap { 0 } else { self.head + 1 }
  self.len -= 1
  item
}

///|
#valtype
priv struct QueuedChunk {
  is_first_piece : Bool
  is_last_piece : Bool
  fin_only : Bool
  break_stream_before : Bool
  object_id : UInt64
  default_priority : Bool
  pub_priority : Byte
  status : UInt64
  subgroup_first_object : Bool
  meta : @loc.LocFastMeta
  raw_props : BytesView
  payload_len : Int32
  payload : BytesView
  arrival_ms : UInt64
  accounted_bytes : Int32
  fin_after : Bool
}

///|
fn QueuedChunk::empty() -> QueuedChunk {
  {
    is_first_piece: false,
    is_last_piece: false,
    fin_only: false,
    break_stream_before: false,
    object_id: 0UL,
    default_priority: false,
    pub_priority: b'\x00',
    status: 0UL,
    subgroup_first_object: false,
    meta: @loc.LocFastMeta::empty(),
    raw_props: b""[:],
    payload_len: 0,
    payload: b""[:],
    arrival_ms: 0UL,
    accounted_bytes: 0,
    fin_after: false,
  }
}

///|
/// In-place `#valtype` ring buffer per Subgroup stream (0 steady-state `malloc`, $O(1)$ pop).
priv struct ChunkRing {
  mut slots : Array[QueuedChunk]
  mut head : Int32
  mut len : Int32
}

///|
fn ChunkRing::new() -> ChunkRing {
  { slots: [], head: 0, len: 0, }
}

///|
fn ChunkRing::is_empty(self : ChunkRing) -> Bool {
  self.len == 0
}

///|
fn ChunkRing::phys(self : ChunkRing, i : Int32) -> Int32 {
  let cap = self.slots.length()
  let s = self.head + i
  if s >= cap {
    s - cap
  } else {
    s
  }
}

///|
fn ChunkRing::peek_front(self : ChunkRing) -> QueuedChunk {
  self.slots[self.head]
}

///|
fn ChunkRing::mark_back_fin(self : ChunkRing) -> Unit {
  if self.len == 0 {
    return
  }
  let idx = self.phys(self.len - 1)
  let prev = self.slots[idx]
  self.slots[idx] = { ..prev, fin_after: true, }
}

///|
fn ChunkRing::push_back(self : ChunkRing, item : QueuedChunk) -> Unit {
  let cap = self.slots.length()
  if self.len == cap {
    let next_cap = if cap == 0 { 8 } else { cap * 2 }
    let next : Array[QueuedChunk] = Array(capacity=next_cap)
    for i = 0; i < self.len; i = i + 1 {
      next.push(self.slots[self.phys(i)])
    }
    let empty = QueuedChunk::empty()
    for i = self.len; i < next_cap; i = i + 1 {
      next.push(empty)
    }
    self.slots = next
    self.head = 0
  }
  let tail = self.phys(self.len)
  self.slots[tail] = item
  self.len += 1
}

///|
fn ChunkRing::pop_front(self : ChunkRing) -> QueuedChunk {
  let item = self.slots[self.head]
  self.slots[self.head] = QueuedChunk::empty()
  let cap = self.slots.length()
  self.head = if self.head + 1 >= cap { 0 } else { self.head + 1 }
  self.len -= 1
  item
}

///|
fn ChunkRing::peek_back(self : ChunkRing) -> QueuedChunk {
  self.slots[self.phys(self.len - 1)]
}

///|
fn ChunkRing::pop_back(self : ChunkRing) -> QueuedChunk {
  let idx = self.phys(self.len - 1)
  let item = self.slots[idx]
  self.slots[idx] = QueuedChunk::empty()
  self.len -= 1
  item
}

///|
fn ChunkRing::clear_and_sum_bytes(self : ChunkRing) -> (Int32, Int32) {
  let mut bytes = 0
  let count = self.len
  let empty = QueuedChunk::empty()
  for i = 0; i < self.len; i = i + 1 {
    let idx = self.phys(i)
    bytes += self.slots[idx].accounted_bytes
    self.slots[idx] = empty
  }
  self.head = 0
  self.len = 0
  (bytes, count)
}
