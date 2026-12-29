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
        if s.kind == Video && s.prev_last_piece && s.has_prev_oid {
          s.wm.drained_video_streams += 1UL
        } else if s.kind == Audio && s.prev_last_piece && s.has_prev_oid {
          self.drained_audio_streams += 1UL
        }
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
