///|
/// Keep roughly one base RTT of paced data outstanding. A queue-induced
/// increase in the current RTT must not raise the admission budget.
fn TransportStats::span_budget(self : TransportStats) -> Int64 {
  let mut budget = self.cwnd_bytes
  if self.rtt_sampled && self.min_rtt_us > 0L && self.pacing_bytes_per_us > 0.0 {
    let bdp = self.pacing_bytes_per_us * self.min_rtt_us.to_double()
    if bdp < budget.to_double() {
      budget = bdp.to_int64()
    }
  }
  if budget < 1L {
    1L
  } else {
    budget
  }
}

///|
/// Sequence-span estimate for publishers that only track stream IDs.
/// Use `publish_credit` to account for partial deliveries and ACK holes.
pub fn TransportStats::publish_window(
  self : TransportStats,
  payload_bytes : Int32,
) -> UInt64 {
  self.stream_slots(payload_bytes, self.span_budget().reinterpret_as_uint64())
}

///|
/// Allow enough objects to fill the byte budget plus one spare for ACK
/// turnaround. During PTO even a single active stream blocks admission.
fn TransportStats::stream_slots(
  self : TransportStats,
  payload_bytes : Int32,
  budget : UInt64,
  tails~ : UInt64 = 0UL,
) -> UInt64 {
  if self.pto_count > 0 {
    return 1UL
  }
  let size = if payload_bytes < 1 { 1UL } else { payload_bytes.to_uint64() }
  if budget <= size {
    return 2UL
  }
  let limit = (budget - 1UL) / size + 2UL
  // At high loss many otherwise settled objects have one fragment in
  // recovery. Account for the bytes as usual, but allow a bounded number
  // of extra streams when this flight can already hold several objects.
  let extra = if self.rtt_sampled && budget / size >= 2UL {
    tails.min(limit / 2UL)
  } else {
    0UL
  }
  (limit + extra).min(24UL)
}

///|
/// Reserve a short supply of unsent data independently of bytes already
/// in flight. Bound the reserve to 5 ms of pacing and a quarter-window.
/// Use the latter alone until the sender has a pacing estimate.
fn TransportStats::publish_reserve(self : TransportStats) -> UInt64 {
  if self.pto_count > 0 || self.cwnd_bytes <= 0L {
    return 0UL
  }
  let cap = self.cwnd_bytes / 4L
  let paced = self.pacing_bytes_per_us * 5000.0
  if paced > 0.0 && paced < cap.to_double() {
    paced.to_int64().reinterpret_as_uint64()
  } else {
    cap.reinterpret_as_uint64()
  }
}

///|
/// Local admission feedback for one-shot subgroups. The byte limit applies
/// before adding the next object. Queued and in-flight MOQT bytes count
/// until ACKed. Of these, `queued_bytes` counts only data waiting for its
/// first transmission. Each soft limit may be exceeded by one whole write.
/// This is independent of the peer's QUIC flow-control credit.
/// `span` includes acknowledged holes. If it exceeds 24, admission is
/// blocked and only the oldest 24 stream IDs contribute to the counters.
#valtype
pub struct PublishCredit {
  span : UInt64
  active : UInt64
  pending_bytes : UInt64
  queued_bytes : UInt64
  queue_limit : UInt64
  byte_limit : UInt64
  stream_limit : UInt64
  ready : Bool
}

///|
/// Check current credit without pumping I/O. NewReno retains the adaptive
/// sequence span. BBR accounts for active streams and buffered bytes,
/// releasing slots on out-of-order ACKs. Override `use_bytes` to compare
/// the two policies. Both require an empty backlog during PTO backoff.
pub fn MoqtClient::publish_credit(
  self : MoqtClient,
  payload_bytes : Int32,
  use_bytes? : Bool,
) -> PublishCredit {
  let span = self.pending_uni_span()
  let stats = self.transport_stats()
  let queue_limit = stats.publish_reserve()
  let byte_limit = stats.cwnd_bytes.reinterpret_as_uint64() + queue_limit
  let by_bytes = use_bytes.unwrap_or(self.quic.sender.congestion is Bbr)
  let tail_limit = if by_bytes &&
    self.quic.sender.congestion is Bbr &&
    payload_bytes >= 4800 {
    (payload_bytes.to_uint64() / 4UL).min(4800UL)
  } else {
    0UL
  }
  let mut tails = 0UL
  let mut active = 0UL
  let mut pending_bytes = 0UL
  let mut queued_bytes = 0UL
  for i = 0UL; i < span && i < 24UL; i = i + 1UL {
    let sid = (self.first_pending_uni + i) * 4UL + 2UL
    if self.ctrl_sid != Some(sid) {
      let bytes = self.quic.buffered(sid)
      if bytes > 0UL {
        active += 1UL
        pending_bytes += bytes
        let queued = match self.quic.sender.sched.streams.get(sid) {
          Some(out) => out.pending
          None => 0UL
        }
        queued_bytes += queued
        if queued == 0UL && bytes <= tail_limit {
          tails += 1UL
        }
      }
    }
  }
  let stream_limit = if by_bytes {
    stats.stream_slots(payload_bytes, byte_limit, tails~)
  } else {
    stats.publish_window(payload_bytes)
  }
  {
    span,
    active,
    pending_bytes,
    queued_bytes,
    queue_limit,
    byte_limit,
    stream_limit,
    ready: if by_bytes {
      span < 24UL &&
      active < stream_limit &&
      pending_bytes <= byte_limit &&
      queued_bytes <= queue_limit
    } else {
      span < stream_limit
    },
  }
}

///|
/// Before sending a one-shot subgroup, service QUIC until the local
/// admission window has room. Returns false on close or timeout. A zero
/// timeout only checks current credit. Call from the connection's I/O owner.
pub async fn MoqtClient::wait_publish_slot(
  self : MoqtClient,
  payload_bytes : Int32,
  timeout_ms~ : Int32 = 15_000,
) -> Bool {
  guard self.is_established() else { return false }
  if timeout_ms <= 0 {
    return self.publish_credit(payload_bytes).ready
  }
  let deadline = self.clock.now_us() + timeout_ms.to_int64() * 1000L
  while !self.publish_credit(payload_bytes).ready {
    self.pump_once(wait_ms=1)
    // A batch can include an ACK and still finish after the deadline.
    if !self.is_established() || self.clock.now_us() >= deadline {
      return false
    }
  }
  true
}

///|
/// Keep serving the connection for at least `hold_ms` after the last
/// one-shot publish. Then wait up to `timeout_ms` for all its media bytes
/// to be ACKed before sending PUBLISH_DONE on a separate control stream.
/// A transport ACK confirms receipt by the peer, not by its subscribers.
pub async fn MoqtClient::wait_publish_drained(
  self : MoqtClient,
  hold_ms~ : Int32 = 0,
  timeout_ms~ : Int32 = 15_000,
) -> Bool {
  let start = self.clock.now_us()
  let hold = if hold_ms > 0 { hold_ms.to_int64() * 1000L } else { 0L }
  let timeout = if timeout_ms > 0 { timeout_ms.to_int64() * 1000L } else { 0L }
  while self.is_established() {
    let elapsed = self.clock.now_us() - start
    if elapsed >= hold {
      if self.pending_uni_span() == 0UL {
        return true
      }
      if elapsed >= hold + timeout {
        return false
      }
    }
    let remaining = if elapsed < hold {
      hold - elapsed
    } else {
      hold + timeout - elapsed
    }
    self.pump_once(
      wait_ms=if remaining >= 10_000L {
        10
      } else {
        ((remaining + 999L) / 1000L).to_int()
      },
    )
  }
  false
}
