///|
/// Multi-Worker Room State Aggregation & WebSocket SFU Subscriber Scheduling (`server/sfu_room_sync.mbt`):
/// - Synchronizes room track registrations/removals across L2 sibling workers via `loop_op_room_sync`
///   so Worker 0 serves a complete, non-split-brain MSF catalog and Admin `/rooms` / `/kick` / `/mute`
/// - Forwards cross-worker Simulcast `SeedKeyframe` requests to the origin worker holding the publisher
/// - Runs water-filling BWE & IDR-gated `SimulcastSwitcher` for WebSocket `QMUX-v1` subscribers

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
    guard parse_room_participant_ns(tr.track_ns) is Some((room_id, uid)) &&
      (Some(@cluster.decode_utf8_strict(tr.name[:])) catch { _ => None })
      is Some(tname) else {
      return
    }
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
    let src_json : Array[Json] = []
    for s in caps.can_publish_sources {
      src_json.push(Json::string(s))
    }
    let obj : Json = {
      "op": Json::string("pub"),
      "room": Json::string(room_id),
      "uid": Json::string(uid),
      "track": Json::string(tname),
      "gen": Json::number(gen.to_double()),
      "sources": Json::array(src_json),
      "hidden": Json::boolean(caps.hidden),
      "recorder": Json::boolean(caps.recorder),
      "is_admin": Json::boolean(caps.is_admin),
    }
    out.push(@cluster.string_to_utf8_bytes(obj.stringify()))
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
fn WorkerRuntime::record_sibling_room_track(
  self : WorkerRuntime,
  peer_slot : Byte,
  room_id : String,
  uid : String,
  tname : String,
) -> Unit {
  for entry in self.sibling_room_tracks {
    if entry.0 == peer_slot &&
      entry.1 == room_id &&
      entry.2 == uid &&
      entry.3 == tname {
      return
    }
  }
  if self.sibling_room_tracks.length() < 8192 {
    self.sibling_room_tracks.push((peer_slot, room_id, uid, tname))
  }
}

///|
fn WorkerRuntime::remove_sibling_room_track(
  self : WorkerRuntime,
  peer_slot : Byte,
  room_id : String,
  uid : String,
  tname : String,
) -> Unit {
  let mut i = 0
  while i < self.sibling_room_tracks.length() {
    let e = self.sibling_room_tracks[i]
    if e.0 == peer_slot && e.1 == room_id && e.2 == uid && e.3 == tname {
      ignore(self.sibling_room_tracks.remove(i))
      return
    }
    i += 1
  }
}

///|
/// Purge all room tracks previously synced from a crashed/restarted sibling worker `slot`,
/// updating Worker 0's authoritative MSF room catalogs and firing `room_finished` webhooks cleanly.
fn WorkerRuntime::purge_restarted_sibling_rooms(
  self : WorkerRuntime,
  slot : Byte,
  now_ms : UInt64,
) -> Unit {
  let mut i = 0
  while i < self.sibling_room_tracks.length() {
    if self.sibling_room_tracks[i].0 == slot {
      let (_, room_id, uid, tname) = self.sibling_room_tracks.remove(i)
      if self.rooms.auto_unregister_published_track(room_id, uid, tname, now_ms)
        is Some(upd) {
        if self.cfg.worker_slot == b'\x00' {
          self.publish_room_catalog_update(upd, now_ms)
          self.maybe_reset_room_agent_dispatch(room_id)
          self.enqueue_pending_room_webhooks()
        }
      }
    } else {
      i += 1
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
  let room_id = json_str_field(obj, "room")
  let uid = json_str_field(obj, "uid")
  let tname = json_str_field(obj, "track")
  if room_id.is_empty() || uid.is_empty() {
    return
  }
  if op == "pub" {
    if tname.is_empty() {
      return
    }
    let pub_ns : @wire.TrackNamespace = {
      parts: [
        b"room",
        @cluster.string_to_utf8_bytes(room_id),
        @cluster.string_to_utf8_bytes(uid),
      ],
    }
    let had_ns = self.has_any_sibling_ns(pub_ns)
    self.record_sibling_ns(pub_ns, peer_slot)
    if !had_ns {
      self.fanout_external_ns_event(ctx, pub_ns, true, now_us)
      if self.cfg.worker_slot == b'\x00' &&
        self.cfg.workers > 1 &&
        self.cfg.cluster_kind != StandaloneDir {
        ignore(
          ctx.pending_ext_ns_announces.try_put(pub_ns) catch {
            _ => false
          },
        )
      }
    }
    self.record_sibling_room_track(peer_slot, room_id, uid, tname)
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
    self.remove_sibling_room_track(peer_slot, room_id, uid, tname)
    let room_b = @cluster.string_to_utf8_bytes(room_id)
    let uid_b = @cluster.string_to_utf8_bytes(uid)
    let tn_b = @cluster.string_to_utf8_bytes(tname)
    let ns : @wire.TrackNamespace = { parts: [b"room", room_b, uid_b], }
    self.dynacast.remove_track({ track_ns: ns, name: tn_b, })
    if self.rooms.auto_unregister_published_track(room_id, uid, tname, now_ms)
      is Some(upd) {
      if self.cfg.worker_slot == b'\x00' {
        self.publish_room_catalog_update(upd, now_ms)
        self.maybe_reset_room_agent_dispatch(room_id)
        self.enqueue_pending_room_webhooks()
      }
    }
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
/// Synchronize compliance `recorder: true` JWT sessions into `RoomManager::has_active_recorder`
/// across both standalone and multi-worker eBPF topologies.
fn WorkerRuntime::tick_sfu_recorders(
  self : WorkerRuntime,
  now_ms : UInt64,
) -> Unit {
  let live_peers : Map[@relay.PeerId, Bool] = Map([])
  let observe = fn(peer_id : @relay.PeerId, claims_opt : AuthClaims?) -> Unit {
    guard claims_opt is Some(cl) && cl.recorder else { return }
    guard extract_recorder_room_id(cl.root) is Some(room_id) else { return }
    live_peers[peer_id] = true
    if self.active_recorder_peers.contains(peer_id) {
      return
    }
    let base_uid = if cl.subject.is_empty() { "recorder" } else { cl.subject }
    // Namespace recorder identity per `(worker_slot, peer_idx, peer_gen)` so concurrent recorders
    // sharing the same JWT subject never prematurely clear each other's `has_active_recorder`!
    let uid = "__rec_\{self.cfg.worker_slot.to_int()}_\{peer_id.key.idx}_\{peer_id.key.gen}_\{base_uid}"
    self.active_recorder_peers[peer_id] = (room_id, uid)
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
          token_generation=cl.generation,
          now_ms~,
        ),
      )
      if self.rooms.sync_recorder_catalog_marker(room_id, now_ms) is Some(upd) {
        self.publish_room_catalog_update(upd, now_ms)
      }
      self.enqueue_pending_room_webhooks()
    } else {
      self.enqueue_room_sync_json({
        "op": Json::string("rec_join"),
        "room": Json::string(room_id),
        "uid": Json::string(uid),
        "track": Json::string(""),
        "gen": Json::number(cl.generation.to_double()),
      })
    }
  }
  for _, pc in self.conns {
    if !pc.closed {
      observe(pc.peer_id, pc.last_claims)
    }
  }
  for pid, wp in self.ws_peers {
    observe(pid, wp.last_claims)
  }
  let gone : Array[(@relay.PeerId, String, String)] = []
  for entry in self.active_recorder_peers {
    if !live_peers.contains(entry.0) {
      gone.push((entry.0, entry.1.0, entry.1.1))
    }
  }
  for item in gone {
    let (pid, room_id, uid) = item
    self.active_recorder_peers.remove(pid)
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
          dispatch_upstream_action(uact, now_us, now_ms, find_conn)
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
  now_ms : UInt64,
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
    let mut audio_reserved = 0L
    let demands : Array[@sfu.VideoTrackDemand] = []
    let active_ags : Array[String] = []
    let sub_lookup : Array[
      (String, UInt64, @relay.TrackId, @wire.FullTrackName),
    ] = []
    let mut ui_idx = 0
    for entry in wp.req_streams {
      if entry.1 is SubSubscribe(req_id) &&
        self.relay.subscription_track(wp.peer_id, req_id) is Some(sub_tr) {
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
    for
      sact in wp.switcher.prune_groups_not_in(active_ags, self.dynacast, now_ms) {
      self.apply_ws_switch_action(wp, sact, now_us, ctx=Some(ctx))
    }
    let allocs = wp.bwe.allocate(ws_cong, audio_reserved, demands, now_ms)
    for alloc in allocs {
      for item in sub_lookup {
        let (ag, req_id, tid, cur_sub_tr) = item
        if ag == alloc.alt_group {
          self.relay.set_subscription_max_layers(
            wp.peer_id,
            req_id,
            tid,
            alloc.max_lid,
            alloc.max_tid,
          )
          let cong_paused = alloc.layer_index < 0
          let cong_changed = self.relay.set_subscription_congestion_paused(
            wp.peer_id,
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
          if wp.switcher.active_track(ag) is None {
            ignore(
              wp.switcher.request_switch(ag, cur_sub_tr, self.dynacast, now_ms),
            )
          }
          if alloc.target_track is Some(ttr) {
            for
              sact in wp.switcher.request_switch(ag, ttr, self.dynacast, now_ms) {
              self.apply_ws_switch_action(wp, sact, now_us, ctx=Some(ctx))
            }
          }
          break
        }
      }
    }
    for sact in wp.switcher.tick(self.dynacast, now_ms) {
      self.apply_ws_switch_action(wp, sact, now_us, ctx=Some(ctx))
    }
  }
}
