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
///    - `poll_next(now_ms) -> PacerOp` avoids closure allocations and `Option` boxing on hot loops.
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
/// Per-subscription watermark and stream-count state keyed by `SubKey(req_id, TrackId)`.
priv struct SubWatermark {
  sub : SubKey
  mut latest_keyframe_group : UInt64
  // A higher group only supersedes a stream once its entire base IDR left
  // the queue. Zero cannot supersede any group, including group zero.
  mut last_emitted_keyframe_group : UInt64
  mut has_keyframe : Bool
  mut min_allowed_group : UInt64
  mut opened_streams : UInt64
  /// Upper temporal-layer cap allowed for this subscription (RFC 9626 TID 0..7).
  /// Lowered on Level-1 shedding and only raised back on keyframe or `base_layer_sync` (`B=1`).
  mut active_max_tid : Byte
  /// Target temporal-layer cap requested by the SFU bandwidth allocator (`b'\x07'` = uncapped).
  mut target_max_tid : Byte
  /// Upper spatial-layer cap allowed for this subscription (RFC 9626 LID 0..255; `0xFF` = uncapped).
  /// Lowered on sustained congestion after TID shedding; raised only on keyframe or `base_layer_sync`.
  mut active_max_lid : Byte
  /// Target spatial-layer cap requested by the SFU bandwidth allocator (`b'\xFF'` = uncapped).
  mut target_max_lid : Byte
}

///|
#valtype
priv struct QueuedDatagram {
  sub : SubKey
  tx_alias : UInt64
  kind : TrackKind
  is_base_keyframe : Bool
  group_id : UInt64
  object_id : UInt64
  sub_priority : Byte
  pub_priority : Byte
  default_priority : Bool
  end_of_group : Bool
  group_order : GroupOrder
  status : UInt64
  raw_props : BytesView
  payload : BytesView
  arrival_ms : UInt64
  delivery_timeout_ms : UInt64
  accounted_bytes : Int32
}

///|
fn QueuedDatagram::empty() -> QueuedDatagram {
  {
    sub: { req_id: 0UL, track: TrackId::invalid(), },
    tx_alias: 0UL,
    kind: Data,
    is_base_keyframe: false,
    group_id: 0UL,
    object_id: 0UL,
    sub_priority: b'\x00',
    pub_priority: b'\x00',
    default_priority: false,
    end_of_group: false,
    group_order: Descending,
    status: 0UL,
    raw_props: b""[:],
    payload: b""[:],
    arrival_ms: 0UL,
    delivery_timeout_ms: 0UL,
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
  wm : SubWatermark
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
  mut prev_keyframe : Bool
  mut prev_delta : Bool
  mut prev_temporal_id : Byte
  mut prev_priority : Byte
  mut prev_arrival_ms : UInt64
  mut prev_last_piece : Bool
  mut last_enqueued_oid : UInt64
  mut has_enqueued_oid : Bool
  mut in_multi_chunk_obj : Bool
  mut multi_chunk_oid : UInt64
  mut multi_chunk_expected_off : Int32
  mut gap_pending : Bool
  mut reset_on_drain : Bool
  mut in_flight_bytes : Int32
  opened_ms : UInt64
  mut stalled_since_ms : UInt64
  mut partial_ack_ms : UInt64
  mut finished : Bool
}

///|
/// Write a `draft-23` §8.1 `vi64` variable-length integer directly into `dst` at `off` via the
/// shared `@wire.put_varint_into` primitive (zero heap allocations).
fn put_varint(dst : FixedArray[Byte], off : Int32, v : UInt64) -> Int32 {
  @wire.put_varint_into(dst, off, v)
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
  priv mut expired_keys : Map[TrackId, UInt64]?
  priv mut scratch : FixedArray[Byte]
  priv mut has_swept_ms : Bool
  priv mut last_sweep_ms : UInt64
  priv mut next_queue_deadline_ms : UInt64
  priv mut delivery_revision : UInt64
  priv mut enqueued_cnt : UInt64
  priv mut sent_objects_cnt : UInt64
  priv mut sent_bytes_cnt : UInt64
  priv mut l1_dropped_cnt : UInt64
  priv mut l2_resets_cnt : UInt64
  priv mut l2_dropped_cnt : UInt64
  priv mut ttl_dropped_cnt : UInt64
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
    expired_keys: None,
    scratch: FixedArray::make(512, b'\x00'),
    has_swept_ms: false,
    last_sweep_ms: 0UL,
    next_queue_deadline_ms: 0UL,
    delivery_revision: 0UL,
    enqueued_cnt: 0UL,
    sent_objects_cnt: 0UL,
    sent_bytes_cnt: 0UL,
    l1_dropped_cnt: 0UL,
    l2_resets_cnt: 0UL,
    l2_dropped_cnt: 0UL,
    ttl_dropped_cnt: 0UL,
    stale_dropped_cnt: 0UL,
    overcap_dropped_cnt: 0UL,
  }
}

///|
pub fn PeerPacer::ttl_dropped(self : PeerPacer) -> UInt64 {
  self.ttl_dropped_cnt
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
fn PeerPacer::shed_aged_video_while_rate_limited(
  self : PeerPacer,
  now_ms : UInt64,
) -> Unit {
  let no_sub : SubKey = { req_id: 0UL, track: TrackId::invalid(), }
  self.sweep_stale_video_groups(now_ms, false, no_sub, 0UL)
  let mut s_idx = 0
  while s_idx < self.streams.length() {
    let st = self.streams[s_idx]
    if st.kind != Video || st.ring.is_empty() {
      s_idx += 1
      continue
    }
    let head = st.ring.peek_front()
    if head.is_first_piece &&
      head.is_last_piece &&
      !head.fin_only &&
      !is_keyframe_object(head.meta, st.subgroup_id, head.object_id) &&
      now_ms >= head.arrival_ms &&
      now_ms - head.arrival_ms >= self.level1_lag_ms &&
      head.meta.has_video_marking() &&
      (
        head.meta.is_discardable() ||
        head.meta.temporal_id() >= self.level1_drop_min_tid
      ) {
      let item = st.ring.pop_front()
      self.queued_bytes -= item.accounted_bytes
      self.queued_chunks -= 1
      self.l1_dropped_cnt += 1UL
      if (item.fin_after || st.reset_on_drain) && st.ring.is_empty() {
        st.finished = true
        let old_sid = st.stream_id
        let had_hdr = st.header_sent
        ignore(self.streams.remove(s_idx))
        if had_hdr {
          self.pending_resets.push({
            stream_id: old_sid,
            code: @wire.reset_delivery_timeout,
          })
          self.l2_resets_cnt += 1UL
        }
        continue
      }
      if st.header_sent {
        if !st.ring.is_empty() {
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
    s_idx += 1
  }
}

///|
/// Drain a single zero-byte `ResetStream` without touching media chunks (safe when rate-limited).
/// When `now_ms` is supplied, proactively sheds aged Level-1 discardable video frames and Level-2
/// stale GOPs so rate-capped peers drop frames cleanly without queueing up to 128 KiB.
pub fn PeerPacer::poll_reset_only(
  self : PeerPacer,
  now_ms? : UInt64,
) -> PacerOp {
  if now_ms is Some(ts) {
    self.expire_live_queues(ts)
  }
  if now_ms is Some(ts) && self.pending_resets.length() == 0 {
    self.shed_aged_video_while_rate_limited(ts)
  }
  if self.pending_resets.length() > 0 {
    let r = self.pending_resets.pop_front()
    ResetStream(stream_id=r.stream_id, code=r.code)
  } else {
    Idle
  }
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
    last_emitted_keyframe_group: 0UL,
    has_keyframe: false,
    min_allowed_group: 0UL,
    opened_streams: 0UL,
    active_max_tid: b'\x07',
    target_max_tid: b'\x07',
    active_max_lid: b'\xFF',
    target_max_lid: b'\xFF',
  }
  self.watermarks.push(wm)
  wm
}

///|
/// Dynamically configure the target temporal layer ceiling (`0..7`) for `sub`.
/// Downgrades take effect immediately; upgrades wait for a keyframe or RFC 9626 `base_layer_sync`.
pub fn PeerPacer::set_subscription_max_tid(
  self : PeerPacer,
  sub : SubKey,
  max_tid : Byte,
) -> Unit {
  let clamped = if max_tid.to_int() > 7 { b'\x07' } else { max_tid }
  let wm = self.get_or_add_watermark(sub)
  wm.target_max_tid = clamped
  if clamped < wm.active_max_tid {
    wm.active_max_tid = clamped
  }
}

///|
/// Return the currently active temporal layer cap (`0..7`) enforced for `sub`.
pub fn PeerPacer::subscription_active_max_tid(
  self : PeerPacer,
  sub : SubKey,
) -> Byte {
  for i = 0; i < self.watermarks.length(); i = i + 1 {
    if self.watermarks[i].sub == sub {
      return self.watermarks[i].active_max_tid
    }
  }
  b'\x07'
}

///|
/// Dynamically configure the target spatial layer ceiling (`0..255`, `0xFF` = uncapped) for `sub`.
/// Downgrades take effect immediately; upgrades wait for an independent keyframe or `base_layer_sync`.
pub fn PeerPacer::set_subscription_max_lid(
  self : PeerPacer,
  sub : SubKey,
  max_lid : Byte,
) -> Unit {
  let wm = self.get_or_add_watermark(sub)
  wm.target_max_lid = max_lid
  if max_lid < wm.active_max_lid {
    wm.active_max_lid = max_lid
  }
}

///|
/// Atomically configure both spatial (`LID`) and temporal (`TID`) layer ceilings for `sub`.
pub fn PeerPacer::set_subscription_max_layers(
  self : PeerPacer,
  sub : SubKey,
  max_lid : Byte,
  max_tid : Byte,
) -> Unit {
  self.set_subscription_max_lid(sub, max_lid)
  self.set_subscription_max_tid(sub, max_tid)
}

///|
/// Return the currently active spatial layer cap (`0..255`, `0xFF` = uncapped) enforced for `sub`.
pub fn PeerPacer::subscription_active_max_lid(
  self : PeerPacer,
  sub : SubKey,
) -> Byte {
  for i = 0; i < self.watermarks.length(); i = i + 1 {
    if self.watermarks[i].sub == sub {
      return self.watermarks[i].active_max_lid
    }
  }
  b'\xFF'
}

///|
/// Return true when `sub` currently has an active in-progress multi-chunk object `(group_id, subgroup_id, object_id)`.
pub fn PeerPacer::has_active_multi_chunk(
  self : PeerPacer,
  sub : SubKey,
  group_id : UInt64,
  subgroup_id : UInt64,
  object_id : UInt64,
) -> Bool {
  let idx = self.find_stream_idx(sub, group_id, subgroup_id)
  if idx < 0 {
    return false
  }
  let s = self.streams[idx]
  !s.finished && s.in_multi_chunk_obj && s.multi_chunk_oid == object_id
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
      self.watermarks[i].last_emitted_keyframe_group = 0UL
      self.watermarks[i].active_max_tid = self.watermarks[i].target_max_tid
      self.watermarks[i].active_max_lid = self.watermarks[i].target_max_lid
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
    if !s.finished &&
      s.sub == sub &&
      s.group_id == group_id &&
      s.subgroup_id == subgroup_id {
      return i
    }
  }
  -1
}

///|
/// Safely abort an incomplete multi-chunk object on `sidx` so downstream streams NEVER carry
/// fewer payload bytes than declared in the object's `Payload Length` header (`draft-23` §11.3.2).
fn PeerPacer::abort_incomplete_multi_chunk(
  self : PeerPacer,
  sidx : Int32,
) -> Unit {
  let s = self.streams[sidx]
  if !s.in_multi_chunk_obj {
    return
  }
  s.in_multi_chunk_obj = false
  let partial_oid = s.multi_chunk_oid
  while !s.ring.is_empty() {
    let tail = s.ring.peek_back()
    if !tail.fin_only && tail.object_id == partial_oid {
      let dropped = s.ring.pop_back()
      self.queued_bytes -= dropped.accounted_bytes
      self.queued_chunks -= 1
    } else {
      break
    }
  }
  s.gap_pending = true
  // If the first piece of `partial_oid` already left on `s.stream_id`, the stream is truncated
  // mid-payload and MUST be reset immediately before rotating to a fresh stream ID!
  if s.header_sent &&
    !s.finished &&
    s.has_prev_oid &&
    s.prev_sent_oid == partial_oid {
    let old_sid = s.stream_id
    s.stream_id = self.alloc_uni_stream_id()
    s.header_sent = false
    s.has_prev_oid = false
    s.prev_sent_oid = 0UL
    s.in_flight_bytes = 0
    s.stalled_since_ms = 0UL
    self.pending_resets.push({
      stream_id: old_sid,
      code: @wire.reset_delivery_timeout,
    })
    self.l2_resets_cnt += 1UL
  }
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
    if self.streams[idx].in_multi_chunk_obj {
      self.abort_incomplete_multi_chunk(idx)
    } else {
      self.streams[idx].gap_pending = true
    }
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
  if s.in_multi_chunk_obj {
    self.abort_incomplete_multi_chunk(idx)
  }
  if !s.ring.is_empty() {
    if s.gap_pending {
      // Incomplete Subgroup cannot end with a clean FIN after dropping trailing pieces;
      // reset the downstream stream immediately once the queued valid prefix drains!
      s.reset_on_drain = true
      return
    }
    s.ring.mark_back_fin()
    s.finished = true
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
      s.finished = true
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
  let mut reorder = false
  for i = 0; i < self.dg_ring.length(); i = i + 1 {
    let pos = self.dg_ring.phys(i)
    let dg = self.dg_ring.slots[pos]
    if dg.sub == sub {
      reorder = true
      self.dg_ring.slots[pos] = { ..dg, sub_priority, delivery_timeout_ms, }
      self.note_queue_deadline(dg.arrival_ms, delivery_timeout_ms)
    }
  }
  if reorder {
    for i = 1; i < self.dg_ring.length(); i = i + 1 {
      self.dg_ring.prioritize(i)
    }
  }
  for i = 0; i < self.streams.length(); i = i + 1 {
    if self.streams[i].sub == sub {
      self.streams[i].sub_priority = sub_priority
      if self.streams[i].delivery_timeout_ms != delivery_timeout_ms {
        self.delivery_revision += 1UL
        self.streams[i].delivery_timeout_ms = delivery_timeout_ms
      }
      if !self.streams[i].ring.is_empty() {
        self.note_queue_deadline(
          self.streams[i].ring.peek_front().arrival_ms,
          delivery_timeout_ms,
        )
      }
      // A tightened timeout may expire a frame in this very poll tick.
      self.has_swept_ms = false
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
        // ACK callbacks have no timestamp. The preceding poll gives a
        // conservative lower bound on progress without reading a clock.
        // Keep the original send time for explicit delivery deadlines.
        s.partial_ack_ms = self.last_sweep_ms
      }
      if s.finished && s.in_flight_bytes == 0 && s.ring.is_empty() {
        ignore(self.streams.remove(i))
      }
      return
    }
  }
}

///|
/// Notify the pacer that the outer transport layer evicted/reset `stream_id` due to its own
/// stream-table cap so subsequent objects NEVER emit headerless continuation bytes on a fresh stream.
pub fn PeerPacer::on_stream_evicted(
  self : PeerPacer,
  stream_id : UInt64,
) -> Unit {
  for i = 0; i < self.streams.length(); i = i + 1 {
    let s = self.streams[i]
    if s.stream_id == stream_id {
      let (b, c) = s.ring.clear_and_sum_bytes()
      self.queued_bytes -= b
      self.queued_chunks -= c
      ignore(self.streams.remove(i))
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
  self.discard_subscription_media(sub, code~)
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
/// During live publisher replacement keep the subscriber's layer caps
/// and cumulative PUBLISH_DONE stream count across the cutover.
fn PeerPacer::discard_subscription_media(
  self : PeerPacer,
  sub : SubKey,
  code~ : UInt64 = @wire.reset_cancelled,
) -> Unit {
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
