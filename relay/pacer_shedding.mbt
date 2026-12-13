///|
fn PeerPacer::reset_video_group(
  self : PeerPacer,
  sub : SubKey,
  group_id : UInt64,
  timed_out : Bool,
) -> Int32 {
  let mut freed = 0
  let mut j = 0
  while j < self.streams.length() {
    let s = self.streams[j]
    if s.sub == sub && s.group_id == group_id {
      // A forwarded keyframe prefix cannot be decoded after its stream is
      // reset. Only request recovery while the upstream object is incomplete.
      if timed_out &&
        s.delivery_timeout_ms > 0UL &&
        s.kind == Video &&
        s.has_prev_oid &&
        s.prev_keyframe &&
        !s.prev_last_piece &&
        s.in_multi_chunk_obj &&
        s.multi_chunk_oid == s.prev_sent_oid &&
        s.wm.latest_keyframe_group == group_id &&
        self.expired_keys is Some(keys) {
        keys[sub.track] = keys.get_or_default(sub.track, 0UL).max(group_id)
      }
      let (b, c) = s.ring.clear_and_sum_bytes()
      self.queued_bytes -= b
      self.queued_chunks -= c
      freed += b
      self.l2_dropped_cnt += c.to_uint64()
      if timed_out {
        self.ttl_dropped_cnt += c.to_uint64()
      }
      // A queued FIN has not reached the downstream transport yet.
      if s.header_sent && (!s.finished || c > 0) {
        self.pending_resets.push({
          stream_id: s.stream_id,
          code: @wire.reset_delivery_timeout,
        })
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
) -> (SubKey, UInt64, Bool)? {
  let mut best_sub : SubKey = { req_id: 0UL, track: TrackId::invalid(), }
  let mut best_group = 0xFFFF_FFFF_FFFF_FFFFUL
  let mut best_sub_priority : Byte = b'\x00'
  let mut best_opened_ms = 0xFFFF_FFFF_FFFF_FFFFUL
  let mut found = false
  let mut best_timed_out = false
  // Overflow-safe 64-bit comparison for 75% pressure watermark.
  let high_pressure = self.queued_bytes.to_int64() * 4L >=
    self.max_pending_bytes.to_int64() * 3L

  for i = 0; i < self.streams.length(); i = i + 1 {
    let s = self.streams[i]
    if s.kind != Video {
      continue
    }
    // An upstream FIN can be attached to media still waiting for credit.
    // Keep the requested queue deadline until that media leaves the ring.
    let has_explicit_timeout = s.delivery_timeout_ms > 0UL
    if s.finished &&
      (
        !has_explicit_timeout ||
        s.ring.is_empty() ||
        s.ring.peek_front().fin_only
      ) {
      continue
    }
    if has_exclude && s.sub == exclude_sub && s.group_id == exclude_group {
      continue
    }
    let wm = s.wm
    if require_newer_kf && !has_explicit_timeout {
      if !wm.has_keyframe || s.group_id >= wm.latest_keyframe_group {
        continue
      }
    }
    // Under pressure, evicting a stream with no pending data frees no
    // queue space. It can still be a victim of a real stall or deadline.
    let queued = !s.ring.is_empty()
    if !require_lag_or_pressure && !queued {
      continue
    }
    let mut timed_out = false
    if require_lag_or_pressure {
      if s.in_flight_bytes == 0 && !queued {
        continue
      }
      // Only superseded groups can use the shorter congestion threshold.
      // A live group must retain its requested delivery interval.
      let has_newer_keyframe = wm.has_keyframe &&
        s.group_id < wm.latest_keyframe_group
      let lag_lim = if has_explicit_timeout && !has_newer_keyframe {
        s.delivery_timeout_ms
      } else {
        self.effective_l2_lag(s)
      }
      let stalled = if s.in_flight_bytes > 0 &&
        s.stalled_since_ms > 0UL &&
        now_ms >= s.stalled_since_ms {
        let age = now_ms - s.stalled_since_ms
        // A retransmitted fragment can arrive before FIN. Allow it to
        // drain with available credit, subject to ring age and pressure.
        // The last piece clears in_multi_chunk_obj as soon as it queues.
        let partial = if queued {
          let front = s.ring.peek_front()
          !front.is_first_piece && !front.fin_only
        } else {
          s.in_multi_chunk_obj
        }
        if !has_explicit_timeout &&
          partial &&
          s.in_flight_bytes < self.stream_low_watermark {
          // Measure lack of progress, not the lifetime of a large frame.
          // Divide rather than multiply to avoid overflowing a large limit.
          let since = if s.partial_ack_ms > s.stalled_since_ms {
            s.partial_ack_ms
          } else {
            s.stalled_since_ms
          }
          now_ms >= since && (now_ms - since) / 4UL >= lag_lim
        } else {
          age >= lag_lim
        }
      } else {
        false
      }
      let ring_lagged = queued &&
        now_ms >= s.ring.peek_front().arrival_ms &&
        now_ms - s.ring.peek_front().arrival_ms >= lag_lim
      timed_out = has_explicit_timeout &&
        lag_lim == s.delivery_timeout_ms &&
        (stalled || ring_lagged)
      // Explicit delivery_timeout_ms triggers even on current group if stalled beyond timeout (§5.2).
      if require_newer_kf && !has_newer_keyframe && !timed_out {
        continue
      }
      // A large frame can fill a stream in less than one RTT. The write
      // watermark pauses that stream in poll_next, but is not evidence of
      // congestion on its own. Require actual lag or peer queue pressure.
      if !stalled && !ring_lagged && !(high_pressure && queued) {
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
      best_timed_out = timed_out
      found = true
    }
  }
  if found {
    Some((best_sub, best_group, best_timed_out))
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
        is Some((sub, gid, timed_out)) {
    ignore(self.reset_video_group(sub, gid, timed_out))
  }
}
