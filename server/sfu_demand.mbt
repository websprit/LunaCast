///|
/// Cache video ladders and speaker status by generational track ID for
/// one synchronous tick. UI priority remains local to each subscriber.
fn WorkerRuntime::collect_sfu_demands(
  self : WorkerRuntime,
  peer_id : @relay.PeerId,
  req_streams : Array[(UInt64, SubStreamKind)],
  tick_cache : Map[@relay.TrackId, @sfu.VideoTrackDemand],
) -> (
  Int64,
  Array[@sfu.VideoTrackDemand],
  Map[String, (UInt64, @relay.TrackId, @wire.FullTrackName)],
) {
  let mut audio_reserved = 0L
  let demands : Array[@sfu.VideoTrackDemand] = []
  let by_group : Map[String, (UInt64, @relay.TrackId, @wire.FullTrackName)] = Map([],
  )
  for entry in req_streams {
    guard entry.1 is SubSubscribe(req_id) &&
      self.relay.subscription_track(peer_id, req_id) is Some(tr) &&
      !is_system_reserved_namespace(tr.track_ns) &&
      !@relay.is_event_timeline_name(tr.name) else {
      continue
    }
    if is_audio_track_name(tr.name) {
      audio_reserved += 64_000L
      continue
    }
    guard self.relay.find_track(tr) is Some(tid) else { continue }
    let demand = match tick_cache.get(tid) {
      Some(d) => d
      None => {
        let (participant_id, is_active_speaker) = match
          parse_room_participant_ns(tr.track_ns) {
          Some((rid, uid)) => (uid, self.dominant_speaker(rid) == Some(uid))
          None => ("", false)
        }
        let (alt_group, layers) = self.resolve_simulcast_demand_layers(
          tr,
          track_id=tid,
        )
        let d : @sfu.VideoTrackDemand = {
          alt_group,
          participant_id,
          is_active_speaker,
          is_screen_share: is_screen_share_track_name(tr.name),
          ui_priority: 0,
          layers,
        }
        tick_cache[tid] = d
        d
      }
    }
    // Keep the first subscription when multiple renditions share an altGroup.
    if !by_group.contains(demand.alt_group) {
      by_group[demand.alt_group] = (req_id, tid, tr)
      demands.push({ ..demand, ui_priority: demands.length(), })
    }
  }
  (audio_reserved, demands, by_group)
}

///|
/// Apply the same allocation policy on both transports. The return value
/// tells QUIC whether to refresh its media watch index.
fn WorkerRuntime::schedule_sfu_peer(
  self : WorkerRuntime,
  peer_id : @relay.PeerId,
  req_streams : Array[(UInt64, SubStreamKind)],
  switcher : @sfu.SimulcastSwitcher,
  bwe : @sfu.PeerBandwidthAllocator,
  congestion : @sfu.TransportCongestion,
  tick_cache : Map[@relay.TrackId, @sfu.VideoTrackDemand],
  now_us : Int64,
  apply_action : (@sfu.SwitchAction) -> Unit,
  probe_idle_base~ : Bool = false,
  hold_video~ : Bool = false,
) -> Bool {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let (audio_reserved, demands, by_group) = self.collect_sfu_demands(
    peer_id, req_streams, tick_cache,
  )
  let mut dirty = false
  let before = switcher.group_count()
  for
    act in switcher.prune_groups_not_in(
      by_group.keys().to_array(),
      self.dynacast,
      now_ms,
    ) {
    dirty = true
    apply_action(act)
  }
  if switcher.group_count() != before {
    dirty = true
  }
  // Do not count the previous high rendition while a switch awaits its IDR.
  let base_video_drains = if probe_idle_base &&
    audio_reserved > 0L &&
    demands.length() == 1 &&
    !demands[0].layers.is_empty() &&
    by_group.get(demands[0].alt_group) is Some((req, tid, tr)) &&
    tr == demands[0].layers[0].track {
    self.relay.subscription_video_drains(peer_id, req, tid)
  } else {
    0UL
  }
  for
    alloc in bwe.allocate(
      congestion,
      audio_reserved,
      demands,
      now_ms,
      probe_idle_base~,
      base_video_drains~,
      audio_drains=if probe_idle_base &&
        audio_reserved == 64_000L &&
        demands.length() == 1 {
        self.relay.peer_audio_drains(peer_id)
      } else {
        0UL
      },
    ) {
    let ag = alloc.alt_group
    guard by_group.get(ag) is Some((req_id, tid, tr)) else { continue }
    self.relay.set_subscription_max_layers(
      peer_id,
      req_id,
      tid,
      alloc.max_lid,
      alloc.max_tid,
    )
    // Keep a temporary delivery hold separate from layer affordability:
    // resume the funded base on a timely pong without accumulating a
    // new exponential layer-upgrade delay for every backed-up marker.
    let paused = hold_video || alloc.layer_index < 0
    let changed = self.relay.set_subscription_congestion_paused(
      peer_id, req_id, tid, paused,
    )
    if group_trace_enabled && (paused || changed) {
      trace_video_group(
        tr,
        if !paused {
          "resume"
        } else if changed {
          "pause"
        } else {
          "held"
        },
        bwe.last_budget_bps().reinterpret_as_uint64(),
      )
      if paused {
        trace_video_group(
          tr,
          "audio_bps",
          audio_reserved.reinterpret_as_uint64(),
        )
        trace_video_group(tr, "pto", congestion.pto_count.to_uint64())
        trace_video_group(
          tr,
          "cwnd",
          congestion.cwnd_bytes.reinterpret_as_uint64(),
        )
        trace_video_group(
          tr,
          "flight",
          congestion.in_flight_bytes.reinterpret_as_uint64(),
        )
      }
    }
    if changed && !paused {
      self.dispatch_dynacast_action(
        @sfu.SeedKeyframe(track=tr, attempt=0),
        now_us,
      )
    }
    // Seed the bound rendition before starting a keyframe-gated switch.
    if switcher.active_track(ag) is None &&
      !switcher.request_switch(ag, tr, self.dynacast, now_ms).is_empty() {
      dirty = true
    }
    if alloc.target_track is Some(target) {
      for act in switcher.request_switch(ag, target, self.dynacast, now_ms) {
        dirty = true
        apply_action(act)
      }
    }
  }
  for act in switcher.tick(self.dynacast, now_ms) {
    dirty = true
    apply_action(act)
  }
  dirty
}
