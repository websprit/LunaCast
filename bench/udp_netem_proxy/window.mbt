///|
priv suberror BadWindow {
  BadWindow(String)
}

///|
priv enum Window {
  Burst(Int32, Int32)
  Dip(Int32, Int32, Int32, Int32)
}

///|
fn positive(value : StringView) -> Int32 raise BadWindow {
  let n = parse_int_or(value, 0)
  guard n > 0 else {
    raise BadWindow("netem periodic options require positive integers")
  }
  n
}

///|
fn make_window(
  cycle : Int32,
  burst : Int32,
  dip : Int32,
  rate : Int32,
  capacity : Int32,
) -> Window? raise BadWindow {
  if cycle == 0 && burst == 0 && dip == 0 && rate == 0 && capacity == 0 {
    return None
  }
  guard cycle <= 3_600_000 && cycle > burst && cycle > dip else {
    raise BadWindow(
      "netem requires a cycle up to 3600000 ms longer than its impairment",
    )
  }
  if burst > 0 && dip == 0 && rate == 0 && capacity == 0 {
    return Some(Burst(cycle, burst))
  }
  guard burst == 0 &&
    dip > 0 &&
    rate > 0 &&
    rate <= 2_000_000 &&
    capacity <= 262_144 else {
    raise BadWindow(
      "choose --burst-ms or --dip-ms with --dip-kbps (up to 2000000) and optional --queue-bytes (up to 262144)",
    )
  }
  Some(Dip(cycle, dip, rate, if capacity == 0 { 12288 } else { capacity }))
}

///|
fn window_label(window : Window?) -> String {
  match window {
    None => ""
    Some(Burst(cycle, burst)) => " cycle_ms=\{cycle} burst_ms=\{burst}"
    Some(Dip(cycle, dip, rate, limit)) =>
      " cycle_ms=\{cycle} dip_ms=\{dip} dip_kbps=\{rate} queue_bytes=\{limit}"
  }
}

///|
/// One direction of one UDP source. The two links share a monotonic
/// origin but no random state, serialization credit or backlog.
priv struct Link {
  window : Window
  origin : @bench.Timestamp
  rng : Ref[UInt64]
  mut epoch : Int64
  mut finish : Int64
  mut pending : Int32
  mut bytes : Int32
}

///|
fn Link::new(window : Window, origin : @bench.Timestamp, seed : UInt64) -> Link {
  {
    window,
    origin,
    rng: Ref(seed),
    epoch: -1L,
    finish: 0L,
    pending: 0,
    bytes: 0,
  }
}

///|
/// Return the absolute departure time in microseconds since this lane's
/// first request. The final interval of each cycle is degraded. Service
/// outside the interval is unlimited, including any residual backlog.
fn Link::serialize(self : Link, now : Int64, n : Int32) -> Int64? {
  match self.window {
    Burst(cycle, burst) => {
      let period = cycle.to_int64() * 1000L
      if now % period >= period - burst.to_int64() * 1000L {
        None
      } else {
        Some(now)
      }
    }
    Dip(cycle, dip, rate, limit) => {
      let period = cycle.to_int64() * 1000L
      let phase = now % period
      guard phase >= period - dip.to_int64() * 1000L else { return Some(now) }
      let epoch = now - phase
      if epoch != self.epoch {
        self.epoch = epoch
        self.finish = 0L
      }
      // At K decimal kbit/s one microsecond serves K thousandths of
      // a bit. Keep fractional work until the final clock conversion.
      // The bounds above limit phase * rate to 7.2e15 even on long runs.
      let speed = rate.to_int64()
      let start = phase * speed
      let end = self.finish.max(start) + n.to_int64() * 8000L
      guard end - start <= limit.to_int64() * 8000L else { return None }
      // Never truncate the accounting to the boundary. That would let
      // extra packets past the tail-drop limit just before recovery.
      self.finish = end
      Some(epoch + period.min((end + speed - 1L) / speed))
    }
  }
}

///|
fn Link::now_us(self : Link) -> Int64 {
  @bench.monotonic_clock_end(self.origin).to_int64()
}

///|
/// A separate safety bound also covers timers and propagation delay,
/// including during healthy intervals. Reject before copying the payload.
fn Link::offer(self : Link, cfg : NetemCfg, n : Int32, now : Int64) -> Int64? {
  guard self.pending < 512 && self.bytes + n <= 262_144 else { return None }
  guard self.serialize(now, n) is Some(departure) else { return None }
  // Random loss is downstream of the bottleneck. Lost packets consume
  // serialization time. Jitter and reordering affect propagation only.
  guard decide_impairment(cfg, self.rng) is Some(delay) else { return None }
  self.pending += 1
  self.bytes += n
  Some(departure + delay.to_int64() * 1000L)
}

///|
fn Link::release(self : Link, n : Int32) -> Unit {
  self.pending -= 1
  self.bytes -= n
}

///|
/// Legacy profiles retain the shared RNG and original relative delay in
/// milliseconds. Periodic links carry absolute deadlines in microseconds.
fn LanePool::offer(self : LanePool, link : Link?, n : Int32) -> Int64? {
  match link {
    None => decide_impairment(self.cfg, self.rng).map(ms => ms.to_int64())
    Some(path) => path.offer(self.cfg, n, path.now_us())
  }
}
