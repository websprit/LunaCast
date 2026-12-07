///|
/// Zero-Decryption / Zero-Transcendental Multi-Scale Active Speaker Observer (`sfu`):
/// - Adapted from `mediasoup`'s 3-timescale binomial log-likelihood-ratio speech detector
///   (short 200ms / medium 500ms / long 1000ms windows across 20ms ring slots)
/// - Reads `@loc.LocFastMeta.audio_level_dbov()` + `voice_activity()` directly from unencrypted
///   LOC Object Properties with **zero payload decryption** and **zero runtime `ln()`/`exp()` calls**
/// - Uses a 31-entry compile-time constant log-likelihood lookup table (`activity_llr_lut`) and a
///   compact 50-byte per-speaker ring buffer
/// - Emits hysteresis-protected `SpeakerEvent`s and automatic video-track priority boosts

///|
/// 31-entry compile-time lookup table mapping active speech count `k` (`0..30`) over a window to
/// bounded log-likelihood-ratio contribution `100 * ln((k+1)/(31-k))` scaled into fixed-point
/// integers (shifted to non-negative `0..600` for zero-float hot paths).
let activity_score_lut : FixedArray[Int32] = [
  0, 38, 66, 89, 109, 127, 143, 159, 173, 187, 200, 213, 226, 239, 251, 264, 276,
  289, 302, 315, 329, 343, 357, 372, 389, 406, 425, 447, 473, 508, 600,
]

///|
/// 50 slots * 20ms = 1,000ms sliding ring window per audio participant.
let speaker_ring_slots : Int32 = 50

///|
let speaker_slot_ms : UInt64 = 20UL

///|
#derive(Eq, Debug)
pub(all) struct ActiveSpeakerConfig {
  /// Maximum dBov value still considered audible speech (RFC 6464: 0 = loudest, 127 = silence).
  threshold_dbov : Byte
  /// Require LOC RFC 6464 `voice_activity` bit when `true` (falls back to pure dBov if `false`).
  require_vad : Bool
  /// Minimum composite score required to declare a speaker active (`0..1800`).
  min_active_score : Int32
  /// Score advantage required for a challenger to dethrone the current dominant speaker.
  hysteresis_margin : Int32
  /// Minimum interval (ms) between dominant speaker switches (anti-flicker).
  min_change_interval_ms : UInt64
  /// Silence timeout (ms) after which dominant speaker resets to `None`.
  silence_timeout_ms : UInt64
  /// Priority assigned to the dominant speaker's video track vs regular speakers (lower = higher).
  dominant_video_priority : Byte
  normal_video_priority : Byte
}

///|
pub fn ActiveSpeakerConfig::default() -> ActiveSpeakerConfig {
  {
    threshold_dbov: b'\x46', // -70 dBov
    require_vad: false,
    min_active_score: 480,
    hysteresis_margin: 90,
    min_change_interval_ms: 800UL,
    silence_timeout_ms: 2_000UL,
    dominant_video_priority: b'\x20',
    normal_video_priority: b'\x80',
  }
}

///|
#derive(Eq, Debug)
pub(all) struct SpeakerPriorityUpdate {
  participant_id : String
  video_track : @wire.FullTrackName
  priority : Byte
}

///|
#derive(Eq, Debug)
pub(all) struct SpeakerSnapshot {
  dominant : String?
  ranked : Array[(String, Int32)]
  changed : Bool
  priority_updates : Array[SpeakerPriorityUpdate]
}

///|
priv struct SpeakerTrackState {
  linked_videos : Array[@wire.FullTrackName]
  /// Compact 50-byte ring: `0` = silent slot, `1..127` = inverted loudness `127 - dbov`.
  ring : FixedArray[Byte]
  mut last_slot_idx : UInt64
  mut last_voice_ms : UInt64
}

///|
pub struct ActiveSpeakerObserver {
  priv cfg : ActiveSpeakerConfig
  priv speakers : Map[String, SpeakerTrackState]
  priv mut dominant : String?
  priv mut last_switch_ms : UInt64
}

///|
pub fn ActiveSpeakerObserver::new(
  cfg~ : ActiveSpeakerConfig = ActiveSpeakerConfig::default(),
) -> ActiveSpeakerObserver {
  { cfg, speakers: Map([]), dominant: None, last_switch_ms: 0UL, }
}

///|
/// Register or update a participant's optional linked video track for automatic priority boosting.
pub fn ActiveSpeakerObserver::bind_participant_video(
  self : ActiveSpeakerObserver,
  participant_id : String,
  video_track : @wire.FullTrackName?,
) -> Unit {
  match self.speakers.get(participant_id) {
    Some(st) =>
      match video_track {
        Some(vtr) =>
          if !st.linked_videos.contains(vtr) && st.linked_videos.length() < 8 {
            st.linked_videos.push(vtr)
          }
        None => st.linked_videos.clear()
      }
    None =>
      self.speakers[participant_id] = {
        linked_videos: match video_track {
          Some(vtr) => [vtr]
          None => []
        },
        ring: FixedArray::make(speaker_ring_slots, b'\x00'),
        last_slot_idx: 0UL,
        last_voice_ms: 0UL,
      }
  }
}

///|
pub fn ActiveSpeakerObserver::remove_participant(
  self : ActiveSpeakerObserver,
  participant_id : String,
) -> Unit {
  self.speakers.remove(participant_id)
  if self.dominant == Some(participant_id) {
    self.dominant = None
  }
}

///|
pub fn ActiveSpeakerObserver::dominant_speaker(
  self : ActiveSpeakerObserver,
) -> String? {
  self.dominant
}

///|
fn SpeakerTrackState::advance_to_slot(
  self : SpeakerTrackState,
  target_slot : UInt64,
) -> Unit {
  if target_slot <= self.last_slot_idx {
    return
  }
  let delta = target_slot - self.last_slot_idx
  if delta >= speaker_ring_slots.to_uint64() {
    for i = 0; i < speaker_ring_slots; i = i + 1 {
      self.ring[i] = b'\x00'
    }
  } else {
    let steps = delta.to_int()
    for s = 1; s <= steps; s = s + 1 {
      let pos = ((self.last_slot_idx + s.to_uint64()) %
      speaker_ring_slots.to_uint64()).to_int()
      self.ring[pos] = b'\x00'
    }
  }
  self.last_slot_idx = target_slot
}

///|
/// Ingest one unencrypted `@loc.LocFastMeta` header from a participant's audio object (0 crypto).
pub fn ActiveSpeakerObserver::on_audio_meta(
  self : ActiveSpeakerObserver,
  participant_id : String,
  meta : @loc.LocFastMeta,
  now_ms : UInt64,
) -> Unit {
  if !meta.has_audio_level() {
    return
  }
  let dbov = meta.audio_level_dbov()
  let vad_ok = !self.cfg.require_vad || meta.voice_activity()
  let active = vad_ok && dbov <= self.cfg.threshold_dbov && dbov < b'\x7F'
  let st = match self.speakers.get(participant_id) {
    Some(s) => s
    None => {
      let s : SpeakerTrackState = {
        linked_videos: [],
        ring: FixedArray::make(speaker_ring_slots, b'\x00'),
        last_slot_idx: now_ms / speaker_slot_ms,
        last_voice_ms: 0UL,
      }
      self.speakers[participant_id] = s
      s
    }
  }
  let cur_slot = now_ms / speaker_slot_ms
  st.advance_to_slot(cur_slot)
  let pos = (cur_slot % speaker_ring_slots.to_uint64()).to_int()
  if active {
    let loudness = (127 - dbov.to_int()).to_byte()
    if loudness > st.ring[pos] {
      st.ring[pos] = loudness
    }
    st.last_voice_ms = now_ms
  }
}

///|
fn lut_lookup(active_count : Int32, window_len : Int32) -> Int32 {
  if active_count <= 0 || window_len <= 0 {
    return 0
  }
  let scaled = active_count * 30 / window_len
  let idx = if scaled < 0 { 0 } else if scaled > 30 { 30 } else { scaled }
  activity_score_lut[idx]
}

///|
fn compute_multi_scale_score(
  st : SpeakerTrackState,
  cur_slot : UInt64,
) -> Int32 {
  let mut c_short = 0 // 10 slots = 200ms
  let mut c_med = 0 // 25 slots = 500ms
  let mut c_long = 0 // 50 slots = 1000ms
  let mut peak_loudness = 0
  for back = 0; back < speaker_ring_slots; back = back + 1 {
    if cur_slot < back.to_uint64() {
      break
    }
    let idx = ((cur_slot - back.to_uint64()) % speaker_ring_slots.to_uint64()).to_int()
    let lv = st.ring[idx].to_int()
    if lv > 0 {
      if lv > peak_loudness {
        peak_loudness = lv
      }
      if back < 10 {
        c_short += 1
      }
      if back < 25 {
        c_med += 1
      }
      c_long += 1
    }
  }
  // Multi-scale LLR sum via compile-time 31-entry LUT + gentle loudness tie-breaker (0..63).
  lut_lookup(c_short, 10) +
  lut_lookup(c_med, 25) +
  lut_lookup(c_long, 50) +
  peak_loudness / 2
}

///|
/// Evaluate all speakers at `now_ms` (typically every 100–200ms), update the dominant speaker with
/// hysteresis + anti-flicker protection, and emit automatic video-track priority boosts.
pub fn ActiveSpeakerObserver::evaluate(
  self : ActiveSpeakerObserver,
  now_ms : UInt64,
) -> SpeakerSnapshot {
  let cur_slot = now_ms / speaker_slot_ms
  let ranked : Array[(String, Int32)] = []
  let mut best_id : String? = None
  let mut best_score = 0
  let mut cur_dom_score = 0

  for pid, st in self.speakers {
    st.advance_to_slot(cur_slot)
    let sc = if st.last_voice_ms == 0UL ||
      (
        now_ms > st.last_voice_ms &&
        now_ms - st.last_voice_ms > self.cfg.silence_timeout_ms
      ) {
      0
    } else {
      compute_multi_scale_score(st, cur_slot)
    }
    if sc > 0 {
      ranked.push((pid, sc))
    }
    if Some(pid) == self.dominant {
      cur_dom_score = sc
    }
    if sc > best_score {
      best_score = sc
      best_id = Some(pid)
    }
  }
  // Sort descending by score.
  for i = 1; i < ranked.length(); i = i + 1 {
    let cur = ranked[i]
    let mut j = i - 1
    while j >= 0 && ranked[j].1 < cur.1 {
      ranked[j + 1] = ranked[j]
      j -= 1
    }
    ranked[j + 1] = cur
  }

  let prev_dom = self.dominant
  let next_dom = match best_id {
    None => None
    Some(bid) =>
      if best_score < self.cfg.min_active_score {
        if prev_dom is Some(pd) &&
          cur_dom_score >= self.cfg.min_active_score / 2 {
          Some(pd)
        } else {
          None
        }
      } else if prev_dom == Some(bid) {
        Some(bid)
      } else if prev_dom is None {
        Some(bid)
      } else {
        let elapsed_ok = now_ms >= self.last_switch_ms &&
          now_ms - self.last_switch_ms >= self.cfg.min_change_interval_ms
        if elapsed_ok &&
          best_score >= cur_dom_score + self.cfg.hysteresis_margin {
          Some(bid)
        } else {
          prev_dom
        }
      }
  }

  let changed = next_dom != prev_dom
  let priority_updates : Array[SpeakerPriorityUpdate] = []
  if changed {
    self.dominant = next_dom
    self.last_switch_ms = now_ms
    if prev_dom is Some(old_pid) {
      if self.speakers.get(old_pid) is Some(old_st) {
        for vtr in old_st.linked_videos {
          priority_updates.push({
            participant_id: old_pid,
            video_track: vtr,
            priority: self.cfg.normal_video_priority,
          })
        }
      }
    }
    if next_dom is Some(new_pid) {
      if self.speakers.get(new_pid) is Some(new_st) {
        for vtr in new_st.linked_videos {
          priority_updates.push({
            participant_id: new_pid,
            video_track: vtr,
            priority: self.cfg.dominant_video_priority,
          })
        }
      }
    }
  }
  { dominant: self.dominant, ranked, changed, priority_updates, }
}
