///|
/// A socket write may stop at a reverse proxy. Keep the pacer's local
/// stream credit separate from the bytes still unconfirmed by the client.
/// Only one ping is outstanding, on the existing keepalive coroutine.
priv struct WsDelivery {
  mut sent : Int64
  mut confirmed : Int64
  mut pending : (Int64, Int64)?
  mut last_pong_us : Int64?
  mut floor_us : Int64
  mut rtt_us : Int64
  mut rate_bps : Int64
  mut hold_video : Bool
}

///|
fn WsDelivery::new() -> WsDelivery {
  {
    sent: 0L,
    confirmed: 0L,
    pending: None,
    last_pong_us: None,
    floor_us: 0L,
    rtt_us: 0L,
    rate_bps: 6_000_000L,
    hold_video: false,
  }
}

///|
fn WsDelivery::written(
  self : WsDelivery,
  bytes : Int64,
  dt_us : Int64,
  local_queue : Int64,
) -> Unit {
  self.sent += bytes
  if dt_us >= 4000L && (local_queue >= 32_768L || bytes >= 16_384L) {
    let bps = (bytes * 8_000_000L / dt_us).max(250_000L)
    self.rate_bps = (self.rate_bps * 3L + bps.min(self.rate_bps)) / 4L
  }
}

///|
fn WsDelivery::needs_ping(self : WsDelivery) -> Bool {
  self.sent > self.confirmed || self.hold_video
}

///|
fn WsDelivery::ping(self : WsDelivery, now_us : Int64) -> Unit {
  self.pending = Some((now_us, self.sent))
}

///|
/// Compare successive delivery markers, even when an upstream proxy
/// accepts more frames immediately. Do not mistake low source bitrate
/// for a capacity limit on a path whose RTT is stable.
fn WsDelivery::pressure(self : WsDelivery, elapsed : Int64) -> Bool {
  let growth = elapsed - self.floor_us
  let late = self.floor_us > 0L && growth > (self.floor_us / 2L).max(125_000L)
  if (self.floor_us > 0L && growth > self.floor_us.max(400_000L)) ||
    (self.floor_us == 0L && elapsed > 1_500_000L) {
    self.hold_video = true
  }
  late || self.hold_video
}

///|
fn WsDelivery::pong(self : WsDelivery, now_us : Int64) -> Unit {
  guard self.pending is Some((start, mark)) else { return }
  self.pending = None
  let rtt = (now_us - start).max(1L)
  let bytes = mark - self.confirmed
  self.confirmed = mark
  self.rtt_us = rtt
  // A fresh marker can release a hold. Data sent *after* that marker
  // remains outstanding. Idle keepalives never increase the rate.
  let held = self.hold_video
  self.hold_video = false
  let slow = self.pressure(rtt)
  if self.last_pong_us is Some(prev) && now_us > prev {
    let elapsed = now_us - prev
    if slow {
      // Back off to SD first. An overdue ping additionally stops new
      // video at the SFU while keeping audio and signaling live.
      let goodput = bytes * 8_000_000L / elapsed
      self.rate_bps = self.rate_bps.min(goodput.max(800_000L).min(1_400_000L))
      self.hold_video = self.hold_video || held
    } else if bytes > 0L && !held {
      let step = (self.rate_bps / 8L).max(125_000L)
      self.rate_bps = (self.rate_bps + step).min(12_000_000L)
    }
    // Age the floor towards a new route, without turning a persistent
    // queue into a healthy RTT after only a few pings.
    self.floor_us = (self.floor_us + elapsed.min(1_000_000L) / 100L).min(rtt)
  } else {
    self.floor_us = rtt
  }
  self.last_pong_us = Some(now_us)
}

///|
fn WsDelivery::sample(
  self : WsDelivery,
  now_us : Int64,
  local_queue : Int64,
  cap : Int64,
) -> @sfu.TransportCongestion {
  let pending = self.sent - self.confirmed + local_queue
  let late = if self.pending is Some((start, _)) {
    let age = now_us - start
    // A marker covers the previous RTT, a 250 ms sampling interval
    // and this RTT. Allow a keyframe burst and some timer jitter, but
    // shed new video sooner if an overdue marker hides a large backlog.
    let horizon = 250_000L + 2L * self.floor_us.min(2_000_000L)
    let window = self.rate_bps * horizon / 8_000_000L + 65_536L
    if self.floor_us > 0L && pending > window && age > self.floor_us + 60_000L {
      self.hold_video = true
    }
    self.pressure(age)
  } else {
    false
  }
  // There is no QUIC cwnd on TCP. Do not synthesize one from a local
  // queue that excludes the proxy, kernel and downstream socket.
  {
    pacing_rate_bps: if late || self.hold_video {
      self.rate_bps.min(800_000L)
    } else {
      self.rate_bps
    },
    cwnd_bytes: 0L,
    in_flight_bytes: pending,
    rtt_ms: self.rtt_us / 1000L,
    pto_count: 0,
    jwt_rate_cap_bps: cap,
  }
}
