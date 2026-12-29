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
  if a.sub != b.sub &&
    (a.delivery_timeout_ms > 0UL || b.delivery_timeout_ms > 0UL) {
    let ar = a.live_rank()
    let br = b.live_rank()
    if ar != br {
      return ar < br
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
  if dg.sub != s.sub &&
    (dg.delivery_timeout_ms > 0UL || s.delivery_timeout_ms > 0UL) {
    let dr = dg.live_rank()
    let sr = s.live_rank()
    if dr != sr {
      return dr < sr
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
  self.expire_live_queues(now_ms)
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
        !s.ring.peek_front().fin_only &&
        !(s.header_sent && s.ring.peek_front().break_stream_before) {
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
    // An upstream FIN may already be queued on the live suffix. The
    // downstream stream still needs RESET before the new header.
    if head.break_stream_before && st.header_sent {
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
    let independent = is_keyframe_object(
      item.meta,
      st.subgroup_id,
      item.object_id,
    )
    let item_is_base_kf = independent &&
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
      if st.header_sent {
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

    // Continuations have no LOC properties. Keep the classification and
    // original queue timestamp of the first piece, even across long gaps.
    if item.is_first_piece {
      let video = st.kind == Video && item.status == @wire.obj_status_normal
      st.prev_keyframe = video && item_is_base_kf
      st.prev_temporal_id = if video && item.meta.has_video_marking() {
        item.meta.temporal_id()
      } else {
        b'\x00'
      }
      st.prev_delta = video &&
        item.payload_len > 0 &&
        item.meta.has_video_marking() &&
        !independent
      st.prev_priority = item.pub_priority
      st.prev_arrival_ms = item.arrival_ms
    }
    st.prev_last_piece = item.is_last_piece
    if item.is_last_piece &&
      st.prev_keyframe &&
      st.group_id > st.wm.last_emitted_keyframe_group {
      st.wm.last_emitted_keyframe_group = st.group_id
    }
    let wire_bytes = prefix_view.length() + item.payload.length()
    // Start the normal stall interval when a fragmented write blocks or
    // finishes. Time spent awaiting upstream bytes does not count against
    // this interval. A requested deadline always keeps its original clock.
    let fragment_boundary = st.delivery_timeout_ms == 0UL &&
      (!item.is_first_piece || !item.is_last_piece) &&
      (
        item.is_last_piece ||
        (
          st.in_flight_bytes < self.stream_low_watermark &&
          wire_bytes >= self.stream_low_watermark - st.in_flight_bytes
        )
      )
    if (st.in_flight_bytes == 0 || fragment_boundary) && wire_bytes > 0 {
      st.stalled_since_ms = if now_ms == 0UL { 1UL } else { now_ms }
      st.partial_ack_ms = 0UL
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
/// Return the exact count of downstream data streams opened for `sub` (`PUBLISH_DONE` §9.9).
pub fn PeerPacer::subscription_stream_count(
  self : PeerPacer,
  sub : SubKey,
) -> UInt64 {
  for wm in self.watermarks {
    if wm.sub == sub {
      return wm.opened_streams
    }
  }
  0UL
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
