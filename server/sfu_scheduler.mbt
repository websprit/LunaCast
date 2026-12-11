///|
/// Live SFU Controller Runtime Wiring (`server/sfu_scheduler.mbt`):
/// Connects all four Sans-I/O `@sfu` schedulers into the live `WorkerRuntime` media & control loops:
/// 1. `ActiveSpeakerObserver` (per room): fed zero-decryption `@loc.LocFastMeta` audio levels on
///    every incoming audio chunk; evaluated every 100ms to boost dominant speaker video priority.
/// 2. `DynacastController`: tracks live downstream subscriber demand per published track, emitting
///    MOQT `draft-23` `REQUEST_UPDATE(PAUSED=0/1, NEW_GROUP_REQUEST=0)` onto upstream `PubTrack`
///    bidirectional streams with 0ms wakeups, exponential IDR seeding, and 4s sleep debounce.
/// 3. `PeerBandwidthAllocator` + `SimulcastSwitcher` (per subscriber connection): samples live QUIC
///    `Session.sender` congestion every 100ms (`sample_quic_congestion`), resolves multi-track MSF
///    `altGroup` renditions (both explicit room catalog `altGroup` and zero-config sibling video
///    renditions under `room/<id>/<uid>`), runs horizontal water-fill allocation reserving audio
///    first, enforces `set_subscription_max_tid`, and executes atomic zero-black-screen cross-track
///    cutovers on clean IDR keyframes via `RelayEngine::rebind_subscription_track`.

///|
let sfu_tick_interval_ms : UInt64 = 100UL

///|
/// Extract `(room_id, uid)` from a standard room namespace `room/<room_id>/<uid>[/...]`.
fn parse_room_participant_ns(ns : @wire.TrackNamespace) -> (String, String)? {
  if ns.parts.length() < 3 || ns.parts[0] != b"room" {
    return None
  }
  let room_id = @cluster.decode_utf8_strict(ns.parts[1][:]) catch {
    _ => return None
  }
  let uid = @cluster.decode_utf8_strict(ns.parts[2][:]) catch {
    _ => return None
  }
  if room_id.is_empty() || uid.is_empty() {
    None
  } else {
    Some((room_id, uid))
  }
}

///|
fn is_audio_track_name(name : Bytes) -> Bool {
  let s = @cluster.decode_utf8_strict(name[:]) catch { _ => return false }
  @sfu.classify_track_source_role(s) == "microphone"
}

///|
fn is_explicit_video_track_name(name : Bytes) -> Bool {
  let s = (@cluster.decode_utf8_strict(name[:]) catch { _ => "" }).to_lower()
  s == "video" ||
  s == "cam" ||
  s == "camera" ||
  s == "screen" ||
  s.has_prefix("video") ||
  s.has_prefix("cam") ||
  s.has_prefix("screen")
}

///|
fn is_screen_share_track_name(name : Bytes) -> Bool {
  let s = (@cluster.decode_utf8_strict(name[:]) catch { _ => "" }).to_lower()
  s == "screen" || s.has_prefix("screen") || s.contains("share")
}

///|
/// Fallback Simulcast `altGroup` discovery from a cached room MSF catalog track
/// (`lunacast/v1/room/<room_id>/catalog`), enabling cross-worker L2/L3 subscribers on workers
/// without a local `RoomManager` entry to resolve the full rendition ladder before pulling layers.
///
/// Precondition: the target worker must already hold the room catalog in its local `RelayEngine`
/// cache (typically because a client subscribed to `lunacast/v1/room/<room_id>/catalog` with
/// `--auto-room-catalog` enabled, or the Room Admin API populated `self.rooms`); video-only native
/// subscribers without a cached room catalog fall back to single-track temporal SVC.
/// Decoded `MsfCatalog` snapshots are memoized per `(room_id, group_id)` in
/// `self.parsed_room_catalogs` so 100ms SFU ticks never re-parse JSON or decompress GZIP repeatedly.
fn WorkerRuntime::resolve_alt_group_from_cached_catalog(
  self : WorkerRuntime,
  room_id : String,
  uid : String,
  tname : String,
) -> (String, Array[@sfu.SimulcastLayer])? {
  let cat_tr = @msf.room_catalog_track(@cluster.string_to_utf8_bytes(room_id)) catch {
    _ => return None
  }
  guard self.relay.latest_cached_object(cat_tr) is Some((gid, _, payload)) else {
    return None
  }
  let cat = match self.parsed_room_catalogs.get(room_id) {
    Some((cached_gid, cached_cat)) if cached_gid == gid => cached_cat
    _ => {
      let doc = @msf.decode_catalog_bytes(payload[:]) catch { _ => return None }
      guard doc is @msf.Independent(parsed) else { return None }
      if self.parsed_room_catalogs.length() >= 256 {
        self.parsed_room_catalogs.clear()
      }
      self.parsed_room_catalogs[room_id] = (gid, parsed)
      parsed
    }
  }
  let target_ns_str = "room/\{room_id}/\{uid}"
  let mut matched_alt : Int64? = None
  let mut target_family = @sfu.codec_family_tag(tname)
  let mut target_enc_scheme : String? = None
  let mut target_cipher_suite : String? = None
  let target_is_sframe = @sfu.is_sframe_track_name(tname)
  for tr in cat.tracks() {
    if tr.track_ns() == Some(target_ns_str) && tr.name() == tname {
      if tr.get_number("altGroup") is Some(ag_num) {
        matched_alt = Some(ag_num.to_int64())
      }
      if tr.get_string("codec") is Some(c) {
        target_family = @sfu.codec_family_tag(c)
      }
      target_enc_scheme = tr.get_string("encryptionScheme")
      target_cipher_suite = tr.get_string("cipherSuite")
      break
    }
  }
  guard matched_alt is Some(alt_id) else { return None }
  let ns_wire = @msf.namespace_from_string(target_ns_str) catch {
    _ => return None
  }
  let layers : Array[@sfu.SimulcastLayer] = []
  for tr in cat.tracks() {
    if tr.track_ns() == Some(target_ns_str) &&
      tr.get_number("altGroup") is Some(ag_num) &&
      ag_num.to_int64() == alt_id {
      let cand_family = match tr.get_string("codec") {
        Some(c) => @sfu.codec_family_tag(c)
        None => @sfu.codec_family_tag(tr.name())
      }
      if cand_family != target_family ||
        @sfu.is_sframe_track_name(tr.name()) != target_is_sframe ||
        tr.get_string("encryptionScheme") != target_enc_scheme ||
        tr.get_string("cipherSuite") != target_cipher_suite {
        continue
      }
      let tr_wire = tr.to_wire_track(ns_wire) catch { _ => continue }
      let br = match tr.get_number("bitrate") {
        Some(v) if v > 0.0 => v.to_int64()
        _ => @sfu.infer_simulcast_video_profile(tr.name()).0
      }
      layers.push({
        layer_id: tr.name(),
        track: tr_wire,
        bitrate_bps: br,
        max_tid: b'\x07',
      })
    }
  }
  if layers.length() < 2 {
    return None
  }
  for i = 1; i < layers.length(); i = i + 1 {
    let cur = layers[i]
    let mut j = i - 1
    while j >= 0 && layers[j].bitrate_bps > cur.bitrate_bps {
      layers[j + 1] = layers[j]
      j -= 1
    }
    layers[j + 1] = cur
  }
  Some(("\{target_ns_str}#alt\{alt_id}", layers))
}

///|
/// Resolve the canonical `alt_group` key and sorted `Array[@sfu.SimulcastLayer]` (`low -> high`
/// bitrate) for `track`:
/// 1. Prefers explicit MSF `altGroup` renditions registered in `self.rooms` (`RoomManager`);
/// 1b. Falls back to the cached room MSF catalog (`lunacast/v1/room/<room_id>/catalog`) pulled
///     over L2/L3 cascade so sibling workers discover full Simulcast ladders automatically;
/// 2. Falls back to zero-config discovery of sibling video renditions published under the same
///    `room/<room_id>/<uid>` namespace (e.g. `video-180p` + `video-720p`);
/// 3. Falls back to single-track temporal SVC layers (`base` TID 0 / `full` TID 7) when only one
///    video rendition exists.
fn WorkerRuntime::resolve_simulcast_demand_layers(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> (String, Array[@sfu.SimulcastLayer]) {
  let tname = @cluster.decode_utf8_strict(track.name[:]) catch { _ => "video" }
  let is_scr = is_screen_share_track_name(track.name)
  if parse_room_participant_ns(track.track_ns) is Some((room_id, uid)) {
    if self.rooms.resolve_alt_group_layers(room_id, uid, tname)
      is Some((ag, cat_layers)) {
      return (ag, cat_layers)
    }
    if self.resolve_alt_group_from_cached_catalog(room_id, uid, tname)
      is Some((ag, cat_layers)) {
      return (ag, cat_layers)
    }
    let sibs = self.relay.list_published_tracks_in_namespace(track.track_ns)
    let cands : Array[@sfu.SimulcastLayer] = []
    for sib in sibs {
      if is_audio_track_name(sib.name) ||
        !is_explicit_video_track_name(sib.name) ||
        is_screen_share_track_name(sib.name) != is_scr {
        continue
      }
      let sname = @cluster.decode_utf8_strict(sib.name[:]) catch {
        _ => continue
      }
      if @sfu.codec_family_tag(sname) != @sfu.codec_family_tag(tname) ||
        @sfu.is_sframe_track_name(sname) != @sfu.is_sframe_track_name(tname) {
        continue
      }
      let (br, _, _, _) = @sfu.infer_simulcast_video_profile(sname)
      cands.push({
        layer_id: sname,
        track: sib,
        bitrate_bps: br,
        max_tid: b'\x07',
      })
    }
    if cands.length() >= 2 {
      for i = 1; i < cands.length(); i = i + 1 {
        let cur = cands[i]
        let mut j = i - 1
        while j >= 0 && cands[j].bitrate_bps > cur.bitrate_bps {
          cands[j + 1] = cands[j]
          j -= 1
        }
        cands[j + 1] = cur
      }
      let (_, _, _, alt_id) = @sfu.infer_simulcast_video_profile(tname)
      return ("room/\{room_id}/\{uid}#alt\{alt_id}", cands)
    }
  }
  let ns_s = format_namespace_slash(track.track_ns)
  (
    "\{ns_s}/\{tname}",
    [
      // Keep the base temporal layer below RFC 9002 initial-RTT BDP (~225-300 kbps) so freshly
      // established QUIC connections are never deadlocked in congestion pause before RTT sampling.
      { layer_id: "base", track, bitrate_bps: 150_000L, max_tid: b'\x00', },
      { layer_id: "full", track, bitrate_bps: 1_200_000L, max_tid: b'\x07', },
    ],
  )
}

///|
/// Return the current dominant speaker UID in `room_id` (if any).
pub fn WorkerRuntime::dominant_speaker(
  self : WorkerRuntime,
  room_id : String,
) -> String? {
  match self.room_speakers.get(room_id) {
    Some(obs) => obs.dominant_speaker()
    None => None
  }
}

///|
/// Return whether `track` is currently marked paused by the worker's `DynacastController`.
pub fn WorkerRuntime::is_dynacast_paused(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> Bool {
  self.dynacast.is_paused(track)
}

///|
/// Return the last computed water-fill bandwidth budget (bps) for `peer_id` (`0` if not yet sampled).
pub fn WorkerRuntime::peer_last_bwe_bps(
  self : WorkerRuntime,
  peer_id : @relay.PeerId,
) -> Int64 {
  if self.peer_to_cid.get(peer_id) is Some(cid) &&
    self.conns.get(cid) is Some(pc) {
    return pc.bwe.last_budget_bps()
  }
  if self.ws_peers.get(peer_id) is Some(wp) {
    return wp.bwe.last_budget_bps()
  }
  0L
}

///|
fn WorkerRuntime::enqueue_room_sync_json(
  self : WorkerRuntime,
  obj : Json,
) -> Unit {
  if self.cfg.workers <= 1 {
    return
  }
  let raw = @cluster.string_to_utf8_bytes(obj.stringify())
  ignore(self.pending_room_syncs.try_put(raw) catch { _ => false })
}

///|
/// Deliver one `DynacastAction` as an upstream MOQT `REQUEST_UPDATE` on the publisher's `PubTrack`
/// bidirectional stream (QUIC/WebTransport or WebSocket `QMUX-v1`), forwarding keyframe seed
/// requests across L2 siblings when the publisher resides on another worker core.
fn WorkerRuntime::dispatch_dynacast_action(
  self : WorkerRuntime,
  act : @sfu.DynacastAction,
  now_us : Int64,
  forward_l2~ : Bool = true,
) -> Unit {
  if self.cfg.server_mode == Relay {
    return
  }
  let target_track = match act {
    @sfu.ResumeUpstream(track~, ..)
    | @sfu.SeedKeyframe(track~, ..)
    | @sfu.PauseUpstream(track~) => track
  }
  let params = @sfu.dynacast_action_params(act)
  for cid, pc in self.conns {
    if pc.closed {
      continue
    }
    for entry in pc.req_streams {
      if entry.1 is PubTrack(tr, _) && tr == target_track {
        if pc.moqt.send_request_update(entry.0, params) is Some(_) {
          if self.sess_refs.get(cid) is Some(s) {
            pc.flush_moqt(s, now_us)
          }
        }
        return
      }
    }
  }
  for _, wp in self.ws_peers {
    if wp.published_tracks.contains(target_track) {
      (wp.dynacast_upd_fn)(target_track, params)
      return
    }
  }
  if forward_l2 &&
    self.cfg.workers > 1 &&
    !(act is @sfu.PauseUpstream(..)) &&
    (Some(@cluster.decode_utf8_strict(target_track.name[:])) catch {
      _ => None
    })
    is Some(tname) {
    self.enqueue_room_sync_json({
      "op": Json::string("keyframe"),
      "ns": Json::string(format_namespace_slash(target_track.track_ns)),
      "track": Json::string(tname),
    })
  }
}

///|
/// Handle a `SwitchAction` produced by `pc.switcher` during overlap setup, keyframe cutover, or tick.
fn WorkerRuntime::apply_peer_switch_action(
  self : WorkerRuntime,
  pc : ActivePeerConn,
  sact : @sfu.SwitchAction,
  now_us : Int64,
  ctx~ : WorkerRunCtx? = None,
) -> Unit {
  match sact {
    @sfu.Dynacast(dact) => self.dispatch_dynacast_action(dact, now_us)
    @sfu.OverlapSubscribe(target_track~, ..) => {
      if ctx is Some(c) && self.relay.find_track(target_track) is None {
        ignore(self.handle_sub_miss(c, target_track))
      }
      // Request an immediate IDR keyframe on the target layer so cutover completes rapidly.
      self.dispatch_dynacast_action(
        @sfu.SeedKeyframe(track=target_track, attempt=0),
        now_us,
      )
    }
    @sfu.CommitSwitch(old_track=Some(old_tr), new_track~, ..) =>
      if old_tr != new_track && old_tr.track_ns == new_track.track_ns {
        let now_ms = (now_us / 1000L).reinterpret_as_uint64()
        let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
        let handle_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
          dispatch_upstream_action(uact, now_us, now_ms, find_conn)
        }
        for entry in pc.req_streams {
          if entry.1 is SubSubscribe(req_id) &&
            self.relay.subscription_track(pc.peer_id, req_id) == Some(old_tr) {
            ignore(
              self.relay.rebind_subscription_track(
                pc.peer_id,
                req_id,
                new_track,
                on_upstream=handle_upstream,
              ),
            )
            break
          }
        }
      }
    @sfu.CommitSwitch(old_track=None, ..) | @sfu.AbortOverlap(..) => ()
  }
}

///|
/// Register a newly published local track with room `ActiveSpeakerObserver`, `DynacastController`,
/// and (when `--auto-room-catalog` is enabled) synthesize the room's MSF catalog automatically.
/// Reconcile local Dynacast subscriber demand on L2 sibling sink join/leave (no-op in Relay mode).
fn WorkerRuntime::refresh_l2_track_dynacast(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  now_us : Int64,
) -> Unit {
  if self.cfg.server_mode == Relay {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  for
    act in self.dynacast.set_subscriber_count(
      track,
      self.total_downstream_demand(track),
      now_ms,
    ) {
    self.dispatch_dynacast_action(act, now_us, forward_l2=false)
  }
}

///|
fn WorkerRuntime::on_sfu_track_published(
  self : WorkerRuntime,
  peer_id : @relay.PeerId,
  track : @wire.FullTrackName,
  now_us : Int64,
  ctx~ : WorkerRunCtx? = None,
) -> Unit {
  if self.cfg.server_mode == Relay ||
    is_system_reserved_namespace(track.track_ns) {
    return
  }
  if self.is_track_role_muted(track) {
    self.relay.set_track_muted(track, true)
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  if parse_room_participant_ns(track.track_ns) is Some((room_id, uid)) {
    if self.cfg.auto_room_catalog &&
      check_room_participant_quota(self.rooms, self.cfg, room_id, uid)
      is Some(q_err) {
      self.audit("quota_exceeded", uid, room_id, uid, 429, detail=q_err)
      return
    }
    let obs = match self.room_speakers.get(room_id) {
      Some(o) => o
      None => {
        if self.room_speakers.length() >= self.cfg.max_rooms_per_node {
          self.room_speakers.clear()
        }
        let o = @sfu.ActiveSpeakerObserver::new()
        self.room_speakers[room_id] = o
        o
      }
    }
    if !is_audio_track_name(track.name) {
      obs.bind_participant_video(uid, Some(track))
    }
    if self.cfg.auto_room_catalog {
      if (Some(@cluster.decode_utf8_strict(track.name[:])) catch { _ => None })
        is Some(tname) {
        let (caps, gen) : (@sfu.ParticipantCapabilities, Int64) = match
          self.peer_auth_claims(peer_id) {
          Some(cl) =>
            (
              {
                can_publish_sources: cl.can_publish_sources,
                hidden: cl.hidden,
                recorder: cl.recorder,
                is_admin: cl.is_admin,
              },
              cl.generation,
            )
          None => (@sfu.ParticipantCapabilities::standard(), 1L)
        }
        if self.rooms.auto_register_published_track(
            room_id,
            uid,
            tname,
            caps,
            now_ms,
            token_generation=gen,
          )
          is Some(upd) {
          if self.cfg.workers <= 1 || self.cfg.worker_slot == b'\x00' {
            self.publish_room_catalog_update(upd, now_ms)
            self.maybe_auto_dispatch_room_agent(
              room_id,
              uid,
              caps.hidden,
              caps.recorder,
              now_ms,
            )
            self.enqueue_pending_room_webhooks()
            if ctx is Some(c) {
              self.notify_local_publish(c, upd.catalog_track.track_ns)
              self.wake_all_rendezvous(c, now_us)
            }
          }
          if self.cfg.workers > 1 {
            let src_json : Array[Json] = []
            for s in caps.can_publish_sources {
              src_json.push(Json::string(s))
            }
            self.enqueue_room_sync_json({
              "op": Json::string("pub"),
              "room": Json::string(room_id),
              "uid": Json::string(uid),
              "track": Json::string(tname),
              "gen": Json::number(gen.to_double()),
              "sources": Json::array(src_json),
              "hidden": Json::boolean(caps.hidden),
              "recorder": Json::boolean(caps.recorder),
            })
          }
        }
      }
    }
  }
  let sub_cnt = self.total_downstream_demand(track)
  for act in self.dynacast.on_track_published(track, sub_cnt, now_ms) {
    self.dispatch_dynacast_action(act, now_us)
  }
}

///|
/// Remove `peer_id` from the per-track `SimulcastSwitcher` watch index and invalidate the
/// `TrackId` fast-path cache. Called only on control-plane state changes and peer disconnects.
fn WorkerRuntime::clear_peer_switcher_watches(
  self : WorkerRuntime,
  peer_id : @relay.PeerId,
) -> Unit {
  guard self.switcher_peer_keys.get(peer_id) is Some(old_keys) else { return }
  for k in old_keys {
    if self.switcher_watch_by_name.get(k) is Some(arr) {
      let mut i = 0
      while i < arr.length() {
        if arr[i].peer_id == peer_id {
          ignore(arr.remove(i))
        } else {
          i += 1
        }
      }
      if arr.is_empty() {
        self.switcher_watch_by_name.remove(k)
      }
    }
  }
  self.switcher_peer_keys.remove(peer_id)
  self.switcher_tid_cache.clear()
}

///|
/// Synchronize the per-track `SimulcastSwitcher` watch index for `pc` after any control-plane
/// switch request, cutover commit, overlap abort, or track removal.
fn WorkerRuntime::sync_peer_switcher_watches(
  self : WorkerRuntime,
  pc : ActivePeerConn,
) -> Unit {
  self.clear_peer_switcher_watches(pc.peer_id)
  if pc.closed {
    return
  }
  let tracks = pc.switcher.watched_tracks()
  if tracks.is_empty() {
    return
  }
  let keys : Array[Bytes] = Array(capacity=tracks.length())
  for tr in tracks {
    let k = @relay.encode_track_key(tr)
    keys.push(k)
    match self.switcher_watch_by_name.get(k) {
      Some(arr) => arr.push(pc)
      None => self.switcher_watch_by_name[k] = [pc]
    }
  }
  self.switcher_peer_keys[pc.peer_id] = keys
  self.switcher_tid_cache.clear()
}

///|
/// Clean up SFU controller state when a local track is unpublished.
fn WorkerRuntime::on_sfu_track_unpublished(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  now_ms : UInt64,
) -> Unit {
  if self.cfg.server_mode == Relay ||
    is_system_reserved_namespace(track.track_ns) {
    return
  }
  if self.is_track_role_muted(track) {
    self.relay.set_track_muted(track, true)
  }
  let (ag, _) = self.resolve_simulcast_demand_layers(track)
  self.dynacast.remove_track(track)
  for _, pc in self.conns {
    pc.bwe.remove_group(ag)
    let before_groups = pc.switcher.group_count()
    let r1 = pc.switcher.remove_group(ag, self.dynacast, now_ms)
    let r2 = pc.switcher.remove_track(track, self.dynacast, now_ms)
    if !r1.is_empty() ||
      !r2.is_empty() ||
      pc.switcher.group_count() != before_groups {
      self.sync_peer_switcher_watches(pc)
    }
  }
  for _, wp in self.ws_peers {
    wp.bwe.remove_group(ag)
    ignore(wp.switcher.remove_group(ag, self.dynacast, now_ms))
    ignore(wp.switcher.remove_track(track, self.dynacast, now_ms))
  }
  self.switcher_tid_cache.clear()
  if self.cfg.auto_room_catalog {
    if parse_room_participant_ns(track.track_ns) is Some((room_id, uid)) &&
      (Some(@cluster.decode_utf8_strict(track.name[:])) catch { _ => None })
      is Some(tname) {
      if self.rooms.auto_unregister_published_track(room_id, uid, tname, now_ms)
        is Some(upd) {
        if self.cfg.workers <= 1 || self.cfg.worker_slot == b'\x00' {
          self.publish_room_catalog_update(upd, now_ms)
          self.maybe_reset_room_agent_dispatch(room_id)
          self.enqueue_pending_room_webhooks()
        }
        if self.cfg.workers > 1 {
          self.enqueue_room_sync_json({
            "op": Json::string("unpub"),
            "room": Json::string(room_id),
            "uid": Json::string(uid),
            "track": Json::string(tname),
          })
        }
      }
    }
  }
}

///|
/// Clean up participant speaker & track state across all SFU controllers on Leave / Kick.
fn WorkerRuntime::on_sfu_participant_removed(
  self : WorkerRuntime,
  room_id : String,
  uid : String,
  tracks : Array[@wire.FullTrackName],
  now_ms : UInt64,
) -> Unit {
  if self.room_speakers.get(room_id) is Some(obs) {
    obs.remove_participant(uid)
  }
  for tr in tracks {
    self.on_sfu_track_unpublished(tr, now_ms)
  }
  self.maybe_reset_room_agent_dispatch(room_id)
}

///|
/// Fast-path media ingestion hook (invoked right BEFORE `RelayEngine::dispatch_object_piece`):
/// feeds audio levels to `ActiveSpeakerObserver` and drives atomic IDR-gated `SimulcastSwitcher`
/// cutovers so the triggering keyframe itself is fanned out onto the rebound subscriber!
fn WorkerRuntime::on_sfu_media_ingested(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  fobj : @relay.FastObjectRef,
  now_us : Int64,
) -> Unit {
  if self.cfg.server_mode == Relay ||
    !fobj.is_first_piece() ||
    fobj.status != @wire.obj_status_normal {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  if fobj.meta.has_audio_level() {
    let cached_opt = match self.audio_speaker_tid_cache.get(fobj.track_id) {
      Some(v) => v
      None => {
        if self.audio_speaker_tid_cache.length() >= 4096 {
          self.audio_speaker_tid_cache.clear()
        }
        let resolved : (@sfu.ActiveSpeakerObserver, String)? = match
          parse_room_participant_ns(track.track_ns) {
          Some((room_id, uid)) => {
            let obs = match self.room_speakers.get(room_id) {
              Some(o) => o
              None => {
                let o = @sfu.ActiveSpeakerObserver::new()
                self.room_speakers[room_id] = o
                o
              }
            }
            Some((obs, uid))
          }
          None => None
        }
        self.audio_speaker_tid_cache[fobj.track_id] = resolved
        resolved
      }
    }
    if cached_opt is Some((obs, uid)) {
      obs.on_audio_meta(uid, fobj.meta, now_ms)
    }
    return
  }
  if !fobj.meta.has_video_marking() && is_audio_track_name(track.name) {
    // E2EE privacy mode omits cleartext LOC Audio Level (0x0C); skip video dynacast/switcher paths.
    return
  }
  let is_kf = if fobj.meta.has_video_marking() {
    fobj.meta.is_independent()
  } else {
    fobj.group_id > 0UL && fobj.object_id == 0UL
  }
  if is_kf {
    self.dynacast.on_keyframe_observed(track)
  }
  if !self.ws_peers.is_empty() {
    for _, wp in self.ws_peers {
      if !is_kf || !wp.switcher.has_pending_switches() {
        wp.switcher.update_active_track_ts(track, fobj.meta)
        continue
      }
      ignore(
        wp.switcher.on_track_object_meta_each(
          track,
          fobj.meta,
          self.dynacast,
          now_ms,
          sact => self.apply_ws_switch_action(wp, sact, now_us),
          group_id=fobj.group_id,
          object_id=fobj.object_id,
        ),
      )
    }
  }
  // O(1) TrackId-indexed hot path: skips all unrelated connections completely; steady-state
  // frames (non-keyframe or no pending overlap switch) call `update_active_track_ts` directly
  // with zero closure or heap allocation.
  if self.switcher_watch_by_name.is_empty() {
    return
  }
  let watchers = match self.switcher_tid_cache.get(fobj.track_id) {
    Some(w) => w
    None => {
      if self.switcher_tid_cache.length() >= 4096 {
        self.switcher_tid_cache.clear()
      }
      let w = self.switcher_watch_by_name.get(@relay.encode_track_key(track))
      self.switcher_tid_cache[fobj.track_id] = w
      w
    }
  }
  guard watchers is Some(pcs) else { return }
  let mut mutated_peers : Array[ActivePeerConn]? = None
  for pc in pcs {
    if pc.closed {
      continue
    }
    if !is_kf || !pc.switcher.has_pending_switches() {
      pc.switcher.update_active_track_ts(track, fobj.meta)
      continue
    }
    if pc.switcher.on_track_object_meta_each(
        track,
        fobj.meta,
        self.dynacast,
        now_ms,
        sact => self.apply_peer_switch_action(pc, sact, now_us),
        group_id=fobj.group_id,
        object_id=fobj.object_id,
      ) {
      match mutated_peers {
        Some(mp) => mp.push(pc)
        None => mutated_peers = Some([pc])
      }
    }
  }
  if mutated_peers is Some(mp) {
    for pc in mp {
      self.sync_peer_switcher_watches(pc)
    }
  }
}

///|
/// Execute the 100ms SFU control plane tick across rooms, publishers, and downstream subscribers.
fn WorkerRuntime::tick_sfu_controllers(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_us : Int64,
) -> Unit {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  if self.last_sfu_tick_ms != 0UL &&
    now_ms > self.last_sfu_tick_ms &&
    now_ms - self.last_sfu_tick_ms < sfu_tick_interval_ms {
    return
  }
  self.last_sfu_tick_ms = if now_ms == 0UL { 1UL } else { now_ms }
  self.sweep_expired_auth_sessions(now_us)

  // 1. Evaluate room ActiveSpeakerObservers and apply dominant-speaker video priority boosts!
  for _, obs in self.room_speakers {
    let snap = obs.evaluate(now_ms)
    for upd in snap.priority_updates {
      for _, pc in self.conns {
        if pc.closed {
          continue
        }
        for entry in pc.req_streams {
          if entry.1 is SubSubscribe(req_id) &&
            self.relay.subscription_track(pc.peer_id, req_id) ==
            Some(upd.video_track) {
            ignore(
              self.relay.set_subscription_priority(
                pc.peer_id,
                req_id,
                upd.priority,
              ),
            )
          }
        }
      }
      for _, wp in self.ws_peers {
        for entry in wp.req_streams {
          if entry.1 is SubSubscribe(req_id) &&
            self.relay.subscription_track(wp.peer_id, req_id) ==
            Some(upd.video_track) {
            ignore(
              self.relay.set_subscription_priority(
                wp.peer_id,
                req_id,
                upd.priority,
              ),
            )
          }
        }
      }
    }
  }

  // 2. Reconcile Dynacast demand for all locally published tracks and run debounce/seeding timers!
  for _, pc in self.conns {
    if pc.closed {
      continue
    }
    for tr in pc.published_tracks {
      if is_system_reserved_namespace(tr.track_ns) {
        continue
      }
      let cnt = self.total_downstream_demand(tr)
      for act in self.dynacast.set_subscriber_count(tr, cnt, now_ms) {
        self.dispatch_dynacast_action(act, now_us)
      }
    }
  }
  for _, wp in self.ws_peers {
    for tr in wp.published_tracks {
      if is_system_reserved_namespace(tr.track_ns) {
        continue
      }
      let cnt = self.total_downstream_demand(tr)
      for act in self.dynacast.set_subscriber_count(tr, cnt, now_ms) {
        self.dispatch_dynacast_action(act, now_us)
      }
    }
  }
  for act in self.dynacast.tick(now_ms) {
    self.dispatch_dynacast_action(act, now_us)
  }

  // 3. Per-subscriber QUIC congestion sampling -> Water-Filling BWE -> Pacer max_tid + Switcher!
  for cid, pc in self.conns {
    if pc.closed || pc.moqt.state() != @session.Established {
      continue
    }
    guard self.sess_refs.get(cid) is Some(sess) else { continue }
    let cong = sample_quic_congestion(sess, jwt_rate_cap_bps=pc.max_bitrate_bps)
    let mut audio_reserved = 0L
    let demands : Array[@sfu.VideoTrackDemand] = []
    let active_ags : Array[String] = []
    let sub_lookup : Array[
      (String, UInt64, @relay.TrackId, @wire.FullTrackName),
    ] = []
    let mut ui_idx = 0
    for entry in pc.req_streams {
      if entry.1 is SubSubscribe(req_id) &&
        self.relay.subscription_track(pc.peer_id, req_id) is Some(sub_tr) {
        if is_system_reserved_namespace(sub_tr.track_ns) {
          continue
        }
        if is_audio_track_name(sub_tr.name) {
          audio_reserved += 64_000L
          continue
        }
        guard self.relay.find_track(sub_tr) is Some(tid) else { continue }
        let (part_id, is_dom) = match
          parse_room_participant_ns(sub_tr.track_ns) {
          Some((rid, uid)) => (uid, self.dominant_speaker(rid) == Some(uid))
          None => ("", false)
        }
        let (ag, layers) = self.resolve_simulcast_demand_layers(sub_tr)
        // Deduplicate if a subscriber manually subscribed to multiple renditions of the same altGroup.
        if active_ags.contains(ag) {
          continue
        }
        active_ags.push(ag)
        demands.push({
          alt_group: ag,
          participant_id: part_id,
          is_active_speaker: is_dom,
          is_screen_share: is_screen_share_track_name(sub_tr.name),
          ui_priority: ui_idx,
          layers,
        })
        sub_lookup.push((ag, req_id, tid, sub_tr))
        ui_idx += 1
      }
    }
    let mut switcher_dirty = false
    let groups_before_prune = pc.switcher.group_count()
    for
      sact in pc.switcher.prune_groups_not_in(active_ags, self.dynacast, now_ms) {
      switcher_dirty = true
      self.apply_peer_switch_action(pc, sact, now_us, ctx=Some(ctx))
    }
    if pc.switcher.group_count() != groups_before_prune {
      switcher_dirty = true
    }
    let allocs = pc.bwe.allocate(cong, audio_reserved, demands, now_ms)
    for alloc in allocs {
      for item in sub_lookup {
        let (ag, req_id, tid, cur_sub_tr) = item
        if ag == alloc.alt_group {
          self.relay.set_subscription_max_layers(
            pc.peer_id,
            req_id,
            tid,
            alloc.max_lid,
            alloc.max_tid,
          )
          let cong_paused = alloc.layer_index < 0
          let cong_changed = self.relay.set_subscription_congestion_paused(
            pc.peer_id,
            req_id,
            tid,
            cong_paused,
          )
          if cong_changed && !cong_paused {
            self.dispatch_dynacast_action(
              @sfu.SeedKeyframe(track=cur_sub_tr, attempt=0),
              now_us,
            )
          }
          // Seed `SimulcastSwitcher`'s initial active track to the currently bound track first so
          // any subsequent transition to a different `target_track` uses true overlap keyframe gating!
          if pc.switcher.active_track(ag) is None {
            let init_acts = pc.switcher.request_switch(
              ag,
              cur_sub_tr,
              self.dynacast,
              now_ms,
            )
            if !init_acts.is_empty() {
              switcher_dirty = true
            }
          }
          if alloc.target_track is Some(ttr) {
            for
              sact in pc.switcher.request_switch(ag, ttr, self.dynacast, now_ms) {
              switcher_dirty = true
              self.apply_peer_switch_action(pc, sact, now_us, ctx=Some(ctx))
            }
          }
          break
        }
      }
    }
    for sact in pc.switcher.tick(self.dynacast, now_ms) {
      switcher_dirty = true
      self.apply_peer_switch_action(pc, sact, now_us, ctx=Some(ctx))
    }
    if switcher_dirty {
      self.sync_peer_switcher_watches(pc)
    }
  }
  self.tick_ws_sfu_subscribers(ctx, now_us, now_ms)
  self.tick_sfu_recorders(now_ms)
}
