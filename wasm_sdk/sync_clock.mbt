///|
/// Smooth 500 ppm Slew Clock & Shared Audio/Video Sync Playhead (`wasm_sdk`):
/// - Inspired by `moq/js` (`Slew` + `Sync`): eliminates audio pops and video micro-stutter by
///   slewing clock offset at <= 500 ppm (0.5 ms per second) during steady playback while snapping
///   immediately on large discontinuities (> 250 ms)
/// - Coordinates multiple subscribed audio and video tracks behind one shared playhead deadline
///   with bounded jitter buffer (`target_latency_ms`) and clean late-frame drop signaling

///|
let i64_max : Int64 = 0x7FFF_FFFF_FFFF_FFFFL

///|
let i64_min : Int64 = 0x8000_0000_0000_0000UL.reinterpret_as_int64()

///|
fn sat_sub_i64(a : Int64, b : Int64) -> Int64 {
  if b > 0L && a < i64_min + b {
    i64_min
  } else if b < 0L && a > i64_max + b {
    i64_max
  } else {
    a - b
  }
}

///|
fn sat_add_i64(a : Int64, b : Int64) -> Int64 {
  if b > 0L && a > i64_max - b {
    i64_max
  } else if b < 0L && a < i64_min - b {
    i64_min
  } else {
    a + b
  }
}

///|
fn sat_abs_i64(x : Int64) -> Int64 {
  if x == i64_min {
    i64_max
  } else if x < 0L {
    -x
  } else {
    x
  }
}

///|
#derive(Eq, Debug)
pub(all) struct SlewConfig {
  /// Maximum smooth clock slew rate in parts-per-million (`500` => 0.05% rate adjustment).
  max_slew_ppm : Int64
  /// Discontinuity threshold (us) above which the clock snaps immediately (`250_000us` = 250ms).
  hard_snap_us : Int64
}

///|
pub fn SlewConfig::default() -> SlewConfig {
  { max_slew_ppm: 500L, hard_snap_us: 250_000L, }
}

///|
/// Monotonic clock offset tracker converting remote media timestamps into local wall-clock
/// presentation timestamps with <= 500 ppm drift slewing.
pub struct SlewClock {
  priv cfg : SlewConfig
  priv mut initialized : Bool
  /// Estimated `(local_us - media_us)` offset in microseconds.
  priv mut offset_us : Int64
  priv mut last_update_local_us : Int64
}

///|
pub fn SlewClock::new(cfg~ : SlewConfig = SlewConfig::default()) -> SlewClock {
  { cfg, initialized: false, offset_us: 0L, last_update_local_us: 0L, }
}

///|
pub fn SlewClock::is_initialized(self : SlewClock) -> Bool {
  self.initialized
}

///|
pub fn SlewClock::offset_us(self : SlewClock) -> Int64 {
  self.offset_us
}

///|
/// Observe an incoming media frame's `(media_ts_us, arrival_local_us)` and slew the estimated
/// clock offset smoothly within `+-500 ppm`. Returns the current error in microseconds.
pub fn SlewClock::observe(
  self : SlewClock,
  media_ts_us : Int64,
  arrival_local_us : Int64,
) -> Int64 {
  let sample_offset = sat_sub_i64(arrival_local_us, media_ts_us)
  if !self.initialized {
    self.initialized = true
    self.offset_us = sample_offset
    self.last_update_local_us = arrival_local_us
    return 0L
  }
  let err = sat_sub_i64(sample_offset, self.offset_us)
  let abs_err = sat_abs_i64(err)
  if abs_err >= self.cfg.hard_snap_us {
    self.offset_us = sample_offset
    self.last_update_local_us = arrival_local_us
    return 0L
  }
  let dt_us = if arrival_local_us > self.last_update_local_us {
    sat_sub_i64(arrival_local_us, self.last_update_local_us)
  } else {
    0L
  }
  self.last_update_local_us = arrival_local_us
  // Max adjustment = `dt_us * max_slew_ppm / 1_000_000` (overflow-safe).
  let max_step = if dt_us > i64_max / 1_000_000L {
    dt_us / 1_000_000L * self.cfg.max_slew_ppm
  } else {
    dt_us * self.cfg.max_slew_ppm / 1_000_000L
  }
  let step = if max_step < 1L && dt_us > 0L { 1L } else { max_step }
  if err > 0L {
    let adj = if err < step { err } else { step }
    self.offset_us = sat_add_i64(self.offset_us, adj)
  } else if err < 0L {
    let neg_step = if abs_err < step { abs_err } else { step }
    self.offset_us = sat_sub_i64(self.offset_us, neg_step)
  }
  sat_sub_i64(sample_offset, self.offset_us)
}

///|
/// Convert a remote media timestamp into its local presentation time (us) plus jitter buffer delay.
pub fn SlewClock::presentation_time_us(
  self : SlewClock,
  media_ts_us : Int64,
  target_buffer_us : Int64,
) -> Int64 {
  sat_add_i64(sat_add_i64(media_ts_us, self.offset_us), target_buffer_us)
}

///|
#derive(Eq, Debug)
pub(all) enum RenderSchedule {
  /// Render at `present_at_us` (wait `delay_us >= 0` from `now_local_us`).
  RenderAt(present_at_us~ : Int64, delay_us~ : Int64)
  /// Frame arrived past maximum lateness budget and should be dropped (unless keyframe).
  DropLate(late_by_us~ : Int64)
}

///|
/// Shared multi-track AV synchronization playhead coordinating audio + video tracks via `SlewClock`.
pub struct SharedSyncPlayhead {
  priv clock : SlewClock
  priv mut target_buffer_us : Int64
  priv max_late_us : Int64
  priv mut has_audio : Bool
  priv mut last_audio_local_us : Int64
}

///|
pub fn SharedSyncPlayhead::new(
  target_buffer_ms~ : Int64 = 60L,
  max_late_ms~ : Int64 = 120L,
  slew_cfg~ : SlewConfig = SlewConfig::default(),
) -> SharedSyncPlayhead {
  {
    clock: SlewClock::new(cfg=slew_cfg),
    target_buffer_us: target_buffer_ms * 1_000L,
    max_late_us: max_late_ms * 1_000L,
    has_audio: false,
    last_audio_local_us: 0L,
  }
}

///|
pub fn SharedSyncPlayhead::set_target_buffer_ms(
  self : SharedSyncPlayhead,
  ms : Int64,
) -> Unit {
  self.target_buffer_us = if ms < 0L { 0L } else { ms * 1_000L }
}

///|
pub fn SharedSyncPlayhead::clock_offset_us(self : SharedSyncPlayhead) -> Int64 {
  self.clock.offset_us()
}

///|
/// Schedule an arriving audio or video frame against the shared playhead.
/// Audio frames (or the first frame if audio hasn't started) drive the `SlewClock` reference;
/// keyframes are never dropped even when late so video decoders never lose reference state!
pub fn SharedSyncPlayhead::schedule_frame(
  self : SharedSyncPlayhead,
  media_ts_us : Int64,
  now_local_us : Int64,
  is_audio~ : Bool = false,
  is_keyframe~ : Bool = false,
) -> RenderSchedule {
  if is_audio {
    self.has_audio = true
    self.last_audio_local_us = now_local_us
    ignore(self.clock.observe(media_ts_us, now_local_us))
  } else if !self.clock.is_initialized() ||
    !self.has_audio ||
    now_local_us - self.last_audio_local_us > 1_000_000L {
    // Fallback to video clock observation when publisher is muted (> 1s without audio)
    // so crystal drift never freezes `offset_us` and kills all P-frames via `DropLate`!
    ignore(self.clock.observe(media_ts_us, now_local_us))
  }
  let present_at = self.clock.presentation_time_us(
    media_ts_us,
    self.target_buffer_us,
  )
  let delta = sat_sub_i64(present_at, now_local_us)
  if delta >= 0L {
    RenderAt(present_at_us=present_at, delay_us=delta)
  } else {
    let late = sat_abs_i64(delta)
    if late > self.max_late_us && !is_keyframe {
      DropLate(late_by_us=late)
    } else {
      // Keep the original deadline so decoder/reorder time adds to arrival lateness.
      RenderAt(present_at_us=present_at, delay_us=0L)
    }
  }
}
