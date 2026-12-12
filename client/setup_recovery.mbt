///|
/// Count fresh QUIC handshakes before TLS key establishment. Normal QUIC
/// packet retransmissions and application requests are not counted here.
pub fn MoqtClient::initial_restarts(self : MoqtClient) -> Int32 {
  self.initial_restarts
}

///|
/// Some peers ACK an incomplete, multi-packet ClientHello with our original
/// DCID as their SCID. After the missing bytes arrive they select a new SCID
/// for ServerHello. QUIC must reject the change on that connection. Allow
/// one full PTO for key progress, then try with fresh keys and connection IDs.
/// Keep the socket, trust policy and original caller deadline. No SETUP or
/// application request has gone out and a Retry or TLS failure is terminal.
fn MoqtClient::recover_initial(self : MoqtClient, now_us : Int64) -> Unit raise {
  if self.initial_started_us < 0L {
    self.initial_started_us = now_us
    return
  }
  let q = self.quic
  guard self.initial_restarts < 3 &&
    !self.setup_sent &&
    !self.closed &&
    q.phase() == Active &&
    !q.retried &&
    q.seen_server_cid &&
    q.server_scid == q.original_dcid &&
    q.hs_rx is None &&
    !q.is_connected() &&
    now_us - self.initial_started_us >= q.sender.recovery.pto() else {
    return
  }
  self.quic = (self.new_transport)()
  self.activity = @driver.ClientActivity::new(self.quic)
  self.initial_started_us = now_us
  self.initial_restarts += 1
}

///|
/// One timer per connection is enough. A single PING can elicit an ACK
/// covering all outstanding control streams, including earlier requests.
priv struct ControlProbe {
  sid : UInt64
  mut due_us : Int64
  expires_us : Int64
  mut left : Int32
}

///|
fn MoqtClient::watch_control(
  self : MoqtClient,
  sid : UInt64,
  now_us : Int64,
) -> Unit {
  self.control_probe = Some({
    sid,
    due_us: now_us + 200_000L,
    expires_us: now_us + 4_800_000L,
    left: 2,
  })
}

///|
fn MoqtClient::finish_control(self : MoqtClient, sid : UInt64) -> Unit {
  if self.control_probe is Some(probe) && probe.sid == sid {
    self.control_probe = None
  }
}

///|
/// A lost lone SETUP, PUBLISH or SUBSCRIBE has no later packet to expose
/// the gap. Probe using a fresh packet number under QUIC's normal congestion
/// control. An ACK lets QUIC recover the original stream range without ever
/// replaying the application request. Let an imminent PTO fire first.
fn MoqtClient::probe_control(self : MoqtClient, now_us : Int64) -> Unit {
  guard self.control_probe is Some(probe) && now_us >= probe.due_us else {
    return
  }
  let sender = self.quic.sender
  guard now_us < probe.expires_us &&
    self.quic.phase() == Active &&
    sender.recovery.pto_deadline() is Some(deadline) else {
    self.control_probe = None
    return
  }
  let rtt = sender.recovery.rtt()
  let margin = if rtt.sampled() { rtt.smoothed() * 2L } else { 200_000L }
  if deadline <= now_us + margin {
    probe.due_us = deadline + 50_000L
    return
  }
  sender.queue_control(Ping)
  probe.left -= 1
  if probe.left == 0 {
    self.control_probe = None
  } else {
    probe.due_us = now_us + 400_000L
  }
}
