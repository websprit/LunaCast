///|
/// Zero-heap-allocation two-level congestion pacer (`PeerPacer`) with streaming chunk
/// pass-through, $O(1)$ per-stream ring buffers, and full `draft-ietf-moq-transport-23`
/// Subgroup lifecycle compliance.
///
/// Key guarantees:
/// 1. Zero steady-state heap allocations on the Subgroup forwarding hot path:
///    - `QueuedChunk`, `QueuedDatagram`, `PendingReset`, and `PacerOp` are all `#valtype`.
///    - Each active stream owns an in-place `ChunkRing` (no `remove(0)` shifts, $O(1)$ pop).
///    - Wire prefixes and datagrams are encoded directly into a reusable `FixedArray[Byte]`
///      scratch buffer and exposed as zero-copy `BytesView`s (valid until next `poll_next`).
///    - `poll_next(now_ms) -> PacerOp?` avoids closure allocations and indirect calls on hot loops.
/// 2. True streaming pass-through: multi-chunk large keyframes (`> 128 KiB` up to `1 MiB+`)
///    flow piece-by-piece without whole-object reassembly or `DroppedOverCap` blackouts.
/// 3. Full `draft-23` §11.3.2 compliance:
///    - Preserves upstream `FIRST_OBJECT` and `END_OF_GROUP` header bits;
///    - Propagates upstream Subgroup `FIN` (`finish_subgroup`) and `RESET_STREAM` (`abort_subgroup`);
///    - Whenever an object is skipped mid-Subgroup (Level 1 LOC drop, `PAUSED`, or filter narrow),
///      resets the open downstream Subgroup stream (`DELIVERY_TIMEOUT`) and opens a fresh
///      continuation stream with `FIRST_OBJECT = 0` before sending subsequent objects;
///    - Isolates state per `SubKey(req_id, TrackId)` (ABA-safe, multi-subscription safe) and
///      counts exact `opened_streams` per subscription for `PUBLISH_DONE` (§9.9).

///|
let chunk_overhead_bytes : Int32 = 16

///|
/// Decision returned by `PeerPacer::enqueue` for zero-allocation telemetry.
#valtype
#derive(Eq, Debug)
pub(all) enum EnqueueOutcome {
  Enqueued
  DroppedLevel1
  DroppedLevel2
  DroppedStaleGroup
  DroppedOverCap
}

///|
/// Stack-allocated `#valtype` wire action returned by `PeerPacer::poll_next` / `drain`.
/// Returning `Idle` directly instead of `Option[PacerOp]` eliminates `Option::Some` heap boxing
/// on the MoonBit C backend, achieving strictly 0 `moonbit_malloc` calls per steady-state object!
/// Note: `prefix` and `SendDatagram` views borrow the pacer's internal scratch buffer and remain
/// valid until the next `poll_next` / `drain` call on the same `PeerPacer`.
#valtype
#derive(Eq, Debug)
pub(all) enum PacerOp {
  Idle
  SendSubgroupObject(
    stream_id~ : UInt64,
    prefix~ : BytesView,
    payload~ : BytesView,
    fin~ : Bool,
  )
  SendDatagram(BytesView)
  ResetStream(stream_id~ : UInt64, code~ : UInt64)
}

///|
/// Per-peer telemetry counters exposed for observability and gate verification.
pub(all) struct PacerStats {
  enqueued : UInt64
  sent_objects : UInt64
  sent_bytes : UInt64
  l1_dropped : UInt64
  l2_resets : UInt64
  l2_dropped : UInt64
  stale_dropped : UInt64
  overcap_dropped : UInt64
  queued_bytes : Int32
  queued_objects : Int32
  active_streams : Int32
}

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
  // Deduplicate identical stream_id already queued for reset.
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
    // Drop oldest reset only under extreme overflow so memory stays strictly bounded.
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
/// Per-subscription watermark and stream-count state keyed by `SubKey(req_id, TrackId)`.
priv struct SubWatermark {
  sub : SubKey
  mut latest_keyframe_group : UInt64
  mut has_keyframe : Bool
  mut min_allowed_group : UInt64
  mut opened_streams : UInt64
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
  // Clear slice references immediately so underlying `Bytes` RC is released at once.
  self.slots[self.head] = QueuedChunk::empty()
  let cap = self.slots.length()
  self.head = if self.head + 1 >= cap { 0 } else { self.head + 1 }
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

///|
#valtype
priv struct QueuedDatagram {
  sub : SubKey
  tx_alias : UInt64
  kind : TrackKind
  group_id : UInt64
  object_id : UInt64
  sub_priority : Byte
  pub_priority : Byte
  default_priority : Bool
  group_order : GroupOrder
  status : UInt64
  raw_props : BytesView
  payload : BytesView
  arrival_ms : UInt64
  accounted_bytes : Int32
}

///|
fn QueuedDatagram::empty() -> QueuedDatagram {
  {
    sub: { req_id: 0UL, track: TrackId::invalid(), },
    tx_alias: 0UL,
    kind: Data,
    group_id: 0UL,
    object_id: 0UL,
    sub_priority: b'\x00',
    pub_priority: b'\x00',
    default_priority: false,
    group_order: Descending,
    status: 0UL,
    raw_props: b""[:],
    payload: b""[:],
    arrival_ms: 0UL,
    accounted_bytes: 0,
  }
}

///|
priv struct DatagramRing {
  mut slots : Array[QueuedDatagram]
  mut head : Int32
  mut len : Int32
}

///|
fn DatagramRing::new() -> DatagramRing {
  { slots: [], head: 0, len: 0, }
}

///|
fn DatagramRing::is_empty(self : DatagramRing) -> Bool {
  self.len == 0
}

///|
fn DatagramRing::length(self : DatagramRing) -> Int32 {
  self.len
}

///|
fn DatagramRing::phys(self : DatagramRing, i : Int32) -> Int32 {
  let cap = self.slots.length()
  let s = self.head + i
  if s >= cap {
    s - cap
  } else {
    s
  }
}

///|
fn DatagramRing::peek_front(self : DatagramRing) -> QueuedDatagram {
  self.slots[self.head]
}

///|
fn DatagramRing::push_back(self : DatagramRing, item : QueuedDatagram) -> Unit {
  let cap = self.slots.length()
  if self.len == cap {
    let next_cap = if cap == 0 { 8 } else { cap * 2 }
    let next : Array[QueuedDatagram] = Array(capacity=next_cap)
    for i = 0; i < self.len; i = i + 1 {
      next.push(self.slots[self.phys(i)])
    }
    let empty = QueuedDatagram::empty()
    for i = self.len; i < next_cap; i = i + 1 {
      next.push(empty)
    }
    self.slots = next
    self.head = 0
  }
  self.slots[self.phys(self.len)] = item
  self.len += 1
}

///|
fn DatagramRing::pop_front(self : DatagramRing) -> QueuedDatagram {
  let item = self.slots[self.head]
  self.slots[self.head] = QueuedDatagram::empty()
  let cap = self.slots.length()
  self.head = if self.head + 1 >= cap { 0 } else { self.head + 1 }
  self.len -= 1
  item
}

///|
/// State of one active downstream unidirectional Subgroup stream.
priv struct OutStreamState {
  sub : SubKey
  tx_alias : UInt64
  group_id : UInt64
  subgroup_id : UInt64
  mut stream_id : UInt64
  kind : TrackKind
  mut sub_priority : Byte
  pub_priority : Byte
  group_order : GroupOrder
  mut delivery_timeout_ms : UInt64
  end_of_group : Bool
  ring : ChunkRing
  mut header_sent : Bool
  mut has_prev_oid : Bool
  mut prev_sent_oid : UInt64
  mut last_enqueued_oid : UInt64
  mut has_enqueued_oid : Bool
  mut in_multi_chunk_obj : Bool
  mut multi_chunk_oid : UInt64
  mut multi_chunk_expected_off : Int32
  mut gap_pending : Bool
  mut in_flight_bytes : Int32
  opened_ms : UInt64
  mut stalled_since_ms : UInt64
  mut finished : Bool
}

///|
/// Write a QUIC variable-length integer directly into `dst` at `off`, returning new offset.
fn put_varint(dst : FixedArray[Byte], off : Int32, v : UInt64) -> Int32 {
  if v <= 63UL {
    dst[off] = v.to_byte()
    off + 1
  } else if v <= 16_383UL {
    dst[off] = (0x40UL | (v >> 8)).to_byte()
    dst[off + 1] = (v & 0xFFUL).to_byte()
    off + 2
  } else if v <= 1_073_741_823UL {
    dst[off] = (0x80UL | (v >> 24)).to_byte()
    dst[off + 1] = ((v >> 16) & 0xFFUL).to_byte()
    dst[off + 2] = ((v >> 8) & 0xFFUL).to_byte()
    dst[off + 3] = (v & 0xFFUL).to_byte()
    off + 4
  } else {
    dst[off] = (0xC0UL | (v >> 56)).to_byte()
    dst[off + 1] = ((v >> 48) & 0xFFUL).to_byte()
    dst[off + 2] = ((v >> 40) & 0xFFUL).to_byte()
    dst[off + 3] = ((v >> 32) & 0xFFUL).to_byte()
    dst[off + 4] = ((v >> 24) & 0xFFUL).to_byte()
    dst[off + 5] = ((v >> 16) & 0xFFUL).to_byte()
    dst[off + 6] = ((v >> 8) & 0xFFUL).to_byte()
    dst[off + 7] = (v & 0xFFUL).to_byte()
    off + 8
  }
}

///|
fn copy_view_into(
  dst : FixedArray[Byte],
  off : Int32,
  src : BytesView,
) -> Int32 {
  let n = src.length()
  for i = 0; i < n; i = i + 1 {
    dst[off + i] = src.unsafe_get(i)
  }
  off + n
}

///|
/// Per-peer congestion pacer enforcing 128 KiB pending cap, 16..24 KiB write low-watermark,
/// and Level 1 / Level 2 shedding with 0 steady-state heap allocations on Subgroup drain.
pub struct PeerPacer {
  priv max_pending_bytes : Int32
  priv max_queued_chunks : Int32
  priv stream_low_watermark : Int32
  priv level1_lag_ms : UInt64
  priv level2_lag_ms : UInt64
  priv level1_drop_min_tid : Byte
  priv max_active_streams : Int32
  priv mut next_uni_stream_id : UInt64
  priv mut queued_bytes : Int32
  priv mut queued_chunks : Int32
  priv streams : Array[OutStreamState]
  priv dg_ring : DatagramRing
  priv watermarks : Array[SubWatermark]
  priv pending_resets : ResetRing
  priv mut scratch : FixedArray[Byte]
  priv mut enqueued_cnt : UInt64
  priv mut sent_objects_cnt : UInt64
  priv mut sent_bytes_cnt : UInt64
  priv mut l1_dropped_cnt : UInt64
  priv mut l2_resets_cnt : UInt64
  priv mut l2_dropped_cnt : UInt64
  priv mut stale_dropped_cnt : UInt64
  priv mut overcap_dropped_cnt : UInt64
}

///|
pub fn PeerPacer::new(
  config~ : RelayConfig = RelayConfig::default(),
  is_server_side~ : Bool = true,
) -> PeerPacer {
  let max_pending = if config.max_pending_bytes_per_peer <= 0 {
    131_072
  } else {
    config.max_pending_bytes_per_peer
  }
  let max_chunks = if config.max_queued_chunks_per_peer <= 0 {
    1_024
  } else {
    config.max_queued_chunks_per_peer
  }
  let watermark = if config.stream_write_watermark_bytes <= 0 {
    20_480
  } else {
    config.stream_write_watermark_bytes
  }
  let max_streams = if config.max_active_streams_per_peer <= 0 {
    128
  } else {
    config.max_active_streams_per_peer
  }
  {
    max_pending_bytes: max_pending,
    max_queued_chunks: max_chunks,
    stream_low_watermark: watermark,
    level1_lag_ms: config.level1_lag_ms,
    level2_lag_ms: config.level2_lag_ms,
    level1_drop_min_tid: config.level1_drop_min_tid,
    max_active_streams: max_streams,
    // Skip MOQT control streams (server=3, client=2); data streams start at 7 / 6.
    next_uni_stream_id: if is_server_side {
      7UL
    } else {
      6UL
    },
    queued_bytes: 0,
    queued_chunks: 0,
    streams: [],
    dg_ring: DatagramRing::new(),
    watermarks: [],
    pending_resets: ResetRing::new(max_streams * 2),
    scratch: FixedArray::make(512, b'\x00'),
    enqueued_cnt: 0UL,
    sent_objects_cnt: 0UL,
    sent_bytes_cnt: 0UL,
    l1_dropped_cnt: 0UL,
    l2_resets_cnt: 0UL,
    l2_dropped_cnt: 0UL,
    stale_dropped_cnt: 0UL,
    overcap_dropped_cnt: 0UL,
  }
}

///|
fn PeerPacer::ensure_scratch(self : PeerPacer, needed : Int32) -> Unit {
  if needed <= self.scratch.length() {
    return
  }
  let mut cap = self.scratch.length()
  while cap < needed {
    cap = cap * 2
  }
  self.scratch = FixedArray::make(cap, b'\x00')
}

///|
pub fn PeerPacer::stats(self : PeerPacer) -> PacerStats {
  {
    enqueued: self.enqueued_cnt,
    sent_objects: self.sent_objects_cnt,
    sent_bytes: self.sent_bytes_cnt,
    l1_dropped: self.l1_dropped_cnt,
    l2_resets: self.l2_resets_cnt,
    l2_dropped: self.l2_dropped_cnt,
    stale_dropped: self.stale_dropped_cnt,
    overcap_dropped: self.overcap_dropped_cnt,
    queued_bytes: self.queued_bytes,
    queued_objects: self.queued_chunks,
    active_streams: self.streams.length(),
  }
}

///|
pub fn PeerPacer::queued_bytes(self : PeerPacer) -> Int32 {
  self.queued_bytes
}

///|
pub fn PeerPacer::queued_objects(self : PeerPacer) -> Int32 {
  self.queued_chunks
}

///|
pub fn PeerPacer::pending_reset_count(self : PeerPacer) -> Int32 {
  self.pending_resets.length()
}

///|
fn PeerPacer::alloc_uni_stream_id(self : PeerPacer) -> UInt64 {
  let sid = self.next_uni_stream_id
  self.next_uni_stream_id += 4UL
  sid
}

///|
fn PeerPacer::get_or_add_watermark(
  self : PeerPacer,
  sub : SubKey,
) -> SubWatermark {
  for i = 0; i < self.watermarks.length(); i = i + 1 {
    if self.watermarks[i].sub == sub {
      return self.watermarks[i]
    }
  }
  let wm : SubWatermark = {
    sub,
    latest_keyframe_group: 0UL,
    has_keyframe: false,
    min_allowed_group: 0UL,
    opened_streams: 0UL,
  }
  self.watermarks.push(wm)
  wm
}

///|
/// Return the exact count of downstream data streams opened for `sub` (`PUBLISH_DONE` §9.9).
pub fn PeerPacer::subscription_stream_count(
  self : PeerPacer,
  sub : SubKey,
) -> UInt64 {
  for i = 0; i < self.watermarks.length(); i = i + 1 {
    if self.watermarks[i].sub == sub {
      return self.watermarks[i].opened_streams
    }
  }
  0UL
}

///|
/// Reset group watermarks on a subscription when a new publisher rebinds the track from Group 0.
pub fn PeerPacer::reset_track_watermarks(
  self : PeerPacer,
  track : TrackId,
) -> Unit {
  for i = 0; i < self.watermarks.length(); i = i + 1 {
    if self.watermarks[i].sub.track == track {
      self.watermarks[i].min_allowed_group = 0UL
      self.watermarks[i].has_keyframe = false
      self.watermarks[i].latest_keyframe_group = 0UL
    }
  }
}

///|
fn PeerPacer::find_stream_idx(
  self : PeerPacer,
  sub : SubKey,
  group_id : UInt64,
  subgroup_id : UInt64,
) -> Int32 {
  for i = 0; i < self.streams.length(); i = i + 1 {
    let s = self.streams[i]
    if s.sub == sub && s.group_id == group_id && s.subgroup_id == subgroup_id {
      return i
    }
  }
  -1
}

///|
/// Mark that an upstream object belonging to `(sub, group_id, subgroup_id)` was omitted
/// (due to `PAUSED=1`, `REQUEST_UPDATE` filter narrowing, or Level 1 drop), so the stream
/// obeys `draft-23` §11.3.2 (resets open stream and starts a fresh continuation stream).
pub fn PeerPacer::notify_subgroup_gap(
  self : PeerPacer,
  sub : SubKey,
  group_id : UInt64,
  subgroup_id : UInt64,
) -> Unit {
  let idx = self.find_stream_idx(sub, group_id, subgroup_id)
  if idx >= 0 {
    let s = self.streams[idx]
    s.gap_pending = true
    s.in_multi_chunk_obj = false
  }
}

///|
/// Propagate upstream Subgroup `FIN` (`draft-23` §11.3.2): closes the matching downstream
/// Subgroup stream with FIN once its queued objects drain, reclaiming stream credit cleanly.
pub fn PeerPacer::finish_subgroup(
  self : PeerPacer,
  sub : SubKey,
  group_id : UInt64,
  subgroup_id : UInt64,
  now_ms : UInt64,
) -> Unit {
  let idx = self.find_stream_idx(sub, group_id, subgroup_id)
  if idx < 0 {
    return
  }
  let s = self.streams[idx]
  if s.finished {
    return
  }
  s.in_multi_chunk_obj = false
  if !s.ring.is_empty() {
    s.ring.mark_back_fin()
  } else if s.header_sent {
    if s.gap_pending {
      // §11.3.2: An incomplete Subgroup that omitted trailing objects MUST reset rather than FIN!
      self.pending_resets.push({
        stream_id: s.stream_id,
        code: @wire.reset_delivery_timeout,
      })
      ignore(self.streams.remove(idx))
    } else {
      let fin_chunk : QueuedChunk = {
        ..QueuedChunk::empty(),
        fin_only: true,
        fin_after: true,
        arrival_ms: now_ms,
      }
      s.ring.push_back(fin_chunk)
      self.queued_chunks += 1
    }
  } else {
    ignore(self.streams.remove(idx))
  }
}

///|
/// Propagate an upstream Subgroup `RESET_STREAM` to the matching downstream stream.
pub fn PeerPacer::abort_subgroup(
  self : PeerPacer,
  sub : SubKey,
  group_id : UInt64,
  subgroup_id : UInt64,
  code : UInt64,
) -> Unit {
  let idx = self.find_stream_idx(sub, group_id, subgroup_id)
  if idx < 0 {
    return
  }
  let s = self.streams.remove(idx)
  let (bytes, cnt) = s.ring.clear_and_sum_bytes()
  self.queued_bytes -= bytes
  self.queued_chunks -= cnt
  if s.header_sent && !s.finished {
    self.pending_resets.push({ stream_id: s.stream_id, code, })
  }
}

///|
/// Update dynamic priority / delivery timeout on open streams of `sub` (`REQUEST_UPDATE`).
pub fn PeerPacer::update_subscription_priority(
  self : PeerPacer,
  sub : SubKey,
  sub_priority : Byte,
  delivery_timeout_ms : UInt64,
) -> Unit {
  for i = 0; i < self.streams.length(); i = i + 1 {
    if self.streams[i].sub == sub {
      self.streams[i].sub_priority = sub_priority
      self.streams[i].delivery_timeout_ms = delivery_timeout_ms
    }
  }
}

///|
/// Inform the pacer that `acked_bytes` drained out of `stream_id` onto the wire.
pub fn PeerPacer::on_stream_acked(
  self : PeerPacer,
  stream_id : UInt64,
  acked_bytes : Int32,
) -> Unit {
  if acked_bytes <= 0 {
    return
  }
  for i = 0; i < self.streams.length(); i = i + 1 {
    let s = self.streams[i]
    if s.stream_id == stream_id {
      if acked_bytes >= s.in_flight_bytes {
        s.in_flight_bytes = 0
        s.stalled_since_ms = 0UL
      } else {
        s.in_flight_bytes -= acked_bytes
      }
      if s.finished && s.in_flight_bytes == 0 && s.ring.is_empty() {
        ignore(self.streams.remove(i))
      }
      return
    }
  }
}

///|
pub fn PeerPacer::stream_in_flight_by_id(
  self : PeerPacer,
  stream_id : UInt64,
) -> Int32 {
  for i = 0; i < self.streams.length(); i = i + 1 {
    if self.streams[i].stream_id == stream_id {
      return self.streams[i].in_flight_bytes
    }
  }
  0
}

///|
/// Drop all queued entries and reset all active streams for a single subscription `sub`,
/// returning its total `opened_streams` count before removal.
pub fn PeerPacer::clear_subscription(
  self : PeerPacer,
  sub : SubKey,
  code~ : UInt64 = @wire.reset_cancelled,
) -> UInt64 {
  // Remove matching datagrams from dg_ring.
  let dg_n = self.dg_ring.length()
  for i = 0; i < dg_n; i = i + 1 {
    let item = self.dg_ring.pop_front()
    if item.sub == sub {
      self.queued_bytes -= item.accounted_bytes
      self.queued_chunks -= 1
    } else {
      self.dg_ring.push_back(item)
    }
  }
  let mut j = 0
  while j < self.streams.length() {
    let s = self.streams[j]
    if s.sub == sub {
      let (b, c) = s.ring.clear_and_sum_bytes()
      self.queued_bytes -= b
      self.queued_chunks -= c
      if s.header_sent && !s.finished {
        self.pending_resets.push({ stream_id: s.stream_id, code, })
      }
      ignore(self.streams.remove(j))
    } else {
      j += 1
    }
  }
  let mut opened = 0UL
  let mut k = 0
  while k < self.watermarks.length() {
    if self.watermarks[k].sub == sub {
      opened = self.watermarks[k].opened_streams
      ignore(self.watermarks.remove(k))
    } else {
      k += 1
    }
  }
  opened
}

///|
/// Convenience wrapper clearing all subscriptions targeting `track_idx` (legacy single-sub tests).
pub fn PeerPacer::clear_track(
  self : PeerPacer,
  track_idx : Int32,
  code~ : UInt64 = @wire.reset_cancelled,
) -> Unit {
  let subs : Array[SubKey] = []
  for i = 0; i < self.streams.length(); i = i + 1 {
    if self.streams[i].sub.track.index() == track_idx {
      subs.push(self.streams[i].sub)
    }
  }
  for i = 0; i < self.watermarks.length(); i = i + 1 {
    if self.watermarks[i].sub.track.index() == track_idx {
      subs.push(self.watermarks[i].sub)
    }
  }
  for i = 0; i < subs.length(); i = i + 1 {
    ignore(self.clear_subscription(subs[i], code~))
  }
}

///|
fn PeerPacer::reset_video_group(
  self : PeerPacer,
  sub : SubKey,
  group_id : UInt64,
  code : UInt64,
) -> Int32 {
  let mut freed = 0
  let mut j = 0
  while j < self.streams.length() {
    let s = self.streams[j]
    if s.sub == sub && s.group_id == group_id {
      let (b, c) = s.ring.clear_and_sum_bytes()
      self.queued_bytes -= b
      self.queued_chunks -= c
      freed += b
      self.l2_dropped_cnt += c.to_uint64()
      if s.header_sent && !s.finished {
        self.pending_resets.push({ stream_id: s.stream_id, code, })
        self.l2_resets_cnt += 1UL
      }
      ignore(self.streams.remove(j))
    } else {
      j += 1
    }
  }
  let wm = self.get_or_add_watermark(sub)
  let next_min = if group_id == 0xFFFF_FFFF_FFFF_FFFFUL {
    group_id
  } else {
    group_id + 1UL
  }
  if next_min > wm.min_allowed_group {
    wm.min_allowed_group = next_min
  }
  freed
}

///|
fn PeerPacer::effective_l2_lag(self : PeerPacer, s : OutStreamState) -> UInt64 {
  if s.delivery_timeout_ms > 0UL && s.delivery_timeout_ms < self.level2_lag_ms {
    s.delivery_timeout_ms
  } else {
    self.level2_lag_ms
  }
}

///|
fn PeerPacer::find_oldest_video_group(
  self : PeerPacer,
  require_newer_kf : Bool,
  has_exclude : Bool,
  exclude_sub : SubKey,
  exclude_group : UInt64,
  now_ms : UInt64,
  require_lag_or_pressure : Bool,
) -> (SubKey, UInt64)? {
  let mut best_sub : SubKey = { req_id: 0UL, track: TrackId::invalid(), }
  let mut best_group = 0xFFFF_FFFF_FFFF_FFFFUL
  let mut found = false
  // Overflow-safe 64-bit comparison for 75% pressure watermark.
  let high_pressure = self.queued_bytes.to_int64() * 4L >=
    self.max_pending_bytes.to_int64() * 3L

  for i = 0; i < self.streams.length(); i = i + 1 {
    let s = self.streams[i]
    if s.kind != Video || s.finished {
      continue
    }
    if has_exclude && s.sub == exclude_sub && s.group_id == exclude_group {
      continue
    }
    let wm = self.get_or_add_watermark(s.sub)
    let has_explicit_timeout = s.delivery_timeout_ms > 0UL
    if require_newer_kf && !has_explicit_timeout {
      if !wm.has_keyframe || s.group_id >= wm.latest_keyframe_group {
        continue
      }
    }
    if require_lag_or_pressure {
      if s.in_flight_bytes == 0 && s.ring.is_empty() {
        continue
      }
      let lag_lim = self.effective_l2_lag(s)
      let stalled = s.in_flight_bytes > 0 &&
        s.stalled_since_ms > 0UL &&
        now_ms >= s.stalled_since_ms &&
        now_ms - s.stalled_since_ms >= lag_lim
      let ring_lagged = !s.ring.is_empty() &&
        now_ms >= s.ring.peek_front().arrival_ms &&
        now_ms - s.ring.peek_front().arrival_ms >= lag_lim
      // Explicit delivery_timeout_ms triggers even on current group if stalled beyond timeout (§5.2).
      if s.group_id >= wm.latest_keyframe_group &&
        !(has_explicit_timeout && (stalled || ring_lagged)) {
        if require_newer_kf {
          continue
        }
      }
      let clogged = s.in_flight_bytes >= self.stream_low_watermark
      if !stalled && !ring_lagged && !clogged && !high_pressure {
        continue
      }
    }
    if !found || s.group_id < best_group {
      best_sub = s.sub
      best_group = s.group_id
      found = true
    }
  }
  if found {
    Some((best_sub, best_group))
  } else {
    None
  }
}

///|
fn PeerPacer::sweep_stale_video_groups(
  self : PeerPacer,
  now_ms : UInt64,
  has_exclude : Bool,
  exclude_sub : SubKey,
  exclude_group : UInt64,
) -> Unit {
  while self.find_oldest_video_group(
          true, has_exclude, exclude_sub, exclude_group, now_ms, true,
        )
        is Some((sub, gid)) {
    ignore(self.reset_video_group(sub, gid, @wire.reset_delivery_timeout))
  }
}

///|
fn PeerPacer::get_or_create_stream(
  self : PeerPacer,
  route : SubRoute,
  group_id : UInt64,
  subgroup_id : UInt64,
  end_of_group : Bool,
  now_ms : UInt64,
) -> OutStreamState {
  let idx = self.find_stream_idx(route.sub, group_id, subgroup_id)
  if idx >= 0 {
    return self.streams[idx]
  }
  while self.streams.length() >= self.max_active_streams {
    let mut evict_idx = 0
    for i = 0; i < self.streams.length(); i = i + 1 {
      let s = self.streams[i]
      if s.finished && s.ring.is_empty() {
        evict_idx = i
        break
      }
      if s.kind == Video &&
        (
          self.streams[evict_idx].kind != Video ||
          s.opened_ms < self.streams[evict_idx].opened_ms
        ) {
        evict_idx = i
      }
    }
    let old = self.streams.remove(evict_idx)
    let (b, c) = old.ring.clear_and_sum_bytes()
    self.queued_bytes -= b
    self.queued_chunks -= c
    if old.header_sent && !old.finished {
      self.pending_resets.push({
        stream_id: old.stream_id,
        code: @wire.reset_delivery_timeout,
      })
      self.l2_resets_cnt += 1UL
    }
  }
  let st : OutStreamState = {
    sub: route.sub,
    tx_alias: route.tx_alias,
    group_id,
    subgroup_id,
    stream_id: self.alloc_uni_stream_id(),
    kind: route.kind,
    sub_priority: route.sub_priority,
    pub_priority: route.pub_priority,
    group_order: route.group_order,
    delivery_timeout_ms: route.delivery_timeout_ms,
    end_of_group,
    ring: ChunkRing::new(),
    header_sent: false,
    has_prev_oid: false,
    prev_sent_oid: 0UL,
    last_enqueued_oid: 0UL,
    has_enqueued_oid: false,
    in_multi_chunk_obj: false,
    multi_chunk_oid: 0UL,
    multi_chunk_expected_off: 0,
    gap_pending: false,
    in_flight_bytes: 0,
    opened_ms: now_ms,
    stalled_since_ms: 0UL,
    finished: false,
  }
  self.streams.push(st)
  st
}

///|
/// Core zero-allocation enqueue entry point taking a bundled `#valtype SubRoute`.
/// Supports single-chunk objects and multi-chunk large streaming objects (`> 128 KiB`).
pub fn PeerPacer::enqueue_routed(
  self : PeerPacer,
  obj : FastObjectRef,
  route : SubRoute,
  now_ms : UInt64,
) -> EnqueueOutcome {
  let is_first = obj.is_first_piece()
  let is_last = obj.is_last_piece()
  let is_keyframe = is_first &&
    obj.status == @wire.obj_status_normal &&
    is_keyframe_object(obj.meta, obj.subgroup_id, obj.object_id)
  let wm = self.get_or_add_watermark(route.sub)

  if route.kind == Video {
    if obj.group_id < wm.min_allowed_group {
      self.stale_dropped_cnt += 1UL
      return DroppedStaleGroup
    }
    if is_keyframe &&
      (!wm.has_keyframe || obj.group_id > wm.latest_keyframe_group) {
      wm.has_keyframe = true
      wm.latest_keyframe_group = obj.group_id
      self.sweep_stale_video_groups(now_ms, true, route.sub, obj.group_id)
    }
  }

  let sidx = if obj.delivery == @wire.Subgroup {
    self.find_stream_idx(route.sub, obj.group_id, obj.subgroup_id)
  } else {
    -1
  }

  // Continuation piece (`offset > 0`): must match an active in-progress object on its Subgroup!
  if !is_first {
    if sidx < 0 {
      self.stale_dropped_cnt += 1UL
      return DroppedStaleGroup
    }
    let s = self.streams[sidx]
    if s.finished ||
      !s.in_multi_chunk_obj ||
      s.multi_chunk_oid != obj.object_id ||
      obj.offset != s.multi_chunk_expected_off {
      self.stale_dropped_cnt += 1UL
      return DroppedStaleGroup
    }
  } else if sidx >= 0 {
    let s = self.streams[sidx]
    if s.finished {
      self.stale_dropped_cnt += 1UL
      return DroppedStaleGroup
    }
    if s.has_enqueued_oid && obj.object_id <= s.last_enqueued_oid {
      self.stale_dropped_cnt += 1UL
      return DroppedStaleGroup
    }
  }

  // Level 1: Mild congestion LOC shedding on first piece of non-keyframe video objects.
  if is_first &&
    route.kind == Video &&
    !is_keyframe &&
    obj.status == @wire.obj_status_normal {
    let in_flight = if sidx >= 0 {
      self.streams[sidx].in_flight_bytes
    } else {
      0
    }
    let lag_exceeded = now_ms >= obj.arrival_ms &&
      now_ms - obj.arrival_ms >= self.level1_lag_ms
    let queue_half = self.queued_bytes.to_int64() * 2L >=
      self.max_pending_bytes.to_int64()
    let stream_full = in_flight >= self.stream_low_watermark
    if (lag_exceeded || queue_half || stream_full) &&
      obj.meta.has_video_marking() {
      let droppable = obj.meta.is_discardable() ||
        obj.meta.temporal_id() >= self.level1_drop_min_tid
      if droppable {
        // §11.3.2: Record subgroup gap so any open downstream stream resets before next object!
        if obj.delivery == @wire.Subgroup {
          if sidx >= 0 {
            self.streams[sidx].gap_pending = true
            self.streams[sidx].in_multi_chunk_obj = false
          } else {
            let st = self.get_or_create_stream(
              route,
              obj.group_id,
              obj.subgroup_id,
              obj.subgroup_end_of_group,
              now_ms,
            )
            st.gap_pending = true
          }
        }
        self.l1_dropped_cnt += 1UL
        return DroppedLevel1
      }
    }
  }

  let item_bytes64 = checked_accounted_bytes(
    if is_first {
      obj.raw_props.length()
    } else {
      0
    },
    obj.payload.length(),
    chunk_overhead_bytes,
  )
  if item_bytes64 > self.max_pending_bytes.to_int64() {
    self.overcap_dropped_cnt += 1UL
    return DroppedOverCap
  }
  let item_bytes = item_bytes64.to_int()

  // Enforce both byte ceiling (`max_pending_bytes`) and chunk count ceiling (`max_queued_chunks`).
  while self.queued_bytes.to_int64() + item_bytes64 >
        self.max_pending_bytes.to_int64() ||
        self.queued_chunks >= self.max_queued_chunks {
    match
      self.find_oldest_video_group(
        true,
        true,
        route.sub,
        obj.group_id,
        now_ms,
        false,
      ) {
      Some((vsub, gid)) => {
        ignore(self.reset_video_group(vsub, gid, @wire.reset_delivery_timeout))
        continue
      }
      None => ()
    }
    if route.kind == Audio || is_keyframe || !is_first {
      match
        self.find_oldest_video_group(
          false,
          true,
          route.sub,
          obj.group_id,
          now_ms,
          false,
        ) {
        Some((vsub, gid)) => {
          ignore(
            self.reset_video_group(vsub, gid, @wire.reset_delivery_timeout),
          )
          continue
        }
        None => ()
      }
    }
    if route.kind == Video && !is_keyframe {
      if obj.delivery == @wire.Subgroup {
        self.notify_subgroup_gap(route.sub, obj.group_id, obj.subgroup_id)
      }
      self.l2_dropped_cnt += 1UL
      return DroppedLevel2
    }
    if !self.dg_ring.is_empty() &&
      self.dg_ring.peek_front().kind != Audio &&
      route.kind == Audio {
      let dropped_dg = self.dg_ring.pop_front()
      self.queued_bytes -= dropped_dg.accounted_bytes
      self.queued_chunks -= 1
      self.overcap_dropped_cnt += 1UL
      continue
    }
    self.overcap_dropped_cnt += 1UL
    return DroppedOverCap
  }

  if obj.delivery == @wire.Datagram {
    if !is_first || !is_last {
      self.overcap_dropped_cnt += 1UL
      return DroppedOverCap
    }
    self.dg_ring.push_back({
      sub: route.sub,
      tx_alias: route.tx_alias,
      kind: route.kind,
      group_id: obj.group_id,
      object_id: obj.object_id,
      sub_priority: route.sub_priority,
      pub_priority: route.pub_priority,
      default_priority: obj.default_priority,
      group_order: route.group_order,
      status: obj.status,
      raw_props: obj.raw_props,
      payload: obj.payload,
      arrival_ms: obj.arrival_ms,
      accounted_bytes: item_bytes,
    })
    self.queued_bytes += item_bytes
    self.queued_chunks += 1
    self.enqueued_cnt += 1UL
    return Enqueued
  }

  let st = self.get_or_create_stream(
    route,
    obj.group_id,
    obj.subgroup_id,
    obj.subgroup_end_of_group,
    now_ms,
  )
  let break_before = is_first && st.gap_pending
  let first_in_sg = is_first && obj.subgroup_first_object && !st.gap_pending
  if is_first {
    st.gap_pending = false
    st.has_enqueued_oid = true
    st.last_enqueued_oid = obj.object_id
    if is_last {
      st.in_multi_chunk_obj = false
    } else {
      st.in_multi_chunk_obj = true
      st.multi_chunk_oid = obj.object_id
      st.multi_chunk_expected_off = obj.payload.length()
    }
  } else if is_last {
    st.in_multi_chunk_obj = false
  } else {
    st.multi_chunk_expected_off = obj.offset + obj.payload.length()
  }

  let fin_after = is_last &&
    (
      obj.status == @wire.obj_status_end_of_group ||
      obj.status == @wire.obj_status_end_of_track
    )
  st.ring.push_back({
    is_first_piece: is_first,
    is_last_piece: is_last,
    fin_only: false,
    break_stream_before: break_before,
    object_id: obj.object_id,
    default_priority: obj.default_priority,
    pub_priority: route.pub_priority,
    status: obj.status,
    subgroup_first_object: first_in_sg,
    meta: obj.meta,
    raw_props: if is_first {
      obj.raw_props
    } else {
      b""[:]
    },
    payload_len: obj.payload_len,
    payload: obj.payload,
    arrival_ms: obj.arrival_ms,
    accounted_bytes: item_bytes,
    fin_after,
  })
  self.queued_bytes += item_bytes
  self.queued_chunks += 1
  if is_first {
    self.enqueued_cnt += 1UL
  }
  Enqueued
}

///|
/// Backwards-compatible scalar wrapper constructing `SubRoute` with `req_id = 0`.
pub fn PeerPacer::enqueue(
  self : PeerPacer,
  obj : FastObjectRef,
  tx_alias : UInt64,
  kind : TrackKind,
  sub_priority : Byte,
  pub_priority : Byte,
  group_order : GroupOrder,
  now_ms : UInt64,
) -> EnqueueOutcome {
  let route : SubRoute = {
    sub: { req_id: 0UL, track: obj.track_id, },
    tx_alias,
    kind,
    sub_priority,
    pub_priority,
    group_order,
    delivery_timeout_ms: 0UL,
  }
  self.enqueue_routed(obj, route, now_ms)
}

///|
fn stream_beats_stream(a : OutStreamState, b : OutStreamState) -> Bool {
  if a.sub_priority != b.sub_priority {
    return a.sub_priority < b.sub_priority
  }
  if a.pub_priority != b.pub_priority {
    return a.pub_priority < b.pub_priority
  }
  if a.sub == b.sub && a.group_id != b.group_id {
    return match a.group_order {
      Ascending => a.group_id < b.group_id
      Descending => a.group_id > b.group_id
    }
  }
  let a_ts = a.ring.peek_front().arrival_ms
  let b_ts = b.ring.peek_front().arrival_ms
  if a.sub != b.sub && a_ts != b_ts {
    return a_ts < b_ts
  }
  if a.subgroup_id != b.subgroup_id {
    return a.subgroup_id < b.subgroup_id
  }
  a.ring.peek_front().object_id < b.ring.peek_front().object_id
}

///|
fn dg_beats_stream(dg : QueuedDatagram, s : OutStreamState) -> Bool {
  if dg.sub_priority != s.sub_priority {
    return dg.sub_priority < s.sub_priority
  }
  if dg.pub_priority != s.pub_priority {
    return dg.pub_priority < s.pub_priority
  }
  if dg.sub == s.sub && dg.group_id != s.group_id {
    return match dg.group_order {
      Ascending => dg.group_id < s.group_id
      Descending => dg.group_id > s.group_id
    }
  }
  if dg.sub != s.sub && dg.arrival_ms != s.ring.peek_front().arrival_ms {
    return dg.arrival_ms < s.ring.peek_front().arrival_ms
  }
  // §5.1.2 rule 4: Datagram beats Subgroup when priorities tie.
  true
}

///|
fn PeerPacer::encode_subgroup_prefix_in_place(
  self : PeerPacer,
  st : OutStreamState,
  item : QueuedChunk,
) -> BytesView {
  let max_hdr = 64 + item.raw_props.length()
  self.ensure_scratch(max_hdr)
  let mut off = 0
  if !st.header_sent {
    let mode_bits = if st.subgroup_id == 0UL { 0UL } else { 2UL }
    let mut t = 0x10UL | (mode_bits << 1) | 0x01UL // has_properties = true
    if st.end_of_group {
      t = t | 0x08UL
    }
    if item.default_priority {
      t = t | 0x20UL
    }
    if item.subgroup_first_object {
      t = t | 0x40UL
    }
    off = put_varint(self.scratch, off, t)
    off = put_varint(self.scratch, off, st.tx_alias)
    off = put_varint(self.scratch, off, st.group_id)
    if st.subgroup_id != 0UL {
      off = put_varint(self.scratch, off, st.subgroup_id)
    }
    if !item.default_priority {
      self.scratch[off] = item.pub_priority
      off += 1
    }
    st.header_sent = true
    let wm = self.get_or_add_watermark(st.sub)
    wm.opened_streams += 1UL
  }
  let delta = if st.has_prev_oid {
    item.object_id - st.prev_sent_oid - 1UL
  } else {
    item.object_id
  }
  off = put_varint(self.scratch, off, delta)
  off = put_varint(self.scratch, off, item.raw_props.length().to_uint64())
  if item.raw_props.length() > 0 {
    off = copy_view_into(self.scratch, off, item.raw_props)
  }
  off = put_varint(self.scratch, off, item.payload_len.to_uint64())
  if item.payload_len == 0 {
    off = put_varint(self.scratch, off, item.status)
  }
  st.has_prev_oid = true
  st.prev_sent_oid = item.object_id
  self.scratch.unsafe_reinterpret_as_bytes()[0:off]
}

///|
fn PeerPacer::encode_datagram_in_place(
  self : PeerPacer,
  dg : QueuedDatagram,
) -> BytesView {
  let max_len = 64 + dg.raw_props.length() + dg.payload.length()
  self.ensure_scratch(max_len)
  let mut off = 0
  let has_props = dg.raw_props.length() > 0
  let has_status = dg.payload.length() == 0 &&
    dg.status != @wire.obj_status_normal
  let eog = !has_status && dg.status == @wire.obj_status_end_of_group
  let mut t = 0UL
  if has_props {
    t = t | 0x01UL
  }
  if eog {
    t = t | 0x02UL
  }
  if dg.object_id == 0UL {
    t = t | 0x04UL
  }
  if dg.default_priority {
    t = t | 0x08UL
  }
  if has_status {
    t = t | 0x20UL
  }
  off = put_varint(self.scratch, off, t)
  off = put_varint(self.scratch, off, dg.tx_alias)
  off = put_varint(self.scratch, off, dg.group_id)
  if dg.object_id != 0UL {
    off = put_varint(self.scratch, off, dg.object_id)
  }
  if !dg.default_priority {
    self.scratch[off] = dg.pub_priority
    off += 1
  }
  if has_props {
    off = put_varint(self.scratch, off, dg.raw_props.length().to_uint64())
    off = copy_view_into(self.scratch, off, dg.raw_props)
  }
  if has_status {
    off = put_varint(self.scratch, off, dg.status)
  } else if dg.payload.length() > 0 {
    off = copy_view_into(self.scratch, off, dg.payload)
  }
  self.scratch.unsafe_reinterpret_as_bytes()[0:off]
}

///|
/// Pull the next highest-priority wire action in $O(\text{active\_streams})$ with **strictly 0
/// heap allocations** (no closure, no `Option` wrapper box, no newly allocated `Bytes` prefix).
pub fn PeerPacer::poll_next(self : PeerPacer, now_ms : UInt64) -> PacerOp {
  self.sweep_stale_video_groups(
    now_ms,
    false,
    { req_id: 0UL, track: TrackId::invalid(), },
    0UL,
  )

  if self.pending_resets.length() > 0 {
    let r = self.pending_resets.pop_front()
    return ResetStream(stream_id=r.stream_id, code=r.code)
  }

  while self.queued_chunks > 0 {
    // Pick highest-priority ready stream (in_flight < low_watermark) in O(active_streams).
    let mut best_sidx = -1
    for i = 0; i < self.streams.length(); i = i + 1 {
      let s = self.streams[i]
      if s.ring.is_empty() {
        continue
      }
      if s.in_flight_bytes >= self.stream_low_watermark &&
        !s.ring.peek_front().fin_only {
        continue
      }
      if best_sidx < 0 || stream_beats_stream(s, self.streams[best_sidx]) {
        best_sidx = i
      }
    }

    let pick_dg = if self.dg_ring.is_empty() {
      false
    } else if best_sidx < 0 {
      true
    } else {
      dg_beats_stream(self.dg_ring.peek_front(), self.streams[best_sidx])
    }

    if pick_dg {
      let dg = self.dg_ring.pop_front()
      self.queued_bytes -= dg.accounted_bytes
      self.queued_chunks -= 1
      let view = self.encode_datagram_in_place(dg)
      self.sent_objects_cnt += 1UL
      self.sent_bytes_cnt += view.length().to_uint64()
      return SendDatagram(view)
    }

    if best_sidx < 0 {
      return Idle
    }

    let st = self.streams[best_sidx]
    let head = st.ring.peek_front()

    // §11.3.2: If an object was skipped before `head` on an already-opened stream, reset the old
    // Subgroup stream first and rotate to a fresh stream ID for the continuation!
    if head.break_stream_before && st.header_sent && !st.finished {
      let old_sid = st.stream_id
      st.stream_id = self.alloc_uni_stream_id()
      st.header_sent = false
      st.has_prev_oid = false
      st.prev_sent_oid = 0UL
      st.in_flight_bytes = 0
      st.stalled_since_ms = 0UL
      self.l2_resets_cnt += 1UL
      return ResetStream(stream_id=old_sid, code=@wire.reset_delivery_timeout)
    }

    let item = st.ring.pop_front()
    self.queued_bytes -= item.accounted_bytes
    self.queued_chunks -= 1

    // Re-check Level 1 lag on aged single-chunk non-keyframe video frames right before send.
    if item.is_first_piece &&
      item.is_last_piece &&
      !item.fin_only &&
      st.kind == Video &&
      !is_keyframe_object(item.meta, st.subgroup_id, item.object_id) &&
      now_ms >= item.arrival_ms &&
      now_ms - item.arrival_ms >= self.level1_lag_ms &&
      item.meta.has_video_marking() &&
      (
        item.meta.is_discardable() ||
        item.meta.temporal_id() >= self.level1_drop_min_tid
      ) {
      self.l1_dropped_cnt += 1UL
      if st.header_sent && !st.finished {
        if !st.ring.is_empty() {
          // Mark the new front with break_stream_before so §11.3.2 reset+reopen fires next!
          let nxt = st.ring.slots[st.ring.head]
          st.ring.slots[st.ring.head] = {
            ..nxt,
            break_stream_before: true,
            subgroup_first_object: false,
          }
        } else {
          st.gap_pending = true
        }
      } else {
        st.gap_pending = true
      }
      continue
    }

    if item.fin_only {
      st.finished = true
      let sid = st.stream_id
      if st.in_flight_bytes == 0 && st.ring.is_empty() {
        ignore(self.streams.remove(best_sidx))
      }
      return SendSubgroupObject(
        stream_id=sid,
        prefix=b""[:],
        payload=b""[:],
        fin=true,
      )
    }

    let prefix_view = if item.is_first_piece {
      if st.has_prev_oid && item.object_id <= st.prev_sent_oid {
        // Guard against any non-monotonic object_id slip: rotate stream cleanly per §11.3.2.
        let old_sid = st.stream_id
        st.stream_id = self.alloc_uni_stream_id()
        st.header_sent = false
        st.has_prev_oid = false
        st.prev_sent_oid = 0UL
        st.in_flight_bytes = 0
        st.stalled_since_ms = 0UL
        self.pending_resets.push({
          stream_id: old_sid,
          code: @wire.reset_delivery_timeout,
        })
        self.l2_resets_cnt += 1UL
      }
      self.encode_subgroup_prefix_in_place(st, item)
    } else {
      b""[:]
    }

    let wire_bytes = prefix_view.length() + item.payload.length()
    if st.in_flight_bytes == 0 && wire_bytes > 0 {
      st.stalled_since_ms = if now_ms == 0UL { 1UL } else { now_ms }
    }
    st.in_flight_bytes += wire_bytes
    if item.fin_after {
      st.finished = true
    }
    if item.is_first_piece {
      self.sent_objects_cnt += 1UL
    }
    self.sent_bytes_cnt += wire_bytes.to_uint64()
    let sid = st.stream_id
    if st.finished && st.in_flight_bytes == 0 && st.ring.is_empty() {
      ignore(self.streams.remove(best_sidx))
    }
    return SendSubgroupObject(
      stream_id=sid,
      prefix=prefix_view,
      payload=item.payload,
      fin=item.fin_after,
    )
  }
  Idle
}

///|
/// Callback-based batch drain wrapper over zero-allocation `poll_next`.
pub fn PeerPacer::drain(
  self : PeerPacer,
  now_ms : UInt64,
  max_ops : Int32,
  on_op : (PacerOp) -> Unit,
) -> Int32 {
  let mut emitted = 0
  while emitted < max_ops {
    match self.poll_next(now_ms) {
      Idle => break
      op => {
        on_op(op)
        emitted += 1
      }
    }
  }
  emitted
}
