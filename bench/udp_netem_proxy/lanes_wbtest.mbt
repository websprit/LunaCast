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
