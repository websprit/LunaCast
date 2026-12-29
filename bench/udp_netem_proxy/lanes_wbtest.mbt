///|
async test "netem LRU eviction joins blocked lane I/O and cancels delayed packets" {
  let upstream = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer upstream.close()
  let cfg = parse_args(["netem", "--rtt-ms=100"][:])
  let pool = LanePool::new(cfg, upstream.addr, capacity=2)
  let a = @socket.Addr::parse("127.0.0.1:10001")
  let b = @socket.Addr::parse("127.0.0.1:10002")
  let c = @socket.Addr::parse("127.0.0.1:10003")
  let buf = FixedArray::make(1024, b'\x00')
  @async.with_timeout(3000, () => {
    @async.with_task_group(group => {
      let first = pool.get_lane(group, a)
      let old = pool.get_lane(group, b)
      old.incoming.put((b"blocked", 0))
      let (_, old_addr) = upstream.recvfrom(buf)
      upstream.sendto(b"retired reply", old_addr)
      old.incoming.put((b"retired request", 50))
      @async.sleep(5)
      // Touch A after B. FIFO would evict A, while LRU must retire B.
      ignore(pool.get_lane(group, a))
      let fresh = pool.get_lane(group, c)
      assert_true(first.live.val)
      assert_false(old.live.val)
      assert_eq(pool.lanes.length(), 2)
      fresh.incoming.put((b"fresh request", 80))
      let (n, fresh_addr) = upstream.recvfrom(buf)
      assert_eq(Bytes::from_array(buf[:n]), b"fresh request")
      upstream.sendto(b"fresh reply", fresh_addr)
      let packet = pool.replies.get()
      assert_true(@driver.addr_eq(packet.dst, c))
      assert_eq(packet.bytes, b"fresh reply")
      assert_true(packet.live.val)
    })
  })
  for lane in pool.lanes {
    assert_false(lane.live.val)
  }
}

///|
async test "netem repeated eviction and lane recreation keep the live set bounded" {
  let upstream = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer upstream.close()
  let pool = LanePool::new(parse_args([][:]), upstream.addr, capacity=1)
  let buf = FixedArray::make(16, b'\x00')
  @async.with_timeout(3000, () => {
    @async.with_task_group(group => {
      for i in 0..<16 {
        let addr = @socket.Addr::parse("127.0.0.1:\{10000 + i % 2}")
        let lane = pool.get_lane(group, addr)
        assert_eq(pool.lanes.length(), 1)
        lane.incoming.put((b"ping", 0))
        let (_, peer) = upstream.recvfrom(buf)
        upstream.sendto(b"pong", peer)
        let reply = pool.replies.get()
        assert_true(@driver.addr_eq(addr, reply.dst))
        assert_eq(reply.bytes, b"pong")
      }
    })
  })
  assert_false(pool.lanes[0].live.val)
}

///|
async test "netem loopback routes out-of-order replies to distinct clients through a bounded link" {
  let upstream = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer upstream.close()
  let cfg = parse_args(
    [
      "netem",
      "--upstream=\{upstream.addr}",
      "--rtt-ms=2",
      "--cycle-ms=1000",
      "--dip-ms=100",
      "--dip-kbps=80",
      "--queue-bytes=1600",
    ][:],
  )
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let mut ready : @socket.Addr? = None
      group.spawn_bg(no_wait=true, () => {
        run_proxy(cfg, on_ready=addr => ready = Some(addr))
      })
      while ready is None {
        @async.pause()
      }
      let first = @socket.UdpClient(ready.unwrap())
      defer first.close()
      let second = @socket.UdpClient(ready.unwrap())
      defer second.close()
      let buf = FixedArray::make(64, b'\x00')
      first.send(b"")
      first.send(b"left")
      let (n1, a) = upstream.recvfrom(buf)
      assert_eq(Bytes::from_array(buf[:n1]), b"left")
      second.send(b"right")
      let (n2, b) = upstream.recvfrom(buf)
      assert_eq(Bytes::from_array(buf[:n2]), b"right")
      assert_false(@driver.addr_eq(a, b))
      upstream.sendto(b"R", b)
      upstream.sendto(b"L", a)
      let r = second.recv(buf)
      assert_eq(Bytes::from_array(buf[:r]), b"R")
      let l = first.recv(buf)
      assert_eq(Bytes::from_array(buf[:l]), b"L")
      first.send(b"again")
      let (n3, same) = upstream.recvfrom(buf)
      assert_true(@driver.addr_eq(a, same))
      assert_eq(Bytes::from_array(buf[:n3]), b"again")
    })
  })
}
