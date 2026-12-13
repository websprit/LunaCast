///|
/// Observe ingress, before per-subscriber shedding. Only nonzero LOC temporal
/// IDs start a sample. Store counters, never the payload or per-frame IDs.
priv struct TemporalRate {
  mut start_ms : UInt64
  mut last_enhancement_ms : UInt64
  mut base_frames : Int32
  mut middle_frames : Int32
  mut high_frames : Int32
  mut middle_bytes : Int64
  mut total_bytes : Int64
  mut middle_bps : Int64
  mut full_bps : Int64
}

///|
fn TemporalRate::active(self : TemporalRate, now_ms : UInt64) -> Bool {
  now_ms >= self.last_enhancement_ms &&
  now_ms - self.last_enhancement_ms < 2_000UL
}

///|
/// The relay preserves the first piece's metadata on continuation pieces.
/// Charge a complete frame once at its last byte, ignoring aborted prefixes.
/// Wall time measures delivered ciphertext rather than trusting remote PTS.
fn WorkerRuntime::observe_temporal_rate(
  self : WorkerRuntime,
  track_id : @relay.TrackId,
  tid : Byte,
  size : Int32,
  now_ms : UInt64,
) -> Unit {
  let rates = self.temporal_rates
  if tid == b'\x00' && rates.is_empty() {
    return
  }
  let rate = match rates.get(track_id) {
    Some(rate) if rate.active(now_ms) => rate
    _ => {
      if tid == b'\x00' || rates.length() >= 4096 {
        return
      }
      rates[track_id] = {
        start_ms: now_ms,
        last_enhancement_ms: now_ms,
        base_frames: 0,
        middle_frames: 0,
        high_frames: 0,
        middle_bytes: 0L,
        total_bytes: 0L,
        middle_bps: 0L,
        full_bps: 0L,
      }
      // Use this completion as the left endpoint. Subsequent intervals
      // likewise count only objects completing in (start, end].
      return
    }
  }
  if tid != b'\x00' {
    rate.last_enhancement_ms = now_ms
  }
  if tid == b'\x00' {
    rate.base_frames += 1
  } else if tid == b'\x01' {
    rate.middle_frames += 1
  } else {
    rate.high_frames += 1
  }
  if tid <= b'\x01' {
    rate.middle_bytes += size.to_int64()
  }
  rate.total_bytes += size.to_int64()
  let elapsed = now_ms - rate.start_ms
  if elapsed < 800UL {
    return
  }
  let enhancements = rate.middle_frames + rate.high_frames
  // A sparse sample, one stray marking or a run of enhancements without
  // a base is insufficient evidence to lower the static cost.
  if rate.base_frames >= 2 &&
    enhancements >= 2 &&
    rate.base_frames + enhancements >= 8 {
    let full = rate.total_bytes * 8_000L / elapsed.reinterpret_as_int64()
    rate.full_bps = if rate.full_bps > 0L {
      (rate.full_bps + full) / 2L
    } else {
      full
    }
    rate.middle_bps = if rate.middle_frames >= 2 && rate.high_frames >= 2 {
      let mid = rate.middle_bytes * 8_000L / elapsed.reinterpret_as_int64()
      if rate.middle_bps > 0L {
        (rate.middle_bps + mid) / 2L
      } else {
        mid
      }
    } else {
      0L
    }
  } else {
    rate.full_bps = 0L
    rate.middle_bps = 0L
  }
  rate.start_ms = now_ms
  rate.base_frames = 0
  rate.middle_frames = 0
  rate.high_frames = 0
  rate.middle_bytes = 0L
  rate.total_bytes = 0L
}

///|
/// Keep the original base cost below initial-RTT BDP. Intermediate and
/// full costs are cumulative. The allocator still owns grant decisions,
/// audio reserves, JWT rate caps, congestion cuts and upgrade hysteresis.
fn temporal_demand_layers(
  track : @wire.FullTrackName,
  rate : TemporalRate?,
) -> Array[@sfu.SimulcastLayer] {
  let base = 150_000L
  let full = match rate {
    Some(r) if r.full_bps > 0L => r.full_bps.max(base)
    _ => 1_200_000L
  }
  let low : @sfu.SimulcastLayer = {
    layer_id: "base",
    track,
    bitrate_bps: base,
    max_tid: b'\x00',
  }
  let high : @sfu.SimulcastLayer = {
    layer_id: "full",
    track,
    bitrate_bps: full,
    max_tid: b'\x07',
  }
  if rate is Some(r) && r.middle_bps > 0L {
    let mid : @sfu.SimulcastLayer = {
      layer_id: "T1",
      track,
      bitrate_bps: r.middle_bps.max(base).min(full),
      max_tid: b'\x01',
    }
    [low, mid, high]
  } else {
    [low, high]
  }
}
