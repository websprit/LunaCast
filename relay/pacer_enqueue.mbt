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
    prev_keyframe: false,
    prev_delta: false,
    prev_temporal_id: b'\x00',
    prev_priority: route.pub_priority,
    prev_arrival_ms: 0UL,
    prev_last_piece: false,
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
    partial_ack_ms: 0UL,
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
  self.expire_live_queues(now_ms)
  let is_first = obj.is_first_piece()
  let is_last = obj.is_last_piece()
  // An already late object must not advance keyframe watermarks or
  // displace live media when the peer's queue is full.
  if route.delivery_timeout_ms > 0UL &&
    obj.status == @wire.obj_status_normal &&
    now_ms >= obj.arrival_ms &&
    now_ms - obj.arrival_ms >= route.delivery_timeout_ms {
    if obj.delivery == @wire.Subgroup {
      self.notify_subgroup_gap(route.sub, obj.group_id, obj.subgroup_id)
    }
    self.l2_dropped_cnt += 1UL
    self.ttl_dropped_cnt += 1UL
    return DroppedLevel2
  }
  let obj_lid = obj.meta.layer_id()
  let is_raw_keyframe = is_first &&
    obj.status == @wire.obj_status_normal &&
    is_keyframe_object(obj.meta, obj.subgroup_id, obj.object_id)
  let is_base_keyframe = is_raw_keyframe &&
    (obj_lid is None || obj_lid == Some(b'\x00'))
  let wm = self.get_or_add_watermark(route.sub)

  if route.kind == Video {
    // A pressure eviction can advance the admission floor past a live,
    // older stream. Continuations still require its exact object and offset.
    if is_first && obj.group_id < wm.min_allowed_group {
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
      Some((vsub, gid, timed_out)) => {
        ignore(self.reset_video_group(vsub, gid, timed_out))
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
        Some((vsub, gid, timed_out)) => {
          ignore(self.reset_video_group(vsub, gid, timed_out))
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
    self.dg_ring.push_scheduled({
      sub: route.sub,
      tx_alias: route.tx_alias,
      kind: route.kind,
      is_base_keyframe,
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
      delivery_timeout_ms: route.delivery_timeout_ms,
      accounted_bytes: item_bytes,
    })
    self.note_queue_deadline(obj.arrival_ms, route.delivery_timeout_ms)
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
  if st.delivery_timeout_ms != 0UL {
    self.note_queue_deadline(obj.arrival_ms, st.delivery_timeout_ms)
  }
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
