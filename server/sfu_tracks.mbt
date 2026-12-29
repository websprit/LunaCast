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
  if !self.temporal_rates.is_empty() &&
    self.relay.find_track(track) is Some(tid) {
    self.temporal_rates.remove(tid)
  }
  if self.is_track_role_muted(track) {
    self.relay.set_track_muted(track, true)
  }
  let event_timeline = @relay.is_event_timeline_name(track.name)
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  if parse_room_participant_ns(track.track_ns) is Some((room_id, uid)) {
    if self.cfg.auto_room_catalog &&
      check_room_participant_quota(self.rooms, self.cfg, room_id, uid)
      is Some(q_err) {
      self.audit("quota_exceeded", uid, room_id, uid, 429, detail=q_err)
      return
    }
    if !event_timeline {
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
    }
    if self.cfg.auto_room_catalog {
      if (Some(@cluster.decode_utf8_strict(track.name[:])) catch { _ => None })
        is Some(tname) {
        let (caps, gen) = self.published_track_caps(peer_id, track)
        let update = self.rooms.auto_register_published_track(
          room_id,
          uid,
          tname,
          caps,
          now_ms,
          token_generation=gen,
        )
        if update is Some(upd) {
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
        }
        // An overlapping publication often changes no catalog fields.
        // Its ownership still needs to survive snapshots and sibling exits.
        if update is Some(_) ||
          self.rooms
          .resolve_participant_tracks(room_id, uid, "")
          .contains(track) {
          self.publication_seq += 1L
          let publication = self.publication_seq
          let key : RoomTrackKey = { room: room_id, uid, name: tname, }
          self.local_room_tracks[key] = (peer_id, publication)
          if self.cfg.gossip_room_catalog {
            self.gossip_rooms.record_publication(key, caps, gen)
          }
          if self.cfg.workers > 1 {
            self.enqueue_room_sync_json(
              room_publish_sync(room_id, uid, tname, caps, gen, publication~),
            )
          }
        }
      }
    }
  }
  if event_timeline {
    return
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
  owner? : @relay.PeerId,
) -> Unit {
  if self.cfg.server_mode == Relay ||
    is_system_reserved_namespace(track.track_ns) {
    return
  }
  if self.cfg.auto_room_catalog && RoomTrackKey::from_track(track) is Some(key) {
    if self.local_room_tracks.get(key) is Some((pid, publication)) {
      if owner is Some(exiting) && exiting != pid {
        return
      }
      self.local_room_tracks.remove(key)
      if self.cfg.gossip_room_catalog {
        self.gossip_rooms.announced.remove(key)
      }
      self.announce_retired_track(key, publication)
    }
    if self.has_room_source(key) {
      return
    }
  }
  self.cleanup_sfu_track(track, now_ms)
}

///|
fn WorkerRuntime::cleanup_sfu_track(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  now_ms : UInt64,
) -> Unit {
  if !self.temporal_rates.is_empty() &&
    self.relay.find_track(track) is Some(tid) {
    self.temporal_rates.remove(tid)
  }
  if self.is_track_role_muted(track) {
    self.relay.set_track_muted(track, true)
  }
  if !@relay.is_event_timeline_name(track.name) {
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
  }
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
  // A revoked worker may disconnect before sending its unpublish. A stale
  // owner would prevent cleanup of the last track on this worker.
  self.sibling_room_tracks.retain((key, _) => {
    key.1.room != room_id || key.1.uid != uid
  })
  if self.room_speakers.get(room_id) is Some(obs) {
    obs.remove_participant(uid)
  }
  for tr in tracks {
    self.on_sfu_track_unpublished(tr, now_ms)
  }
  self.maybe_reset_room_agent_dispatch(room_id)
}
