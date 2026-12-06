///|
/// MOQT-Native Asymmetric Dynacast Controller (`sfu`):
/// - Eliminates wasted publisher upload bitrate by issuing `REQUEST_UPDATE(PAUSED=1)` when a
///   Simulcast layer has zero active consumers AND zero active layer-switch holds
/// - Asymmetric debounce:
///   * **0 -> 1 (Wakeup)**: 0ms immediate pass-through emitting `ResumeUpstream` (`PAUSED=0` +
///     `NEW_GROUP_REQUEST=0`) plus exponential keyframe seeding retries (`200ms -> 400ms -> 800ms
///     -> 1600ms`) until `on_keyframe_observed` confirms an IDR arrived
///   * **>0 -> 0 (Sleep)**: 3–5s debounce (`pause_debounce_ms = 4000ms`) before emitting
///     `PauseUpstream` (`PAUSED=1`), cancelling immediately if a viewer rejoins
/// - Protects Simulcast transitions via explicit `switching_hold_count` reference locks so neither
///   the outgoing nor the incoming layer gets paused mid-switch

///|
#derive(Eq, Debug)
pub(all) struct DynacastConfig {
  pause_debounce_ms : UInt64
  keyframe_seed_initial_ms : UInt64
  keyframe_seed_max_retries : Int32
}

///|
pub fn DynacastConfig::default() -> DynacastConfig {
  {
    pause_debounce_ms: 4_000UL,
    keyframe_seed_initial_ms: 200UL,
    keyframe_seed_max_retries: 4,
  }
}

///|
#derive(Eq, Debug)
pub(all) enum DynacastAction {
  /// Wake upstream layer (`REQUEST_UPDATE(PAUSED=0, NEW_GROUP_REQUEST=0)`).
  ResumeUpstream(track~ : @wire.FullTrackName, new_group_request~ : UInt64)
  /// Retry keyframe request (`REQUEST_UPDATE(NEW_GROUP_REQUEST=0)`) while awaiting first IDR.
  SeedKeyframe(track~ : @wire.FullTrackName, attempt~ : Int32)
  /// Pause idle upstream layer (`REQUEST_UPDATE(PAUSED=1)`).
  PauseUpstream(track~ : @wire.FullTrackName)
}

///|
priv struct DynacastTrackState {
  track : @wire.FullTrackName
  mut subscriber_count : Int32
  mut switching_hold_count : Int32
  mut upstream_paused : Bool
  mut pause_deadline_ms : UInt64?
  mut awaiting_keyframe : Bool
  mut next_seed_ms : UInt64
  mut seed_attempts : Int32
}

///|
pub struct DynacastController {
  priv cfg : DynacastConfig
  priv tracks : Map[Bytes, DynacastTrackState]
}

///|
pub fn DynacastController::new(
  cfg~ : DynacastConfig = DynacastConfig::default(),
) -> DynacastController {
  { cfg, tracks: Map([]), }
}

///|
fn DynacastController::get_or_init(
  self : DynacastController,
  track : @wire.FullTrackName,
) -> DynacastTrackState {
  let k = @relay.encode_track_key(track)
  match self.tracks.get(k) {
    Some(st) => st
    None => {
      let st : DynacastTrackState = {
        track,
        subscriber_count: 0,
        switching_hold_count: 0,
        upstream_paused: true,
        pause_deadline_ms: None,
        awaiting_keyframe: false,
        next_seed_ms: 0UL,
        seed_attempts: 0,
      }
      self.tracks[k] = st
      st
    }
  }
}

///|
fn DynacastTrackState::effective_demand(self : DynacastTrackState) -> Int32 {
  self.subscriber_count + self.switching_hold_count
}

///|
fn DynacastController::reconcile_demand(
  self : DynacastController,
  st : DynacastTrackState,
  now_ms : UInt64,
) -> Array[DynacastAction] {
  let out : Array[DynacastAction] = []
  let demand = st.effective_demand()
  if demand > 0 {
    st.pause_deadline_ms = None
    if st.upstream_paused {
      // 0ms immediate wake-up + keyframe seeder arming!
      st.upstream_paused = false
      st.awaiting_keyframe = true
      st.seed_attempts = 0
      st.next_seed_ms = now_ms + self.cfg.keyframe_seed_initial_ms
      out.push(ResumeUpstream(track=st.track, new_group_request=0UL))
    }
  } else if !st.upstream_paused && st.pause_deadline_ms is None {
    st.pause_deadline_ms = Some(now_ms + self.cfg.pause_debounce_ms)
  }
  out
}

///|
/// Register a freshly published track as initially active (`upstream_paused = false`) so zero-viewer
/// Simulcast layers and solo room participants arm the 4s pause debounce timer cleanly!
pub fn DynacastController::on_track_published(
  self : DynacastController,
  track : @wire.FullTrackName,
  count : Int32,
  now_ms : UInt64,
) -> Array[DynacastAction] {
  let st = self.get_or_init(track)
  st.upstream_paused = false
  st.subscriber_count = if count < 0 { 0 } else { count }
  self.reconcile_demand(st, now_ms)
}

///|
/// Update the active unpaused subscriber count for `track` and immediately trigger 0ms wakeup on
/// `0 -> >0` or arm the 3–5s pause debounce timer on `>0 -> 0`.
pub fn DynacastController::set_subscriber_count(
  self : DynacastController,
  track : @wire.FullTrackName,
  count : Int32,
  now_ms : UInt64,
) -> Array[DynacastAction] {
  let st = self.get_or_init(track)
  st.subscriber_count = if count < 0 { 0 } else { count }
  self.reconcile_demand(st, now_ms)
}

///|
/// Acquire a transition hold lock (prevents pausing `track` while a Simulcast switch overlaps).
pub fn DynacastController::acquire_switch_hold(
  self : DynacastController,
  track : @wire.FullTrackName,
  now_ms : UInt64,
) -> Array[DynacastAction] {
  let st = self.get_or_init(track)
  st.switching_hold_count += 1
  self.reconcile_demand(st, now_ms)
}

///|
/// Release a transition hold lock once a Simulcast switch commits or aborts.
pub fn DynacastController::release_switch_hold(
  self : DynacastController,
  track : @wire.FullTrackName,
  now_ms : UInt64,
) -> Array[DynacastAction] {
  let st = self.get_or_init(track)
  if st.switching_hold_count > 0 {
    st.switching_hold_count -= 1
  }
  self.reconcile_demand(st, now_ms)
}

///|
/// Inform Dynacast that an independent keyframe arrived on `track`, halting keyframe seeding retries.
pub fn DynacastController::on_keyframe_observed(
  self : DynacastController,
  track : @wire.FullTrackName,
) -> Unit {
  let k = @relay.encode_track_key(track)
  if self.tracks.get(k) is Some(st) {
    st.awaiting_keyframe = false
    st.seed_attempts = 0
  }
}

///|
/// Advance debounce and exponential keyframe seeding timers at `now_ms`.
pub fn DynacastController::tick(
  self : DynacastController,
  now_ms : UInt64,
) -> Array[DynacastAction] {
  let out : Array[DynacastAction] = []
  for _, st in self.tracks {
    if st.effective_demand() == 0 && !st.upstream_paused {
      if st.pause_deadline_ms is Some(dl) && now_ms >= dl {
        st.upstream_paused = true
        st.pause_deadline_ms = None
        st.awaiting_keyframe = false
        out.push(PauseUpstream(track=st.track))
      }
    } else if !st.upstream_paused &&
      st.awaiting_keyframe &&
      st.seed_attempts < self.cfg.keyframe_seed_max_retries &&
      now_ms >= st.next_seed_ms {
      st.seed_attempts += 1
      let shift = if st.seed_attempts > 4 { 4 } else { st.seed_attempts }
      st.next_seed_ms = now_ms + (self.cfg.keyframe_seed_initial_ms << shift)
      out.push(SeedKeyframe(track=st.track, attempt=st.seed_attempts))
    }
  }
  out
}

///|
pub fn DynacastController::is_paused(
  self : DynacastController,
  track : @wire.FullTrackName,
) -> Bool {
  let k = @relay.encode_track_key(track)
  match self.tracks.get(k) {
    Some(st) => st.upstream_paused
    None => true
  }
}

///|
pub fn DynacastController::remove_track(
  self : DynacastController,
  track : @wire.FullTrackName,
) -> Unit {
  self.tracks.remove(@relay.encode_track_key(track))
}

///|
/// Build standard MOQT `draft-23` `REQUEST_UPDATE` parameters for a `DynacastAction`.
pub fn dynacast_action_params(
  action : DynacastAction,
) -> Array[@wire.MessageParam] {
  match action {
    ResumeUpstream(new_group_request~, ..) =>
      [
        { ptype: @wire.param_paused, value: @wire.U8(b'\x00'), },
        {
          ptype: @wire.param_new_group_request,
          value: @wire.VarInt(new_group_request),
        },
      ]
    SeedKeyframe(..) =>
      [{ ptype: @wire.param_new_group_request, value: @wire.VarInt(0UL), }]
    PauseUpstream(..) =>
      [{ ptype: @wire.param_paused, value: @wire.U8(b'\x01'), }]
  }
}
