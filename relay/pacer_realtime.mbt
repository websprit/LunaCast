///|
/// Record a lower bound on the next expiry. Drains may leave an early
/// wakeup, but the normal path does not rescan every queue per packet.
fn PeerPacer::note_queue_deadline(
  self : PeerPacer,
  arrival_ms : UInt64,
  timeout_ms : UInt64,
) -> Unit {
  if timeout_ms == 0UL || timeout_ms > 0xFFFF_FFFF_FFFF_FFFFUL - arrival_ms {
    return
  }
  let deadline = arrival_ms + timeout_ms
  if self.next_queue_deadline_ms == 0UL ||
    deadline < self.next_queue_deadline_ms {
    self.next_queue_deadline_ms = deadline
  }
}

///|
/// Expire individual queued audio and data objects. If a piece is lost,
/// drop the rest of the same object and rotate before the next header.
fn PeerPacer::expire_live_queues(self : PeerPacer, now_ms : UInt64) -> Unit {
  if self.next_queue_deadline_ms == 0UL || now_ms < self.next_queue_deadline_ms {
    return
  }
  self.next_queue_deadline_ms = 0UL
  let n = self.dg_ring.length()
  for j = 0; j < n; j = j + 1 {
    let dg = self.dg_ring.pop_front()
    if dg.delivery_timeout_ms > 0UL &&
      now_ms >= dg.arrival_ms &&
      now_ms - dg.arrival_ms >= dg.delivery_timeout_ms {
      self.queued_bytes -= dg.accounted_bytes
      self.queued_chunks -= 1
      self.l2_dropped_cnt += 1UL
      self.ttl_dropped_cnt += 1UL
    } else {
      self.note_queue_deadline(dg.arrival_ms, dg.delivery_timeout_ms)
      self.dg_ring.push_back(dg)
    }
  }
  let mut i = 0
  while i < self.streams.length() {
    let s = self.streams[i]
    if s.delivery_timeout_ms == 0UL || s.ring.is_empty() {
      i += 1
      continue
    }
    if s.kind == Video {
      // Video expiry applies to the whole group, including sibling layers.
      let head = s.ring.peek_front()
      if !head.fin_only &&
        now_ms >= head.arrival_ms &&
        now_ms - head.arrival_ms >= s.delivery_timeout_ms {
        ignore(self.reset_video_group(s.sub, s.group_id, true))
        // Removal may have shifted earlier siblings.
        i = 0
        continue
      }
      if !head.fin_only {
        self.note_queue_deadline(head.arrival_ms, s.delivery_timeout_ms)
      }
      i += 1
      continue
    }
    let mut omitted = false
    while !s.ring.is_empty() {
      let head = s.ring.peek_front()
      if head.fin_only {
        break
      }
      if (!omitted || head.is_first_piece) &&
        (
          now_ms < head.arrival_ms ||
          now_ms - head.arrival_ms < s.delivery_timeout_ms
        ) {
        self.note_queue_deadline(head.arrival_ms, s.delivery_timeout_ms)
        break
      }
      let item = s.ring.pop_front()
      self.queued_bytes -= item.accounted_bytes
      self.queued_chunks -= 1
      self.l2_dropped_cnt += 1UL
      self.ttl_dropped_cnt += 1UL
      if s.in_multi_chunk_obj && s.multi_chunk_oid == item.object_id {
        s.in_multi_chunk_obj = false
      }
      omitted = true
    }
    if omitted {
      if s.header_sent {
        self.pending_resets.push({
          stream_id: s.stream_id,
          code: @wire.reset_delivery_timeout,
        })
        self.l2_resets_cnt += 1UL
        s.stream_id = self.alloc_uni_stream_id()
        s.header_sent = false
        s.has_prev_oid = false
        s.in_flight_bytes = 0
        s.stalled_since_ms = 0UL
      }
      if s.ring.is_empty() {
        if s.finished || s.reset_on_drain {
          ignore(self.streams.remove(i))
          continue
        }
        s.gap_pending = true
      } else {
        let head = s.ring.peek_front()
        s.ring.slots[s.ring.head] = { ..head, subgroup_first_object: false, }
      }
    }
    i += 1
  }
}

///|
/// Cross-track tiebreak only. Explicit priorities and intra-track group
/// order come first. Keep a keyframe's continuation at the same rank.
fn OutStreamState::live_rank(self : OutStreamState) -> Int32 {
  if self.kind == Audio {
    return 0
  }
  if self.kind == Video &&
    self.delivery_timeout_ms > 0UL &&
    self.wm.has_keyframe &&
    self.group_id == self.wm.latest_keyframe_group {
    let head = self.ring.peek_front()
    let lid = head.meta.layer_id()
    if !head.fin_only &&
      head.status == @wire.obj_status_normal &&
      (lid is None || lid == Some(b'\x00')) &&
      is_keyframe_object(head.meta, self.subgroup_id, head.object_id) {
      return 1
    }
  }
  2
}

///|
fn QueuedDatagram::live_rank(self : QueuedDatagram) -> Int32 {
  if self.kind == Audio {
    0
  } else if self.kind == Video &&
    self.delivery_timeout_ms > 0UL &&
    self.is_base_keyframe {
    1
  } else {
    2
  }
}

///|
/// Preserve FIFO for untimed traffic. Insert a deadline-bearing datagram
/// ahead of lower-priority traffic without disturbing other queued peers.
fn DatagramRing::push_scheduled(
  self : DatagramRing,
  dg : QueuedDatagram,
) -> Unit {
  self.push_back(dg)
  self.prioritize(self.len - 1)
}

///|
fn DatagramRing::prioritize(self : DatagramRing, index : Int32) -> Unit {
  let dg = self.slots[self.phys(index)]
  let mut i = index
  while i > 0 {
    let prev = self.slots[self.phys(i - 1)]
    if dg.delivery_timeout_ms == 0UL && prev.delivery_timeout_ms == 0UL {
      break
    }
    let before = if dg.sub_priority != prev.sub_priority {
      dg.sub_priority < prev.sub_priority
    } else if dg.pub_priority != prev.pub_priority {
      dg.pub_priority < prev.pub_priority
    } else if dg.sub == prev.sub && dg.group_id != prev.group_id {
      match dg.group_order {
        Ascending => dg.group_id < prev.group_id
        Descending => dg.group_id > prev.group_id
      }
    } else {
      dg.sub != prev.sub && dg.live_rank() < prev.live_rank()
    }
    if !before {
      break
    }
    self.slots[self.phys(i)] = prev
    i -= 1
  }
  if i != index {
    self.slots[self.phys(i)] = dg
  }
}
