///|
/// Receive and drive timers for one single-path native client.
struct ClientActivity {
  client : @conn.Client
  mut last_app_rx_us : Int64
}

///|
pub fn ClientActivity::new(client : @conn.Client) -> ClientActivity {
  { client, last_app_rx_us: client.last_rx, }
}

///|
pub fn ClientActivity::recv(
  self : ClientActivity,
  packet : Bytes,
  now_us : Int64,
) -> Unit raise {
  let space = self.client.core.application_space
  let before = space.largest_received()
  self.client.recv(packet, now_us)
  // recv also returns normally for dropped or unauthenticated datagrams.
  if space.largest_received() > before {
    self.last_app_rx_us = now_us
  }
}

///|
/// Queue a keepalive only after both handshake and authenticated application
/// traffic have gone idle. The pinned client's last_rx only tracks long headers.
pub fn ClientActivity::maybe_queue_keepalive(
  self : ClientActivity,
  now_us : Int64,
  interval_us~ : Int64 = 10_000_000L,
) -> Bool {
  now_us - self.last_app_rx_us >= interval_us &&
  maybe_queue_client_keepalive(self.client, now_us, interval_us~)
}

///|
pub fn ClientActivity::tick(self : ClientActivity, now_us : Int64) -> Unit {
  let client = self.client
  let timeout = client.idle_timeout
  // The pinned MoonQUIC client updates its read-only last_rx only on long
  // headers. After HANDSHAKE_DONE our single-path clients have no handshake
  // or extra path timers. Drive the remaining PTO when tick would close a
  // live connection. Let moonquic handle genuine idle and closing deadlines.
  if client.phase() == Active &&
    client.confirmed &&
    timeout > 0L &&
    now_us - client.last_rx >= timeout &&
    now_us - self.last_app_rx_us < timeout {
    ignore(client.sender.on_pto_timeout(now_us))
  } else {
    client.tick(now_us)
  }
}
