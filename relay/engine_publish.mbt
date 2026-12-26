///|
fn is_forbidden_relay_namespace(ns : @wire.TrackNamespace) -> Bool {
  @wire.is_reserved_dot_namespace(ns) || @wire.is_reserved_session_namespace(ns)
}

///|
fn is_system_lunacast_namespace(ns : @wire.TrackNamespace) -> Bool {
  ns.parts.length() >= 2 && ns.parts[0] == b"lunacast" && ns.parts[1] == b"v1"
}

///|
/// Filter `SUBSCRIBE_TRACKS` parameters forwarded on derived `PUBLISH` messages (§3.5.2).
fn filter_subscribe_tracks_publish_params(
  params : Array[@wire.MessageParam],
) -> (Array[@wire.MessageParam], Bool) {
  let out : Array[@wire.MessageParam] = []
  let mut include_props = true
  for p in params {
    if p.ptype == @wire.param_include_properties && p.value is @wire.U8(b'\x00') {
      include_props = false
    } else if p.ptype != @wire.param_authorization_token &&
      p.ptype != @wire.param_track_property_filter &&
      p.ptype != @wire.param_rendezvous_timeout &&
      p.ptype != @wire.param_new_group_request &&
      p.ptype != @wire.param_include_properties {
      out.push(p)
    }
  }
  (out, include_props)
}

///|
/// Apply standard MOQT Track Properties (§10) onto `hub` and its `TrackCache`.
fn apply_track_properties(
  hub : TrackHub,
  props : Array[@wire.KeyValuePair],
) -> Unit {
  hub.track_properties = props.copy()
  hub.dynamic_groups = false
  hub.cache.set_max_cache_duration_ms(0UL)
  for p in props {
    match p {
      IntPair(k, v) =>
        if k == @wire.prop_max_cache_duration {
          hub.cache.set_max_cache_duration_ms(v)
        } else if k == @wire.prop_default_pub_priority && v <= 255UL {
          hub.default_priority = v.to_byte()
        } else if k == @wire.prop_default_pub_group_order {
          if v == 1UL {
            hub.default_group_order = Ascending
          } else if v == 2UL {
            hub.default_group_order = Descending
          }
        } else if k == @wire.prop_dynamic_groups {
          hub.dynamic_groups = v == 1UL
        }
      _ => ()
    }
  }
}

///|
/// Handle `PUBLISH_NAMESPACE`: rejects `[b"."]` / `[b".session"]` and per-peer namespace flood.
pub fn RelayEngine::publish_namespace(
  self : RelayEngine,
  peer : PeerId,
  prefix : @wire.TrackNamespace,
  on_notify : (NamespaceNotify) -> Unit,
) -> Bool {
  if is_forbidden_relay_namespace(prefix) {
    return false
  }
  guard self.peers.get(peer.key) is Some(p) else { return false }
  if !p.is_internal &&
    (prefix.parts.is_empty() || is_system_lunacast_namespace(prefix)) {
    return false
  }
  if p.ns_entries >= self.config.max_namespaces_per_peer {
    return false
  }
  if !self.ns_trie.register_publisher(prefix, peer) {
    return false
  }
  p.ns_entries += 1
  self.ns_trie.match_subscribers(prefix, fn(sub, suffix) {
    if !sub.is_subscribe_tracks && sub.peer != peer {
      on_notify(Announced(peer=sub.peer, request_id=sub.request_id, suffix~))
    }
  })
  true
}

///|
pub fn RelayEngine::unpublish_namespace(
  self : RelayEngine,
  peer : PeerId,
  prefix : @wire.TrackNamespace,
  on_notify : (NamespaceNotify) -> Unit,
) -> Bool {
  if !self.ns_trie.unregister_publisher(prefix, peer) {
    return false
  }
  if self.peers.get(peer.key) is Some(p) && p.ns_entries > 0 {
    p.ns_entries -= 1
  }
  self.ns_trie.match_subscribers(prefix, fn(sub, suffix) {
    if !sub.is_subscribe_tracks && sub.peer != peer {
      on_notify(Done(peer=sub.peer, request_id=sub.request_id, suffix~))
    }
  })
  true
}

///|
/// Handle `SUBSCRIBE_NAMESPACE` (`0x50`): rejects `[b"."]` and emits existing matching suffixes.
pub fn RelayEngine::subscribe_namespace(
  self : RelayEngine,
  peer : PeerId,
  request_id : UInt64,
  prefix : @wire.TrackNamespace,
  on_notify : (NamespaceNotify) -> Unit,
) -> Bool {
  if is_forbidden_relay_namespace(prefix) {
    return false
  }
  guard self.peers.get(peer.key) is Some(p) else { return false }
  if !p.is_internal &&
    (prefix.parts.is_empty() || is_system_lunacast_namespace(prefix)) {
    return false
  }
  if p.ns_entries >= self.config.max_namespaces_per_peer {
    return false
  }
  if !self.ns_trie.register_subscriber(
      prefix,
      peer,
      request_id,
      is_subscribe_tracks=false,
    ) {
    return false
  }
  p.ns_entries += 1
  self.ns_trie.each_published_under(prefix, fn(suffix, pub_peer) {
    if pub_peer != peer {
      on_notify(Announced(peer~, request_id~, suffix~))
    }
  })
  true
}

///|
pub fn RelayEngine::unsubscribe_namespace(
  self : RelayEngine,
  peer : PeerId,
  request_id : UInt64,
  prefix : @wire.TrackNamespace,
) -> Bool {
  let ok = self.ns_trie.unregister_subscriber(prefix, peer, request_id)
  if ok && self.peers.get(peer.key) is Some(p) && p.ns_entries > 0 {
    p.ns_entries -= 1
  }
  ok
}

///|
/// Handle `SUBSCRIBE_TRACKS (0x51)` (`draft-23` §9.17): registers prefix watcher, auto-subscribes
/// to all currently published tracks matching `prefix`, and emits `InitiatePublish` carrying
/// `subscribe_tracks_req_id` (`0x36`). Future matching tracks auto-trigger `InitiatePublish` too.
pub fn RelayEngine::subscribe_tracks(
  self : RelayEngine,
  peer : PeerId,
  request_id : UInt64,
  prefix : @wire.TrackNamespace,
  params~ : Array[@wire.MessageParam] = [],
  now_ms~ : UInt64 = 0UL,
  on_downstream~ : (DownstreamControl) -> Unit = fn(_) { () },
) -> SubscribeResult {
  if is_forbidden_relay_namespace(prefix) {
    return Rejected(
      code=@wire.req_err_does_not_exist,
      reason="reserved namespace is forbidden",
    )
  }
  guard self.peers.get(peer.key) is Some(p) else {
    return Rejected(code=@wire.req_err_internal_error, reason="unknown peer")
  }
  if p.ns_entries >= self.config.max_namespaces_per_peer {
    return Rejected(
      code=@wire.req_err_excessive_load,
      reason="per-peer namespace cap reached",
    )
  }
  // Validate parameters upfront using shared strict parser (including `TRACK_PROPERTY_FILTER 0x29`).
  let parsed_st = match
    validate_and_parse_params(
      params,
      b'\x80',
      Descending,
      ObjLocation::none(),
      max_filter_ranges=self.config.max_filter_ranges,
      allow_group_order=true,
      allow_track_prop=true,
    ) {
    Ok(v) => v
    Err(code) =>
      return if code == @wire.req_err_invalid_filter ||
        code == @wire.req_err_invalid_range {
        Rejected(code~, reason="invalid SUBSCRIBE_TRACKS filter")
      } else {
        ProtocolError(code~, reason="invalid SUBSCRIBE_TRACKS parameter")
      }
  }
  if !self.ns_trie.register_subscriber(
      prefix,
      peer,
      request_id,
      is_subscribe_tracks=true,
    ) {
    return ProtocolError(
      code=@wire.err_invalid_request_id,
      reason="duplicate SUBSCRIBE_TRACKS request",
    )
  }
  p.ns_entries += 1
  let entry : SubTracksEntry = {
    peer_id: peer,
    req_id: request_id,
    prefix,
    params,
    track_filter: parsed_st.range_filter,
    spawned_req_ids: [],
  }
  self.sub_tracks.push(entry)

  // Immediately bind all currently live published tracks under `prefix` matching `0x29` filter.
  let matching_tracks : Array[(@wire.FullTrackName, Array[@wire.KeyValuePair])] = []
  self.tracks.each(fn(_, hub) {
    let prop_ok = match entry.track_filter {
      Some(rf) => rf.matches_track_properties(hub.track_properties)
      None => true
    }
    if hub.publisher_bound &&
      hub.publisher_peer != peer &&
      namespace_has_prefix(hub.full_name.track_ns, prefix) &&
      prop_ok {
      matching_tracks.push((hub.full_name, hub.track_properties.copy()))
    }
  })
  let (base_fwd_params, include_props) = filter_subscribe_tracks_publish_params(
    params,
  )
  let mut total_replayed = 0
  for i = 0; i < matching_tracks.length(); i = i + 1 {
    let (tr, raw_tprops) = matching_tracks[i]
    let tr_fwd_params = project_subscribe_tracks_params_for_track(
      base_fwd_params,
      entry.track_filter,
      raw_tprops,
    )
    let sub_req_id = p.alloc_local_sub_req_id()
    if self.subscribe(peer, sub_req_id, tr, params=tr_fwd_params, now_ms~)
      is Ok(track_id=tid, tx_alias~, largest~, late_join_objects~, ..) {
      entry.spawned_req_ids.push(sub_req_id)
      total_replayed += late_join_objects
      let tprops = if include_props { self.track_properties(tid) } else { [] }
      on_downstream(
        InitiatePublish(
          peer~,
          subscribe_tracks_req_id=request_id,
          sub_req_id~,
          track=tr,
          tx_alias~,
          largest~,
          params=tr_fwd_params,
          track_properties=tprops,
        ),
      )
    }
  }
  Ok(
    track_id=TrackId::invalid(),
    tx_alias=0UL,
    largest=None,
    late_join_objects=total_replayed,
    upstream_deduped=true,
  )
}

///|
pub fn RelayEngine::unsubscribe_tracks(
  self : RelayEngine,
  peer : PeerId,
  request_id : UInt64,
  on_upstream~ : (UpstreamAction) -> Unit = fn(_) { () },
) -> Bool {
  for i = 0; i < self.sub_tracks.length(); i = i + 1 {
    let e = self.sub_tracks[i]
    if e.peer_id == peer && e.req_id == request_id {
      ignore(self.sub_tracks.remove(i))
      ignore(self.unsubscribe_namespace(peer, request_id, e.prefix))
      for j = 0; j < e.spawned_req_ids.length(); j = j + 1 {
        ignore(self.unsubscribe(peer, e.spawned_req_ids[j], on_upstream~))
      }
      return true
    }
  }
  false
}

///|
/// Register a publisher (`PUBLISH` or confirmed upstream `SUBSCRIBE_OK`) for `track`.
/// Resets stale subscriber group watermarks when a new publisher rebinds from Group 0 and
/// triggers `InitiatePublish` for any matching `SUBSCRIBE_TRACKS` watchers.
pub fn RelayEngine::register_publisher(
  self : RelayEngine,
  peer : PeerId,
  track : @wire.FullTrackName,
  rx_alias : UInt64,
  kind~ : TrackKind = default_track_kind(track),
  default_priority~ : Byte = b'\x80',
  default_group_order~ : GroupOrder = Descending,
  track_properties~ : Array[@wire.KeyValuePair] = [],
  cache_mode? : CacheMode,
  cache_cap_bytes? : Int32,
  now_ms~ : UInt64 = 0UL,
  allow_replace~ : Bool = true,
  on_downstream~ : (DownstreamControl) -> Unit = fn(_) { () },
) -> TrackId? {
  if is_forbidden_relay_namespace(track.track_ns) {
    return None
  }
  if @wire.find_unsupported_mandatory_track_property(track_properties[:])
    is Some(_) {
    return None
  }
  guard self.peers.get(peer.key) is Some(pub_state) else { return None }
  if !pub_state.is_internal && is_system_lunacast_namespace(track.track_ns) {
    return None
  }
  let (eff_kind, eff_cache_mode) = publication_policy(
    track, kind, cache_mode, track_properties,
  )
  guard self.get_or_create_track(
      track, eff_kind, default_priority, default_group_order, eff_cache_mode, cache_cap_bytes,
    )
    is Some(tid) else {
    return None
  }
  // If `rx_alias` was previously bound to a DIFFERENT track on `pub_state`, cleanly terminate
  // the old publication first so the orphaned track does not leak `publisher_bound = true`.
  let prev_tid = pub_state.lookup_rx_track(rx_alias)
  if prev_tid.is_valid() && prev_tid != tid {
    pub_state.unbind_rx_alias(rx_alias)
    self.terminate_track_publication(
      prev_tid, peer, @wire.pub_done_track_ended, b"alias rebound", on_downstream,
    )
  }
  let max_pub = if pub_state.is_internal {
    self.config.max_tracks
  } else {
    self.config.max_published_tracks_per_peer
  }
  if !pub_state.bind_rx_alias(rx_alias, tid, max_pub) {
    self.maybe_gc_track(tid)
    return None
  }
  guard self.tracks.get(tid.key) is Some(hub) else { return None }
  let was_bound = hub.publisher_bound
  let old_pub = hub.publisher_peer
  if !allow_replace &&
    was_bound &&
    old_pub.is_valid() &&
    old_pub != peer &&
    self.peers.contains(old_pub.key) {
    pub_state.unbind_rx_alias(rx_alias)
    return None
  }
  // Detach stale rx_alias entries on any displaced publisher peer so it cannot linger.
  if was_bound &&
    old_pub.is_valid() &&
    old_pub != peer &&
    self.peers.get(old_pub.key) is Some(old_state) {
    let stale_aliases : Array[UInt64] = []
    for i = 0; i < old_state.published_bindings.length(); i = i + 1 {
      if old_state.published_bindings[i].1 == tid {
        stale_aliases.push(old_state.published_bindings[i].0)
      }
    }
    for i = 0; i < stale_aliases.length(); i = i + 1 {
      old_state.unbind_rx_alias(stale_aliases[i])
    }
  }
  // Commit the policy only once this publisher is authorized to replace the
  // previous one. A subscriber may have created this hub before PUBLISH.
  self.configure_track_cache(
    tid, hub, eff_kind, eff_cache_mode, cache_cap_bytes,
  )
  hub.default_priority = default_priority
  hub.default_group_order = default_group_order
  hub.publisher_peer = peer
  hub.publisher_bound = true
  hub.upstream_paused = false
  apply_track_properties(hub, track_properties)
  if old_pub != peer || !was_bound {
    hub.prior_new_group = None
    hub.outstanding_new_group_req = None
    self.expired_keys.remove(tid)
    hub.latest_video_group = 0UL
    hub.last_recovery = None
    // A live publisher swap can restart group numbering at zero. Unlike
    // cache eviction, it invalidates even the largest advertised location.
    if was_bound {
      hub.upstream_largest = None
      hub.cache.clear()
      hub.cache.largest = ObjLocation::none()
    }
    // Clear stale group watermarks on existing subscribers so a fresh publisher starting at
    // Group 0 is never dropped as `DroppedStaleGroup`!
    for i = 0; i < hub.subs.length(); i = i + 1 {
      let binding = hub.subs[i]
      if self.peers.get(binding.peer_id.key) is Some(sp) {
        if was_bound {
          if binding.staged_head < binding.staged_replays.length() &&
            sp.staged_replay_subs > 0 {
            sp.staged_replay_subs -= 1
          }
          binding.staged_replays.clear()
          binding.staged_head = 0
          sp.pacer.discard_subscription_media({
            req_id: binding.req_id,
            track: tid,
          })
        }
        sp.pacer.reset_track_watermarks(tid)
      }
    }
  }

  // Auto-subscribe any active `SUBSCRIBE_TRACKS` watchers matching `track.track_ns` and `0x29`.
  if !was_bound {
    for i = 0; i < self.sub_tracks.length(); i = i + 1 {
      let st = self.sub_tracks[i]
      let prop_ok = match st.track_filter {
        Some(rf) => rf.matches_track_properties(hub.track_properties)
        None => true
      }
      if st.peer_id != peer &&
        namespace_has_prefix(track.track_ns, st.prefix) &&
        prop_ok &&
        self.peers.get(st.peer_id.key) is Some(sp) {
        let (base_fwd_params, include_props) = filter_subscribe_tracks_publish_params(
          st.params,
        )
        let fwd_params = project_subscribe_tracks_params_for_track(
          base_fwd_params,
          st.track_filter,
          hub.track_properties,
        )
        let sub_req_id = sp.alloc_local_sub_req_id()
        if self.subscribe(
            st.peer_id,
            sub_req_id,
            track,
            params=fwd_params,
            now_ms~,
          )
          is Ok(tx_alias~, largest~, ..) {
          st.spawned_req_ids.push(sub_req_id)
          let tprops = if include_props {
            hub.track_properties.copy()
          } else {
            []
          }
          on_downstream(
            InitiatePublish(
              peer=st.peer_id,
              subscribe_tracks_req_id=st.req_id,
              sub_req_id~,
              track~,
              tx_alias~,
              largest~,
              params=fwd_params,
              track_properties=tprops,
            ),
          )
        }
      }
    }
  }
  Some(tid)
}

///|
/// Unbind a publisher `rx_alias` and emit `PUBLISH_DONE` (with exact `stream_count`, §9.9)
/// to all downstream subscribers of that track.
pub fn RelayEngine::unregister_publisher(
  self : RelayEngine,
  peer : PeerId,
  rx_alias : UInt64,
  status_code~ : UInt64 = @wire.pub_done_track_ended,
  reason~ : Bytes = b"",
  on_downstream~ : (DownstreamControl) -> Unit = fn(_) { () },
) -> Unit {
  guard self.peers.get(peer.key) is Some(pub_state) else { return }
  let tid = pub_state.lookup_rx_track(rx_alias)
  pub_state.unbind_rx_alias(rx_alias)
  if tid.is_valid() {
    self.terminate_track_publication(
      tid, peer, status_code, reason, on_downstream,
    )
  }
}

///|
fn RelayEngine::terminate_track_publication(
  self : RelayEngine,
  tid : TrackId,
  pub_peer : PeerId,
  status_code : UInt64,
  reason : Bytes,
  on_downstream : (DownstreamControl) -> Unit,
) -> Unit {
  guard self.tracks.get(tid.key) is Some(hub) else { return }
  if hub.publisher_peer != pub_peer {
    return
  }
  hub.publisher_peer = PeerId::invalid()
  hub.publisher_bound = false
  hub.upstream_subscribed = false

  // Emit PUBLISH_DONE with exact per-subscription `stream_count` and detach subscribers cleanly.
  while !hub.subs.is_empty() {
    let b = hub.subs.remove(hub.subs.length() - 1)
    let sub_key : SubKey = { req_id: b.req_id, track: tid, }
    let mut stream_count = 0UL
    if self.peers.get(b.peer_id.key) is Some(sp) {
      if b.staged_head < b.staged_replays.length() && sp.staged_replay_subs > 0 {
        sp.staged_replay_subs -= 1
      }
      stream_count = sp.pacer.clear_subscription(sub_key)
      for i = 0; i < sp.subs.length(); i = i + 1 {
        if sp.subs[i].req_id == b.req_id && sp.subs[i].track_id == tid {
          ignore(sp.subs.remove(i))
          break
        }
      }
    }
    on_downstream(
      PublishDone(
        peer=b.peer_id,
        req_id=b.req_id,
        status_code~,
        stream_count~,
        reason~,
      ),
    )
  }
  self.maybe_gc_track(tid)
}

///|
/// Move a pending SUBSCRIBE to another namespace owner. The caller opens
/// the replacement stream synchronously and must not re-enter the relay.
/// On failure the old stream remains authoritative. Publication still
/// requires the normal per-track authorization and registration on OK.
///
/// ```mbt test
/// test {
///   let engine = @relay.RelayEngine::new()
///   let gone = @relay.TrackId::invalid()
///   assert_false(
///     engine.retry_pending_pull(gone, @relay.PeerId::invalid(), [], _ => true),
///   )
/// }
/// ```
pub fn RelayEngine::retry_pending_pull(
  self : RelayEngine,
  id : TrackId,
  previous : PeerId,
  tried : Array[PeerId],
  try_open : (PeerId) -> Bool,
) -> Bool {
  guard self.tracks.get(id.key) is Some(hub) &&
    !hub.publisher_bound &&
    hub.upstream_subscribed &&
    hub.publisher_peer == previous &&
    !hub.subs.is_empty() else {
    return false
  }
  let ns = hub.full_name.track_ns
  for candidate in self.ns_trie.match_publishers(ns) {
    guard candidate != previous &&
      !tried.contains(candidate) &&
      self.peers.get(candidate.key) is Some(p) &&
      (p.is_internal || !is_system_lunacast_namespace(ns)) else {
      continue
    }
    if hub.subs.any(s => s.peer_id == candidate) {
      continue
    }
    if try_open(candidate) {
      hub.publisher_peer = candidate
      return true
    }
  }
  false
}
