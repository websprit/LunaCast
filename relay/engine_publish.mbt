///|
/// Handle `PUBLISH_NAMESPACE`: rejects `[b"."]` and per-peer namespace flood.
pub fn RelayEngine::publish_namespace(
  self : RelayEngine,
  peer : PeerId,
  prefix : @wire.TrackNamespace,
  on_notify : (NamespaceNotify) -> Unit,
) -> Bool {
  if @wire.is_reserved_dot_namespace(prefix) {
    return false
  }
  guard self.peers.get(peer.key) is Some(p) else { return false }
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
  if @wire.is_reserved_dot_namespace(prefix) {
    return false
  }
  guard self.peers.get(peer.key) is Some(p) else { return false }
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
  if @wire.is_reserved_dot_namespace(prefix) {
    return Rejected(
      code=@wire.req_err_does_not_exist,
      reason="reserved '.' namespace is forbidden",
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
  // Validate parameters upfront using shared strict parser.
  guard validate_and_parse_params(
      params,
      b'\x80',
      Descending,
      ObjLocation::none(),
      allow_group_order=true,
    )
    is Ok(_) else {
    return ProtocolError(
      code=@wire.err_invalid_parameter,
      reason="invalid SUBSCRIBE_TRACKS parameter",
    )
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
    spawned_req_ids: [],
  }
  self.sub_tracks.push(entry)

  // Immediately bind all currently live published tracks under `prefix`.
  let matching_tracks : Array[@wire.FullTrackName] = []
  self.tracks.each(fn(_, hub) {
    if hub.publisher_bound &&
      hub.publisher_peer != peer &&
      namespace_has_prefix(hub.full_name.track_ns, prefix) {
      matching_tracks.push(hub.full_name)
    }
  })
  let mut total_replayed = 0
  for i = 0; i < matching_tracks.length(); i = i + 1 {
    let tr = matching_tracks[i]
    let sub_req_id = p.alloc_local_sub_req_id()
    if self.subscribe(peer, sub_req_id, tr, params~, now_ms~)
      is Ok(tx_alias~, largest~, late_join_objects~, ..) {
      entry.spawned_req_ids.push(sub_req_id)
      total_replayed += late_join_objects
      on_downstream(
        InitiatePublish(
          peer~,
          subscribe_tracks_req_id=request_id,
          sub_req_id~,
          track=tr,
          tx_alias~,
          largest~,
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
  kind~ : TrackKind = Video,
  default_priority~ : Byte = b'\x80',
  default_group_order~ : GroupOrder = Descending,
  cache_mode? : CacheMode,
  cache_cap_bytes? : Int32,
  now_ms~ : UInt64 = 0UL,
  on_downstream~ : (DownstreamControl) -> Unit = fn(_) { () },
) -> TrackId? {
  if @wire.is_reserved_dot_namespace(track.track_ns) {
    return None
  }
  guard self.peers.get(peer.key) is Some(pub_state) else { return None }
  guard self.get_or_create_track(
      track, kind, default_priority, default_group_order, cache_mode, cache_cap_bytes,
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
  if !pub_state.bind_rx_alias(
      rx_alias,
      tid,
      self.config.max_published_tracks_per_peer,
    ) {
    self.maybe_gc_track(tid)
    return None
  }
  guard self.tracks.get(tid.key) is Some(hub) else { return None }
  let was_bound = hub.publisher_bound
  let old_pub = hub.publisher_peer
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
  hub.publisher_peer = peer
  hub.publisher_bound = true
  if old_pub != peer || !was_bound {
    // Clear stale group watermarks on existing subscribers so a fresh publisher starting at
    // Group 0 is never dropped as `DroppedStaleGroup`!
    for i = 0; i < hub.subs.length(); i = i + 1 {
      if self.peers.get(hub.subs[i].peer_id.key) is Some(sp) {
        sp.pacer.reset_track_watermarks(tid)
      }
    }
  }

  // Auto-subscribe any active `SUBSCRIBE_TRACKS` watchers matching `track.track_ns`.
  if !was_bound {
    for i = 0; i < self.sub_tracks.length(); i = i + 1 {
      let st = self.sub_tracks[i]
      if st.peer_id != peer &&
        namespace_has_prefix(track.track_ns, st.prefix) &&
        self.peers.get(st.peer_id.key) is Some(sp) {
        let sub_req_id = sp.alloc_local_sub_req_id()
        if self.subscribe(
            st.peer_id,
            sub_req_id,
            track,
            params=st.params,
            now_ms~,
          )
          is Ok(tx_alias~, largest~, ..) {
          st.spawned_req_ids.push(sub_req_id)
          on_downstream(
            InitiatePublish(
              peer=st.peer_id,
              subscribe_tracks_req_id=st.req_id,
              sub_req_id~,
              track~,
              tx_alias~,
              largest~,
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
