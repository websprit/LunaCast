///|
/// Serialize a `FastObjectRef` (or streaming slice) into one or more 32-byte headed `LoopFrame`s.
/// Normal `<= 32 KiB` chunks produce a single exact `32B + props + payload` frame.
pub fn encode_object_to_loop_frames(
  track_slot : UInt32,
  obj : @relay.FastObjectRef,
  out : Array[Bytes],
) -> Unit raise CascadeError {
  if obj.subgroup_id > 0xFFFF_FFFFUL ||
    obj.object_id > 0xFFFF_FFFFUL ||
    obj.status > 0xFFUL {
    raise ProtocolError(
      "object subgroup_id/object_id/status exceeds LoopHeader 32B wire bounds",
    )
  }
  let loc_flags16 = pack_loc_flags16(obj.meta)
  let base_flags = (if obj.delivery == @wire.Datagram {
      loop_flag_datagram.to_int()
    } else {
      0
    }) |
    (if obj.subgroup_first_object {
      loop_flag_sg_first_obj.to_int()
    } else {
      0
    }) |
    (if obj.subgroup_end_of_group { loop_flag_sg_eog.to_int() } else { 0 }) |
    (if obj.default_priority { loop_flag_default_prio.to_int() } else { 0 })

  let total = obj.payload_len
  let slice_len = obj.payload.length()
  let is_single_small = obj.is_first_piece() &&
    obj.is_last_piece() &&
    total <= 65_535 &&
    slice_len <= loop_max_slice_bytes

  if is_single_small {
    let flags = (base_flags |
    loop_flag_first_piece.to_int() |
    loop_flag_last_piece.to_int()).to_byte()
    let hdr : LoopHeader = {
      op: loop_op_object_slice,
      flags,
      track_slot,
      group_id: obj.group_id,
      subgroup_id: obj.subgroup_id.to_uint(),
      object_id: obj.object_id.to_uint(),
      priority: obj.priority,
      status_byte: obj.status.to_byte(),
      loc_flags16,
      props_len: 0,
      payload_len: 0,
    }
    out.push(encode_loop_frame(hdr, obj.raw_props, obj.payload))
    return
  }

  // Multi-slice or `> 65,535` total object: slice `obj.payload` into `<= 32 KiB` frames.
  let mut pos = 0
  let mut first_iter = true
  while pos < slice_len || (slice_len == 0 && first_iter) {
    let rem = slice_len - pos
    let take = if rem <= loop_max_slice_bytes {
      rem
    } else {
      loop_max_slice_bytes
    }
    let piece_first = obj.is_first_piece() && first_iter
    let piece_last = obj.offset + pos + take >= total
    let mut f = base_flags
    if piece_first {
      f = f | loop_flag_first_piece.to_int()
    }
    if piece_last {
      f = f | loop_flag_last_piece.to_int()
    }
    let props_wire : BytesView = if piece_first {
      if total > 65_535 || !piece_last {
        f = f | loop_flag_large_total.to_int()
        let pb = Buffer(capacity=4 + obj.raw_props.length())
        pb.write_byte(((total >> 24) & 0xFF).to_byte())
        pb.write_byte(((total >> 16) & 0xFF).to_byte())
        pb.write_byte(((total >> 8) & 0xFF).to_byte())
        pb.write_byte((total & 0xFF).to_byte())
        pb.write_bytesview(obj.raw_props)
        pb.to_bytes()[:]
      } else {
        obj.raw_props
      }
    } else {
      b""[:]
    }
    let hdr : LoopHeader = {
      op: loop_op_object_slice,
      flags: f.to_byte(),
      track_slot,
      group_id: obj.group_id,
      subgroup_id: obj.subgroup_id.to_uint(),
      object_id: obj.object_id.to_uint(),
      priority: obj.priority,
      status_byte: obj.status.to_byte(),
      loc_flags16,
      props_len: 0,
      payload_len: 0,
    }
    out.push(encode_loop_frame(hdr, props_wire, obj.payload[pos:pos + take]))
    pos += take
    first_iter = false
    if slice_len == 0 {
      break
    }
  }
}

///|
priv struct InflightSlice {
  track_slot : UInt32
  group_id : UInt64
  subgroup_id : UInt32
  object_id : UInt32
  total_len : Int32
  offset : Int32
  meta : @loc.LocFastMeta
}

///|
/// Stateful streaming receiver tracking only current multi-slice offsets per
/// `(track_slot, group_id, subgroup_id)` without buffering or reassembling payload bytes.
struct LoopRxStreamTracker {
  inflight : Array[InflightSlice]
}

///|
pub fn LoopRxStreamTracker::new() -> LoopRxStreamTracker {
  { inflight: [], }
}

///|
/// Clear any unfinished multi-slice state for `(track_slot, group_id, subgroup_id)` on FIN/RESET.
pub fn LoopRxStreamTracker::clear_subgroup(
  self : LoopRxStreamTracker,
  track_slot : UInt32,
  group_id : UInt64,
  subgroup_id : UInt32,
) -> Unit {
  let mut i = 0
  while i < self.inflight.length() {
    let e = self.inflight[i]
    if e.track_slot == track_slot &&
      e.group_id == group_id &&
      e.subgroup_id == subgroup_id {
      ignore(self.inflight.remove(i))
    } else {
      i += 1
    }
  }
}

///|
/// Clear all unfinished multi-slice state for `track_slot` on `UnsubTrack` or disconnect.
pub fn LoopRxStreamTracker::clear_track(
  self : LoopRxStreamTracker,
  track_slot : UInt32,
) -> Unit {
  let mut i = 0
  while i < self.inflight.length() {
    if self.inflight[i].track_slot == track_slot {
      ignore(self.inflight.remove(i))
    } else {
      i += 1
    }
  }
}

///|
pub fn LoopRxStreamTracker::decode_to_fast_object(
  self : LoopRxStreamTracker,
  tid : @relay.TrackId,
  hdr : LoopHeader,
  props : Bytes,
  payload : Bytes,
  now_ms : UInt64,
) -> @relay.FastObjectRef raise CascadeError {
  let fl = hdr.flags.to_int()
  let is_first = (fl & loop_flag_first_piece.to_int()) != 0
  let is_last = (fl & loop_flag_last_piece.to_int()) != 0
  let is_dg = (fl & loop_flag_datagram.to_int()) != 0
  let sg_first = (fl & loop_flag_sg_first_obj.to_int()) != 0
  let sg_eog = (fl & loop_flag_sg_eog.to_int()) != 0
  let def_prio = (fl & loop_flag_default_prio.to_int()) != 0
  let has_large_total = (fl & loop_flag_large_total.to_int()) != 0

  let mut real_props : BytesView = props[:]
  let mut total_len = payload.length()
  let mut offset = 0
  let mut meta = unpack_loc_flags16(hdr.loc_flags16)

  if is_first {
    if has_large_total {
      if props.length() < 4 {
        raise InvalidHeader("missing 4B total_payload_len on large LoopFrame")
      }
      let raw_u32 = get_u32_be(props[0:4], 0)
      if raw_u32 > 16_777_216U {
        raise InvalidHeader(
          "LoopFrame total_payload_len exceeds 16 MiB object cap",
        )
      }
      total_len = raw_u32.reinterpret_as_int()
      if total_len < payload.length() {
        raise InvalidHeader("LoopFrame total_payload_len smaller than slice")
      }
      real_props = props[4:]
    }
    if real_props.length() > 0 {
      meta = @loc.parse_loc_properties(real_props) catch {
        _ => unpack_loc_flags16(hdr.loc_flags16)
      }
    }
    if is_last && payload.length() != total_len {
      raise ProtocolError(
        "single-piece LoopFrame payload length mismatches total_len",
      )
    }
    if !is_last {
      let next_rec : InflightSlice = {
        track_slot: hdr.track_slot,
        group_id: hdr.group_id,
        subgroup_id: hdr.subgroup_id,
        object_id: hdr.object_id,
        total_len,
        offset: payload.length(),
        meta,
      }
      let mut updated = false
      for i = 0; i < self.inflight.length(); i = i + 1 {
        let e = self.inflight[i]
        if e.track_slot == hdr.track_slot &&
          e.group_id == hdr.group_id &&
          e.subgroup_id == hdr.subgroup_id {
          self.inflight[i] = next_rec
          updated = true
          break
        }
      }
      if !updated {
        if self.inflight.length() >= 1024 {
          ignore(self.inflight.remove(0))
        }
        self.inflight.push(next_rec)
      }
    }
  } else {
    let mut found_idx = -1
    for i = 0; i < self.inflight.length(); i = i + 1 {
      let e = self.inflight[i]
      if e.track_slot == hdr.track_slot &&
        e.group_id == hdr.group_id &&
        e.subgroup_id == hdr.subgroup_id &&
        e.object_id == hdr.object_id {
        found_idx = i
        total_len = e.total_len
        offset = e.offset
        meta = e.meta
        break
      }
    }
    if found_idx < 0 {
      raise ProtocolError("orphan continuation LoopFrame slice")
    }
    let slice_len = payload.length()
    if offset < 0 || slice_len > total_len - offset {
      ignore(self.inflight.remove(found_idx))
      raise ProtocolError("LoopFrame continuation slice overflows total_len")
    }
    let next_off = offset + slice_len
    if is_last {
      ignore(self.inflight.remove(found_idx))
      if next_off != total_len {
        raise ProtocolError(
          "LoopFrame final continuation slice does not reach total_len",
        )
      }
    } else {
      let prev = self.inflight[found_idx]
      self.inflight[found_idx] = { ..prev, offset: next_off, }
    }
    real_props = b""[:]
  }

  {
    track_id: tid,
    delivery: if is_dg {
      @wire.Datagram
    } else {
      @wire.Subgroup
    },
    group_id: hdr.group_id,
    subgroup_id: hdr.subgroup_id.to_uint64(),
    object_id: hdr.object_id.to_uint64(),
    priority: hdr.priority,
    default_priority: def_prio,
    status: hdr.status_byte.to_uint64(),
    subgroup_first_object: is_first && sg_first,
    subgroup_end_of_group: sg_eog,
    meta,
    raw_props: real_props,
    payload_len: total_len,
    offset,
    payload: payload[:],
    arrival_ms: now_ms,
  }
}

///|
/// Deduplicates intra-node `SubTrack` pulls so $N \ge 1$ local viewers on Worker $A$ send
/// exactly **1** `SubTrack` frame to sibling Worker $B$, and only send `UnsubTrack` when $N \to 0$.
struct LoopPullTable {
  entries : Array[(@wire.FullTrackName, Byte, UInt32, Int32)]
  max_entries : Int32
  mut next_slot : UInt32
}

///|
pub fn LoopPullTable::new(max_entries~ : Int32 = 4096) -> LoopPullTable {
  {
    entries: [],
    max_entries: if max_entries < 1 {
      1
    } else {
      max_entries
    },
    next_slot: 1U,
  }
}

///|
/// Acquire a pull reference for `(track, owner_worker)`. Returns `Some((slot, is_first))` where
/// `is_first == true` ONLY on the `0 -> 1` transition, or `None` when `max_entries` is reached.
pub fn LoopPullTable::acquire(
  self : LoopPullTable,
  track : @wire.FullTrackName,
  owner_worker : Byte,
) -> (UInt32, Bool)? {
  let mut candidate = self.next_slot.max(1U)
  let mut occupied = false
  for i = 0; i < self.entries.length(); i = i + 1 {
    let (tr, ow, slot, refs) = self.entries[i]
    if ow == owner_worker && tr == track {
      self.entries[i] = (tr, ow, slot, refs + 1)
      return Some((slot, false))
    }
    if slot == candidate {
      occupied = true
    }
  }
  if self.entries.length() >= self.max_entries {
    return None
  }
  // A long-lived pull can outlast a complete UInt32 allocation cycle.
  // Only allocate a lookup set when the counter reaches a live slot.
  if occupied {
    let used : Set[UInt32] = Set([])
    for (_, _, slot, _) in self.entries {
      used.insert(slot)
    }
    while used.contains(candidate) {
      candidate = (candidate + 1U).max(1U)
    }
  }
  self.next_slot = candidate + 1U
  self.entries.push((track, owner_worker, candidate, 1))
  Some((candidate, true))
}

///|
/// Release one pull reference. When `owner_worker` is provided, verifies ownership before releasing.
/// Returns `Some((owner_worker, slot))` ONLY on the `1 -> 0` transition!
pub fn LoopPullTable::release(
  self : LoopPullTable,
  track : @wire.FullTrackName,
  owner_worker? : Byte,
) -> (Byte, UInt32)? {
  for i = 0; i < self.entries.length(); i = i + 1 {
    let (tr, ow, slot, refs) = self.entries[i]
    if tr == track && (owner_worker is None || owner_worker == Some(ow)) {
      if refs <= 1 {
        ignore(self.entries.remove(i))
        return Some((ow, slot))
      } else {
        self.entries[i] = (tr, ow, slot, refs - 1)
        return None
      }
    }
  }
  None
}

///|
/// Evict all active pulls targeting a disconnected sibling `owner_worker`, returning freed slots.
pub fn LoopPullTable::clear_worker(
  self : LoopPullTable,
  owner_worker : Byte,
) -> Array[UInt32] {
  let freed : Array[UInt32] = []
  let mut i = 0
  while i < self.entries.length() {
    let (_, ow, slot, _) = self.entries[i]
    if ow == owner_worker {
      freed.push(slot)
      ignore(self.entries.remove(i))
    } else {
      i += 1
    }
  }
  freed
}

///|
pub fn LoopPullTable::find_track_by_slot(
  self : LoopPullTable,
  slot : UInt32,
) -> @wire.FullTrackName? {
  for i = 0; i < self.entries.length(); i = i + 1 {
    let (tr, _, s, _) = self.entries[i]
    if s == slot {
      return Some(tr)
    }
  }
  None
}

///|
pub fn LoopPullTable::has_track(
  self : LoopPullTable,
  track : @wire.FullTrackName,
) -> Bool {
  for i = 0; i < self.entries.length(); i = i + 1 {
    if self.entries[i].0 == track {
      return true
    }
  }
  false
}

///|
pub fn LoopPullTable::length(self : LoopPullTable) -> Int32 {
  self.entries.length()
}
