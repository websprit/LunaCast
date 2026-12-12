///|
/// Snapshot of this endpoint's QUIC application-data sender on the primary
/// path. RTT samples are in microseconds and zero before the first ACK.
/// `pto_us` is the base timeout before backoff. `pto_count` counts consecutive
/// probe timeouts and resets on ACK progress. `pto_events_total` counts
/// expirations for this sender since connection creation, including those
/// followed immediately by an ACK. A PTO does not imply packet loss.
/// `pacing_bytes_per_us` is zero while the sender is unpaced.
#valtype
pub struct TransportStats {
  rtt_sampled : Bool
  smoothed_rtt_us : Int64
  min_rtt_us : Int64
  latest_rtt_us : Int64
  rtt_var_us : Int64
  cwnd_bytes : Int64
  bytes_in_flight : Int64
  packets_in_flight : Int32
  pto_us : Int64
  pto_count : Int32
  pto_events_total : Int64
  pacing_bytes_per_us : Double
}

///|
/// Read sender feedback without pumping I/O or consuming events. For
/// example, `client.transport_stats().cwnd_bytes` returns the current
/// congestion window, including when the application has no queued data.
pub fn MoqtClient::transport_stats(self : MoqtClient) -> TransportStats {
  let sender = self.quic.sender
  let recovery = sender.recovery
  let rtt = recovery.rtt()
  {
    rtt_sampled: rtt.sampled(),
    smoothed_rtt_us: rtt.smoothed(),
    min_rtt_us: rtt.min(),
    latest_rtt_us: rtt.latest(),
    rtt_var_us: rtt.variation(),
    cwnd_bytes: recovery.window(),
    bytes_in_flight: recovery.in_flight(),
    packets_in_flight: recovery.flight.packets.length(),
    pto_us: recovery.pto(),
    pto_count: recovery.pto_count(),
    pto_events_total: self.pto_events_total,
    pacing_bytes_per_us: sender.pacing_rate(),
  }
}

///|
/// Both timer paths in ClientActivity run the primary sender's PTO once.
/// Observe the backoff change before receiving an ACK can clear it.
fn MoqtClient::tick_transport(self : MoqtClient, now_us : Int64) -> Unit {
  let recovery = self.quic.sender.recovery
  let before = recovery.pto_count()
  self.activity.tick(now_us)
  if recovery.pto_count() > before {
    self.pto_events_total += 1L
  }
}

///|
/// A receive batch must not keep restarting a full timeout while a paced
/// send is due. Round up to the native async timer's millisecond resolution.
fn recv_wait_ms(timeout : Int32, next_tx : Int64?, now : Int64) -> Int32 {
  guard next_tx is Some(at) else { return timeout }
  let left = at - now
  if left <= 0L {
    0
  } else if left >= timeout.to_int64() * 1000L {
    timeout
  } else {
    ((left + 999L) / 1000L).to_int()
  }
}
