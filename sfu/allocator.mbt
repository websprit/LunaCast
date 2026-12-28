///|
/// Cross-Track Horizontal Water-Filling Peer Bandwidth Allocator (`sfu`):
/// - Ingests real QUIC transport congestion snapshots (`pacing_rate_bps`, `cwnd_bytes`,
///   `in_flight_bytes`, `rtt_ms`, `pto_count`) plus optional JWT `rate` caps
/// - Hard-reserves all active audio tracks first so voice is NEVER starved by video
/// - Water-fills remaining video budget across subscribed MSF `altGroup` simulcast ladders in
///   priority order: `Active Speaker > Screen Share > UI Priority`
/// - Eliminates layer oscillation (ping-pong) with:
///   * **1.2x upgrade headroom cushion**: upgrades only when surplus >= 1.2x delta bitrate
///   * **3s -> 2min exponential BWE backoff**: downgrades arm an exponential upgrade cooldown

///|
#derive(Eq, Debug)
pub(all) struct TransportCongestion {
  /// Estimated downlink pacing rate in bits per second (`moonquic` `pacing_rate() * 8_000_000`).
  pacing_rate_bps : Int64
  cwnd_bytes : Int64
  in_flight_bytes : Int64
  rtt_ms : Int64
  pto_count : Int32
  /// Optional JWT `rate` hard ceiling in bps (`0` = unlimited).
  jwt_rate_cap_bps : Int64
}

///|
pub fn TransportCongestion::unconstrained(
  pacing_rate_bps : Int64,
) -> TransportCongestion {
  {
    pacing_rate_bps,
    cwnd_bytes: 262_144L,
    in_flight_bytes: 0L,
    rtt_ms: 20L,
    pto_count: 0,
    jwt_rate_cap_bps: 0L,
  }
}

///|
/// One simulcast layer inside an MSF `altGroup` ladder (ordered lowest -> highest bitrate).
#derive(Eq, Debug)
pub(all) struct SimulcastLayer {
  layer_id : String
  track : @wire.FullTrackName
  bitrate_bps : Int64
  max_tid : Byte
}

///|
#derive(Eq, Debug)
pub(all) struct VideoTrackDemand {
  alt_group : String
  participant_id : String
  is_active_speaker : Bool
  is_screen_share : Bool
  ui_priority : Int32
  /// Simulcast layers sorted ascending by `bitrate_bps` (`[low, mid, high]`).
  layers : Array[SimulcastLayer]
}

///|
#derive(Eq, Debug)
pub(all) struct AllocatorConfig {
  /// Safety margin applied to raw QUIC pacing rate (`0.85` leaves room for headers/ACKs).
  pacing_utilization : Double
  /// Conservative multiplier triggered immediately on PTO loss or >90% cwnd saturation.
  congestion_cut_factor : Double
  /// Upgrade headroom cushion (`1.2` => require 20% spare bandwidth above delta bitrate).
  upgrade_cushion : Double
  /// Initial upgrade backoff after a downgrade (`3,000ms`), doubling up to `max_backoff_ms`.
  initial_backoff_ms : UInt64
  max_backoff_ms : UInt64
  /// Stable duration (ms) without downgrade after which backoff resets to `initial_backoff_ms`.
  backoff_reset_ms : UInt64
}

///|
pub fn AllocatorConfig::default() -> AllocatorConfig {
  {
    pacing_utilization: 0.85,
    congestion_cut_factor: 0.75,
    upgrade_cushion: 1.2,
    initial_backoff_ms: 3_000UL,
    max_backoff_ms: 120_000UL,
    backoff_reset_ms: 30_000UL,
  }
}

///|
#derive(Eq, Debug)
pub(all) struct LayerAllocation {
  alt_group : String
  /// Selected layer index (`-1` means paused/suspended due to severe congestion).
  layer_index : Int32
  target_track : @wire.FullTrackName?
  max_tid : Byte
  /// Spatial layer ceiling (`0..255`, `0xFF` = uncapped). Lowered on sustained lowest-layer loss.
  max_lid : Byte
  allocated_bps : Int64
  changed : Bool
}

///|
priv struct TrackAllocState {
  mut current_layer : Int32
  mut last_downgrade_ms : UInt64
  mut backoff_ms : UInt64
  mut upgrade_blocked_until_ms : UInt64
}

///|
struct PeerBandwidthAllocator {
  cfg : AllocatorConfig
  track_states : Map[String, TrackAllocState]
  mut pending_base : (String, @wire.FullTrackName)?
  mut audio_probe : AudioBaseProbe?
  mut last_budget_bps : Int64
}

///|
pub fn PeerBandwidthAllocator::new(
  cfg~ : AllocatorConfig = AllocatorConfig::default(),
) -> PeerBandwidthAllocator {
  {
    cfg,
    track_states: Map([]),
    pending_base: None,
    audio_probe: None,
    last_budget_bps: 0L,
  }
}

///|
pub fn PeerBandwidthAllocator::last_budget_bps(
  self : PeerBandwidthAllocator,
) -> Int64 {
  self.last_budget_bps
}

///|
pub fn PeerBandwidthAllocator::remove_group(
  self : PeerBandwidthAllocator,
  alt_group : String,
) -> Unit {
  self.track_states.remove(alt_group)
  if self.audio_probe is Some(probe) && probe.group == alt_group {
    self.audio_probe = None
  }
  if self.pending_base is Some((group, _)) && group == alt_group {
    self.pending_base = None
  }
}

///|
pub fn PeerBandwidthAllocator::clear(self : PeerBandwidthAllocator) -> Unit {
  self.track_states.clear()
  self.pending_base = None
  self.audio_probe = None
}

///|
fn TransportCongestion::congested(self : TransportCongestion) -> Bool {
  self.pto_count > 0 ||
  (self.cwnd_bytes > 0L && self.in_flight_bytes * 10L >= self.cwnd_bytes * 9L)
}

///|
fn PeerBandwidthAllocator::effective_budget_bps(
  self : PeerBandwidthAllocator,
  c : TransportCongestion,
) -> Int64 {
  let base_bps = if c.pacing_rate_bps > 0L {
    c.pacing_rate_bps
  } else if c.cwnd_bytes > 0L && c.rtt_ms > 0L {
    // Fallback BDP estimate when QUIC pacer is unpaced: cwnd * 8 / rtt_sec.
    c.cwnd_bytes * 8_000L / c.rtt_ms
  } else {
    1_500_000L
  }
  let mult = if c.congested() {
    self.cfg.pacing_utilization * self.cfg.congestion_cut_factor
  } else {
    self.cfg.pacing_utilization
  }
  let mut est = (base_bps.to_double() * mult).to_int64()
  if c.jwt_rate_cap_bps > 0L && est > c.jwt_rate_cap_bps {
    est = c.jwt_rate_cap_bps
  }
  if est < 0L {
    0L
  } else {
    est
  }
}

///|
fn video_demand_comes_before(
  a : VideoTrackDemand,
  b : VideoTrackDemand,
) -> Bool {
  if a.is_active_speaker != b.is_active_speaker {
    return a.is_active_speaker
  }
  if a.is_screen_share != b.is_screen_share {
    return a.is_screen_share
  }
  a.ui_priority < b.ui_priority
}

///|
/// Run one 100ms water-filling allocation cycle for a single downstream peer.
/// `probe_idle_base` permits the base layer of one idle video track to
/// restart a delivery-rate estimator starved of application data. It also
/// allows that track to resume at base after two healthy, funded ticks.
/// With audio, a single camera can briefly probe a safe base layer even
/// when the sparse audio delivery rate alone would keep video paused.
/// `base_video_drains` counts completed streams on that base subscription.
/// `audio_drains` counts completed audio streams on this connection.
/// Without feedback a probe always ends at its original deadline.
pub fn PeerBandwidthAllocator::allocate(
  self : PeerBandwidthAllocator,
  congestion : TransportCongestion,
  audio_reserved_bps : Int64,
  videos : Array[VideoTrackDemand],
  now_ms : UInt64,
  probe_idle_base~ : Bool = false,
  base_video_drains~ : UInt64 = 0UL,
  audio_drains~ : UInt64 = 0UL,
) -> Array[LayerAllocation] {
  let budget = self.effective_budget_bps(congestion)
  self.last_budget_bps = budget
  // Consume the previous sample even when the subscription disappears.
  let pending_base = self.pending_base
  self.pending_base = None
  let audio_probe = probe_idle_base &&
    audio_reserved_bps > 0L &&
    videos.length() == 1 &&
    !videos[0].is_screen_share &&
    !videos[0].layers.is_empty() &&
    videos[0].layers[0].bitrate_bps > 0L &&
    // Include the 360p base of the default 720p and 1080p presets.
    videos[0].layers[0].bitrate_bps <= 500_000L
  if !audio_probe {
    self.audio_probe = None
  }
  // Step 1: Hard-reserve all audio tracks first (voice is NEVER starved!).
  let mut remaining = budget -
    (if audio_reserved_bps < 0L { 0L } else { audio_reserved_bps })
  if remaining < 0L {
    remaining = 0L
  }
  if videos.is_empty() {
    return []
  }

  // Step 2: Order video tracks by priority (`Active Speaker > Screen Share > UI Priority`).
  let order : Array[Int32] = Array::makei(videos.length(), i => i)
  for i = 1; i < order.length(); i = i + 1 {
    let cur = order[i]
    let mut j = i - 1
    while j >= 0 && video_demand_comes_before(videos[cur], videos[order[j]]) {
      order[j + 1] = order[j]
      j -= 1
    }
    order[j + 1] = cur
  }

  // Initialize state and select baseline layer (-1 = paused) per track.
  let chosen = FixedArray::make(videos.length(), -1)
  let prev_layer = FixedArray::make(videos.length(), -1)
  for idx in order {
    let v = videos[idx]
    let st = match self.track_states.get(v.alt_group) {
      Some(s) => s
      None => {
        let s : TrackAllocState = {
          current_layer: -1,
          last_downgrade_ms: 0UL,
          backoff_ms: self.cfg.initial_backoff_ms,
          upgrade_blocked_until_ms: 0UL,
        }
        self.track_states[v.alt_group] = s
        s
      }
    }
    // Reset backoff after prolonged stability without downgrade.
    if st.last_downgrade_ms > 0UL &&
      now_ms >= st.last_downgrade_ms &&
      now_ms - st.last_downgrade_ms >= self.cfg.backoff_reset_ms {
      st.backoff_ms = self.cfg.initial_backoff_ms
    }
    prev_layer[idx] = st.current_layer
  }

  // Step 3: Horizontal Pass 1 — grant lowest layer (`index 0`) to as many tracks as budget allows.
  let mut probe_bps = 0L
  for idx in order {
    let v = videos[idx]
    if v.layers.is_empty() {
      continue
    }
    let st = self.track_states.get(v.alt_group).unwrap()
    let base_bps = v.layers[0].bitrate_bps
    let upgrading_from_paused = st.current_layer < 0 &&
      st.last_downgrade_ms > 0UL
    let need = if upgrading_from_paused {
      (base_bps.to_double() * self.cfg.upgrade_cushion).to_int64()
    } else {
      base_bps
    }
    let blocked = upgrading_from_paused && now_ms < st.upgrade_blocked_until_ms
    // A brief BBR pacing dip can pause the only camera. Do not hold a
    // fully funded base layer for the entire quality-upgrade cooldown.
    // The second pass still observes the original deadline for higher layers.
    let resume_base = if blocked &&
      probe_idle_base &&
      videos.length() == 1 &&
      remaining >= need &&
      !congestion.congested() &&
      v.layers.all(layer => layer.track == v.layers[0].track) {
      let candidate = Some((v.alt_group, v.layers[0].track))
      if pending_base == candidate {
        true
      } else {
        self.pending_base = candidate
        false
      }
    } else {
      false
    }
    let funded = (!blocked || resume_base) && remaining >= need
    // Keep sampling through a BBR gain cycle. A brief funded interval
    // must not discard recent evidence of successful video delivery.
    let decision = if audio_probe {
      self.try_audio_base(
        v,
        congestion,
        audio_reserved_bps,
        need,
        st.current_layer,
        base_video_drains,
        audio_drains,
        funded,
        now_ms,
      )
    } else {
      UseBudget
    }
    if decision is ProtectAudio {
      self.last_budget_bps = budget.min(audio_reserved_bps)
      continue
    } else if decision is ProbeBase(trial_bps) {
      chosen[idx] = 0
      probe_bps = trial_bps
      self.last_budget_bps = budget.max(audio_reserved_bps + trial_bps)
    } else if funded {
      chosen[idx] = 0
      remaining -= base_bps
    } else if probe_idle_base &&
      !blocked &&
      audio_reserved_bps == 0L &&
      videos.length() == 1 &&
      congestion.in_flight_bytes == 0L &&
      congestion.pto_count == 0 &&
      congestion.cwnd_bytes > 0L &&
      congestion.rtt_ms > 0L &&
      v.layers.all(layer => layer.track == v.layers[0].track) {
      // A sparse sender can get stuck below the minimum needed to
      // generate a fresh delivery sample. Try only this track's base
      // layer if the window/RTT estimate also fits the JWT ceiling.
      let window_budget = self.effective_budget_bps({
        ..congestion,
        pacing_rate_bps: 0L,
      })
      if window_budget >= need {
        chosen[idx] = 0
        self.last_budget_bps = base_bps
        probe_bps = base_bps
      }
    }
  }

  // Step 4: Horizontal Water-Fill Pass 2+ — step tracks up layer by layer in priority order
  // while respecting 1.2x upgrade cushion & exponential BWE backoff cooldowns.
  let mut max_layers = 0
  for v in videos {
    if v.layers.length() > max_layers {
      max_layers = v.layers.length()
    }
  }
  // A probe grants exactly the base, including when two advertised layers
  // have the same bitrate and a promotion would cost zero.
  for target_l = 1
      probe_bps == 0L && target_l < max_layers
      target_l = target_l + 1 {
    for idx in order {
      let v = videos[idx]
      if chosen[idx] != target_l - 1 || target_l >= v.layers.length() {
        continue
      }
      let st = self.track_states.get(v.alt_group).unwrap()
      let delta = v.layers[target_l].bitrate_bps -
        v.layers[target_l - 1].bitrate_bps
      let is_upgrade = target_l > st.current_layer
      if is_upgrade && now_ms < st.upgrade_blocked_until_ms {
        continue
      }
      let req_surplus = if is_upgrade {
        (delta.to_double() * self.cfg.upgrade_cushion).to_int64()
      } else {
        delta
      }
      if remaining >= req_surplus {
        chosen[idx] = target_l
        remaining -= delta
      }
    }
  }

  // Step 5: Commit decisions, arm exponential backoff on any downgrade, and emit allocations.
  let out : Array[LayerAllocation] = Array(capacity=videos.length())
  for i = 0; i < videos.length(); i = i + 1 {
    let v = videos[i]
    let st = self.track_states.get(v.alt_group).unwrap()
    let next_l = chosen[i]
    let old_l = prev_layer[i]
    if old_l >= 0 && next_l < old_l {
      // Downgrade detected -> arm exponential anti-ping-pong cooldown (`3s -> 6s -> ... -> 120s`).
      st.last_downgrade_ms = now_ms
      st.upgrade_blocked_until_ms = now_ms + st.backoff_ms
      let doubled = st.backoff_ms * 2UL
      st.backoff_ms = if doubled > self.cfg.max_backoff_ms {
        self.cfg.max_backoff_ms
      } else {
        doubled
      }
    }
    st.current_layer = next_l
    if next_l >= 0 && next_l < v.layers.length() {
      let lay = v.layers[next_l]
      // Progressive single-track SVC shedding on lowest layer: clip TID first (pto >= 1), then spatial LID (pto >= 2).
      let eff_tid = if next_l == 0 &&
        (congestion.pto_count > 0 || (probe_bps > 0L && probe_bps < 80_000L)) {
        b'\x00'
      } else {
        lay.max_tid
      }
      let eff_lid = if next_l == 0 && congestion.pto_count >= 2 {
        b'\x00'
      } else {
        b'\xFF'
      }
      out.push({
        alt_group: v.alt_group,
        layer_index: next_l,
        target_track: Some(lay.track),
        max_tid: eff_tid,
        max_lid: eff_lid,
        allocated_bps: if probe_bps > 0L {
          probe_bps
        } else {
          lay.bitrate_bps
        },
        changed: next_l != old_l,
      })
    } else {
      out.push({
        alt_group: v.alt_group,
        layer_index: -1,
        target_track: None,
        max_tid: b'\x00',
        max_lid: b'\x00',
        allocated_bps: 0L,
        changed: next_l != old_l,
      })
    }
  }
  out
}
