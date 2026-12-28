///|
/// Identity of the current live video path for a latency-sensitive
/// single-object FETCH. This only controls scheduling and sharing.
/// Authorization, cache lifetime and FETCH range checks still apply.
pub fn RelayEngine::video_repair_source(
  self : RelayEngine,
  peer : PeerId,
  track : @wire.FullTrackName,
  group_id : UInt64,
  object_id : UInt64,
) -> (TrackId, PeerId, UInt64)? {
  guard object_id != 0UL &&
    self.find_track(track) is Some(tid) &&
    self.tracks.get(tid.key) is Some(hub) &&
    !hub.muted &&
    hub.kind == Video &&
    hub.publisher_peer.is_valid() &&
    hub.publisher_peer != peer &&
    hub.cache.mode() != Disabled else {
    return None
  }
  for b in hub.subs {
    if b.peer_id == peer &&
      !b.paused &&
      !b.sfu_congestion_paused &&
      b.range_filter is None &&
      b.range.matches(group_id, object_id) {
      return Some((tid, hub.publisher_peer, b.req_id))
    }
  }
  None
}

///|
/// Relay inspection, server-side track mute enforcement, and DX discovery helpers (`relay/engine_query.mbt`).

///|
/// Enforce or lift server-side data-plane mute on `track` (survives track re-creation until unmuted).
pub fn RelayEngine::set_track_muted(
  self : RelayEngine,
  track : @wire.FullTrackName,
  muted : Bool,
) -> Unit {
  let tkey = encode_track_key(track)
  if muted {
    if !self.muted_tracks.contains(tkey) && self.muted_tracks.length() >= 4096 {
      let stale : Array[Bytes] = []
      for k, _ in self.muted_tracks {
        if !self.track_index.contains(k) {
          stale.push(k)
          if stale.length() >= 512 {
            break
          }
        }
      }
      if stale.is_empty() {
        for k, _ in self.muted_tracks {
          stale.push(k)
          break
        }
      }
      for k in stale {
        self.muted_tracks.remove(k)
      }
    }
    self.muted_tracks[tkey] = track
  } else {
    self.muted_tracks.remove(tkey)
  }
  if self.track_index.get(tkey) is Some(tid) &&
    self.tracks.get(tid.key) is Some(hub) {
    hub.muted = muted
    if muted {
      // Purge cached pre-mute keyframes and abort/reset any queued downstream streams immediately!
      hub.cache.clear()
      for sb in hub.subs {
        sb.staged_replays.clear()
        sb.staged_head = 0
        if self.peers.get(sb.peer_id.key) is Some(ps) {
          ignore(
            ps.pacer.clear_subscription(
              { req_id: sb.req_id, track: tid, },
              code=@wire.reset_delivery_timeout,
            ),
          )
        }
      }
    }
  }
}

///|
pub fn RelayEngine::is_track_muted(
  self : RelayEngine,
  track : @wire.FullTrackName,
) -> Bool {
  self.muted_tracks.contains(encode_track_key(track))
}

///|
/// Export all currently muted tracks (for L2 sibling resync after worker restart).
pub fn RelayEngine::export_muted_tracks(
  self : RelayEngine,
) -> Array[@wire.FullTrackName] {
  let out : Array[@wire.FullTrackName] = []
  for _, tr in self.muted_tracks {
    out.push(tr)
  }
  out
}

///|
/// List deduplicated announced track namespaces currently known to this `RelayEngine`
/// (from both active `TrackHub`s and `PUBLISH_NAMESPACE` trie entries), optionally filtered
/// by `prefix` (used by authenticated DX `GET /announced` endpoints).
pub fn RelayEngine::list_announced_namespaces(
  self : RelayEngine,
  prefix~ : @wire.TrackNamespace = { parts: [], },
) -> Array[@wire.TrackNamespace] {
  let out : Array[@wire.TrackNamespace] = []
  let push_unique = fn(ns : @wire.TrackNamespace) -> Unit {
    if !namespace_has_prefix(ns, prefix) {
      return
    }
    for existing in out {
      if existing == ns {
        return
      }
    }
    out.push(ns)
  }
  for _, tid in self.track_index {
    if self.tracks.get(tid.key) is Some(hub) &&
      (hub.publisher_bound || hub.publisher_peer.is_valid()) {
      push_unique(hub.full_name.track_ns)
    }
  }
  self.ns_trie.each_published_under(prefix, fn(suffix, _peer) {
    let full_parts : Array[Bytes] = Array(
      capacity=prefix.parts.length() + suffix.parts.length(),
    )
    for p in prefix.parts {
      full_parts.push(p)
    }
    for s in suffix.parts {
      full_parts.push(s)
    }
    push_unique({ parts: full_parts, })
  })
  out
}

///|
/// Return the latest non-expired cached object `(group_id, object_id, payload)` for `track`:
/// picks the highest `object_id` within the newest non-expired `group_id`!
pub fn RelayEngine::latest_cached_object(
  self : RelayEngine,
  track : @wire.FullTrackName,
  now_ms~ : UInt64 = 0UL,
) -> (UInt64, UInt64, Bytes)? {
  guard self.find_track(track) is Some(tid) else { return None }
  guard self.tracks.get(tid.key) is Some(hub) else { return None }
  let mut latest_gid : UInt64? = None
  let mut latest : (UInt64, UInt64, Bytes)? = None
  ignore(
    hub.cache.query_range(
      ResolvedRange::all(),
      true,
      fn(o) {
        match latest_gid {
          None => {
            latest_gid = Some(o.group_id)
            latest = Some((o.group_id, o.object_id, o.payload))
          }
          Some(gid) if o.group_id == gid =>
            // `query_range(descending=true)` visits groups newest-first and objects ascending;
            // keep overwriting within the newest group so we return its true latest object!
            latest = Some((o.group_id, o.object_id, o.payload))
          _ => ()
        }
      },
      now_ms~,
    ),
  )
  latest
}

///|
/// Compare ASCII track-name tokens without decoding arbitrary MOQT bytes or
/// allocating a lowercase copy on every scheduler tick.
fn track_token_at(name : Bytes, offset : Int32, token : Bytes) -> Bool {
  guard offset >= 0 && name.length() - offset >= token.length() else {
    return false
  }
  for i in 0..<token.length() {
    let mut c = name.unsafe_get(offset + i).to_int()
    if c >= 65 && c <= 90 {
      c += 32
    }
    if c != token.unsafe_get(i).to_int() {
      return false
    }
  }
  true
}

///|
/// Non-control event timelines use data streams with lower priority than
/// video. The room key-rotation timeline stays at control priority.
fn auxiliary_event_name(name : Bytes) -> Bool {
  let n = name.length()
  if n >= 7 &&
    (
      track_token_at(name, 0, b"events-") ||
      track_token_at(name, n - 7, b"-events")
    ) {
    return true
  }
  match n {
    4 => track_token_at(name, 0, b"chat")
    5 => track_token_at(name, 0, b"event")
    6 => track_token_at(name, 0, b"events")
    7 => track_token_at(name, 0, b"caption")
    8 => track_token_at(name, 0, b"captions")
    10 => track_token_at(name, 0, b"transcript")
    _ => false
  }
}

///|
/// Naming convention shared with automatic MSF room catalog generation.
pub fn is_event_timeline_name(name : Bytes) -> Bool {
  auxiliary_event_name(name) ||
  (name.length() == 9 && track_token_at(name, 0, b"e2ee-ctrl"))
}

///|
/// Keep the existing video fallback for direct API callers. An explicit
/// publisher kind or subscription hint always overrides this default.
fn default_track_kind(track : @wire.FullTrackName) -> TrackKind {
  if is_event_timeline_name(track.name) {
    Data
  } else {
    Video
  }
}

///|
/// Classify a track's default `(TrackKind, CacheMode?)` so audio tracks never waste `KeyframeOnly`
/// cache slots or get evicted as video streams, and system room catalogs stay `KeyframeOnly`.
pub fn classify_track_kind_and_cache(
  track : @wire.FullTrackName,
) -> (TrackKind, CacheMode?) {
  if track.track_ns.parts.length() >= 1 &&
    track.track_ns.parts[0] == b"lunacast" {
    return (Data, Some(KeyframeOnly))
  }
  let name = track.name
  if is_event_timeline_name(name) {
    return (Data, None)
  }
  if track_token_at(name, 0, b"audio") ||
    track_token_at(name, 0, b"opus") ||
    track_token_at(name, 0, b"mic") {
    return (Audio, Some(Disabled))
  }
  (Video, None)
}

///|
fn encode_ns_index_key(ns : @wire.TrackNamespace) -> Bytes {
  let buf = Buffer(capacity=48)
  for part in ns.parts {
    let n = part.length()
    buf.write_byte(((n >> 8) & 0xFF).to_byte())
    buf.write_byte((n & 0xFF).to_byte())
    buf.write_bytesview(part[:])
  }
  buf.to_bytes()
}

///|
fn RelayEngine::ns_tracks_add(
  self : RelayEngine,
  ns : @wire.TrackNamespace,
  tid : TrackId,
) -> Unit {
  let k = encode_ns_index_key(ns)
  match self.ns_tracks.get(k) {
    Some(arr) => {
      for x in arr {
        if x == tid {
          return
        }
      }
      arr.push(tid)
    }
    None => self.ns_tracks[k] = [tid]
  }
}

///|
fn RelayEngine::ns_tracks_remove(
  self : RelayEngine,
  ns : @wire.TrackNamespace,
  tid : TrackId,
) -> Unit {
  let k = encode_ns_index_key(ns)
  guard self.ns_tracks.get(k) is Some(arr) else { return }
  let mut i = 0
  while i < arr.length() {
    if arr[i] == tid {
      ignore(arr.remove(i))
      break
    }
    i += 1
  }
  if arr.is_empty() {
    self.ns_tracks.remove(k)
  }
}

///|
/// List all currently bound or upstream-active tracks published under exact `track_ns` in $O(|T_{ns}|)$.
pub fn RelayEngine::list_published_tracks_in_namespace(
  self : RelayEngine,
  track_ns : @wire.TrackNamespace,
) -> Array[@wire.FullTrackName] {
  let out : Array[@wire.FullTrackName] = []
  let k = encode_ns_index_key(track_ns)
  guard self.ns_tracks.get(k) is Some(bucket) else { return out }
  for tid in bucket {
    if self.tracks.get(tid.key) is Some(hub) &&
      (hub.publisher_bound || hub.publisher_peer.is_valid()) {
      out.push(hub.full_name)
    }
  }
  out
}

///|
/// Atomically rebind an existing downstream subscription `(peer, req_id)` to a sibling rendition
/// `target_track` (e.g. during an MSF `altGroup` Simulcast layer switch on an IDR keyframe):
/// - Preserves the subscriber's original `req_id` and `tx_alias` (zero control-stream churn!)
/// - Resets any open Subgroup streams from the old rendition (`DELIVERY_TIMEOUT`) and carries
///   forward `opened_streams` onto the new `SubKey` for exact `PUBLISH_DONE` accounting
/// - Resets `range` to `ResolvedRange::all()` so independent rendition `group_id` sequences pass
pub fn RelayEngine::rebind_subscription_track(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  target_track : @wire.FullTrackName,
  on_upstream~ : (UpstreamAction) -> Unit = fn(_) { () },
) -> Bool {
  if is_forbidden_relay_namespace(target_track.track_ns) {
    return false
  }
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
  let old_tid = sub_peer.subs[ref_idx].track_id
  guard self.find_track(target_track) is Some(new_tid) else { return false }
  if old_tid == new_tid {
    return true
  }
  guard self.tracks.get(old_tid.key) is Some(old_hub) else { return false }
  guard self.tracks.get(new_tid.key) is Some(new_hub) else { return false }
  // Defense-in-depth: Simulcast rebinding MUST stay strictly within the original track namespace
  // so an altGroup catalog misconfiguration can NEVER cross room/JWT authorization boundaries!
  if old_hub.full_name.track_ns != new_hub.full_name.track_ns {
    return false
  }

  let mut binding_opt : SubBinding? = None
  for i = 0; i < old_hub.subs.length(); i = i + 1 {
    if old_hub.subs[i].peer_id == peer && old_hub.subs[i].req_id == req_id {
      let b = old_hub.subs.remove(i)
      if b.staged_head < b.staged_replays.length() {
        b.staged_replays.clear()
        b.staged_head = 0
        if sub_peer.staged_replay_subs > 0 {
          sub_peer.staged_replay_subs -= 1
        }
      }
      binding_opt = Some(b)
      break
    }
  }
  guard binding_opt is Some(binding) else { return false }

  let prior_opened = sub_peer.pacer.clear_subscription(
    { req_id, track: old_tid, },
    code=@wire.reset_delivery_timeout,
  )
  sub_peer.pacer.carry_opened_streams({ req_id, track: new_tid, }, prior_opened)

  binding.raw_filter = {
    filter_type: @wire.loc_filter_none,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  binding.range = ResolvedRange::all()
  new_hub.subs.push(binding)
  sub_peer.subs[ref_idx] = { req_id, track_id: new_tid, }

  // A paused viewer still owns a reference to the old upstream request.
  if old_hub.subs.is_empty() && old_hub.upstream_subscribed {
    old_hub.upstream_subscribed = false
    if old_hub.publisher_peer.is_valid() {
      on_upstream(
        UnsubscribeUpstream(
          peer=old_hub.publisher_peer,
          track_id=old_tid,
          track=old_hub.full_name,
        ),
      )
    }
  }
  ignore(
    self.sync_upstream_subscription(
      new_tid,
      new_hub,
      peer,
      binding.raw_filter,
      on_upstream,
    ),
  )
  true
}

///|
/// Completed audio streams on this peer. Partial credit and evictions
/// do not count. Compare successive samples within the same connection.
pub fn RelayEngine::peer_audio_drains(
  self : RelayEngine,
  peer : PeerId,
) -> UInt64 {
  match self.peers.get(peer.key) {
    Some(sp) => sp.pacer.drained_audio_streams
    None => 0UL
  }
}

///|
/// Completed video streams whose data drained via transport feedback.
/// This is scoped to the current track binding and never carried on switch.
pub fn RelayEngine::subscription_video_drains(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  track_id : TrackId,
) -> UInt64 {
  guard self.peers.get(peer.key) is Some(sp) else { return 0UL }
  for wm in sp.pacer.watermarks {
    if wm.sub.req_id == req_id && wm.sub.track == track_id {
      return wm.drained_video_streams
    }
  }
  0UL
}

///|
/// Dynamically adjust spatial (`LID`) and temporal (`TID`) layer ceilings for one subscription.
pub fn RelayEngine::set_subscription_max_layers(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  track_id : TrackId,
  max_lid : Byte,
  max_tid : Byte,
) -> Unit {
  guard self.peers.get(peer.key) is Some(sp) else { return }
  sp.pacer.set_subscription_max_layers(
    { req_id, track: track_id, },
    max_lid,
    max_tid,
  )
}

///|
/// Return the currently active spatial layer cap (`0..255`, `0xFF` = uncapped) for one subscription.
pub fn RelayEngine::subscription_active_max_lid(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  track_id : TrackId,
) -> Byte {
  guard self.peers.get(peer.key) is Some(sp) else { return b'\xFF' }
  sp.pacer.subscription_active_max_lid({ req_id, track: track_id, })
}

///|
fn pacer_drop_breakdown(pacer : PeerPacer) -> (UInt64, UInt64, UInt64) {
  let st = pacer.stats()
  let ttl = pacer.ttl_dropped()
  let l2_non_ttl = if st.l2_dropped > ttl { st.l2_dropped - ttl } else { 0UL }
  let budget = st.l1_dropped + l2_non_ttl + st.overcap_dropped
  (budget, ttl, st.stale_dropped)
}

///|
/// Absorb a disconnecting peer's final `PeerPacer` drop counters into monotonic worker totals
/// so exported Prometheus Counters never drop when peers detach.
fn RelayEngine::absorb_exited_peer_pacer(
  self : RelayEngine,
  p : PeerState,
) -> Unit {
  let (b, t, s) = pacer_drop_breakdown(p.pacer)
  self.telemetry.exited_pacer_budget += b
  self.telemetry.exited_pacer_ttl += t
  self.telemetry.exited_pacer_stale += s
}

///|
fn RelayEngine::aggregate_pacer_drops(
  self : RelayEngine,
) -> (UInt64, UInt64, UInt64) {
  let mut b = self.telemetry.exited_pacer_budget
  let mut t = self.telemetry.exited_pacer_ttl
  let mut s = self.telemetry.exited_pacer_stale
  self.peers.each(fn(_k, p) {
    let (pb, pt, ps) = pacer_drop_breakdown(p.pacer)
    b += pb
    t += pt
    s += ps
  })
  (b, t, s)
}
