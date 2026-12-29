///|
let fast_rx_alias_slots : Int32 = 256

///|
/// QMUX permits 256 simultaneous receive streams. Grow on demand so the
/// last stream cannot evict the first stream's unfinished object.
let max_active_rx_subgroups_per_peer : Int32 = 256

///|
priv struct PeerSubRef {
  req_id : UInt64
  track_id : TrackId
  tracks_parent : UInt64?
}

///|
/// Lightweight header/LOC metadata cache for an active upstream Subgroup so multi-chunk objects
/// and non-zero first objects preserve exact `FIRST_OBJECT`, `END_OF_GROUP`, and `LocFastMeta`.
#valtype
priv struct RxSubgroupCtx {
  stream_id : UInt64
  track_alias : UInt64
  group_id : UInt64
  subgroup_id : UInt64
  is_first_obj_mode : Bool
  first_object_flag : Bool
  end_of_group_flag : Bool
  has_seen_obj : Bool
  cur_object_id : UInt64
  cur_meta : @loc.LocFastMeta
}

///|
/// Per-peer relay state: hash-free `rx_alias -> TrackId` lookup + `PeerPacer`.
priv struct PeerState {
  pacer : PeerPacer
  is_internal : Bool
  control_only : Bool
  mut rx_alias_fast : FixedArray[TrackId]
  /// Sorted flat array of `(rx_alias, TrackId)` for `rx_alias >= 256` (zero `Map` on hot path).
  rx_alias_extra : Array[(UInt64, TrackId)]
  published_bindings : Array[(UInt64, TrackId)]
  rx_subgroups : Array[RxSubgroupCtx]
  subs : Array[PeerSubRef]
  mut staged_replay_subs : Int32
  mut ns_entries : Int32
  mut next_tx_alias : UInt64
  mut next_server_req_id : UInt64
}

///|
fn PeerState::new(
  config : RelayConfig,
  is_server_side : Bool,
  is_internal : Bool,
  control_only~ : Bool = false,
) -> PeerState {
  {
    pacer: PeerPacer::new(config~, is_server_side~),
    is_internal,
    control_only,
    rx_alias_fast: [],
    rx_alias_extra: [],
    published_bindings: [],
    rx_subgroups: [],
    subs: [],
    staged_replay_subs: 0,
    ns_entries: 0,
    next_tx_alias: 0UL,
    next_server_req_id: if is_server_side {
      1UL
    } else {
      0UL
    },
  }
}

///|
fn PeerState::alloc_local_sub_req_id(self : PeerState) -> UInt64 {
  while true {
    let cand = self.next_server_req_id
    self.next_server_req_id += 2UL
    let mut conflict = false
    for i = 0; i < self.subs.length(); i = i + 1 {
      if self.subs[i].req_id == cand {
        conflict = true
        break
      }
    }
    if !conflict {
      return cand
    }
  }
  0UL
}

///|
fn PeerState::bind_rx_alias(
  self : PeerState,
  rx_alias : UInt64,
  track_id : TrackId,
  max_bindings : Int32,
) -> Bool {
  // Check if already bound -> update in place.
  for i = 0; i < self.published_bindings.length(); i = i + 1 {
    if self.published_bindings[i].0 == rx_alias {
      self.published_bindings[i] = (rx_alias, track_id)
      if rx_alias < fast_rx_alias_slots.to_uint64() {
        self.rx_alias_fast[rx_alias.to_int()] = track_id
      } else {
        for j = 0; j < self.rx_alias_extra.length(); j = j + 1 {
          if self.rx_alias_extra[j].0 == rx_alias {
            self.rx_alias_extra[j] = (rx_alias, track_id)
            break
          }
        }
      }
      return true
    }
  }
  if self.published_bindings.length() >= max_bindings {
    return false
  }
  self.published_bindings.push((rx_alias, track_id))
  if rx_alias < fast_rx_alias_slots.to_uint64() {
    // Keep O(1) reads for publishers without charging every subscriber
    // for a receive table. Allocate only after accepting the first binding.
    if self.rx_alias_fast.length() == 0 {
      self.rx_alias_fast = FixedArray::make(
        fast_rx_alias_slots,
        TrackId::invalid(),
      )
    }
    self.rx_alias_fast[rx_alias.to_int()] = track_id
  } else {
    // Insert maintaining ascending `rx_alias` order for binary search.
    let mut lo = 0
    let mut hi = self.rx_alias_extra.length()
    while lo < hi {
      let mid = lo + ((hi - lo) >> 1)
      if self.rx_alias_extra[mid].0 < rx_alias {
        lo = mid + 1
      } else {
        hi = mid
      }
    }
    self.rx_alias_extra.insert(lo, (rx_alias, track_id))
  }
  true
}

///|
fn PeerState::unbind_rx_alias(self : PeerState, rx_alias : UInt64) -> Unit {
  if rx_alias < fast_rx_alias_slots.to_uint64() {
    if self.rx_alias_fast.length() != 0 {
      self.rx_alias_fast[rx_alias.to_int()] = TrackId::invalid()
    }
  } else {
    for i = 0; i < self.rx_alias_extra.length(); i = i + 1 {
      if self.rx_alias_extra[i].0 == rx_alias {
        ignore(self.rx_alias_extra.remove(i))
        break
      }
    }
  }
  for i = 0; i < self.published_bindings.length(); i = i + 1 {
    if self.published_bindings[i].0 == rx_alias {
      ignore(self.published_bindings.remove(i))
      break
    }
  }
  let mut k = 0
  while k < self.rx_subgroups.length() {
    if self.rx_subgroups[k].track_alias == rx_alias {
      ignore(self.rx_subgroups.remove(k))
    } else {
      k += 1
    }
  }
}

///|
/// Hash-free $O(1)$ / bounded binary-search lookup on the media hot path (zero `Map` access).
fn PeerState::lookup_rx_track(self : PeerState, rx_alias : UInt64) -> TrackId {
  if rx_alias < fast_rx_alias_slots.to_uint64() {
    if self.rx_alias_fast.length() == 0 {
      return TrackId::invalid()
    }
    return self.rx_alias_fast[rx_alias.to_int()]
  }
  let mut lo = 0
  let mut hi = self.rx_alias_extra.length()
  while lo < hi {
    let mid = lo + ((hi - lo) >> 1)
    let cur = self.rx_alias_extra[mid]
    if cur.0 == rx_alias {
      return cur.1
    } else if cur.0 < rx_alias {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  TrackId::invalid()
}

///|
fn PeerState::upsert_rx_subgroup(self : PeerState, ctx : RxSubgroupCtx) -> Unit {
  for i = 0; i < self.rx_subgroups.length(); i = i + 1 {
    let c = self.rx_subgroups[i]
    if c.track_alias == ctx.track_alias &&
      c.group_id == ctx.group_id &&
      c.subgroup_id == ctx.subgroup_id &&
      c.is_first_obj_mode == ctx.is_first_obj_mode &&
      (
        !ctx.is_first_obj_mode ||
        (ctx.stream_id != 0UL && c.stream_id == ctx.stream_id)
      ) {
      self.rx_subgroups[i] = ctx
      return
    }
  }
  if self.rx_subgroups.length() >= max_active_rx_subgroups_per_peer {
    let mut evict_idx = 0
    for i = 0; i < self.rx_subgroups.length(); i = i + 1 {
      if self.rx_subgroups[i].has_seen_obj {
        evict_idx = i
        break
      }
    }
    ignore(self.rx_subgroups.remove(evict_idx))
  }
  self.rx_subgroups.push(ctx)
}

///|
fn PeerState::find_rx_subgroup_idx(
  self : PeerState,
  track_alias : UInt64,
  group_id : UInt64,
  subgroup_id : UInt64,
) -> Int32 {
  for i = 0; i < self.rx_subgroups.length(); i = i + 1 {
    let c = self.rx_subgroups[i]
    if !c.is_first_obj_mode &&
      c.track_alias == track_alias &&
      c.group_id == group_id &&
      c.subgroup_id == subgroup_id {
      return i
    }
  }
  -1
}

///|
fn PeerState::find_pending_first_obj_subgroup_idx(
  self : PeerState,
  stream_id : UInt64,
  track_alias : UInt64,
  group_id : UInt64,
) -> Int32 {
  for i = 0; i < self.rx_subgroups.length(); i = i + 1 {
    let c = self.rx_subgroups[i]
    if c.is_first_obj_mode &&
      c.stream_id == stream_id &&
      !c.has_seen_obj &&
      c.track_alias == track_alias &&
      c.group_id == group_id {
      return i
    }
  }
  -1
}
