///|
extern "c" fn ffi_udp_prepare(fd : Int32) -> Bool = "lunacast_udp_prepare"

///|
#borrow(packets, peers)
extern "c" fn ffi_udp_send_batch(
  fd : Int32,
  packets : FixedArray[Bytes],
  peers : FixedArray[@socket.Addr],
  count : Int32,
) -> Int32 = "lunacast_udp_send_batch"

///|
#borrow(buf, peer)
extern "c" fn ffi_udp_recv_now(
  fd : Int32,
  buf : FixedArray[Byte],
  peer : FixedArray[@socket.Addr],
) -> Int32 = "lunacast_udp_recv_now"

///|
/// A bounded turn for both directions. The TX lock protects the two send
/// arrays. Only the receive coroutine accesses the source address slot.
priv struct UdpBatch {
  fd : Int32
  packets : FixedArray[Bytes]
  peers : FixedArray[@socket.Addr]
  source : FixedArray[@socket.Addr]
  mut enabled : Bool
  mut rx_left : Int32
}

///|
fn UdpBatch::new(fd : Int32, addr : @socket.Addr) -> UdpBatch {
  {
    fd,
    packets: FixedArray::make(16, b""),
    peers: FixedArray::make(16, addr),
    source: [addr],
    enabled: true,
    rx_left: 0,
  }
}

///|
/// Flush only datagrams already released by QUIC. Never wait for a batch to
/// fill. A successful prefix is final, even if a later packet hit backpressure.
async fn UdpBatch::flush(
  self : UdpBatch,
  srv : @socket.UdpServer,
  count : Int32,
  stats : DriverStats?,
) -> Unit {
  let accepted = if count > 1 {
    ffi_udp_send_batch(self.fd, self.packets, self.peers, count)
  } else {
    0
  }
  if accepted < 0 {
    self.enabled = false
  }
  let done = if accepted > 0 { accepted } else { 0 }
  if stats is Some(st) {
    st.packets_out += done.to_uint64()
  }
  if done == count {
    // Successful async sendto normally yields once per packet. Give RX and
    // cancellation a turn even when every sendmmsg succeeds synchronously.
    @async.pause()
    return
  }
  for i in done..<count {
    send_udp_packet(srv, self.packets[i], self.peers[i], None, b""[:], stats)
    if stats is Some(st) {
      st.packets_out += 1UL
    }
  }
}

///|
/// The async socket owns all readiness waits. While datagrams are already
/// available, process at most one turn before returning to its fair scheduler.
async fn recv_udp_packet(
  srv : @socket.UdpServer,
  buf : FixedArray[Byte],
  batch : UdpBatch?,
) -> (Int32, @socket.Addr) {
  if batch is Some(io) && io.enabled {
    if io.rx_left > 0 {
      let n = ffi_udp_recv_now(io.fd, buf, io.source)
      if n >= 0 {
        io.rx_left -= 1
        return (n, io.source[0])
      }
    }
    io.rx_left = io.packets.length() - 1
  }
  srv.recvfrom(buf)
}
