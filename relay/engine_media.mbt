///|
fn scan_loc_fast_meta(props : BytesView) -> @loc.LocFastMeta {
  if props.length() == 0 {
    return @loc.LocFastMeta::empty()
  }
  @loc.parse_loc_properties(props) catch {
    _ => @loc.LocFastMeta::empty()
  }
}

///|
/// Register upstream `SubgroupHeader` metadata so `FIRST_OBJECT` and `END_OF_GROUP` bits
/// transfer verbatim even when the first object has a nonzero ID.
/// Supply the same unidirectional stream ID on chunks, FIN and reset. Zero
/// denotes ordered, untagged input (it cannot be a QUIC unidirectional ID).
pub fn RelayEngine::on_subgroup_header(
  self : RelayEngine,
  pub_peer : PeerId,
  hdr : @wire.SubgroupHeader,
  stream_id~ : UInt64 = 0UL,
) -> Unit {
  guard self.peers.get(pub_peer.key) is Some(peer_state) else { return }
  let tid = peer_state.lookup_rx_track(hdr.track_alias)
  if tid.is_valid() {
    if self.tracks.get(tid.key) is Some(hub) &&
      (!hub.publisher_bound || hub.publisher_peer != pub_peer) {
      return
    }
  }
  let is_first_obj_mode = hdr.subgroup_id_mode == @wire.FirstObjectId
  let prev_idx = if is_first_obj_mode {
    -1
  } else {
    peer_state.find_rx_subgroup_idx(
      hdr.track_alias,
      hdr.group_id,
      hdr.subgroup_id,
    )
  }
  let switched_upstream_stream = !is_first_obj_mode &&
    (
      (prev_idx >= 0 && peer_state.rx_subgroups[prev_idx].has_seen_obj) ||
      !hdr.first_object
    )
  peer_state.upsert_rx_subgroup({
    stream_id,
    track_alias: hdr.track_alias,
    group_id: hdr.group_id,
    subgroup_id: hdr.subgroup_id,
    is_first_obj_mode,
    first_object_flag: hdr.first_object,
    end_of_group_flag: hdr.end_of_group,
    has_seen_obj: false,
    cur_object_id: 0UL,
    cur_meta: @loc.LocFastMeta::empty(),
  })
  // §11.3.2: Even if QUIC reorders a new continuation Subgroup stream ahead of the old stream's
  // RESET_STREAM, never splice objects from a different upstream Subgroup stream onto an open
  // downstream stream!
  if switched_upstream_stream &&
    tid.is_valid() &&
    self.tracks.get(tid.key) is Some(hub) {
    for i = 0; i < hub.subs.length(); i = i + 1 {
      let sub = hub.subs[i]
      if self.peers.get(sub.peer_id.key) is Some(sp) {
        sp.pacer.notify_subgroup_gap(
          { req_id: sub.req_id, track: tid, },
          hdr.group_id,
          hdr.subgroup_id,
        )
      }
    }
  }
}

///|
/// Allow the next NEW_GROUP_REQUEST to retry if upstream dispatch failed.
/// Pass the original action received by `on_upstream`. Matching by identity
/// protects a later request for the same group from a stale failure.
pub fn RelayEngine::reject_new_group(
  self : RelayEngine,
  action : UpstreamAction,
) -> Unit {
  if action is RequestNewGroupUpstream(track_id~, ..) &&
    self.tracks.get(track_id.key) is Some(hub) &&
    hub.outstanding_new_group_req is Some(pending) &&
    physical_equal(pending, action) {
    hub.outstanding_new_group_req = None
  }
}

///|
fn RelayEngine::dispatch_object_piece(
  self : RelayEngine,
  tid : TrackId,
  hub : TrackHub,
  obj : FastObjectRef,
  now_ms : UInt64,
) -> Int32 {
  if obj.is_first_piece() {
    if obj.meta.is_live_audio() {
      self.apply_live_audio_hint(tid, hub)
    }
    if hub.kind == Video && obj.group_id > hub.latest_video_group {
      hub.latest_video_group = obj.group_id
    }
    hub.objects_in += 1UL
    self.total_objects_in += 1UL
    if hub.outstanding_new_group_req is Some(_) ||
      hub.prior_new_group is Some(_) {
      let prev_largest_g = match hub.cache.largest_location() {
        Some((g, _)) => g
        None => 0UL
      }
      if hub.cache.largest_location() is None || obj.group_id > prev_largest_g {
        hub.prior_new_group = None
        hub.outstanding_new_group_req = None
      }
    }
  }
  let plen64 = if obj.payload.length() > 0 {
    obj.payload.length().to_uint64()
  } else {
    0UL
  }
  hub.bytes_in += plen64
  self.total_bytes_in += plen64

  let will_cache = hub.cache.mode != Disabled &&
    hub.cache.cap_bytes > 0L &&
    obj.status == @wire.obj_status_normal &&
    obj.is_first_piece() &&
    obj.is_last_piece()
  let fan_obj : FastObjectRef = if will_cache || hub.subs.length() > 1 {
    let sp = materialize_shared_bytes(obj.payload)
    let sr : BytesView = if will_cache {
      materialize_shared_bytes(obj.raw_props)[:]
    } else {
      obj.raw_props
    }
    { ..obj, raw_props: sr, payload: sp[:], }
  } else {
    obj
  }

  ignore(hub.cache.insert(fan_obj))

  let eff_pub_prio = if fan_obj.default_priority {
    hub.default_priority
  } else {
    fan_obj.priority
  }
  let mut fanned = 0
  let subs = hub.subs
  for i = 0; i < subs.length(); i = i + 1 {
    let sub = subs[i]
    let sub_key : SubKey = { req_id: sub.req_id, track: tid, }
    let rf_rejected = if fan_obj.is_first_piece() {
      sub.range_filter is Some(rf) &&
      !rf.matches_object(
        fan_obj.subgroup_id,
        fan_obj.object_id,
        eff_pub_prio,
        fan_obj.raw_props,
      )
    } else if sub.range_filter is Some(_) {
      match self.peers.get(sub.peer_id.key) {
        Some(sp) =>
          !sp.pacer.has_active_multi_chunk(
            sub_key,
            fan_obj.group_id,
            fan_obj.subgroup_id,
            fan_obj.object_id,
          )
        None => true
      }
    } else {
      false
    }
    if sub.paused ||
      sub.sfu_congestion_paused ||
      rf_rejected ||
      !sub.range.matches(fan_obj.group_id, fan_obj.object_id) {
      // §11.3.2: If an open Subgroup stream omits an object due to pause or narrowed filter,
      // notify the pacer so resumption resets and opens a fresh Subgroup stream!
      if fan_obj.is_first_piece() &&
        fan_obj.delivery == @wire.Subgroup &&
        self.peers.get(sub.peer_id.key) is Some(sp) {
        sp.pacer.notify_subgroup_gap(
          sub_key,
          fan_obj.group_id,
          fan_obj.subgroup_id,
        )
      }
      continue
    }
    if self.peers.get(sub.peer_id.key) is Some(sub_peer) &&
      !sub_peer.control_only {
      let route : SubRoute = {
        sub: sub_key,
        tx_alias: sub.tx_alias,
        kind: hub.kind,
        sub_priority: sub.sub_priority,
        pub_priority: eff_pub_prio,
        group_order: sub.group_order,
        delivery_timeout_ms: sub.delivery_timeout_ms,
      }
      let outcome = sub_peer.pacer.enqueue_routed(fan_obj, route, now_ms)
      if outcome == Enqueued && fan_obj.is_first_piece() {
        fanned += 1
      }
    }
  }
  if fanned > 0 {
    hub.objects_fanned_out += fanned.to_uint64()
    self.total_objects_fanned_out += fanned.to_uint64()
  }
  fanned
}

///|
/// Direct hot-path entry point accepting a pre-resolved `#valtype FastObjectRef`.
pub fn RelayEngine::on_fast_object(
  self : RelayEngine,
  obj : FastObjectRef,
  now_ms : UInt64,
) -> Int32 {
  guard self.tracks.get(obj.track_id.key) is Some(hub) else { return 0 }
  if hub.muted {
    return 0
  }
  self.dispatch_object_piece(obj.track_id, hub, obj, now_ms)
}

///|
/// Streaming zero-copy hot-path entry point wired straight to `MoqtSession::on_uni_stream_data`
/// and `MoqtSession::on_datagram`. Never reassembles payloads in Relay; forwards each chunk
/// straight through `PeerPacer`.
pub fn RelayEngine::on_object_chunk(
  self : RelayEngine,
  pub_peer : PeerId,
  chunk : @wire.ObjectChunk,
  now_ms : UInt64,
  stream_id~ : UInt64 = 0UL,
  on_ingested~ : (@wire.FullTrackName, FastObjectRef) -> Unit = (_, _) => (),
) -> Int32 {
  guard self.peers.get(pub_peer.key) is Some(peer_state) else { return 0 }
  let tid = peer_state.lookup_rx_track(chunk.track_alias)
  if !tid.is_valid() {
    return 0
  }
  guard self.tracks.get(tid.key) is Some(hub) else { return 0 }
  if !hub.publisher_bound || hub.publisher_peer != pub_peer || hub.muted {
    return 0
  }

  let is_first = chunk.is_first()
  let mut sg_first_obj = is_first && chunk.object_id == 0UL
  let mut sg_eog = false
  let mut meta = @loc.LocFastMeta::empty()

  if chunk.delivery == @wire.Subgroup {
    let cidx = peer_state.find_rx_subgroup_idx(
      chunk.track_alias,
      chunk.group_id,
      chunk.subgroup_id,
    )
    if is_first {
      meta = scan_loc_fast_meta(chunk.properties)
      if cidx >= 0 &&
        !peer_state.rx_subgroups[cidx].has_seen_obj &&
        peer_state.rx_subgroups[cidx].stream_id == stream_id {
        let prev = peer_state.rx_subgroups[cidx]
        sg_first_obj = prev.first_object_flag
        sg_eog = prev.end_of_group_flag
        peer_state.rx_subgroups[cidx] = {
          ..prev,
          has_seen_obj: true,
          cur_object_id: chunk.object_id,
          cur_meta: meta,
        }
      } else {
        // Check if this first object resolves a pending `FirstObjectId`-mode `SubgroupHeader`
        // whose `subgroup_id` was still 0 at header arrival time (e.g. first `object_id = K > 0`).
        let pidx = peer_state.find_pending_first_obj_subgroup_idx(
          stream_id,
          chunk.track_alias,
          chunk.group_id,
        )
        if pidx >= 0 {
          let pending = peer_state.rx_subgroups.remove(pidx)
          let existing_idx = peer_state.find_rx_subgroup_idx(
            chunk.track_alias,
            chunk.group_id,
            chunk.subgroup_id,
          )
          let switched = (
              existing_idx >= 0 &&
              peer_state.rx_subgroups[existing_idx].has_seen_obj
            ) ||
            !pending.first_object_flag
          if switched {
            for i = 0; i < hub.subs.length(); i = i + 1 {
              let sub = hub.subs[i]
              if self.peers.get(sub.peer_id.key) is Some(sp) {
                sp.pacer.notify_subgroup_gap(
                  { req_id: sub.req_id, track: tid, },
                  chunk.group_id,
                  chunk.subgroup_id,
                )
              }
            }
          }
          sg_first_obj = pending.first_object_flag
          sg_eog = pending.end_of_group_flag
          peer_state.upsert_rx_subgroup({
            track_alias: chunk.track_alias,
            group_id: chunk.group_id,
            subgroup_id: chunk.subgroup_id,
            is_first_obj_mode: false,
            stream_id,
            first_object_flag: pending.first_object_flag,
            end_of_group_flag: pending.end_of_group_flag,
            has_seen_obj: true,
            cur_object_id: chunk.object_id,
            cur_meta: meta,
          })
        } else if cidx >= 0 {
          let prev = peer_state.rx_subgroups[cidx]
          sg_first_obj = false
          sg_eog = prev.end_of_group_flag
          peer_state.rx_subgroups[cidx] = {
            ..prev,
            has_seen_obj: true,
            cur_object_id: chunk.object_id,
            cur_meta: meta,
          }
        } else {
          // Implicit first object on subgroup when `on_subgroup_header` was not called separately.
          sg_first_obj = true
          peer_state.upsert_rx_subgroup({
            track_alias: chunk.track_alias,
            group_id: chunk.group_id,
            subgroup_id: chunk.subgroup_id,
            is_first_obj_mode: false,
            stream_id,
            first_object_flag: true,
            end_of_group_flag: chunk.end_of_group,
            has_seen_obj: true,
            cur_object_id: chunk.object_id,
            cur_meta: meta,
          })
        }
      }
    } else {
      // A rejected head (for example, a publication over its rate limit)
      // must never leave an orphan tail in accounting, SFU or fan-out.
      guard cidx >= 0 &&
        peer_state.rx_subgroups[cidx].has_seen_obj &&
        peer_state.rx_subgroups[cidx].stream_id == stream_id &&
        peer_state.rx_subgroups[cidx].cur_object_id == chunk.object_id else {
        return 0
      }
      meta = peer_state.rx_subgroups[cidx].cur_meta
      sg_eog = peer_state.rx_subgroups[cidx].end_of_group_flag
    }
  } else {
    sg_eog = chunk.end_of_group
    if is_first {
      meta = scan_loc_fast_meta(chunk.properties)
    }
  }

  let obj : FastObjectRef = {
    track_id: tid,
    delivery: chunk.delivery,
    group_id: chunk.group_id,
    subgroup_id: chunk.subgroup_id,
    object_id: chunk.object_id,
    priority: chunk.priority,
    default_priority: chunk.default_priority,
    status: chunk.status,
    subgroup_first_object: sg_first_obj,
    subgroup_end_of_group: sg_eog,
    meta,
    raw_props: chunk.properties,
    payload_len: chunk.payload_len,
    offset: chunk.offset,
    payload: chunk.data,
    arrival_ms: now_ms,
  }
  on_ingested(hub.full_name, obj)
  self.dispatch_object_piece(tid, hub, obj, now_ms)
}

///|
/// An unresolved FirstObjectId header owns no downstream subgroup yet.
/// In particular its reset must not abort an unrelated active subgroup zero.
fn PeerState::retire_rx_subgroup(
  self : PeerState,
  stream_id : UInt64,
  track_alias : UInt64,
  group_id : UInt64,
  subgroup_id : UInt64,
) -> Bool {
  let idx = self.find_rx_subgroup_idx(track_alias, group_id, subgroup_id)
  if idx >= 0 &&
    (stream_id == 0UL || self.rx_subgroups[idx].stream_id == stream_id) {
    ignore(self.rx_subgroups.remove(idx))
    return true
  }
  let pending = self.find_pending_first_obj_subgroup_idx(
    stream_id, track_alias, group_id,
  )
  if pending >= 0 && (stream_id != 0UL || subgroup_id == 0UL) {
    ignore(self.rx_subgroups.remove(pending))
    return false
  }
  // An older stream can finish after its replacement has taken over.
  idx < 0
}

///|
/// Propagate upstream Subgroup `FIN` (`MoqtSession::SubgroupFinished`) to `TrackCache` AND
/// every subscribed `PeerPacer` so downstream Subgroup streams receive FIN and free stream slots!
pub fn RelayEngine::on_subgroup_finished(
  self : RelayEngine,
  pub_peer : PeerId,
  track_alias : UInt64,
  group_id : UInt64,
  end_of_group : Bool,
  subgroup_id~ : UInt64 = 0UL,
  stream_id~ : UInt64 = 0UL,
  now_ms~ : UInt64 = 0UL,
) -> Unit {
  guard self.peers.get(pub_peer.key) is Some(peer_state) else { return }
  guard peer_state.retire_rx_subgroup(
    stream_id, track_alias, group_id, subgroup_id,
  ) else {
    return
  }
  let tid = peer_state.lookup_rx_track(track_alias)
  if !tid.is_valid() {
    return
  }
  guard self.tracks.get(tid.key) is Some(hub) else { return }
  if !hub.publisher_bound || hub.publisher_peer != pub_peer {
    return
  }
  if end_of_group {
    hub.cache.mark_group_complete(group_id)
  }
  for i = 0; i < hub.subs.length(); i = i + 1 {
    let sub = hub.subs[i]
    if self.peers.get(sub.peer_id.key) is Some(sp) {
      sp.pacer.finish_subgroup(
        { req_id: sub.req_id, track: tid, },
        group_id,
        subgroup_id,
        now_ms,
      )
    }
  }
}

///|
/// Propagate an upstream Subgroup `RESET_STREAM` to `TrackCache` (aborting any partial cache
/// entry) and to every subscribed downstream `PeerPacer` (§11.3.2).
pub fn RelayEngine::on_upstream_stream_reset(
  self : RelayEngine,
  pub_peer : PeerId,
  track_alias : UInt64,
  group_id : UInt64,
  subgroup_id : UInt64,
  stream_id~ : UInt64 = 0UL,
  code~ : UInt64 = @wire.reset_delivery_timeout,
) -> Unit {
  guard self.peers.get(pub_peer.key) is Some(peer_state) else { return }
  guard peer_state.retire_rx_subgroup(
    stream_id, track_alias, group_id, subgroup_id,
  ) else {
    return
  }
  let tid = peer_state.lookup_rx_track(track_alias)
  if !tid.is_valid() {
    return
  }
  guard self.tracks.get(tid.key) is Some(hub) else { return }
  if !hub.publisher_bound || hub.publisher_peer != pub_peer {
    return
  }
  hub.cache.abort_subgroup(group_id, subgroup_id)
  for i = 0; i < hub.subs.length(); i = i + 1 {
    let sub = hub.subs[i]
    if self.peers.get(sub.peer_id.key) is Some(sp) {
      sp.pacer.abort_subgroup(
        { req_id: sub.req_id, track: tid, },
        group_id,
        subgroup_id,
        code,
      )
    }
  }
}

///|
fn RelayEngine::pump_peer_replays(
  self : RelayEngine,
  peer : PeerId,
  p : PeerState,
  now_ms : UInt64,
) -> Unit {
  for i = 0; i < p.subs.length(); i = i + 1 {
    if p.staged_replay_subs <= 0 {
      break
    }
    let tid = p.subs[i].track_id
    let rid = p.subs[i].req_id
    if self.tracks.get(tid.key) is Some(hub) {
      for j = 0; j < hub.subs.length(); j = j + 1 {
        let b = hub.subs[j]
        if b.peer_id == peer &&
          b.req_id == rid &&
          !b.paused &&
          !b.sfu_congestion_paused &&
          b.staged_head < b.staged_replays.length() {
          ignore(pump_staged_replays(tid, hub.kind, hub.cache, b, p, now_ms))
          break
        }
      }
    }
  }
}

///|
/// Zero-closure, strictly zero-allocation hot-path pull of the next wire action for `peer`.
///
/// **Lifetime contract**: `SendSubgroupObject.prefix` and `SendDatagram` borrow `peer`'s internal
/// `PeerPacer` scratch buffer and remain valid only until the next `poll_peer_next` / `drain_peer`
/// call on the same `peer`.
pub fn RelayEngine::poll_peer_next(
  self : RelayEngine,
  peer : PeerId,
  now_ms : UInt64,
) -> PacerOp {
  guard self.peers.get(peer.key) is Some(p) else { return Idle }
  if p.staged_replay_subs > 0 &&
    p.pacer.queued_bytes() * 2 <= p.pacer.max_pending_bytes {
    self.pump_peer_replays(peer, p, now_ms)
  }
  p.pacer.poll_next(now_ms)
}

///|
/// Metadata for the most recent object emitted on a live pacer stream.
/// `is_delta` requires explicit dependent video marking on a normal picture.
/// `auxiliary_event` excludes the E2EE key-rotation and system control tracks.
/// `is_keyframe` denotes an independent base-layer picture. A newer such
/// picture has left the pacer when `newer_keyframe` is true, but delivery
/// has not necessarily been acknowledged by the transport.
#valtype
#derive(Eq, Debug)
pub(all) enum PeerStreamInfo {
  Missing
  Media(
    sub~ : SubKey,
    kind~ : TrackKind,
    group_id~ : UInt64,
    object_id~ : UInt64,
    is_keyframe~ : Bool,
    is_delta~ : Bool,
    temporal_id~ : Byte,
    auxiliary_event~ : Bool,
    newer_keyframe~ : Bool,
    pub_priority~ : Byte,
    arrival_ms~ : UInt64,
    delivery_timeout_ms~ : UInt64,
    last_piece~ : Bool,
  )
}

///|
/// Look up a stream returned by `poll_peer_next`. Stream IDs are local to
/// each peer. A rotated, evicted or fully released stream returns `Missing`.
pub fn RelayEngine::peer_stream_info(
  self : RelayEngine,
  peer : PeerId,
  stream_id : UInt64,
) -> PeerStreamInfo {
  guard self.peers.get(peer.key) is Some(p) else { return Missing }
  for st in p.pacer.streams {
    if st.stream_id == stream_id && st.has_prev_oid {
      return Media(
        sub=st.sub,
        kind=st.kind,
        group_id=st.group_id,
        object_id=st.prev_sent_oid,
        is_keyframe=st.prev_keyframe,
        is_delta=st.prev_delta,
        temporal_id=st.prev_temporal_id,
        auxiliary_event=st.kind == Data &&
          self.tracks.get(st.sub.track.key) is Some(hub) &&
          !is_system_lunacast_namespace(hub.full_name.track_ns) &&
          auxiliary_event_name(hub.full_name.name),
        newer_keyframe=st.kind == Video &&
          st.wm.last_emitted_keyframe_group > st.group_id,
        pub_priority=st.prev_priority,
        arrival_ms=st.prev_arrival_ms,
        delivery_timeout_ms=st.delivery_timeout_ms,
        last_piece=st.prev_last_piece,
      )
    }
  }
  Missing
}

///|
/// Changes when a subscription update alters a live stream's delivery
/// timeout. Compare for equality only, once per peer before draining.
pub fn RelayEngine::peer_delivery_revision(
  self : RelayEngine,
  peer : PeerId,
) -> UInt64 {
  guard self.peers.get(peer.key) is Some(p) else { return 0UL }
  p.pacer.delivery_revision
}

///|
/// Drain a queued 0-byte `ResetStream` for `peer` even while token-bucket rate-capped,
/// proactively shedding stale video frames/groups when `now_ms` is provided so rate limits drop
/// frames immediately instead of stalling until the 128 KiB buffer ceiling.
pub fn RelayEngine::poll_peer_reset_only(
  self : RelayEngine,
  peer : PeerId,
  now_ms? : UInt64,
) -> PacerOp {
  guard self.peers.get(peer.key) is Some(p) else { return Idle }
  p.pacer.poll_reset_only(now_ms?)
}

///|
/// Callback-based batch drain wrapper over `poll_peer_next`.
pub fn RelayEngine::drain_peer(
  self : RelayEngine,
  peer : PeerId,
  now_ms : UInt64,
  max_ops : Int32,
  on_op : (PacerOp) -> Unit,
) -> Int32 {
  guard self.peers.get(peer.key) is Some(p) else { return 0 }
  let mut emitted = 0
  while emitted < max_ops {
    if p.staged_replay_subs > 0 &&
      p.pacer.queued_bytes() * 2 <= p.pacer.max_pending_bytes {
      self.pump_peer_replays(peer, p, now_ms)
    }
    match p.pacer.poll_next(now_ms) {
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
pub fn RelayEngine::on_peer_stream_acked(
  self : RelayEngine,
  peer : PeerId,
  stream_id : UInt64,
  acked_bytes : Int32,
) -> Unit {
  guard self.peers.get(peer.key) is Some(p) else { return }
  p.pacer.on_stream_acked(stream_id, acked_bytes)
}

///|
pub fn RelayEngine::on_peer_stream_evicted(
  self : RelayEngine,
  peer : PeerId,
  stream_id : UInt64,
) -> Unit {
  guard self.peers.get(peer.key) is Some(p) else { return }
  p.pacer.on_stream_evicted(stream_id)
}

///|
/// Coalesce expired keyframe prefixes across subscribers. The next group
/// supersedes the request, and recovery is limited to once per 500 ms per
/// publication. Use the same deduplication as subscriber NEW_GROUP_REQUEST.
pub fn RelayEngine::poll_keyframe_recovery(
  self : RelayEngine,
  now_ms : UInt64,
) -> UpstreamAction? {
  while !self.expired_keys.is_empty() {
    guard self.expired_keys.keys().next() is Some(tid) else { break }
    let gid = self.expired_keys[tid]
    self.expired_keys.remove(tid)
    guard self.tracks.get(tid.key) is Some(hub) &&
      hub.kind == Video &&
      hub.publisher_bound &&
      !hub.muted &&
      hub.latest_video_group == gid &&
      gid != 0xFFFF_FFFF_FFFF_FFFFUL else {
      continue
    }
    if hub.last_recovery is Some((prev, at)) &&
      (gid <= prev || now_ms < at || now_ms - at < 500UL) {
      continue
    }
    let mut action = None
    maybe_forward_new_group_request(tid, hub, gid + 1UL, a => action = Some(a))
    if action is Some(_) {
      hub.last_recovery = Some((gid, now_ms))
      return action
    }
  }
  None
}
