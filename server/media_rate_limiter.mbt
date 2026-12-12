///|
/// Per-peer JWT media budget shared by QUIC and QMUX. An operation may finish
/// on credit, then the pump must wait for its debt to be repaid.
priv struct MediaRateLimiter {
  mut limited : Bool
  mut last_ms : UInt64
  mut bytes : Int64
  // One byte costs 8,000 bit-milliseconds. Keep fractions across pump ticks.
  mut remainder : Int64
}

///|
fn MediaRateLimiter::new() -> MediaRateLimiter {
  { limited: false, last_ms: 0UL, bytes: 0L, remainder: 0L, }
}

///|
fn MediaRateLimiter::refill(
  self : MediaRateLimiter,
  rate_bps : Int64,
  now_ms : UInt64,
) -> Unit {
  if rate_bps <= 0L {
    self.limited = false
    return
  }
  // Allow a quarter-second burst, with a floor of one small media object.
  let burst = if rate_bps / 32L > 4096L { rate_bps / 32L } else { 4096L }
  if !self.limited {
    self.limited = true
    self.last_ms = now_ms
    self.bytes = burst
    self.remainder = 0L
    return
  }
  let elapsed = if now_ms > self.last_ms {
    let dt = now_ms - self.last_ms
    self.last_ms = now_ms
    dt
  } else {
    0UL
  }
  // A new claim may have lowered the ceiling even within the same tick.
  if self.bytes >= burst {
    self.bytes = burst
    self.remainder = 0L
    return
  }
  if elapsed == 0UL {
    return
  }
  // Split long idle periods and large rates before multiplication. Every
  // 8,000 ms adds exactly rate_bps bytes, bounded by the missing credit.
  if elapsed >= 8000UL {
    let periods = (elapsed / 8000UL).reinterpret_as_int64()
    if periods > (burst - self.bytes) / rate_bps {
      self.bytes = burst
      self.remainder = 0L
      return
    }
    self.bytes += periods * rate_bps
  }
  let ms = (elapsed % 8000UL).reinterpret_as_int64()
  let fractional = rate_bps % 8000L * ms + self.remainder
  let whole = rate_bps / 8000L * ms + fractional / 8000L
  if whole >= burst - self.bytes {
    self.bytes = burst
    self.remainder = 0L
  } else {
    self.bytes += whole
    self.remainder = fractional % 8000L
  }
}

///|
fn MediaRateLimiter::can_send(self : MediaRateLimiter) -> Bool {
  !self.limited || self.bytes > 0L
}

///|
fn MediaRateLimiter::charge(self : MediaRateLimiter, bytes : Int32) -> Unit {
  if self.limited {
    self.bytes -= bytes.to_int64()
  }
}
