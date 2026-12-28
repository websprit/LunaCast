///|
/// Multi-Worker Room State Aggregation & WebSocket SFU Subscriber Scheduling (`server/sfu_room_sync.mbt`):
/// - Synchronizes room track registrations/removals across L2 sibling workers via `loop_op_room_sync`
///   so Worker 0 serves a complete, non-split-brain MSF catalog and Admin `/rooms` / `/kick` / `/mute`
/// - Forwards cross-worker Simulcast `SeedKeyframe` requests to the origin worker holding the publisher
/// - Runs water-filling BWE & IDR-gated `SimulcastSwitcher` for WebSocket `QMUX-v1` subscribers

///|
/// Resolve the grant for the published track. A later subscription on the
/// same connection can carry different capabilities.
fn WorkerRuntime::published_track_caps(
  self : WorkerRuntime,
  pid : @relay.PeerId,
  track : @wire.FullTrackName,
) -> (@sfu.ParticipantCapabilities, Int64) {
  let find = fn(
    streams : Array[(UInt64, SubStreamKind)],
    grants : Array[StreamAuthGrant],
  ) -> AuthClaims? {
    for (sid, kind) in streams {
      if kind is PubTrack(t, _) && t == track {
        for g in grants {
          if g.stream_id == sid {
            return Some(g.claims)
          }
        }
        return None
      }
    }
    self.peer_auth_claims(pid)
  }
  let claims = if self.peer_to_cid.get(pid) is Some(cid) &&
    self.conns.get(cid) is Some(pc) {
    find(pc.req_streams, pc.stream_grants)
  } else if self.ws_peers.get(pid) is Some(wp) {
    find(wp.req_streams, wp.stream_grants)
  } else {
    None
  }
  match claims {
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
}

///|
fn room_publish_sync(
  room_id : String,
  uid : String,
  tname : String,
  caps : @sfu.ParticipantCapabilities,
  gen : Int64,
  publication~ : Int64 = 0L,
) -> Json {
  {
    "op": Json::string("pub"),
    "publication": Json::number(publication.to_double()),
    "room": Json::string(room_id),
    "uid": Json::string(uid),
    "track": Json::string(tname),
    "gen": Json::number(gen.to_double()),
    "sources": Json::array(caps.can_publish_sources.map(s => Json::string(s))),
    "hidden": Json::boolean(caps.hidden),
    "recorder": Json::boolean(caps.recorder),
    "is_admin": Json::boolean(caps.is_admin),
  }
}

///|
fn recorder_join_sync(room_id : String, uid : String, gen : Int64) -> Json {
  {
    "op": Json::string("rec_join"),
    "room": Json::string(room_id),
    "uid": Json::string(uid),
    "track": Json::string(""),
    "gen": Json::number(gen.to_double()),
  }
}

///|
fn WorkerRuntime::snapshot_local_room_syncs(
  self : WorkerRuntime,
) -> Array[Bytes] {
  let out : Array[Bytes] = []
  if !self.cfg.auto_room_catalog {
    return out
  }
  let push_peer_track = fn(
    peer_id : @relay.PeerId,
    tr : @wire.FullTrackName,
  ) -> Unit {
    if is_system_reserved_namespace(tr.track_ns) {
      return
    }
    guard RoomTrackKey::from_track(tr) is Some(track) else { return }
    let { room: room_id, uid, name: tname, } = track
    let (caps, gen) = self.published_track_caps(peer_id, tr)
    guard self.local_room_tracks.get(track) is Some((owner, publication)) &&
      owner == peer_id else {
      return
    }
    let obj = room_publish_sync(room_id, uid, tname, caps, gen, publication~)
    out.push(self.room_sync_bytes(obj))
  }
  // Include subscription-only recorders even if the owner reconnects
  // before the next controller tick.
  for (pid, room, subject), gen in self.live_recorders() {
    let obj = recorder_join_sync(room, self.recorder_uid(pid, subject), gen)
    out.push(self.room_sync_bytes(obj))
  }
  for _, pc in self.conns {
    if !pc.closed {
      for tr in pc.published_tracks {
        push_peer_track(pc.peer_id, tr)
      }
    }
  }
  for _, wp in self.ws_peers {
    for tr in wp.published_tracks {
      push_peer_track(wp.peer_id, tr)
    }
  }
  out
}

///|
/// The catalog and the switcher belong to the logical track. Only the last
/// publisher leaving the room may tear them down, irrespective of event order.
fn WorkerRuntime::has_room_source(
  self : WorkerRuntime,
  track : RoomTrackKey,
) -> Bool {
  if self.local_room_tracks.contains(track) ||
    self.gossip_rooms.visible.contains(track) {
    return true
  }
  for i in 0..<self.cfg.workers {
    if self.sibling_room_tracks.contains((i.to_byte(), track)) {
      return true
    }
  }
  false
}

///|
fn WorkerRuntime::forget_sibling_room_track(
  self : WorkerRuntime,
  key : (Byte, RoomTrackKey),
  now_ms : UInt64,
) -> Unit {
  let (_, track) = key
  self.sibling_room_tracks.remove(key)
  if self.has_room_source(track) {
    return
  }
  self.cleanup_sfu_track(track.to_track(), now_ms)
}

///|
/// Drop only publications that belonged to the restarted sibling.
fn WorkerRuntime::purge_restarted_sibling_rooms(
  self : WorkerRuntime,
  slot : Byte,
  now_ms : UInt64,
) -> Unit {
  let stale = []
  for key, _ in self.sibling_room_tracks {
    if key.0 == slot {
      stale.push(key)
    }
  }
  for key in stale {
    self.forget_sibling_room_track(key, now_ms)
  }
  for key in self.retired_room_tracks.keys().to_array() {
    if key.0 == slot {
      self.retired_room_tracks.remove(key)
    }
  }
  let mut r = 0
  while r < self.sibling_recorders.length() {
    if self.sibling_recorders[r].0 == slot {
      let (_, room_id, rec_uid) = self.sibling_recorders.remove(r)
      if self.cfg.worker_slot == b'\x00' {
        ignore(self.rooms.remove_participant(room_id, rec_uid, now_ms))
        if self.rooms.sync_recorder_catalog_marker(room_id, now_ms) is Some(upd) {
          self.publish_room_catalog_update(upd, now_ms)
        }
        self.maybe_reset_room_agent_dispatch(room_id)
        self.enqueue_pending_room_webhooks()
      }
    } else {
      r += 1
    }
  }
}

///|
fn WorkerRuntime::apply_incoming_room_sync(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  peer_slot : Byte,
  raw : BytesView,
  now_us : Int64,
) -> Unit {
  if self.cfg.server_mode == Relay {
    return
  }
  let txt = @cluster.decode_utf8_strict(raw) catch { _ => return }
  guard (Some(@json.parse(txt[:])) catch { _ => None }) is Some(Object(obj)) else {
    return
  }
  if peer_slot == self.cfg.worker_slot || peer_slot.to_int() >= self.cfg.workers {
    return
  }
  if self.lookup_sibling_addr(peer_slot) is Some(addr) &&
    obj.contains("origin") &&
    json_str_field(obj, "origin") != addr {
    return
  }
  let op = json_str_field(obj, "op")
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  if op == "keyframe" {
    let ns_str = json_str_field(obj, "ns")
    let tname = json_str_field(obj, "track")
    if !ns_str.is_empty() &&
      !tname.is_empty() &&
      (Some(@msf.namespace_from_string(ns_str)) catch { _ => None })
      is Some(ns_wire) {
      let tr : @wire.FullTrackName = {
        track_ns: ns_wire,
        name: @cluster.string_to_utf8_bytes(tname),
      }
      self.dispatch_dynacast_action(
        @sfu.SeedKeyframe(track=tr, attempt=0),
        now_us,
        forward_l2=false,
      )
    }
    return
  }
  if !self.cfg.auto_room_catalog {
    return
  }
  if op == "live_publications" {
    self.reconcile_room_ids(peer_slot, obj, now_ms)
    return
  }
  let room_id = json_str_field(obj, "room")
  let uid = json_str_field(obj, "uid")
  let tname = json_str_field(obj, "track")
  if room_id.is_empty() || uid.is_empty() {
    return
  }
  let track : RoomTrackKey = { room: room_id, uid, name: tname, }
  let key = (peer_slot, track)
  // Legacy workers have no publication field. Their unpublish messages
  // can only retire legacy entries, never a versioned registration.
  let publication = if obj.contains("publication") {
    guard json_i64_field(obj, "publication") is Some(id) else { return }
    id
  } else {
    0L
  }
  if op == "probe_pub" {
    // Only the target can confirm a missing publication. A replacement
    // must be announced without any gap in ownership.
    guard publication > 0L &&
      !tname.is_empty() &&
      json_i64_field(obj, "owner") == Some(self.cfg.worker_slot.to_int64()) &&
      json_i64_field(obj, "gen") is Some(gen) else {
      return
    }
    match self.local_room_tracks.get(track) {
      None => self.announce_retired_track(track, publication)
      Some((pid, id)) if id == publication =>
        self.probe_room_publisher(pid, track, gen, now_us)
      Some((pid, id)) => {
        let tr = track.to_track()
        let (caps, actual_gen) = self.published_track_caps(pid, tr)
        self.enqueue_room_sync_json(
          room_publish_sync(
            room_id,
            uid,
            tname,
            caps,
            actual_gen,
            publication=id,
          ),
        )
      }
    }
    return
  }
  if op == "pub" {
    if tname.is_empty() {
      return
    }
    if self.retired_room_tracks.get(key) is Some(retired) &&
      publication <= retired {
      return
    }
    match self.sibling_room_tracks.get(key) {
      Some(prev) if prev > publication => return
      None if self.sibling_room_tracks.length() >= 8192 => return
      _ => ()
    }
    self.sibling_room_tracks[key] = publication
    let pub_ns : @wire.TrackNamespace = {
      parts: [
        b"room",
        @cluster.string_to_utf8_bytes(room_id),
        @cluster.string_to_utf8_bytes(uid),
      ],
    }
    let had_ns = self.has_any_sibling_ns(pub_ns)
    self.record_sibling_ns(pub_ns, peer_slot, now_ms~)
    if !had_ns {
      self.fanout_external_ns_event(ctx, pub_ns, true, now_us)
    }
    let caps : @sfu.ParticipantCapabilities = {
      can_publish_sources: json_str_list_field(obj, "sources"),
      hidden: json_bool_field(obj, "hidden"),
      recorder: json_bool_field(obj, "recorder"),
      is_admin: json_bool_field(obj, "is_admin"),
    }
    let gen = json_i64_field(obj, "gen").unwrap_or(1L)
    if self.rooms.auto_register_published_track(
        room_id,
        uid,
        tname,
        caps,
        now_ms,
        token_generation=gen,
      )
      is Some(upd) {
      if self.cfg.worker_slot == b'\x00' {
        self.publish_room_catalog_update(upd, now_ms)
        self.maybe_auto_dispatch_room_agent(
          room_id,
          uid,
          caps.hidden,
          caps.recorder,
          now_ms,
        )
        self.enqueue_pending_room_webhooks()
        self.notify_local_publish(ctx, upd.catalog_track.track_ns)
        self.wake_all_rendezvous(ctx, now_us)
      }
    }
  } else if op == "unpub" {
    if tname.is_empty() {
      return
    }
    self.retire_sibling_publication(key, publication, now_ms)
  } else if op == "rec_join" && self.cfg.worker_slot == b'\x00' {
    let mut exists = false
    for sr in self.sibling_recorders {
      if sr.0 == peer_slot && sr.1 == room_id && sr.2 == uid {
        exists = true
        break
      }
    }
    if !exists && self.sibling_recorders.length() < 1024 {
      self.sibling_recorders.push((peer_slot, room_id, uid))
    }
    let gen = json_i64_field(obj, "gen").unwrap_or(1L)
    let rec_caps : @sfu.ParticipantCapabilities = {
      can_publish_sources: [],
      hidden: true,
      recorder: true,
      is_admin: false,
    }
    ignore(
      self.rooms.join_participant(
        room_id,
        uid,
        caps=rec_caps,
        token_generation=gen,
        now_ms~,
      ),
    )
    if self.rooms.sync_recorder_catalog_marker(room_id, now_ms) is Some(upd) {
      self.publish_room_catalog_update(upd, now_ms)
    }
    self.enqueue_pending_room_webhooks()
  } else if op == "rec_leave" && self.cfg.worker_slot == b'\x00' {
    let mut k = 0
    while k < self.sibling_recorders.length() {
      let sr = self.sibling_recorders[k]
      if sr.0 == peer_slot && sr.1 == room_id && sr.2 == uid {
        ignore(self.sibling_recorders.remove(k))
      } else {
        k += 1
      }
    }
    ignore(self.rooms.remove_participant(room_id, uid, now_ms))
    if self.rooms.sync_recorder_catalog_marker(room_id, now_ms) is Some(upd) {
      self.publish_room_catalog_update(upd, now_ms)
    }
    self.maybe_reset_room_agent_dispatch(room_id)
    self.enqueue_pending_room_webhooks()
  }
}

///|
fn extract_recorder_room_id(root : String) -> String? {
  if !root.has_prefix("room/") {
    return None
  }
  let rest = root[5:]
  let mut slash = rest.length()
  for i = 0; i < rest.length(); i = i + 1 {
    if rest.code_unit_at(i).to_int() == 47 {
      slash = i
      break
    }
  }
  if slash <= 0 {
    None
  } else {
    Some(rest[:slash].to_owned())
  }
}

///|
/// Multiple subscriptions under one grant count as one recorder. Unrelated
/// requests can use other grants on the same connection, including another room.
fn WorkerRuntime::live_recorders(
  self : WorkerRuntime,
) -> Map[(@relay.PeerId, String, String), Int64] {
  let live : Map[(@relay.PeerId, String, String), Int64] = Map([])
  let collect = fn(pid : @relay.PeerId, grants : Array[StreamAuthGrant]) {
    for g in grants {
      let cl = g.claims
      guard cl.recorder && extract_recorder_room_id(cl.root) is Some(room) else {
        continue
      }
      let key = (pid, room, cl.subject)
      if live.get(key) is Some(gen) && gen >= cl.generation {
        continue
      }
      live[key] = cl.generation
    }
  }
  for _, pc in self.conns {
    if !pc.closed {
      collect(pc.peer_id, pc.stream_grants)
    }
  }
  for pid, wp in self.ws_peers {
    collect(pid, wp.stream_grants)
  }
  live
}

///|
fn WorkerRuntime::recorder_uid(
  self : WorkerRuntime,
  peer : @relay.PeerId,
  subject : String,
) -> String {
  let base = if subject.is_empty() { "recorder" } else { subject }
  "__rec_\{self.cfg.worker_slot.to_int()}_\{peer.key.idx}_\{peer.key.gen}_\{base}"
}

///|
/// Keep the owner and sibling workers in sync with live recorder grants.
fn WorkerRuntime::tick_sfu_recorders(
  self : WorkerRuntime,
  now_ms : UInt64,
) -> Unit {
  let live = self.live_recorders()
  for key, generation in live {
    if self.active_recorder_peers.get(key) == Some(generation) {
      continue
    }
    let (pid, room_id, subject) = key
    let uid = self.recorder_uid(pid, subject)
    self.active_recorder_peers[key] = generation
    if self.cfg.workers <= 1 || self.cfg.worker_slot == b'\x00' {
      let rec_caps : @sfu.ParticipantCapabilities = {
        can_publish_sources: [],
        hidden: true,
        recorder: true,
        is_admin: false,
      }
      ignore(
        self.rooms.join_participant(
          room_id,
          uid,
          caps=rec_caps,
          token_generation=generation,
          now_ms~,
        ),
      )
      if self.rooms.sync_recorder_catalog_marker(room_id, now_ms) is Some(upd) {
        self.publish_room_catalog_update(upd, now_ms)
      }
      self.enqueue_pending_room_webhooks()
    } else {
      self.enqueue_room_sync_json(recorder_join_sync(room_id, uid, generation))
    }
  }
  let gone : Array[(@relay.PeerId, String, String)] = []
  for key, _ in self.active_recorder_peers {
    if !live.contains(key) {
      gone.push(key)
    }
  }
  for key in gone {
    let (pid, room_id, subject) = key
    let uid = self.recorder_uid(pid, subject)
    self.active_recorder_peers.remove(key)
    if self.cfg.workers <= 1 || self.cfg.worker_slot == b'\x00' {
      ignore(self.rooms.remove_participant(room_id, uid, now_ms))
      if self.rooms.sync_recorder_catalog_marker(room_id, now_ms) is Some(upd) {
        self.publish_room_catalog_update(upd, now_ms)
      }
      self.maybe_reset_room_agent_dispatch(room_id)
      self.enqueue_pending_room_webhooks()
    } else {
      self.enqueue_room_sync_json({
        "op": Json::string("rec_leave"),
        "room": Json::string(room_id),
        "uid": Json::string(uid),
        "track": Json::string(""),
      })
    }
  }
}

///|
fn WorkerRuntime::apply_ws_switch_action(
  self : WorkerRuntime,
  wp : ActiveWsPeer,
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
          dispatch_upstream_action(
            uact,
            now_us,
            now_ms,
            find_conn,
            self.relay,
            ws_peers=self.ws_peers,
          )
        }
        for entry in wp.req_streams {
          if entry.1 is SubSubscribe(req_id) &&
            self.relay.subscription_track(wp.peer_id, req_id) == Some(old_tr) {
            ignore(
              self.relay.rebind_subscription_track(
                wp.peer_id,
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
fn WorkerRuntime::tick_ws_sfu_subscribers(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_us : Int64,
  tick_cache : Map[@relay.TrackId, @sfu.VideoTrackDemand],
) -> Unit {
  for _, wp in self.ws_peers {
    let ws_cong : @sfu.TransportCongestion = {
      pacing_rate_bps: wp.est_bitrate_bps,
      cwnd_bytes: 262_144L,
      in_flight_bytes: wp.tx_in_flight_bytes,
      rtt_ms: 20L,
      pto_count: 0,
      jwt_rate_cap_bps: wp.max_bitrate_bps,
    }
    ignore(
      self.schedule_sfu_peer(
        wp.peer_id,
        wp.req_streams,
        wp.switcher,
        wp.bwe,
        ws_cong,
        tick_cache,
        now_us,
        act => self.apply_ws_switch_action(wp, act, now_us, ctx=Some(ctx)),
      ),
    )
  }
}
