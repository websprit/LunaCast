///|
async fn expect_udp(
  srv : @socket.UdpServer,
  data : Bytes,
  io : UdpBatch?,
) -> @socket.Addr {
  let buf = FixedArray::make(64, b'\x00')
  let (n, from) = @async.with_timeout(2000, () => recv_udp_packet(srv, buf, io))
  assert_eq(Bytes::from_array(buf[:n]), data)
  from
}

///|
async test "UDP batch keeps destinations and received peers distinct" {
  for bind in ["127.0.0.1:0", "[::1]:0"] {
    let loopback = @socket.Addr::parse(bind)
    let sender = @socket.UdpServer(loopback)
    defer sender.close()
    let a = @socket.UdpServer(loopback)
    defer a.close()
    let b = @socket.UdpServer(loopback)
    defer b.close()
    let fd = udp_server_raw_fd(sender)
    let native = ffi_udp_prepare(fd)
    let io = UdpBatch::new(fd, sender.addr)
    let stats = DriverStats::new()
    io.packets[0] = b"one"
    io.peers[0] = a.addr
    io.packets[1] = b"two"
    io.peers[1] = b.addr
    io.flush(sender, 2, Some(stats))
    // A Linux container can deny sendmmsg even when socket setup succeeds.
    if !native ||
      @env.get_env_var("LUNACAST_TEST_REQUIRE_SENDMMSG") == Some("1") {
      assert_eq(io.enabled, native)
    }
    assert_eq(stats.packets_out, 2UL)
    assert_eq(stats.sendto_errors, 0UL)
    assert_true(addr_eq(expect_udp(a, b"one", None), sender.addr))
    assert_true(addr_eq(expect_udp(b, b"two", None), sender.addr))
    // Both replies are ready before the receive turn. Keep the first address
    // live across the next read, as QUIC does when indexing its sessions.
    a.sendto(b"a", sender.addr)
    b.sendto(b"b", sender.addr)
    io.rx_left = 2
    let from_a = expect_udp(sender, b"a", Some(io))
    let from_b = expect_udp(sender, b"b", Some(io))
    assert_true(addr_eq(from_a, a.addr))
    assert_true(addr_eq(from_b, b.addr))
    if io.enabled {
      assert_eq(io.rx_left, 0)
    }
  }
}

///|
async test "UDP short batch retries only the unsent suffix and reports the failing datagram" {
  let loopback = @socket.Addr::parse("127.0.0.1:0")
  let sender = @socket.UdpServer(loopback)
  defer sender.close()
  let receiver = @socket.UdpServer(loopback)
  defer receiver.close()
  let io = UdpBatch::new(udp_server_raw_fd(sender), receiver.addr)
  let stats = DriverStats::new()
  io.packets[0] = b"prefix"
  // EMSGSIZE on the second packet makes Linux return a successful prefix.
  io.packets[1] = Bytes::make(65536, 0)
  io.packets[2] = b"suffix"
  io.flush(sender, 3, Some(stats))
  assert_eq(stats.packets_out, 3UL)
  assert_eq(stats.sendto_errors, 1UL)
  ignore(expect_udp(receiver, b"prefix", None))
  ignore(expect_udp(receiver, b"suffix", None))
}

///|
async test "idle UDP batch returns to cancellable socket wait and restarts" {
  let srv = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer srv.close()
  let io = UdpBatch::new(udp_server_raw_fd(srv), srv.addr)
  io.rx_left = 1
  let buf = FixedArray::make(16, b'\x00')
  let result = @async.with_timeout_opt(10, () => {
    recv_udp_packet(srv, buf, Some(io))
  })
  assert_true(result is None)
  io.packets[0] = b"single"
  io.flush(srv, 1, None)
  assert_true(addr_eq(expect_udp(srv, b"single", Some(io)), srv.addr))
}
