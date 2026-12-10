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
      if s.delivery_timeout_ms > 0UL {
        self.ttl_dropped_cnt += c.to_uint64()
      }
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
  let mut best_sub_priority : Byte = b'\x00'
  let mut best_opened_ms = 0xFFFF_FFFF_FFFF_FFFFUL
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
    let wm = s.wm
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
    // Cross-track victim selection: NEVER compare raw `group_id` across independent publishers!
    // 1. Shed lowest-priority tracks first (higher numeric `sub_priority` = lower MOQT priority).
    // 2. Within the same subscription, evict the oldest `group_id`.
    // 3. Across equal-priority tracks, evict the stream with the earliest `opened_ms` (most lagged).
    let better = if !found {
      true
    } else if s.sub_priority != best_sub_priority {
      s.sub_priority > best_sub_priority
    } else if s.sub == best_sub {
      s.group_id < best_group
    } else if s.opened_ms != best_opened_ms {
      s.opened_ms < best_opened_ms
    } else {
      s.group_id < best_group
    }
    if better {
      best_sub = s.sub
      best_group = s.group_id
      best_sub_priority = s.sub_priority
      best_opened_ms = s.opened_ms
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
    wm: self.get_or_add_watermark(route.sub),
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
    reset_on_drain: false,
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
  let obj_lid = obj.meta.layer_id()
  let is_raw_keyframe = is_first &&
    obj.status == @wire.obj_status_normal &&
    is_keyframe_object(obj.meta, obj.subgroup_id, obj.object_id)
  let is_base_keyframe = is_raw_keyframe &&
    (obj_lid is None || obj_lid == Some(b'\x00'))
  let wm = self.get_or_add_watermark(route.sub)

  if route.kind == Video {
    if obj.group_id < wm.min_allowed_group {
      self.stale_dropped_cnt += 1UL
      return DroppedStaleGroup
    }
    if is_base_keyframe {
      // Base-layer keyframe starts an independent decoding boundary: restore active TID & LID to target.
      wm.active_max_tid = wm.target_max_tid
      wm.active_max_lid = wm.target_max_lid
      if !wm.has_keyframe || obj.group_id > wm.latest_keyframe_group {
        wm.has_keyframe = true
        wm.latest_keyframe_group = obj.group_id
        self.sweep_stale_video_groups(now_ms, true, route.sub, obj.group_id)
      }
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
    if s.in_multi_chunk_obj {
      self.abort_incomplete_multi_chunk(sidx)
    }
  }

  // Level 1: Mild congestion LOC SVC shedding (TID first, then LID) & RFC 9626 up-switch gating (`I=1` / `B=1`).
  if is_first &&
    route.kind == Video &&
    !is_base_keyframe &&
    obj.status == @wire.obj_status_normal &&
    obj.meta.has_video_marking() {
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
    let congested = lag_exceeded || queue_half || stream_full
    let tid = obj.meta.temporal_id()
    let can_upswitch = obj.meta.is_independent() || obj.meta.base_layer_sync()
    // Recovery gate: once temporal or spatial layers were shed, NEVER admit higher layers until
    // a reference-clean up-switch point arrives under calm load.
    // Note: `B=1` on `LID=0` only synchronizes temporal layers; spatial `LID > active_max_lid`
    // only upgrades when THAT spatial layer itself carries `I=1` or `B=1` (or on `is_base_keyframe`).
    if !congested && can_upswitch {
      if wm.active_max_tid < wm.target_max_tid {
        wm.active_max_tid = wm.target_max_tid
      }
      if obj_lid is Some(lid) &&
        lid > wm.active_max_lid &&
        wm.active_max_lid < wm.target_max_lid {
        wm.active_max_lid = if lid < wm.target_max_lid {
          lid
        } else {
          wm.target_max_lid
        }
      }
    }
    let mut shed = false
    if tid > wm.active_max_tid {
      shed = true
    } else if obj_lid is Some(lid) && lid > wm.active_max_lid {
      shed = true
    } else if congested {
      if obj.meta.is_discardable() || tid >= self.level1_drop_min_tid {
        // Drop temporal enhancement layers FIRST.
        shed = true
        if tid >= self.level1_drop_min_tid {
          let lower_cap = if self.level1_drop_min_tid.to_int() > 0 {
            (self.level1_drop_min_tid.to_int() - 1).to_byte()
          } else {
            b'\x00'
          }
          if lower_cap < wm.active_max_tid {
            wm.active_max_tid = lower_cap
          }
        }
      } else if obj_lid is Some(lid) && lid > b'\x00' {
        // Temporal layers already at base (`TID=0`) under sustained congestion: drop upper spatial LID.
        shed = true
        let lower_lid = (lid.to_int() - 1).to_byte()
        if lower_lid < wm.active_max_lid {
          wm.active_max_lid = lower_lid
        }
      }
    }
    if shed {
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
    if !is_first && obj.delivery == @wire.Subgroup {
      self.notify_subgroup_gap(route.sub, obj.group_id, obj.subgroup_id)
    }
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
    if route.kind == Audio || is_base_keyframe || !is_first {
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
    if route.kind == Video && !is_base_keyframe {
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
    if obj.delivery == @wire.Subgroup {
      self.notify_subgroup_gap(route.sub, obj.group_id, obj.subgroup_id)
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
      end_of_group: obj.subgroup_end_of_group,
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
  let max_hdr = 96 + item.raw_props.length()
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
    st.wm.opened_streams += 1UL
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
  let eog = !has_status &&
    (dg.end_of_group || dg.status == @wire.obj_status_end_of_group)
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
///
/// **Lifetime contract**: `SendSubgroupObject.prefix` and `SendDatagram` borrow this `PeerPacer`'s
/// internal reusable `scratch` buffer and remain valid only until the next `poll_next` / `drain`
/// call on the same `PeerPacer`. Callers MUST transmit or copy the view before polling again.
pub fn PeerPacer::poll_next(self : PeerPacer, now_ms : UInt64) -> PacerOp {
  if !self.streams.is_empty() &&
    (!self.has_swept_ms || now_ms != self.last_sweep_ms) {
    self.has_swept_ms = true
    self.last_sweep_ms = now_ms
    self.sweep_stale_video_groups(
      now_ms,
      false,
      { req_id: 0UL, track: TrackId::invalid(), },
      0UL,
    )
  }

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

    // Re-check Level 1 lag on aged single-chunk non-base-keyframe video frames right before send.
    let item_lid = item.meta.layer_id()
    let item_is_base_kf = is_keyframe_object(
        item.meta,
        st.subgroup_id,
        item.object_id,
      ) &&
      (item_lid is None || item_lid == Some(b'\x00'))
    if item.is_first_piece &&
      item.is_last_piece &&
      !item.fin_only &&
      st.kind == Video &&
      !item_is_base_kf &&
      now_ms >= item.arrival_ms &&
      now_ms - item.arrival_ms >= self.level1_lag_ms &&
      item.meta.has_video_marking() &&
      (
        item.meta.is_discardable() ||
        item.meta.temporal_id() >= self.level1_drop_min_tid ||
        (item_lid is Some(lid) && lid > b'\x00')
      ) {
      let wm = self.get_or_add_watermark(st.sub)
      let itid = item.meta.temporal_id()
      if itid >= self.level1_drop_min_tid {
        let lower_cap = if self.level1_drop_min_tid.to_int() > 0 {
          (self.level1_drop_min_tid.to_int() - 1).to_byte()
        } else {
          b'\x00'
        }
        if lower_cap < wm.active_max_tid {
          wm.active_max_tid = lower_cap
        }
      } else if !item.meta.is_discardable() &&
        item_lid is Some(lid) &&
        lid > b'\x00' {
        let lower_lid = (lid.to_int() - 1).to_byte()
        if lower_lid < wm.active_max_lid {
          wm.active_max_lid = lower_lid
        }
      }
      self.l1_dropped_cnt += 1UL
      if (item.fin_after || st.reset_on_drain) && st.ring.is_empty() {
        st.finished = true
        let old_sid = st.stream_id
        let had_hdr = st.header_sent
        ignore(self.streams.remove(best_sidx))
        if had_hdr {
          self.l2_resets_cnt += 1UL
          return ResetStream(
            stream_id=old_sid,
            code=@wire.reset_delivery_timeout,
          )
        }
        continue
      }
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
      let had_hdr = st.header_sent
      st.finished = true
      let sid = st.stream_id
      if st.in_flight_bytes == 0 && st.ring.is_empty() {
        ignore(self.streams.remove(best_sidx))
      }
      if !had_hdr {
        continue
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
    } else if st.reset_on_drain && st.ring.is_empty() {
      st.finished = true
      self.pending_resets.push({
        stream_id: st.stream_id,
        code: @wire.reset_delivery_timeout,
      })
      ignore(self.streams.remove(best_sidx))
    }
    if item.is_first_piece {
      self.sent_objects_cnt += 1UL
    }
    self.sent_bytes_cnt += wire_bytes.to_uint64()
    let sid = st.stream_id
    if st.finished &&
      st.in_flight_bytes == 0 &&
      st.ring.is_empty() &&
      best_sidx < self.streams.length() &&
      self.streams[best_sidx].stream_id == sid {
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

///|
/// Carry forward accumulated `opened_streams` onto a newly rebound `SubKey` during a seamless
/// Simulcast `altGroup` track switch so `PUBLISH_DONE(stream_count)` stays exact (§9.9).
pub fn PeerPacer::carry_opened_streams(
  self : PeerPacer,
  sub : SubKey,
  prior_opened : UInt64,
) -> Unit {
  if prior_opened > 0UL {
    let wm = self.get_or_add_watermark(sub)
    wm.opened_streams += prior_opened
  }
}
