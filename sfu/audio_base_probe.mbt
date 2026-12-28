///|
/// The peer can probe just one camera at a time. Never carry a successful
/// observation or an open probe window over to a different publisher.
priv struct AudioBaseProbe {
  group : String
  track : @wire.FullTrackName
  mut ready_since : UInt64?
  mut sampled_at : UInt64
  mut drains : UInt64
  mut until_ms : UInt64
  mut retry_ms : UInt64
  mut backoff_ms : UInt64
}

///|
fn AudioBaseProbe::matches(
  self : AudioBaseProbe,
  video : VideoTrackDemand,
) -> Bool {
  self.group == video.alt_group && self.track == video.layers[0].track
}

///|
/// A BBR peer sending only audio can stay application-limited indefinitely.
/// Test the window/RTT estimate independently of the current pacing rate.
/// Never borrow the audio reservation or increase the JWT ceiling.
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
) -> Bool {
  let probe = match self.audio_probe {
    Some(p) if p.matches(video) => p
    _ => {
      let p : AudioBaseProbe = {
        group: video.alt_group,
        track: video.layers[0].track,
        ready_since: None,
        sampled_at: now_ms,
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
  if now_ms < probe.sampled_at ||
    now_ms - probe.sampled_at > 250UL ||
    drains < probe.drains ||
    layer > 0 {
    probe.ready_since = None
    probe.until_ms = 0UL
    probe.drains = drains
  }
  probe.sampled_at = now_ms
  let running = now_ms < probe.until_ms
  guard sample.cwnd_bytes > 0L &&
    sample.rtt_ms > 0L &&
    sample.in_flight_bytes >= 0L &&
    !sample.congested() &&
    (running || layer == 0 || sample.in_flight_bytes <= sample.cwnd_bytes / 2L) &&
    self.last_budget_bps >= audio_bps &&
    self.effective_budget_bps({ ..sample, pacing_rate_bps: 0L, }) - audio_bps >=
    need else {
    probe.ready_since = None
    probe.until_ms = 0UL
    probe.drains = drains
    return false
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
    return false
  }
  if now_ms < probe.until_ms {
    return true
  }
  if layer >= 0 || now_ms < probe.retry_ms {
    return false
  }
  guard probe.ready_since is Some(since) else {
    probe.ready_since = Some(now_ms)
    return false
  }
  guard now_ms - since >= 200UL else { return false }
  // Budget for an upstream wakeup, a keyframe and delivery feedback.
  // Idle ticks or audio alone cannot extend this initial deadline.
  let duration = (sample.rtt_ms.min(450L) * 4L + 200L).max(600L)
  probe.ready_since = None
  probe.drains = drains
  probe.until_ms = now_ms + duration.reinterpret_as_uint64()
  probe.retry_ms = probe.until_ms + probe.backoff_ms
  probe.backoff_ms = (2UL * probe.backoff_ms).min(8000UL)
  true
}
