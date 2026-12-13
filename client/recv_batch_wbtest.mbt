///|
async test "receive burst has one shared deadline and a hard packet budget" {
  let mut now = 10_000L
  let mut seen = 0
  let receive : async () -> Int32 = () => 1
  recv_batch(8, None, () => now, receive, (_, _) => {
    now += 250L
    seen += 1
  })
  assert_eq(seen, 4)
  seen = 0
  recv_batch(8, Some(now + 500L), () => now, receive, (_, _) => {
    now += 250L
    seen += 1
  })
  assert_eq(seen, 2)
  seen = 0
  recv_batch(8, None, () => now, receive, (_, _) => seen += 1)
  assert_eq(seen, 16)
}

///|
async test "a read that completes before a timeout handoff is delivered exactly once" {
  let server = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let client = @socket.UdpClient(server.addr)
  defer client.close()
  let buf = FixedArray::make(32, b'\x00')
  let got = []
  for delay_at in 1..<=2 {
    for _ in 0..<delay_at {
      server.sendto(b"frame", client.addr)
    }
    let mut reads = 0
    let mut timer_won = false
    // Keep the pacing clock fixed. Only the real async timeout should
    // end this batch, even if the host preempts the test between reads.
    recv_batch(
      5,
      None,
      () => 10_000L,
      () => {
        let n = client.recv(buf)
        reads += 1
        if reads == delay_at {
          // Simulate the uncancellable pause after a successful Unix read.
          @async.protect_from_cancel(() => @async.sleep(20))
          timer_won = @async.is_being_cancelled()
        }
        n
      },
      (n, _) => got.push(Bytes::from_array(buf[:n])),
    )
    assert_eq(reads, delay_at)
    assert_true(timer_won)
  }
  assert_eq(got, [b"frame", b"frame", b"frame"])
}

///|
async test "a timeout before receipt cannot dispatch stale buffer contents" {
  // With two sleeps, a preempted event loop can resume the simulated
  // read before delivering the earlier timeout. This socket has no sender.
  let server = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let stale = FixedArray::make(4, b'x')
  let mut seen = 0
  let mut cancelled = false
  @async.with_timeout(5000, () => {
    recv_batch(
      1,
      None,
      () => 10_000L,
      () => {
        defer {
          cancelled = @async.is_being_cancelled()
        }
        let (n, _) = server.recvfrom(stale)
        n
      },
      (_, _) => seen += 1,
    )
  })
  assert_true(cancelled)
  assert_eq(seen, 0)
}
