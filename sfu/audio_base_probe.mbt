///|
/// The peer can probe just one camera at a time. Never carry a successful
/// observation or an open probe window over to a different publisher.
priv struct AudioBaseProbe {
  group : String
  track : @wire.FullTrackName
  mut ready_since : (UInt64, Bool)?
  mut sampled_at : UInt64
  mut base_rtt_ms : Int64
  mut delayed_since : UInt64?
  mut drains : UInt64
  mut until_ms : UInt64
  mut retry_ms : UInt64
  mut backoff_ms : UInt64
}

///|
priv enum AudioBaseDecision {
  UseBudget
  ProtectAudio
  ProbeBase(Int64)
}

///|
/// BBR can retain a high pacing estimate for several seconds after a
/// bandwidth drop. Require a large *increase* in RTT while data is in
/// flight. A stable long path must still qualify for base-layer probes.
fn AudioBaseProbe::queue_delay(
  self : AudioBaseProbe,
  sample : TransportCongestion,
  now_ms : UInt64,
) -> Bool {
  let rtt = sample.rtt_ms
  if rtt <= 0L || sample.cwnd_bytes <= 0L || sample.in_flight_bytes <= 0L {
    self.delayed_since = None
    return false
  }
  // Follow shorter paths immediately. Age the floor upwards by about
  // 1% per 100 ms so that a route change cannot latch a pause forever.
  let floor = self.base_rtt_ms
  self.base_rtt_ms = if floor == 0L {
    rtt
  } else if now_ms == self.sampled_at {
    rtt.min(floor)
  } else {
    let elapsed = (now_ms - self.sampled_at).reinterpret_as_int64()
    rtt.min(floor + (floor * elapsed / 10_000L).max(1L))
  }
  if rtt - self.base_rtt_ms < self.base_rtt_ms.max(250L) {
    self.delayed_since = None
    return false
  }
  guard self.delayed_since is Some(since) else {
    self.delayed_since = Some(now_ms)
    return false
  }
  now_ms - since >= 200UL
}

///|
fn AudioBaseProbe::matches(
  self : AudioBaseProbe,
  video : VideoTrackDemand,
) -> Bool {
  self.group == video.alt_group && self.track == video.layers[0].track
}

///|
/// Audio alone may leave too little window for a 150 kbps temporal base.
/// On a persistently long path allow the browser's 64 kbps encoder floor
/// plus 25% headroom. End the smaller trial at 250 ms of extra delay
/// or over 75% occupancy, before the general congestion thresholds.
fn AudioBaseProbe::has_camera_room(
  self : AudioBaseProbe,
  sample : TransportCongestion,
  room_bps : Int64,
) -> Bool {
  room_bps >= 150_000L ||
  (
    self.base_rtt_ms >= 600L &&
    room_bps >= 80_000L &&
    sample.rtt_ms - self.base_rtt_ms < 250L &&
    sample.in_flight_bytes <= sample.cwnd_bytes * 3L / 4L
  )
}

///|
/// A BBR peer sending only audio can stay application-limited indefinitely.
/// Test the window/RTT estimate independently of the current pacing rate.
/// Protect audio during a queue surge, even if the old rate looks ample.
fn PeerBandwidthAllocator::try_audio_base(
  self : PeerBandwidthAllocator,
  video : VideoTrackDemand,
  sample : TransportCongestion,
  audio_bps : Int64,
  need : Int64,
  layer : Int32,
  drains : UInt64,
  funded : Bool,
  now_ms : UInt64,
) -> AudioBaseDecision {
  let probe = match self.audio_probe {
    Some(p) if p.matches(video) => p
    _ => {
      let p : AudioBaseProbe = {
        group: video.alt_group,
        track: video.layers[0].track,
        ready_since: None,
        sampled_at: now_ms,
        base_rtt_ms: 0L,
        delayed_since: None,
        drains,
        until_ms: 0UL,
        retry_ms: 0UL,
        backoff_ms: 2000UL,
      }
      self.audio_probe = Some(p)
      p
    }
  }
  // Measurements are per 100 ms tick. Do not resume on a stale sample.
  let stale = now_ms < probe.sampled_at || now_ms - probe.sampled_at > 250UL
  if stale {
    probe.base_rtt_ms = 0L
    probe.delayed_since = None
  }
  let delayed = probe.queue_delay(sample, now_ms)
  probe.sampled_at = now_ms
  if stale || delayed || drains < probe.drains || layer > 0 {
    probe.ready_since = None
    probe.until_ms = 0UL
    probe.drains = drains
  }
  if delayed {
    return ProtectAudio
  }
  let running = now_ms < probe.until_ms
  let window = self.effective_budget_bps({ ..sample, pacing_rate_bps: 0L, })
  // A long-RTT, audio-only BBR window may never grow to the nominal
  // simulcast rate. Give one small base a longer, stricter qualification
  // period. Never discount the JWT cost or the upgrade cushion.
  let room = window - audio_bps
  let limited = room < need
  let qualifying = !running && layer < 0
  let can_probe = if limited {
    sample.rtt_ms >= 200L &&
    sample.pacing_rate_bps > 0L &&
    probe.has_camera_room(sample, room) &&
    (
      sample.jwt_rate_cap_bps <= 0L ||
      sample.jwt_rate_cap_bps - audio_bps >= need
    ) &&
    (
      !qualifying ||
      (
        sample.in_flight_bytes > 0L &&
        sample.in_flight_bytes <= sample.cwnd_bytes / 4L
      )
    )
  } else {
    !qualifying || sample.in_flight_bytes <= sample.cwnd_bytes / 2L
  }
  guard sample.cwnd_bytes > 0L &&
    sample.rtt_ms > 0L &&
    sample.in_flight_bytes >= 0L &&
    !sample.congested() &&
    self.last_budget_bps >= audio_bps &&
    can_probe else {
    probe.ready_since = None
    probe.until_ms = 0UL
    probe.drains = drains
    return UseBudget
  }
  // A low-complexity picture may need less than the advertised bitrate.
  // Only fresh video drains with spare window earn a short extension.
  // After a successful probe, a later ProbeRTT needs no failed-probe penalty.
  if layer == 0 &&
    drains - probe.drains >= 3UL &&
    sample.in_flight_bytes <= sample.cwnd_bytes * 3L / 4L {
    probe.drains = drains
    let grace = (sample.rtt_ms.min(400L) * 2L + 200L).max(500L)
    probe.until_ms = probe.until_ms.max(now_ms + grace.reinterpret_as_uint64())
    probe.backoff_ms = 2000UL
    probe.retry_ms = 0UL
  }
  if funded {
    probe.ready_since = None
    return UseBudget
  }
  let trial_bps = room.min(video.layers[0].bitrate_bps)
  if now_ms < probe.until_ms {
    return ProbeBase(trial_bps)
  }
  if layer >= 0 || now_ms < probe.retry_ms {
    return UseBudget
  }
  guard probe.ready_since is Some((since, was_limited)) &&
    was_limited == limited else {
    probe.ready_since = Some((now_ms, limited))
    return UseBudget
  }
  let wait = if limited {
    (sample.rtt_ms.min(500L) * 2L).max(600L).reinterpret_as_uint64()
  } else {
    200UL
  }
  guard now_ms - since >= wait else { return UseBudget }
  // Budget for an upstream wakeup, a keyframe and delivery feedback.
  // Idle ticks or audio alone cannot extend this initial deadline.
  let duration = (sample.rtt_ms.min(450L) * 4L + 200L).max(600L)
  probe.ready_since = None
  probe.drains = drains
  probe.until_ms = now_ms + duration.reinterpret_as_uint64()
  probe.retry_ms = probe.until_ms + probe.backoff_ms
  probe.backoff_ms = (2UL * probe.backoff_ms).min(8000UL)
  ProbeBase(trial_bps)
}
