///|
/// Live SFU Controller Runtime Wiring (`server/sfu_scheduler.mbt`):
/// Connects all four Sans-I/O `@sfu` schedulers into the live `WorkerRuntime` media & control loops:
/// 1. `ActiveSpeakerObserver` (per room): fed zero-decryption `@loc.LocFastMeta` audio levels on
///    every incoming audio chunk; evaluated every 100ms to boost dominant speaker video priority.
/// 2. `DynacastController`: tracks live downstream subscriber demand per published track, emitting
///    MOQT `draft-23` `REQUEST_UPDATE(PAUSED=0/1, NEW_GROUP_REQUEST=0)` onto upstream `PubTrack`
///    bidirectional streams with 0ms wakeups, exponential IDR seeding, and 4s sleep debounce.
/// 3. `PeerBandwidthAllocator` + `SimulcastSwitcher` (per subscriber connection): samples live QUIC
///    `Session.sender` congestion every 100ms (`sample_quic_congestion`), runs horizontal water-fill
///    allocation reserving audio first, enforces `set_subscription_max_tid` on `PeerPacer`, and
///    drives keyframe-gated Simulcast layer transitions.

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
  let s = (@cluster.decode_utf8_strict(name[:]) catch { _ => "" }).to_lower()
  s == "audio" || s == "mic" || s == "microphone" || s.has_prefix("audio")
}

///|
fn is_screen_share_track_name(name : Bytes) -> Bool {
  let s = (@cluster.decode_utf8_strict(name[:]) catch { _ => "" }).to_lower()
  s == "screen" || s.has_prefix("screen") || s.contains("share")
}

///|
fn default_alt_group_key(track : @wire.FullTrackName) -> String {
  let ns_s = format_namespace_slash(track.track_ns)
  let name_s = @cluster.decode_utf8_strict(track.name[:]) catch { _ => "track" }
  "\{ns_s}/\{name_s}"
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
    pc.bwe.last_budget_bps()
  } else {
    0L
  }
}

///|
/// Deliver one `DynacastAction` as an upstream MOQT `REQUEST_UPDATE` on the publisher's `PubTrack`
/// bidirectional stream (if published locally on this worker).
fn WorkerRuntime::dispatch_dynacast_action(
  self : WorkerRuntime,
  act : @sfu.DynacastAction,
  now_us : Int64,
) -> Unit {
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
}

///|
/// Register a newly published local track with room `ActiveSpeakerObserver` & `DynacastController`.
fn WorkerRuntime::on_sfu_track_published(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  now_us : Int64,
) -> Unit {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  if parse_room_participant_ns(track.track_ns) is Some((room_id, uid)) {
    let obs = match self.room_speakers.get(room_id) {
      Some(o) => o
      None => {
        let o = @sfu.ActiveSpeakerObserver::new()
        self.room_speakers[room_id] = o
        o
      }
    }
    if !is_audio_track_name(track.name) {
      obs.bind_participant_video(uid, Some(track))
    }
  }
  let sub_cnt = self.relay.active_unpaused_subscribers(track)
  for act in self.dynacast.set_subscriber_count(track, sub_cnt, now_ms) {
    self.dispatch_dynacast_action(act, now_us)
  }
}

///|
/// Clean up SFU controller state when a local track is unpublished.
fn WorkerRuntime::on_sfu_track_unpublished(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  now_ms : UInt64,
) -> Unit {
  self.dynacast.remove_track(track)
  let ag = default_alt_group_key(track)
  for _, pc in self.conns {
    pc.bwe.remove_group(ag)
    ignore(pc.switcher.remove_group(ag, self.dynacast, now_ms))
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
}

///|
/// Fast-path media ingestion hook: feeds audio levels to `ActiveSpeakerObserver` and keyframe
/// observations to `DynacastController` + subscriber `SimulcastSwitcher`s.
fn WorkerRuntime::on_sfu_media_ingested(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  fobj : @relay.FastObjectRef,
  now_us : Int64,
) -> Unit {
  if !fobj.is_first_piece() || fobj.status != @wire.obj_status_normal {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  if fobj.meta.has_audio_level() {
    if parse_room_participant_ns(track.track_ns) is Some((room_id, uid)) {
      let obs = match self.room_speakers.get(room_id) {
        Some(o) => o
        None => {
          let o = @sfu.ActiveSpeakerObserver::new()
          self.room_speakers[room_id] = o
          o
        }
      }
      obs.on_audio_meta(uid, fobj.meta, now_ms)
    }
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
  let ag = default_alt_group_key(track)
  for _, pc in self.conns {
    if pc.closed {
      continue
    }
    if pc.switcher.active_track(ag) is Some(_) ||
      pc.switcher.pending_track(ag) is Some(_) {
      let (_, sacts) = pc.switcher.on_object_meta(
        ag,
        track,
        fobj.meta,
        self.dynacast,
        now_ms,
        group_id=fobj.group_id,
        object_id=fobj.object_id,
      )
      for sact in sacts {
        if sact is @sfu.Dynacast(dact) {
          self.dispatch_dynacast_action(dact, now_us)
        }
      }
    }
  }
}

///|
/// Execute the 100ms SFU control plane tick across rooms, publishers, and downstream subscribers.
fn WorkerRuntime::tick_sfu_controllers(
  self : WorkerRuntime,
  now_us : Int64,
) -> Unit {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  if self.last_sfu_tick_ms != 0UL &&
    now_ms > self.last_sfu_tick_ms &&
    now_ms - self.last_sfu_tick_ms < sfu_tick_interval_ms {
    return
  }
  self.last_sfu_tick_ms = if now_ms == 0UL { 1UL } else { now_ms }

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
      let cnt = self.relay.active_unpaused_subscribers(tr)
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
    let sub_Lookup : Array[(String, UInt64, @relay.TrackId)] = []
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
        let ag = default_alt_group_key(sub_tr)
        demands.push({
          alt_group: ag,
          participant_id: part_id,
          is_active_speaker: is_dom,
          is_screen_share: is_screen_share_track_name(sub_tr.name),
          ui_priority: ui_idx,
          layers: [
            {
              layer_id: "base",
              track: sub_tr,
              bitrate_bps: 400_000L,
              max_tid: b'\x00',
            },
            {
              layer_id: "full",
              track: sub_tr,
              bitrate_bps: 1_200_000L,
              max_tid: b'\x07',
            },
          ],
        })
        sub_Lookup.push((ag, req_id, tid))
        ui_idx += 1
      }
    }
    let allocs = pc.bwe.allocate(cong, audio_reserved, demands, now_ms)
    for alloc in allocs {
      for item in sub_Lookup {
        let (ag, req_id, tid) = item
        if ag == alloc.alt_group {
          self.relay.set_subscription_max_tid(
            pc.peer_id,
            req_id,
            tid,
            alloc.max_tid,
          )
          if alloc.target_track is Some(ttr) {
            for
              sact in pc.switcher.request_switch(ag, ttr, self.dynacast, now_ms) {
              if sact is @sfu.Dynacast(dact) {
                self.dispatch_dynacast_action(dact, now_us)
              }
            }
          }
          break
        }
      }
    }
    for sact in pc.switcher.tick(self.dynacast, now_ms) {
      if sact is @sfu.Dynacast(dact) {
        self.dispatch_dynacast_action(dact, now_us)
      }
    }
  }
}
