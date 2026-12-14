///|
fn materialize_shared_bytes(v : BytesView) -> Bytes {
  if v.length() == 0 {
    return b""
  }
  let backing = v.data()
  if v.start_offset() == 0 && v.length() == backing.length() {
    backing
  } else {
    v.to_owned()
  }
}

///|
/// Feed one MOQT object or streaming object piece into `TrackCache`.
/// Handles single-chunk objects in 0 intermediate copies and multi-chunk objects with strict
/// chunk-by-chunk budget accounting. Status-only markers (`0x3` / `0x4`) update group/track
/// completion metadata instead of being stored as fake 0B normal objects.
pub fn TrackCache::insert(self : TrackCache, obj : FastObjectRef) -> Bool {
  if obj.is_first_piece() {
    if !self.largest.present ||
      compare_location(
        obj.group_id,
        obj.object_id,
        self.largest.group,
        self.largest.object,
      ) >
      0 {
      self.largest = ObjLocation::some(obj.group_id, obj.object_id)
    }
  }

  if self.mode == Disabled || self.cap_bytes <= 0L {
    return false
  }
  ignore(self.purge_expired_groups(obj.arrival_ms))

  // Handle status-only EndOfGroup / EndOfTrack markers cleanly without fake 0B objects.
  if obj.status != @wire.obj_status_normal {
    if obj.status == @wire.obj_status_end_of_group ||
      obj.status == @wire.obj_status_end_of_track {
      for i = 0; i < self.groups.length(); i = i + 1 {
        let g = self.groups.get(i)
        if g.group_id == obj.group_id {
          g.complete = true
          if obj.status == @wire.obj_status_end_of_track {
            g.ended_track = true
          }
          if !g.has_max_known || obj.object_id > g.max_known_oid {
            g.max_known_oid = obj.object_id
            g.has_max_known = true
          }
          break
        }
      }
    }
    return false
  }

  // Recheck continuation pieces too. A different stream may already have
  // completed this object or filled the group since this partial started.
  let slot_idx = self.insertion_slot(obj.group_id, obj.object_id)
  if slot_idx < 0 && obj.is_first_piece() {
    return false
  }

  // Fast path: complete single-chunk object.
  if obj.is_first_piece() && obj.is_last_piece() {
    let need = checked_accounted_bytes(
      obj.raw_props.length(),
      obj.payload.length(),
      cached_object_overhead_bytes,
    )
    if !self.reserve_room(obj.group_id, need) {
      return false
    }
    let entry : CachedObject = {
      group_id: obj.group_id,
      subgroup_id: obj.subgroup_id,
      object_id: obj.object_id,
      subgroup_first_object: obj.subgroup_first_object,
      priority: obj.priority,
      is_datagram: obj.delivery == @wire.Datagram,
      meta: obj.meta,
      raw_props: materialize_shared_bytes(obj.raw_props),
      payload: materialize_shared_bytes(obj.payload),
      arrival_ms: obj.arrival_ms,
      accounted_bytes: need,
    }
    self.commit_object(entry, 0L, slot_idx)
    return true
  }

  // Multi-chunk streaming path: strictly account only arrived bytes at each step!
  let total_declared = checked_accounted_bytes(
    obj.raw_props.length(),
    obj.payload_len,
    cached_object_overhead_bytes,
  )
  if obj.is_first_piece() &&
    (total_declared > self.cap_bytes || total_declared > self.budget.cap_bytes) {
    self.budget.oversize_skipped += 1UL
    return false
  }

  if obj.is_first_piece() {
    // Deduplicate any stale partial with the exact same (group_id, subgroup_id, object_id).
    let mut k = 0
    while k < self.inflight.length() {
      let s = self.inflight[k]
      if s.group_id == obj.group_id &&
        s.subgroup_id == obj.subgroup_id &&
        s.object_id == obj.object_id {
        self.drop_inflight_at(k)
      } else {
        k += 1
      }
    }
    if self.inflight.length() >= max_streaming_cache_slots {
      self.drop_inflight_at(0)
    }
    let chunk_cost = checked_accounted_bytes(
      obj.raw_props.length(),
      obj.payload.length(),
      cached_object_overhead_bytes,
    )
    if !self.reserve_room(obj.group_id, chunk_cost) {
      return false
    }
    // Allocate only for the arrived slice (never trusting unverified `payload_len` upfront).
    let buf = Buffer(capacity=obj.payload.length())
    buf.write_bytesview(obj.payload)
    self.bytes_used += chunk_cost
    self.budget.total_bytes += chunk_cost
    self.sync_lru_membership()
    self.inflight.push({
      delivery: obj.delivery,
      group_id: obj.group_id,
      subgroup_id: obj.subgroup_id,
      object_id: obj.object_id,
      subgroup_first_object: obj.subgroup_first_object,
      priority: obj.priority,
      meta: obj.meta,
      raw_props: obj.raw_props.to_owned(),
      payload_len: obj.payload_len,
      buf,
      received: obj.payload.length(),
      accounted_bytes: chunk_cost,
      arrival_ms: obj.arrival_ms,
    })
    return false
  }

  // Continuation chunk (`offset > 0`).
  let mut idx = -1
  for i = 0; i < self.inflight.length(); i = i + 1 {
    let s = self.inflight[i]
    if s.group_id == obj.group_id &&
      s.subgroup_id == obj.subgroup_id &&
      s.object_id == obj.object_id {
      idx = i
      break
    }
  }
  if idx < 0 {
    return false
  }
  let slot = self.inflight[idx]
  if slot_idx < 0 {
    self.drop_inflight_at(idx)
    return false
  }
  if obj.offset != slot.received ||
    slot.received.to_int64() + obj.payload.length().to_int64() >
    slot.payload_len.to_int64() {
    self.drop_inflight_at(idx)
    self.budget.oversize_skipped += 1UL
    return false
  }
  let add_cost = checked_accounted_bytes(obj.payload.length(), 0, 0)
  if !self.reserve_room(obj.group_id, add_cost) {
    self.drop_inflight_at(idx)
    return false
  }
  slot.buf.write_bytesview(obj.payload)
  slot.received += obj.payload.length()
  slot.accounted_bytes += add_cost
  self.bytes_used += add_cost
  self.budget.total_bytes += add_cost
  self.sync_lru_membership()

  if slot.received < slot.payload_len {
    return false
  }
  let done = self.inflight.remove(idx)
  let entry : CachedObject = {
    group_id: done.group_id,
    subgroup_id: done.subgroup_id,
    object_id: done.object_id,
    subgroup_first_object: done.subgroup_first_object,
    priority: done.priority,
    is_datagram: done.delivery == @wire.Datagram,
    meta: done.meta,
    raw_props: done.raw_props,
    payload: done.buf.to_bytes(),
    arrival_ms: done.arrival_ms,
    accounted_bytes: done.accounted_bytes,
  }
  self.commit_object(entry, done.accounted_bytes, slot_idx)
  true
}

///|
/// Shared range-pruned group traversal (eliminating duplicated asc/desc loops).
fn TrackCache::each_group_in_range(
  self : TrackCache,
  range : ResolvedRange,
  descending : Bool,
  f : (GroupBucket) -> Unit,
) -> Unit {
  let n = self.groups.length()
  if descending {
    let mut gi = n - 1
    while gi >= 0 {
      let g = self.groups.get(gi)
      if (!range.has_start || g.group_id >= range.start_group) &&
        (!range.has_end || g.group_id <= range.end_group) {
        f(g)
      }
      gi -= 1
    }
  } else {
    for gi = 0; gi < n; gi = gi + 1 {
      let g = self.groups.get(gi)
      if range.has_start && g.group_id < range.start_group {
        continue
      }
      if range.has_end && g.group_id > range.end_group {
        break
      }
      f(g)
    }
  }
}

///|
/// Emit cached objects of the newest keyframe-bearing group (for SFU late-join), skipping
/// objects that have expired past `MAX_CACHE_DURATION` (§10.3).
pub fn TrackCache::each_latest_keyframe_group(
  self : TrackCache,
  on_obj : (CachedObject) -> Unit,
  now_ms~ : UInt64 = 0UL,
) -> Int32 {
  ignore(self.purge_expired_groups(now_ms))
  let n = self.groups.length()
  if n == 0 {
    return 0
  }
  let mut idx = n - 1
  while idx >= 0 {
    let g = self.groups.get(idx)
    if g.has_keyframe && !g.objects.is_empty() {
      let mut emitted = 0
      let mut seen_live_kf = false
      for i = 0; i < g.objects.length(); i = i + 1 {
        let o = g.objects[i]
        if self.is_object_expired(o.arrival_ms, now_ms) {
          if seen_live_kf {
            break
          }
          continue
        }
        if !seen_live_kf {
          if !is_keyframe_object(o.meta, o.subgroup_id, o.object_id) {
            continue
          }
          seen_live_kf = true
        }
        on_obj(o)
        emitted += 1
      }
      if emitted > 0 {
        self.touch()
        return emitted
      }
    }
    idx -= 1
  }
  0
}

///|
/// Query cached objects falling inside `range`, ordered ascending or descending by Group ID
/// (and ascending by Object ID within each Group), skipping `MAX_CACHE_DURATION`-expired objects.
pub fn TrackCache::query_range(
  self : TrackCache,
  range : ResolvedRange,
  descending : Bool,
  on_obj : (CachedObject) -> Unit,
  now_ms~ : UInt64 = 0UL,
) -> Int32 {
  ignore(self.purge_expired_groups(now_ms))
  if self.groups.is_empty() {
    return 0
  }
  let mut count = 0
  self.each_group_in_range(range, descending, fn(g) {
    for oi = 0; oi < g.objects.length(); oi = oi + 1 {
      let o = g.objects[oi]
      if self.is_object_expired(o.arrival_ms, now_ms) {
        continue
      }
      if range.matches(o.group_id, o.object_id) {
        on_obj(o)
        count += 1
      }
    }
  })
  if count > 0 {
    self.touch()
  }
  count
}

///|
/// Encode a compliant `draft-23` Fetch unidirectional stream (§3.2, §11.4).
/// - Rejects relative filters (`0x01`, `0x05`), empty tracks, or `start > largest` with
///   `req_err_invalid_range (0x11)`.
/// - Always writes `FETCH_HEADER` even when 0 objects match (§3.2.1).
/// - Emits `EndOfUnknownRange (0x10C)` over LRU-evicted gaps and emits `EndOfGroup (0x80)` /
///   `EndOfTrack (0x81)` only when the query was NOT clipped before the true end of the group.
pub fn TrackCache::encode_fetch_stream(
  self : TrackCache,
  request_id : UInt64,
  filter : @wire.LocationFilter,
  descending : Bool,
  buf : Buffer,
  now_ms~ : UInt64 = 0UL,
  predicate~ : (CachedObject) -> Bool = _ => true,
) -> Int32 raise @wire.WireError {
  if filter.filter_type == @wire.loc_filter_relative_start ||
    filter.filter_type == @wire.loc_filter_next_object {
    raise @wire.WireError(
      @wire.req_err_invalid_range, "FETCH forbids relative LOCATION_FILTER",
    )
  }
  if !self.largest.present {
    raise @wire.WireError(
      @wire.req_err_invalid_range, "FETCH on track with no published objects",
    )
  }
  guard resolve_location_filter(filter, self.largest) is Some(range) else {
    raise @wire.WireError(
      @wire.req_err_invalid_range, "invalid LOCATION_FILTER range for FETCH",
    )
  }
  if range.has_start &&
    compare_location(
      range.start_group,
      range.start_object,
      self.largest.group,
      self.largest.object,
    ) >
    0 {
    raise @wire.WireError(
      @wire.req_err_invalid_range, "FETCH Start Location exceeds Largest Object",
    )
  }

  ignore(self.purge_expired_groups(now_ms))
  // §3.2.1: Always write FETCH_HEADER on valid FETCH, even if 0 objects match.
  @wire.encode_fetch_header(buf, request_id)
  let writer = @wire.FetchWriter::new(descending~)
  let mut written = 0
  let req_start_group = if range.has_start { range.start_group } else { 0UL }
  let req_end_group = if range.has_end && range.end_group < self.largest.group {
    range.end_group
  } else {
    self.largest.group
  }

  let n = self.groups.length()
  let emit_group = fn(g : GroupBucket) -> Unit raise @wire.WireError {
    let mut last_emitted_oid = 0UL
    let mut group_wrote = 0
    let mut pending_exp_end : UInt64? = None
    for oi = 0; oi < g.objects.length(); oi = oi + 1 {
      let o = g.objects[oi]
      if !range.matches(o.group_id, o.object_id) || !predicate(o) {
        continue
      }
      if self.is_object_expired(o.arrival_ms, now_ms) {
        pending_exp_end = Some(o.object_id)
        continue
      }
      if pending_exp_end is Some(exp_oid) {
        writer.write_end_of_range(
          buf,
          @wire.fetch_end_of_unknown_range,
          g.group_id,
          exp_oid,
        )
        pending_exp_end = None
      }
      let sg_opt : UInt64? = if o.is_datagram {
        None
      } else {
        Some(o.subgroup_id)
      }
      writer.write_object(
        buf,
        o.group_id,
        sg_opt,
        o.object_id,
        o.priority,
        o.raw_props[:],
        o.payload[:],
      )
      last_emitted_oid = o.object_id
      written += 1
      group_wrote += 1
    }
    if pending_exp_end is Some(exp_oid) {
      writer.write_end_of_range(
        buf,
        @wire.fetch_end_of_unknown_range,
        g.group_id,
        exp_oid,
      )
    }
    // Only emit EndOfGroup / EndOfTrack when this group is genuinely complete AND the requested
    // range was NOT clipped before `g.max_known_oid` (prevents false EndOfGroup on partial FETCH).
    if group_wrote > 0 &&
      pending_exp_end is None &&
      g.complete &&
      g.has_max_known {
      let unclipped_end = !range.has_end ||
        range.end_group > g.group_id ||
        range.end_full_group ||
        range.end_object >= g.max_known_oid
      if unclipped_end && last_emitted_oid == g.max_known_oid {
        writer.write_end(buf, g.ended_track)
      }
    }
  }

  if descending {
    let mut has_upper = true
    let mut upper_expected = req_end_group
    let mut gi = n - 1
    while gi >= 0 {
      let g = self.groups.get(gi)
      if (!range.has_start || g.group_id >= range.start_group) &&
        (!range.has_end || g.group_id <= range.end_group) {
        if self.has_evicted &&
          has_upper &&
          g.group_id < upper_expected &&
          g.group_id < self.max_evicted_group {
          let gap_low = g.group_id + 1UL
          writer.write_end_of_range(
            buf, @wire.fetch_end_of_unknown_range, gap_low, @wire.max_varint,
          )
        }
        emit_group(g)
        if g.group_id == 0UL {
          has_upper = false
        } else {
          upper_expected = g.group_id - 1UL
        }
      }
      gi -= 1
    }
    if self.has_evicted &&
      has_upper &&
      req_start_group <= upper_expected &&
      req_start_group <= self.max_evicted_group {
      writer.write_end_of_range(
        buf, @wire.fetch_end_of_unknown_range, req_start_group, @wire.max_varint,
      )
    }
  } else {
    let mut has_next = true
    let mut next_expected = req_start_group
    for gi = 0; gi < n; gi = gi + 1 {
      let g = self.groups.get(gi)
      if range.has_start && g.group_id < range.start_group {
        continue
      }
      if range.has_end && g.group_id > range.end_group {
        break
      }
      if self.has_evicted &&
        has_next &&
        next_expected < g.group_id &&
        next_expected <= self.max_evicted_group {
        let gap_end = if g.group_id - 1UL < self.max_evicted_group {
          g.group_id - 1UL
        } else {
          self.max_evicted_group
        }
        writer.write_end_of_range(
          buf, @wire.fetch_end_of_unknown_range, gap_end, @wire.max_varint,
        )
      }
      emit_group(g)
      if g.group_id == 0xFFFF_FFFF_FFFF_FFFFUL {
        has_next = false
      } else {
        next_expected = g.group_id + 1UL
      }
    }
    if self.has_evicted &&
      has_next &&
      next_expected <= req_end_group &&
      next_expected <= self.max_evicted_group {
      let tail_end = if req_end_group < self.max_evicted_group {
        req_end_group
      } else {
        self.max_evicted_group
      }
      let end_oid = if range.has_end &&
        !range.end_full_group &&
        range.end_group == tail_end {
        range.end_object
      } else {
        @wire.max_varint
      }
      writer.write_end_of_range(
        buf, @wire.fetch_end_of_unknown_range, tail_end, end_oid,
      )
    }
  }
  if written > 0 {
    self.touch()
  }
  written
}
