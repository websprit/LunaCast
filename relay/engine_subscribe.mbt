///|
/// Parsed subscription parameter bundle shared by `SUBSCRIBE`, `SUBSCRIBE_TRACKS`, and `REQUEST_UPDATE`.
priv struct ParsedSubParams {
  sub_priority : Byte
  group_order : GroupOrder
  raw_filter : @wire.LocationFilter
  range : ResolvedRange
  range_filter : CompiledFilterSet?
  paused : Bool
  delivery_timeout_ms : UInt64
  filter_updated : Bool
  has_fill_params : Bool
  new_group_request : UInt64?
}

///|
/// Strict `draft-23` §9.19 parameter parser: `SUBSCRIBER_PRIORITY`, `GROUP_ORDER`, and `PAUSED`
/// MUST carry `U8` values (rejecting wire-illegal `VarInt` encodings).
fn validate_and_parse_params(
  params : Array[@wire.MessageParam],
  init_priority : Byte,
  init_order : GroupOrder,
  largest : ObjLocation,
  init_paused~ : Bool = false,
  init_timeout_ms~ : UInt64 = 0UL,
  init_raw_filter~ : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_none,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  },
  init_range~ : ResolvedRange = ResolvedRange::all(),
  init_range_filter~ : CompiledFilterSet? = None,
  max_filter_ranges~ : Int32 = 0,
  allow_group_order~ : Bool = true,
  allow_track_prop~ : Bool = false,
  allow_range_remove~ : Bool = false,
) -> Result[ParsedSubParams, UInt64] {
  let mut sub_priority = init_priority
  let mut group_order = init_order
  let mut paused = init_paused
  let mut obj_timeout = 0UL
  let mut sg_timeout = 0UL
  let mut has_timeout_param = false
  let mut raw_filter = init_raw_filter
  let mut range = init_range
  let mut filter_updated = false
  let mut has_fill_params = false
  let mut new_group_request : UInt64? = None

  for i = 0; i < params.length(); i = i + 1 {
    let p = params[i]
    if p.ptype == @wire.param_subscriber_priority {
      match p.value {
        @wire.U8(v) => sub_priority = v
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_group_order {
      if !allow_group_order {
        // §5.1: group order of an existing subscription cannot be changed.
        return Err(@wire.err_invalid_parameter)
      }
      match p.value {
        @wire.U8(v) =>
          match GroupOrder::from_byte(v) {
            Some(ord) => group_order = ord
            None => return Err(@wire.err_invalid_parameter)
          }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_paused {
      match p.value {
        @wire.U8(v) =>
          if v == b'\x00' {
            paused = false
          } else if v == b'\x01' {
            paused = true
          } else {
            return Err(@wire.err_invalid_parameter)
          }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_location_filter {
      match p.value {
        @wire.LocFilter(lf) =>
          match resolve_location_filter(lf, largest) {
            Some(r) => {
              raw_filter = lf
              range = r
              filter_updated = true
            }
            None =>
              return Err(
                if lf.filter_type > @wire.loc_filter_next_object {
                  @wire.err_invalid_parameter
                } else {
                  @wire.req_err_invalid_range
                },
              )
          }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_object_delivery_timeout {
      match p.value {
        @wire.VarInt(ms) => {
          obj_timeout = ms
          has_timeout_param = true
        }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_subgroup_delivery_timeout {
      match p.value {
        @wire.VarInt(ms) => {
          sg_timeout = ms
          has_timeout_param = true
        }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_include_properties {
      match p.value {
        @wire.U8(b'\x00') | @wire.U8(b'\x01') => ()
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_fill_parameters {
      match p.value {
        @wire.Nested(_) => has_fill_params = true
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_new_group_request {
      match p.value {
        @wire.VarInt(v) => new_group_request = Some(v)
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if @wire.is_range_filter_param(p.ptype) {
      // Validated and compiled below via `compile_or_update_range_filters`.
      ()
    }
  }

  let (range_filter, rf_updated) = match
    compile_or_update_range_filters(
      params,
      init_range_filter,
      max_filter_ranges,
      allow_track_prop~,
      allow_remove=allow_range_remove,
    ) {
    Ok(v) => v
    Err(code) => return Err(code)
  }
  if has_fill_params {
    if validate_fill_range_filters(params, range_filter, max_filter_ranges)
      is Err(code) {
      return Err(code)
    }
  }
  if rf_updated {
    filter_updated = true
  }

  let delivery_timeout_ms = if has_timeout_param {
    if obj_timeout > 0UL && sg_timeout > 0UL {
      if obj_timeout < sg_timeout {
        obj_timeout
      } else {
        sg_timeout
      }
    } else if obj_timeout > 0UL {
      obj_timeout
    } else {
      sg_timeout
    }
  } else {
    init_timeout_ms
  }

  Ok({
    sub_priority,
    group_order,
    raw_filter,
    range,
    range_filter,
    paused,
    delivery_timeout_ms,
    filter_updated,
    has_fill_params,
    new_group_request,
  })
}

///|
/// Deduplicated `NEW_GROUP_REQUEST (0x32)` upstream propagation (§9.19.19).
fn maybe_forward_new_group_request(
  tid : TrackId,
  hub : TrackHub,
  req_group : UInt64,
  on_upstream : (UpstreamAction) -> Unit,
) -> Unit {
  if !hub.dynamic_groups || !hub.publisher_peer.is_valid() {
    return
  }
  let largest_group = match hub.cache.largest_location() {
    Some((cg, _)) =>
      match hub.upstream_largest {
        Some((ug, _)) if ug > cg => ug
        _ => cg
      }
    None =>
      match hub.upstream_largest {
        Some((ug, _)) => ug
        None => 0UL
      }
  }
  let has_largest = hub.cache.largest_location() is Some(_) ||
    hub.upstream_largest is Some(_)
  if req_group != 0UL && has_largest && req_group <= largest_group {
    return
  }
  let eff_req = if req_group == 0UL && has_largest {
    largest_group + 1UL
  } else {
    req_group
  }
  // The callback rejects failed sends synchronously. If the previous attempt
  // survived, retain just its group so a failed higher request cannot erase it.
  if hub.outstanding_new_group_req
    is Some(RequestNewGroupUpstream(requested_group=pending, ..)) {
    if pending >= eff_req {
      return
    }
    hub.prior_new_group = Some(pending)
  } else if hub.prior_new_group is Some(prior) && prior >= eff_req {
    return
  }
  let action : UpstreamAction = RequestNewGroupUpstream(
    peer=hub.publisher_peer,
    track_id=tid,
    track=hub.full_name,
    requested_group=eff_req,
  )
  hub.outstanding_new_group_req = Some(action)
  on_upstream(action)
}

///|
/// Push staged late-join slices for `binding` while keeping `PeerPacer` below half pending cap
/// so even `200 KiB..1 MiB` cached keyframes replay with 0 drops inside the 128 KiB peer ceiling.
fn pump_staged_replays(
  tid : TrackId,
  kind : TrackKind,
  cache : TrackCache,
  binding : SubBinding,
  sub_peer : PeerState,
  now_ms : UInt64,
) -> Int32 {
  let mut pushed_objects = 0
  let half_cap = sub_peer.pacer.max_pending_bytes / 2
  let sub_key : SubKey = { req_id: binding.req_id, track: tid, }
  let route : SubRoute = {
    sub: sub_key,
    tx_alias: binding.tx_alias,
    kind,
    sub_priority: binding.sub_priority,
    pub_priority: b'\x80',
    group_order: binding.group_order,
    delivery_timeout_ms: binding.delivery_timeout_ms,
  }
  while binding.staged_head < binding.staged_replays.length() {
    if sub_peer.pacer.queued_bytes() > half_cap {
      break
    }
    let sr = binding.staged_replays[binding.staged_head]
    let total = sr.payload.length()
    let rem = total - sr.next_offset
    let take = if rem <= late_join_slice_bytes {
      rem
    } else {
      late_join_slice_bytes
    }
    let off = sr.next_offset
    let piece = sr.payload[off:off + take]
    let fast_obj : FastObjectRef = {
      track_id: tid,
      delivery: @wire.Subgroup,
      group_id: sr.group_id,
      subgroup_id: sr.subgroup_id,
      object_id: sr.object_id,
      priority: sr.priority,
      default_priority: false,
      status: @wire.obj_status_normal,
      subgroup_first_object: off == 0 && sr.subgroup_first_object,
      subgroup_end_of_group: false,
      meta: sr.meta,
      raw_props: if off == 0 {
        sr.raw_props[:]
      } else {
        b""[:]
      },
      payload_len: total,
      offset: off,
      payload: piece,
      arrival_ms: now_ms,
    }
    let item_route = { ..route, pub_priority: sr.priority, }
    if sub_peer.pacer.enqueue_routed(fast_obj, item_route, now_ms) != Enqueued {
      break
    }
    if off == 0 {
      pushed_objects += 1
    }
    sr.next_offset += take
    if sr.next_offset >= total {
      let finished_gid = sr.group_id
      let finished_sgid = sr.subgroup_id
      binding.staged_head += 1
      let more_in_same_sg = binding.staged_head <
        binding.staged_replays.length() &&
        binding.staged_replays[binding.staged_head].group_id == finished_gid &&
        binding.staged_replays[binding.staged_head].subgroup_id == finished_sgid
      if !more_in_same_sg && cache.is_group_complete(finished_gid) {
        sub_peer.pacer.finish_subgroup(
          sub_key, finished_gid, finished_sgid, now_ms,
        )
      }
      if binding.staged_head >= binding.staged_replays.length() {
        binding.staged_replays.clear()
        binding.staged_head = 0
        if sub_peer.staged_replay_subs > 0 {
          sub_peer.staged_replay_subs -= 1
        }
      }
    }
  }
  pushed_objects
}

///|
/// Ensure an upstream `SUBSCRIBE` is active when at least one non-paused subscriber exists.
fn RelayEngine::sync_upstream_subscription(
  self : RelayEngine,
  tid : TrackId,
  hub : TrackHub,
  exclude_peer : PeerId,
  preferred_filter : @wire.LocationFilter,
  on_upstream : (UpstreamAction) -> Unit,
) -> Bool {
  let mut has_active_sub = false
  for i = 0; i < hub.subs.length(); i = i + 1 {
    if !hub.subs[i].paused && !hub.subs[i].sfu_congestion_paused {
      has_active_sub = true
      break
    }
  }
  if !has_active_sub {
    return false
  }
  if hub.publisher_bound || hub.upstream_subscribed {
    return true
  }
  let upstream = if hub.publisher_peer.is_valid() {
    hub.publisher_peer
  } else {
    self.find_upstream_publisher(hub.full_name.track_ns, exclude_peer)
  }
  if upstream.is_valid() {
    hub.publisher_peer = upstream
    hub.upstream_subscribed = true
    on_upstream(
      SubscribeUpstream(
        peer=upstream,
        track_id=tid,
        track=hub.full_name,
        filter=preferred_filter,
      ),
    )
  }
  false
}

///|
/// Subscribe `peer` to `track` with automatic upstream aggregation, `PAUSED=1` lazy pull,
/// and instant Late-Join (`KeyframeOnly` or `Windowed` multi-group replay, streaming `> 128 KiB`
/// cached keyframes without drops).
pub fn RelayEngine::subscribe(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  track : @wire.FullTrackName,
  params~ : Array[@wire.MessageParam] = [],
  now_ms~ : UInt64 = 0UL,
  kind_hint~ : TrackKind = default_track_kind(track),
  on_upstream~ : (UpstreamAction) -> Unit = fn(_) { () },
) -> SubscribeResult {
  if is_forbidden_relay_namespace(track.track_ns) {
    return Rejected(
      code=@wire.req_err_does_not_exist,
      reason="reserved namespace is forbidden",
    )
  }
  guard self.peers.get(peer.key) is Some(sub_peer) else {
    return Rejected(code=@wire.req_err_internal_error, reason="unknown peer")
  }
  if sub_peer.subs.length() >= self.config.max_subs_per_peer {
    return Rejected(
      code=@wire.req_err_excessive_load,
      reason="per-peer subscription cap reached",
    )
  }
  for i = 0; i < sub_peer.subs.length(); i = i + 1 {
    if sub_peer.subs[i].req_id == req_id {
      return ProtocolError(
        code=@wire.err_invalid_request_id,
        reason="duplicate subscription request id",
      )
    }
  }

  let existing_tid = self.find_track(track)
  let pre_largest = match existing_tid {
    Some(id) =>
      match self.tracks.get(id.key) {
        Some(h) => {
          let c_loc = h.cache.largest_obj()
          match h.upstream_largest {
            Some((ug, uo)) =>
              if !c_loc.present ||
                ug > c_loc.group ||
                (ug == c_loc.group && uo > c_loc.object) {
                ObjLocation::some(ug, uo)
              } else {
                c_loc
              }
            None => c_loc
          }
        }
        None => ObjLocation::none()
      }
    None => ObjLocation::none()
  }
  let def_order = match existing_tid {
    Some(id) =>
      match self.tracks.get(id.key) {
        Some(h) => h.default_group_order
        None => Descending
      }
    None => Descending
  }

  // §9.19: Always validate parameters BEFORE checking track existence so invalid parameters
  // or invalid location ranges fail immediately instead of hanging under `RENDEZVOUS_TIMEOUT`!
  let parsed = match
    validate_and_parse_params(
      params,
      b'\x80',
      def_order,
      pre_largest,
      max_filter_ranges=self.config.max_filter_ranges,
      allow_group_order=true,
    ) {
    Ok(v) => v
    Err(code) =>
      return if code == @wire.req_err_invalid_range ||
        code == @wire.req_err_invalid_filter {
        Rejected(code~, reason="invalid SUBSCRIBE range or filter")
      } else {
        ProtocolError(code~, reason="invalid SUBSCRIBE parameter")
      }
  }

  let mut matched_upstream = PeerId::invalid()
  if existing_tid is None {
    matched_upstream = self.find_upstream_publisher(track.track_ns, peer)
    if !matched_upstream.is_valid() {
      return Rejected(
        code=@wire.req_err_does_not_exist,
        reason="no publisher for track namespace",
      )
    }
  }

  let tid = match existing_tid {
    Some(id) => id
    None =>
      match
        self.get_or_create_track(
          track,
          kind_hint,
          b'\x80',
          Descending,
          None,
          None,
        ) {
        Some(id) => id
        None =>
          return Rejected(
            code=@wire.req_err_excessive_load,
            reason="worker track cap reached",
          )
      }
  }
  guard self.tracks.get(tid.key) is Some(hub) else {
    return Rejected(
      code=@wire.req_err_internal_error,
      reason="missing track hub",
    )
  }
  if !hub.publisher_peer.is_valid() && matched_upstream.is_valid() {
    hub.publisher_peer = matched_upstream
  }

  let had_active = hub.publisher_bound ||
    hub.upstream_subscribed ||
    !hub.subs.is_empty()
  let tx_alias = sub_peer.next_tx_alias
  sub_peer.next_tx_alias += 1UL
  let binding : SubBinding = {
    peer_id: peer,
    req_id,
    tx_alias,
    sub_priority: parsed.sub_priority,
    group_order: parsed.group_order,
    raw_filter: parsed.raw_filter,
    range: parsed.range,
    range_filter: parsed.range_filter,
    paused: parsed.paused,
    sfu_congestion_paused: false,
    delivery_timeout_ms: parsed.delivery_timeout_ms,
    staged_replays: [],
    staged_head: 0,
  }
  hub.subs.push(binding)
  sub_peer.subs.push({ req_id, track_id: tid, })

  // Upstream aggregation: only pull when !paused, and deduplicate across multiple viewers.
  let mut upstream_deduped = false
  if !parsed.paused {
    if had_active && (hub.publisher_bound || hub.upstream_subscribed) {
      upstream_deduped = true
      self.upstream_dedup_hits += 1UL
    } else {
      let already = self.sync_upstream_subscription(
        tid,
        hub,
        peer,
        parsed.raw_filter,
        on_upstream,
      )
      if already && had_active {
        upstream_deduped = true
        self.upstream_dedup_hits += 1UL
      }
    }
    if parsed.new_group_request is Some(ngr) {
      maybe_forward_new_group_request(tid, hub, ngr, on_upstream)
    }
  }

  // Late-Join cache replay (skipped when subscriber explicitly uses `FILL_PARAMETERS (0x23)`
  // so objects are delivered once on the standard Fill Fetch Stream per `draft-23` §3.4).
  let mut late_join = 0
  if !parsed.paused && !parsed.has_fill_params && hub.cache.group_count() > 0 {
    let sub_key : SubKey = { req_id, track: tid, }
    let route : SubRoute = {
      sub: sub_key,
      tx_alias,
      kind: hub.kind,
      sub_priority: parsed.sub_priority,
      pub_priority: b'\x80',
      group_order: parsed.group_order,
      delivery_timeout_ms: parsed.delivery_timeout_ms,
    }
    let direct_sgs : Array[(UInt64, UInt64)] = []
    let replay_one = fn(cached : CachedObject) -> Unit {
      if !parsed.range.matches(cached.group_id, cached.object_id) {
        return
      }
      if parsed.range_filter is Some(rf) &&
        !rf.matches_object(
          cached.subgroup_id,
          cached.object_id,
          cached.priority,
          cached.raw_props[:],
        ) {
        return
      }
      if !cached.is_datagram &&
        (
          binding.staged_head < binding.staged_replays.length() ||
          cached.payload.length() > late_join_slice_bytes * 2
        ) {
        if binding.staged_head >= binding.staged_replays.length() {
          sub_peer.staged_replay_subs += 1
        }
        binding.staged_replays.push({
          group_id: cached.group_id,
          subgroup_id: cached.subgroup_id,
          object_id: cached.object_id,
          subgroup_first_object: cached.subgroup_first_object,
          priority: cached.priority,
          meta: cached.meta,
          raw_props: cached.raw_props,
          payload: cached.payload,
          next_offset: 0,
        })
      } else {
        let fast_obj : FastObjectRef = {
          track_id: tid,
          delivery: if cached.is_datagram {
            @wire.Datagram
          } else {
            @wire.Subgroup
          },
          group_id: cached.group_id,
          subgroup_id: cached.subgroup_id,
          object_id: cached.object_id,
          priority: cached.priority,
          default_priority: false,
          status: @wire.obj_status_normal,
          subgroup_first_object: cached.subgroup_first_object,
          subgroup_end_of_group: false,
          meta: cached.meta,
          raw_props: cached.raw_props[:],
          payload_len: cached.payload.length(),
          offset: 0,
          payload: cached.payload[:],
          arrival_ms: now_ms,
        }
        let r = { ..route, pub_priority: cached.priority, }
        if sub_peer.pacer.enqueue_routed(fast_obj, r, now_ms) == Enqueued {
          late_join += 1
          if !cached.is_datagram {
            let mut seen = false
            for k = 0; k < direct_sgs.length(); k = k + 1 {
              if direct_sgs[k].0 == cached.group_id &&
                direct_sgs[k].1 == cached.subgroup_id {
                seen = true
                break
              }
            }
            if !seen {
              direct_sgs.push((cached.group_id, cached.subgroup_id))
            }
          }
        }
      }
    }
    if hub.cache.mode() == Windowed {
      ignore(
        hub.cache.query_range(
          parsed.range,
          parsed.group_order == Descending,
          replay_one,
          now_ms~,
        ),
      )
    } else if hub.cache.has_keyframe() {
      ignore(hub.cache.each_latest_keyframe_group(replay_one, now_ms~))
    }
    // Close completed historical Subgroup streams that finished replaying directly.
    for k = 0; k < direct_sgs.length(); k = k + 1 {
      let (gid, sgid) = direct_sgs[k]
      if !hub.cache.is_group_complete(gid) {
        continue
      }
      let mut has_staged = false
      for m = binding.staged_head
          m < binding.staged_replays.length()
          m = m + 1 {
        if binding.staged_replays[m].group_id == gid &&
          binding.staged_replays[m].subgroup_id == sgid {
          has_staged = true
          break
        }
      }
      if !has_staged {
        sub_peer.pacer.finish_subgroup(sub_key, gid, sgid, now_ms)
      }
    }
    if binding.staged_head < binding.staged_replays.length() {
      late_join += pump_staged_replays(
        tid,
        hub.kind,
        hub.cache,
        binding,
        sub_peer,
        now_ms,
      )
    }
    if late_join > 0 {
      self.late_join_replays += 1UL
    }
  }

  let eff_largest = match (hub.cache.largest_location(), hub.upstream_largest) {
    (Some((cg, co)), Some((ug, uo))) =>
      if ug > cg || (ug == cg && uo > co) {
        Some((ug, uo))
      } else {
        Some((cg, co))
      }
    (Some(c), None) => Some(c)
    (None, Some(u)) => Some(u)
    (None, None) => None
  }
  Ok(
    track_id=tid,
    tx_alias~,
    largest=eff_largest,
    late_join_objects=late_join,
    upstream_deduped~,
  )
}

///|
/// Persist `LARGEST_OBJECT` learned from an upstream `SUBSCRIBE_OK` (§7.5) so subsequent
/// downstream subscribers observe an accurate largest location before new media arrives.
pub fn RelayEngine::record_upstream_largest(
  self : RelayEngine,
  tid : TrackId,
  group_id : UInt64,
  object_id : UInt64,
) -> Unit {
  guard self.tracks.get(tid.key) is Some(hub) else { return }
  match hub.upstream_largest {
    Some((g, o)) if g > group_id || (g == group_id && o >= object_id) => ()
    _ => hub.upstream_largest = Some((group_id, object_id))
  }
}

///|
/// Return `true` when `track` already has a confirmed, live upstream publisher (`publisher_bound`).
pub fn RelayEngine::is_publisher_bound(
  self : RelayEngine,
  track : @wire.FullTrackName,
) -> Bool {
  guard self.find_track(track) is Some(tid) else { return false }
  match self.tracks.get(tid.key) {
    Some(hub) => hub.publisher_bound
    None => false
  }
}

///|
/// Return `true` when at least one active downstream subscription remains on `track`.
pub fn RelayEngine::has_active_subs(
  self : RelayEngine,
  track : @wire.FullTrackName,
) -> Bool {
  guard self.find_track(track) is Some(tid) else { return false }
  match self.tracks.get(tid.key) {
    Some(hub) => !hub.subs.is_empty()
    None => false
  }
}

///|
/// Read-only zero-decode iteration over the latest cached keyframe group of `track`
/// (replaces creating a temporary peer + re-encoding/re-decoding MOQT streams for L2 cascade).
pub fn RelayEngine::for_each_cached_keyframe(
  self : RelayEngine,
  track : @wire.FullTrackName,
  now_ms~ : UInt64 = 0UL,
  f : (FastObjectRef) -> Unit,
) -> Int32 {
  guard self.find_track(track) is Some(tid) else { return 0 }
  guard self.tracks.get(tid.key) is Some(hub) else { return 0 }
  if !hub.cache.has_keyframe() {
    return 0
  }
  let mut count = 0
  ignore(
    hub.cache.each_latest_keyframe_group(
      fn(cached) {
        count += 1
        let fast_obj : FastObjectRef = {
          track_id: tid,
          delivery: if cached.is_datagram {
            @wire.Datagram
          } else {
            @wire.Subgroup
          },
          group_id: cached.group_id,
          subgroup_id: cached.subgroup_id,
          object_id: cached.object_id,
          priority: cached.priority,
          default_priority: false,
          status: @wire.obj_status_normal,
          subgroup_first_object: cached.subgroup_first_object,
          subgroup_end_of_group: false,
          meta: cached.meta,
          raw_props: cached.raw_props[:],
          payload_len: cached.payload.length(),
          offset: 0,
          payload: cached.payload[:],
          arrival_ms: now_ms,
        }
        f(fast_obj)
      },
      now_ms~,
    ),
  )
  count
}

///|
/// Apply `REQUEST_UPDATE` to an active subscription, enforcing strict `uint8` parameter typing,
/// lazy upstream pull on `PAUSED: 1 -> 0`, and §11.3.2 Subgroup stream reset on `PAUSED: 0 -> 1`.
pub fn RelayEngine::update_subscription(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  params : Array[@wire.MessageParam],
  on_upstream~ : (UpstreamAction) -> Unit = fn(_) { () },
) -> Bool {
  guard self.peers.get(peer.key) is Some(sub_peer) else { return false }
  let mut found_tid = TrackId::invalid()
  for i = 0; i < sub_peer.subs.length(); i = i + 1 {
    if sub_peer.subs[i].req_id == req_id {
      found_tid = sub_peer.subs[i].track_id
      break
    }
  }
  if !found_tid.is_valid() {
    return false
  }
  guard self.tracks.get(found_tid.key) is Some(hub) else { return false }
  for i = 0; i < hub.subs.length(); i = i + 1 {
    let b = hub.subs[i]
    if b.peer_id == peer && b.req_id == req_id {
      let parsed = match
        validate_and_parse_params(
          params,
          b.sub_priority,
          b.group_order,
          hub.cache.largest_obj(),
          init_paused=b.paused,
          init_timeout_ms=b.delivery_timeout_ms,
          init_raw_filter=b.raw_filter,
          init_range=b.range,
          init_range_filter=b.range_filter,
          max_filter_ranges=self.config.max_filter_ranges,
          allow_group_order=false,
          allow_range_remove=true,
        ) {
        Ok(v) => v
        Err(_) => return false
      }
      let was_paused = b.paused
      b.sub_priority = parsed.sub_priority
      b.paused = parsed.paused
      b.raw_filter = parsed.raw_filter
      b.range = parsed.range
      b.range_filter = parsed.range_filter
      b.delivery_timeout_ms = parsed.delivery_timeout_ms
      let sub_key : SubKey = { req_id, track: found_tid, }
      sub_peer.pacer.update_subscription_priority(
        sub_key,
        parsed.sub_priority,
        parsed.delivery_timeout_ms,
      )
      if was_paused && !parsed.paused {
        ignore(
          self.sync_upstream_subscription(
            found_tid,
            hub,
            peer,
            b.raw_filter,
            on_upstream,
          ),
        )
      }
      if !parsed.paused && parsed.new_group_request is Some(ngr) {
        maybe_forward_new_group_request(found_tid, hub, ngr, on_upstream)
      }
      if parsed.filter_updated && b.staged_head < b.staged_replays.length() {
        b.staged_replays.clear()
        b.staged_head = 0
        if sub_peer.staged_replay_subs > 0 {
          sub_peer.staged_replay_subs -= 1
        }
      }
      return true
    }
  }
  false
}

///|
/// Cancel one subscription cleanly without affecting any sibling subscription on the same track.
pub fn RelayEngine::unsubscribe(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  on_upstream~ : (UpstreamAction) -> Unit = fn(_) { () },
) -> Bool {
  guard self.peers.get(peer.key) is Some(sub_peer) else { return false }
  let mut ref_idx = -1
  for i = 0; i < sub_peer.subs.length(); i = i + 1 {
    if sub_peer.subs[i].req_id == req_id {
      ref_idx = i
      break
    }
  }
  if ref_idx < 0 {
    return false
  }
  let sub_ref = sub_peer.subs.remove(ref_idx)
  let tid = sub_ref.track_id
  ignore(sub_peer.pacer.clear_subscription({ req_id, track: tid, }))
  if self.tracks.get(tid.key) is Some(hub) {
    for i = 0; i < hub.subs.length(); i = i + 1 {
      if hub.subs[i].peer_id == peer && hub.subs[i].req_id == req_id {
        if hub.subs[i].staged_head < hub.subs[i].staged_replays.length() &&
          sub_peer.staged_replay_subs > 0 {
          sub_peer.staged_replay_subs -= 1
        }
        ignore(hub.subs.remove(i))
        break
      }
    }
    if hub.subs.is_empty() && hub.upstream_subscribed {
      let up = hub.publisher_peer
      hub.upstream_subscribed = false
      if !hub.publisher_bound {
        hub.publisher_peer = PeerId::invalid()
      }
      if up.is_valid() {
        on_upstream(
          UnsubscribeUpstream(peer=up, track_id=tid, track=hub.full_name),
        )
      }
    }
    self.maybe_gc_track(tid)
  }
  true
}

///|
/// Remove a disconnected peer, emitting `PUBLISH_DONE` to downstream subscribers of its tracks,
/// `UnsubscribeUpstream` for orphaned upstream pulls, and `NamespaceNotify::Done` for withdrawn
/// namespaces.
pub fn RelayEngine::remove_peer(
  self : RelayEngine,
  peer : PeerId,
  on_upstream~ : (UpstreamAction) -> Unit = fn(_) { () },
  on_notify~ : (NamespaceNotify) -> Unit = fn(_) { () },
  on_downstream~ : (DownstreamControl) -> Unit = fn(_) { () },
) -> Bool {
  guard self.peers.get(peer.key) is Some(p) else { return false }

  let mut st_i = 0
  while st_i < self.sub_tracks.length() {
    if self.sub_tracks[st_i].peer_id == peer {
      ignore(self.sub_tracks.remove(st_i))
    } else {
      st_i += 1
    }
  }

  self.ns_trie.remove_peer(peer, fn(full_prefix) {
    self.ns_trie.match_subscribers(full_prefix, fn(sub, suffix) {
      if !sub.is_subscribe_tracks && sub.peer != peer {
        on_notify(Done(peer=sub.peer, request_id=sub.request_id, suffix~))
      }
    })
  })

  while !p.subs.is_empty() {
    let req_id = p.subs[p.subs.length() - 1].req_id
    ignore(self.unsubscribe(peer, req_id, on_upstream~))
  }

  let pub_tids : Array[TrackId] = []
  for i = 0; i < p.published_bindings.length(); i = i + 1 {
    pub_tids.push(p.published_bindings[i].1)
  }
  p.published_bindings.clear()
  p.rx_alias_extra.clear()
  for i = 0; i < pub_tids.length(); i = i + 1 {
    self.terminate_track_publication(
      pub_tids[i],
      peer,
      @wire.pub_done_going_away,
      b"publisher disconnected",
      on_downstream,
    )
  }

  if p.is_internal && self.internal_peer_count > 0 {
    self.internal_peer_count -= 1
  }
  self.absorb_exited_peer_pacer(p)
  ignore(self.peers.remove(peer.key))
  true
}
